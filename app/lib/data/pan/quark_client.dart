// 夸克网盘接口（2026-12-03）。照抄 `D:\个人知识库\qk-share\qk-share.py`
// 的请求形状 —— 那套已经在桌面端跑了几十次，参数名不要再发明。
//
// ## 用到哪五个接口
//
//   POST /1/clouddrive/share/sharepage/token   拿 stoken
//   POST /1/clouddrive/share/sharepage/detail   读分享目录（根层）
//   POST /1/clouddrive/file                     建目录
//   POST /1/clouddrive/share/sharepage/save     转存
//   POST /1/clouddrive/file/download            取播放直链
//   GET  /1/clouddrive/file/sort                列自己的目录
//   GET  /1/clouddrive/task                     等转存任务
//
// ## 已知坑（qk-share 里踩过，这里照做）
//
// · **递归遍历分享子目录会刷新 share token**，旧 stoken 立刻 403。
//   所以这里只读根层，且转存前**重新取一次** token。
// · 转存是异步任务：save 返回 task_id，必须轮询 /task 到 status==2。
// · 所有请求固定带 `pr=ucpro&fr=pc`，缺了会被当成旧版客户端。
library;

import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../infra/trace.dart';
import 'pan_member_info.dart';

/// 网盘接口错误。[status] 是 HTTP 层或业务层状态码，0 = 网络异常。
class QuarkException implements Exception {
  QuarkException(this.message, {this.status = 0});

  final String message;
  final int status;

  @override
  String toString() => message;
}

/// 登录失效（2026-12-03）。
///
/// 夸克对「Cookie 过期」的回应**不是 403**，是
/// `{"status":401,"code":31001,"message":"require login [guest]"}`。
/// 它和「直链签名过期（403）」是两回事：前者重取多少次都没用，
/// 只能让用户重新登录；后者重取一次就好。所以单独一个类型。
class QuarkAuthException extends QuarkException {
  QuarkAuthException({super.status = 401}) : super('夸克登录已过期，请重新登录');
}

/// 分享包 / 自己网盘里的一个条目。
class QuarkEntry {
  QuarkEntry({
    required this.fid,
    required this.name,
    required this.size,
    required this.isDir,
    this.shareToken = '',
  });

  final String fid;
  final String name;
  final int size;
  final bool isDir;

  /// 分享目录里才有（转存时必须一起提交）。自己的文件为空。
  final String shareToken;

  factory QuarkEntry.fromJson(Map m) => QuarkEntry(
        fid: '${m['fid'] ?? ''}',
        name: '${m['file_name'] ?? ''}',
        size: int.tryParse('${m['size'] ?? 0}') ?? 0,
        isDir: m['dir'] == true || m['file_type'] == 0,
        shareToken: '${m['share_fid_token'] ?? ''}',
      );

  bool get isVideo => !isDir && _videoExt.hasMatch(name.toLowerCase());

  static final RegExp _videoExt =
      RegExp(r'\.(mp4|mkv|m3u8|ts|flv|mov|avi|wmv|m4v)$');
}

/// 一条播放直链 + 它大概什么时候过期。
class QuarkLink {
  const QuarkLink(this.url, this.expireAt);

  final String url;
  final DateTime expireAt;
}

/// 请求分两级（2026-12-03）：
///
/// · [read]：列目录 / 详情 / 取直链 / 轮询任务 —— 只读，间隔 150ms
/// · [write]：建目录 / 转存 —— 会改用户网盘，间隔 200ms
///
/// **两个闸各自记 `lastRequestAt`、各自排队**，互不阻塞。
/// 否则会出现这种坏情况：用户正在转存一部剧（8 个写请求连发），
/// 这时点播放要取直链，却排在那 8 个请求后面 —— 表现是「点播放没反应」。
enum QuarkGateKind { read, write }

/// 串行 + 最小间隔的请求闸。
///
/// 夸克对短时间内的密集请求会风控，而风控不像 401 那样好认 ——
/// 表现是「一会儿成功一会儿失败」，查起来极费劲。
///
/// 注意是**补差**不是硬等：只补 `gap - (now - last)` 那一段，
/// 人手点（间隔本来就 >200ms）几乎零成本。
class QuarkGate {
  QuarkGate._();

  static const int readGapMs = 150;
  static const int writeGapMs = 200;

  /// D2（2026-12-06）：read 闸从「全局单链」改成「窗口多链」。
  ///
  /// ## 为什么改
  ///
  /// 改造前所有 read 请求挂在**同一条 Future 链**上 —— 严格一次一个。
  /// 实测（EXEC §8.29）：探活 24 条、3 并发 worker，从 `agg.search` 到
  /// `search.probe.done` 用了 **28.9 秒**，而同期 `pan.gate` 的 `wait=` 一条都没打
  /// —— 说明卡的不是 150ms 间隔，而是**链本身**：每条请求 ~1s RTT，串起来就是 24×1s。
  ///
  /// 现在 read 走 [readWindow] 条独立链（默认 3，与探活 worker 数对齐）：
  /// 每条链内部仍守 150ms 间隔，链之间并行。
  /// **write 闸保持单链 200ms**，一个字都没动 —— 风控主要盯写（转存/建目录）。
  ///
  /// 回滚：`kQuarkReadWindow = 1` 即回到改造前的全局串行。
  static const int readWindow = 3;

  /// 回滚开关：置 1 立刻退回全局串行（写死 1 即旧行为）。
  static const int kQuarkReadWindow = readWindow;

  static final Map<String, Future<void>> _tail = <String, Future<void>>{};
  static final Map<String, DateTime> _last = <String, DateTime>{};

  /// read 窗口的轮转下标。
  static int _rr = 0;

  /// 排队执行。同一 (kind, slot) 串行；不同 slot 之间并行。
  static Future<T> run<T>(QuarkGateKind kind, Future<T> Function() fn) {
    final slots = kind == QuarkGateKind.write
        ? 1
        : (kQuarkReadWindow < 1 ? 1 : kQuarkReadWindow);
    final slot = slots == 1 ? 0 : (_rr = (_rr + 1) % slots);
    final key = '${kind.name}#$slot';
    final prev = _tail[key] ?? Future<void>.value();
    final minGap = kind == QuarkGateKind.write ? writeGapMs : readGapMs;
    final c = Completer<T>();
    _tail[key] = () async {
      await prev;
      final last = _last[key] ?? DateTime.fromMillisecondsSinceEpoch(0);
      final gap = DateTime.now().difference(last).inMilliseconds;
      if (gap < minGap) {
        final wait = minGap - gap;
        trace('pan.gate',
            'kind=${kind.name} slot=$slot wait=${wait}ms gap=${gap}ms');
        await Future<void>.delayed(Duration(milliseconds: wait));
      }
      _last[key] = DateTime.now();
      try {
        c.complete(await fn());
      } catch (e, st) {
        c.completeError(e, st);
      }
    }();
    return c.future;
  }
}

class QuarkClient {
  QuarkClient(this.cookie);

  final String cookie;

  static const String _base = 'https://drive-pc.quark.cn';

  /// 桌面版 UA：夸克按 UA 决定是否走 PC 接口。
  /// **必须是夸克 PC 客户端的 UA**（2026-12-04 实测定位）。
  ///
  /// 用浏览器 UA 调 `/file/download`，服务端按「网页端」处理，
  /// 单文件超过限制就回 `400 / code=23018 download file size limit`
  /// —— 跟账号是不是会员无关（龙哥的号是会员照样被拦，4.2G 的 mp4 必失败）。
  /// 换成客户端 UA 同一个 fid 直接 200 并给出 `download_url`。
  static const String ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 '
      'Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch';

  /// 给代理层用的请求头（Cookie 只在这里交给代理，不进 trace）。
  Map<String, String> get mediaHeaders => <String, String>{
        'Cookie': cookie,
        'Referer': 'https://pan.quark.cn/',
        'User-Agent': ua,
      };

  /// D2（2026-12-06）：共用一条 http.Client —— 它内部维护连接池，
  /// 省掉每个请求都重做 TCP+TLS（与 D8 同思路，只是这一层走 package:http）。
  static final http.Client _http = http.Client();

  static const Duration _timeout = Duration(seconds: 20);

  Map<String, String> _headers({bool json = false}) => <String, String>{
        'Cookie': cookie,
        'Referer': 'https://pan.quark.cn/',
        'Origin': 'https://pan.quark.cn',
        'User-Agent': ua,
        if (json) 'Content-Type': 'application/json',
      };

  Uri _uri(String path, [Map<String, String>? params]) => Uri.parse('$_base$path')
      .replace(queryParameters: <String, String>{
    'pr': 'ucpro',
    'fr': 'pc',
    ...?params,
  });

  Future<Map<String, dynamic>> _get(String path,
      [Map<String, String>? params]) async {
    http.Response r;
    try {
      r = await QuarkGate.run(QuarkGateKind.read,
          () => _http.get(_uri(path, params), headers: _headers()).timeout(_timeout));
    } catch (e) {
      throw QuarkException('网络异常：$e');
    }
    return _decode(path, r);
  }

  /// [kind] 决定走哪个闸：只读接口传 [QuarkGateKind.read]，
  /// 会改用户网盘的（建目录 / 转存）用默认的 write。
  Future<Map<String, dynamic>> _post(String path, Map<String, dynamic> body,
      [Map<String, String>? params,
      QuarkGateKind kind = QuarkGateKind.write]) async {
    http.Response r;
    try {
      r = await QuarkGate.run(kind, () => _http
          .post(_uri(path, params),
              headers: _headers(json: true), body: jsonEncode(body))
          .timeout(_timeout));
    } catch (e) {
      throw QuarkException('网络异常：$e');
    }
    return _decode(path, r);
  }

  Map<String, dynamic> _decode(String path, http.Response r) {
    Map<String, dynamic> m;
    try {
      final j = jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true));
      m = j is Map<String, dynamic> ? j : <String, dynamic>{};
    } catch (_) {
      // 401 时夸克回的是 HTML 登录页，不是 JSON
      throw QuarkException('接口返回非 JSON（HTTP ${r.statusCode}），Cookie 可能失效',
          status: r.statusCode);
    }
    final status = (m['status'] is num) ? (m['status'] as num).toInt() : r.statusCode;
    final code = '${m['code'] ?? ''}';
    if (status != 200) {
      // 401 / 31001 = 登录失效：重试没有意义，交给上层弹「重新登录」
      if (status == 401 || code == '31001') {
        trace('pan.api.auth', 'path=$path status=$status code=$code');
        throw QuarkAuthException(status: status == 401 ? 401 : 31001);
      }
      final msg = '${m['message'] ?? m['code'] ?? 'HTTP $status'}';
      // 23018 = 夸克「单文件下载大小超限」（2026-12-03 真机抓到的原文：
      // `download file size limit`）。这是**账号档位**的限制，重试多少遍都一样，
      // 必须翻成人话，否则用户在「播放失败 / 请重试」里出不来。
      if (code == '23018' || msg.contains('file size limit')) {
        // 2026-12-04：这个错**不是会员档位** —— 浏览器 UA 会被当网页端限大小，
        // 换客户端 UA 就好了（见 [ua] 的注释）。真出现说明该文件确实超限。
        throw QuarkException(
            '夸克拒绝下载这个文件（单文件大小超限）；换个小一点的资源试试',
            status: status);
      }
      // 带上 code/msg：400 这类「只说失败不说原因」的，光看状态码定位不了
      // （2026-12-03 取直链 400，查了半天才知道要打 body）。
      trace('pan.api.err', 'path=$path status=$status code=$code msg=$msg');
      throw QuarkException(spaceHint(msg) ?? msg, status: status);
    }
    final d = m['data'];
    return d is Map<String, dynamic> ? d : <String, dynamic>{'raw': d};
  }

  /// 「空间不足」这类失败夸克只给一句英文/含糊文案，用户看不懂也猜不到。
  /// 命中关键词就换成能照着做的话；没命中返回 null（保留原话）。
  static String? spaceHint(String msg) {
    final s = msg.toLowerCase();
    if (s.contains('space') ||
        s.contains('no space') ||
        s.contains('capacity') ||
        msg.contains('空间') ||
        msg.contains('容量不足') ||
        msg.contains('已满')) {
      return '网盘空间不足：去夸克清理一些文件，或在网盘设置里扩容后再试';
    }
    if (s.contains('forbidden') || s.contains('permission')) {
      return '没有权限转存这个分享（可能被分享者限制）';
    }
    return null;
  }

  /// 校验登录态。true = Cookie 还能用。
  Future<bool> checkLogin() async {
    try {
      final d = await _get('/1/clouddrive/member');
      return '${d['member_type'] ?? ''}'.isNotEmpty;
    } catch (e) {
      trace('pan.login.err', '$e');
      return false;
    }
  }

  /// 刷新会话：拿一份新的 `__puus`（2026-12-09）。
  ///
  /// ## 为什么需要它
  ///
  /// 夸克 Cookie 里的 `__puus` 是**有寿命的会话字段**（服务端 `Max-Age=86400`）。
  /// 它过期后**接口层照样宽松**：`/member`、`/file/download` 都 200、照样发直链；
  /// 但取流 CDN（`dl-pc-zb.drive.quark.cn`）严格校验它，一律回 412
  /// Precondition Failed —— 真机上就是「播放失败」。
  ///
  /// 实测（docs/AUDIT-网盘夸克直链412诊断-20261209.md）：
  /// · 请求里**不带** `__puus` 打一次 `/member`，服务端会在 `Set-Cookie` 里
  ///   回一个新 `__puus`（`Max-Age=86400`）；
  /// · 把它并回 Cookie，同一个 fid 立刻 206（`video/mp4` + 正常 `Content-Range`）；
  /// · 不需要用户重新扫码 —— 只要 `__pus` 那一层还没过期。
  ///
  /// 返回 `null` = 没刷到（`/member` 也 401 → 真的该重新登录了）。
  /// 返回**新 Cookie 串但不落盘** —— 落盘由调用方决定（`PanAccount.save`）。
  Future<String?> refreshSession() async {
    // 请求里去掉 `__puus` / `tfstk`：服务端正是靠「没带旧 __puus」才肯发新的。
    // `tfstk` 与取流无关，且带旧值只会互相干扰。
    final parts = <String>[];
    for (final seg in cookie.split(';')) {
      final t = seg.trim();
      if (t.isEmpty) continue;
      final k = t.split('=').first.trim();
      if (k == '__puus' || k == 'tfstk') continue;
      parts.add(t);
    }
    final head = <String, String>{
      'Cookie': parts.join('; '),
      'Referer': 'https://pan.quark.cn/',
      'Origin': 'https://pan.quark.cn',
      'User-Agent': ua,
    };
    http.Response r;
    try {
      r = await QuarkGate.run(
          QuarkGateKind.read,
          () => _http
              .get(_uri('/1/clouddrive/member'), headers: head)
              .timeout(_timeout));
    } catch (e) {
      trace('pan.session.err', '$e');
      return null;
    }
    final fresh = _puusOf(r);
    if (fresh == null) {
      // 401 / 31001 也落在这里：`__pus` 那层也过期了，只能重新登录。
      trace('pan.session.none', 'status=${r.statusCode}');
      return null;
    }
    // 并回旧串：其它字段原样保留，`__puus` 换成新的，旧的 `tfstk` 丢掉。
    final out = <String>[];
    for (final seg in cookie.split(';')) {
      final t = seg.trim();
      if (t.isEmpty) continue;
      final k = t.split('=').first.trim();
      if (k == '__puus' || k == 'tfstk') continue;
      out.add(t);
    }
    out.add('__puus=$fresh');
    final merged = out.join('; ');
    // 只打状态码与长度，不打 Cookie 内容（红线 5）。
    trace('pan.session.ok',
        'status=${r.statusCode} old=${cookie.length} new=${merged.length}');
    return merged;
  }

  /// 从响应里抠出 `__puus` 的值。
  ///
  /// 必须**逐条 header** 取（`headersSplitValues`），不能按逗号切整串 ——
  /// `Expires=Thu, 10-Dec-2026` 里就有逗号，切完会把值劈成两半。
  static String? _puusOf(http.Response r) {
    const key = '__puus=';
    final list = r.headersSplitValues['set-cookie'] ?? const <String>[];
    for (final c in list) {
      for (final seg in c.split(';')) {
        final t = seg.trim();
        if (t.startsWith(key) && t.length > key.length) {
          return t.substring(key.length);
        }
      }
    }
    return null;
  }

  /// 会员 / 容量快照（2026-12-05，我的页账号卡要显示「有效期」和「网盘空间」）。
  ///
  /// 复用现成的 `/1/clouddrive/member`（`checkLogin` 用的就是它），
  /// 它除 `member_type` 外还带到期时间和容量。各端字段名略有差异，
  /// 这里做容错并打一条原始 JSON，方便对字段。
  Future<PanMemberInfo?> memberInfo() async {
    try {
      final d = await _get('/1/clouddrive/member');
      trace('pan.member.raw', '$d');
      return PanMemberInfo(
        type: '${d['member_type'] ?? ''}',
        // 2026-12-05 实测：夸克这叫 `exp_at`（还有 `super_vip_exp_at` 同值），
        // 不是 member_expire_at / expire_at 那些想当然的名字。
        expireAt: d['exp_at'] ?? d['super_vip_exp_at'] ?? d['member_expire_at'],
        total: (d['total_capacity'] ?? d['capacity'] ?? 0) as num,
        used: (d['use_capacity'] ?? d['used_capacity'] ?? 0) as num,
      );
    } catch (e) {
      trace('pan.member.err', '$e');
      return null;
    }
  }

  /// 取分享 token。[pdirFid] 固定传 '0'（只读根层，见文件头「已知坑」）。
  Future<String> shareToken(String pwdId, {String passcode = ''}) async {
    final info = await shareTokenInfo(pwdId, passcode: passcode);
    return info.stoken;
  }

  /// 取分享 token，**同时带回服务端认的 `pwd_id`**。
  ///
  /// 2026-12-07（网盘转存 403/41020「转存文件token校验异常」）：
  /// 目录里的那串 `pwd_id` 是我们从分享链接解析出来的，服务端 `sharepage/token`
  /// 的响应里**还会回一个它自己的 `pwd_id`**。读接口（token/detail）对这个差异
  /// 宽容，写接口（save）不宽容 —— 一旦两者不一致，save 就报 41020，
  /// 而 detail 一切正常（真机实测：读全通、写必拒、与分享/时间无关）。
  /// 这里把响应里的 `pwd_id` 带出来，`saveAll` 用它。
  Future<({String stoken, String pwdId})> shareTokenInfo(String pwdId,
      {String passcode = ''}) async {
    final d = await _post(
        '/1/clouddrive/share/sharepage/token', <String, dynamic>{
      'pwd_id': pwdId,
      'passcode': passcode,
      'pdir_fid': '0',
    }, null, QuarkGateKind.read);
    final st = '${d['stoken'] ?? ''}';
    if (st.isEmpty) throw QuarkException('分享需要提取码或已失效');
    final echo = '${d['pwd_id'] ?? ''}';
    trace('pan.share.token',
        'in=${pwdId.length > 8 ? pwdId.substring(0, 8) : pwdId} out=${echo.length > 8 ? echo.substring(0, 8) : echo} same=${echo == pwdId} stokenLen=${st.length}');
    return (stoken: st, pwdId: echo.isEmpty ? pwdId : echo);
  }

  /// 读分享根目录。
  /// 列分享里的文件（`pdirFid` = '0' 是根层，子目录传该目录的分享 fid）。
  Future<List<QuarkEntry>> shareDetail(String pwdId, String stoken,
      {String pdirFid = '0'}) async {
    final d = await _get('/1/clouddrive/share/sharepage/detail', <String, String>{
      'pwd_id': pwdId,
      'stoken': stoken,
      'pdir_fid': pdirFid,
      'force': '0',
      '_page': '1',
      '_size': '100',
      '_fetch_banner': '0',
      '_fetch_share': '0',
      '_fetch_total': '1',
      '_sort': 'file_type:asc,updated_at:desc',
    });
    final list = d['list'];
    final out = <QuarkEntry>[];
    if (list is List) {
      for (final e in list) {
        if (e is Map) out.add(QuarkEntry.fromJson(e));
      }
    }
    return out;
  }

  /// 列自己的目录。
  Future<List<QuarkEntry>> listDir(String pdirFid) async {
    final d = await _get('/1/clouddrive/file/sort', <String, String>{
      'pdir_fid': pdirFid,
      '_page': '1',
      '_size': '200',
      '_fetch_total': '1',
      '_fetch_sub_dirs': '0',
      '_sort': 'file_type:asc,updated_at:desc',
    });
    final list = d['list'];
    final out = <QuarkEntry>[];
    if (list is List) {
      for (final e in list) {
        if (e is Map) out.add(QuarkEntry.fromJson(e));
      }
    }
    return out;
  }

  /// 在 [parentFid] 下找同名目录，没有就建。返回目录 fid。
  Future<String> ensureDir(String name, String parentFid) async {
    for (final e in await listDir(parentFid)) {
      if (e.isDir && e.name == name) return e.fid;
    }
    final d = await _post('/1/clouddrive/file', <String, dynamic>{
      'pdir_fid': parentFid,
      'file_name': name,
      'dir_path': '',
      'dir_init_lock': false,
    });
    final fid = '${d['fid'] ?? ''}';
    if (fid.isEmpty) throw QuarkException('建目录失败：$name');
    trace('pan.mkdir', 'name=$name parent=$parentFid');
    return fid;
  }

  /// 转存 [entries] 到 [toPdirFid]，等到任务完成。
  Future<void> saveAll({
    required List<QuarkEntry> entries,
    required String toPdirFid,
    required String pwdId,
    required String stoken,
  }) async {
    if (entries.isEmpty) throw QuarkException('分享里没有可转存的文件');
    final d = await _post('/1/clouddrive/share/sharepage/save', <String, dynamic>{
      'fid_list': entries.map((e) => e.fid).toList(),
      'fid_token_list': entries.map((e) => e.shareToken).toList(),
      'to_pdir_fid': toPdirFid,
      'pwd_id': pwdId,
      'stoken': stoken,
      'pdir_fid': '0',
      'scene': 'link',
    });
    final taskId = '${d['task_id'] ?? ''}';
    if (taskId.isEmpty) return; // 有的账号直接同步完成，没有 task_id
    await _waitTask(taskId);
  }

  /// 轮询转存任务到 status==2（成功）。3 = 失败。最多等 90 秒（qk-share 同值）。
  Future<void> _waitTask(String taskId) async {
    final sw = Stopwatch()..start();
    var i = 0;
    while (sw.elapsed < const Duration(seconds: 90)) {
      final d = await _get('/1/clouddrive/task', <String, String>{
        'task_id': taskId,
        'retry_index': '$i',
      });
      final st = (d['status'] is num) ? (d['status'] as num).toInt() : -1;
      if (st == 2) {
        trace('pan.save', 'ok +${sw.elapsedMilliseconds}ms');
        return;
      }
      if (st == 3) {
        // 转存失败里最常见的就是空间不足 / 分享失效，别只甩一句「转存失败」
        final msg = '${d['message'] ?? d['msg'] ?? ''}';
        throw QuarkException(spaceHint(msg) ?? '转存失败（分享可能已失效或空间不足）');
      }
      i++;
      await Future<void>.delayed(const Duration(milliseconds: 800));
    }
    throw QuarkException('转存超时');
  }

  /// 重命名网盘里的一个文件。
  ///
  /// 2026-12-04（P0-3）：转存后按「版本标签 + 原扩展名」改名，对齐沃TV
  ///（它转存后网盘里是 `4K HDR 高码率.mkv` 这种，不是分享里的原始长文件名）。
  /// 走写闸 —— 改的是用户网盘。
  Future<void> rename(String fid, String fileName) async {
    await _post('/1/clouddrive/file/rename', <String, dynamic>{
      'fid': fid,
      'file_name': fileName,
    });
    trace('pan.rename', 'fid=$fid name=$fileName');
  }

  /// 取播放直链。
  ///
  /// 直链几十分钟就 403，所以返回里带 [QuarkLink.expireAt]：
  /// 能从 URL 参数里读出过期时间就用它，读不出来按 20 分钟保守估。
  Future<QuarkLink> download(String fid) async {
    // 取直链是**读**：播放时 403 重取要走读闸，不能被后台转存的写请求挡住
    final d = await _post('/1/clouddrive/file/download', <String, dynamic>{
      'fids': <String>[fid],
    }, null, QuarkGateKind.read);
    final raw = d['raw'] ?? d;
    String url = '';
    if (raw is List && raw.isNotEmpty && raw.first is Map) {
      url = '${(raw.first as Map)['download_url'] ?? ''}';
    } else if (d['download_url'] != null) {
      url = '${d['download_url']}';
    }
    if (url.isEmpty) throw QuarkException('取直链失败（账号可能被限流）');
    return QuarkLink(url, _expireOf(url));
  }

  /// 视频播放地址（`/file/video/preview`）。
  ///
  /// 2026-12-04：`file/download` 给的是**原始文件**直链（`dl-pc-zb.drive.quark.cn`），
  /// 实测被 CDN 回 412（Tengine 签名校验），而沃TV 同一账号同一文件能播 ——
  /// 差别就在这个接口：夸克给视频单开的 `preview`，会 302 到转码/切片地址
  ///（m3u8 或分片 mp4），播放器不需要对 4G 文件做尾部 seek。
  ///
  /// 返回 `null` = 这个文件没有预览地址（非视频 / 接口拒绝），调用方回落到
  /// [download]。
  Future<String?> videoPreview(String fid) async {
    final uri = _uri('/1/clouddrive/file/video/preview', <String, String>{
      'fid': fid,
    });
    try {
      final c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      try {
        final req = await c.getUrl(uri);
        // 不跟随：302 的 Location 就是要播的地址，跟下去会把 body 吃进内存。
        req.followRedirects = false;
        _headers().forEach(req.headers.set);
        final r = await req.close().timeout(const Duration(seconds: 10));
        if (r.statusCode == 301 ||
            r.statusCode == 302 ||
            r.statusCode == 303 ||
            r.statusCode == 307 ||
            r.statusCode == 308) {
          final loc = r.headers.value('location');
          await r.drain<void>();
          if (loc != null && loc.startsWith('http')) return loc;
          return null;
        }
        // 有的返回 200 + JSON（里面带 m3u8/mp4 地址）
        final body = await r.transform(utf8.decoder).join();
        if (r.statusCode == 200 && body.contains('http')) {
          final m = RegExp(r'https?://[^"\s]+\.(?:m3u8|mp4)[^"\s]*')
              .firstMatch(body);
          if (m != null) return m.group(0);
        }
        trace('pan.preview.none', 'fid=$fid status=${r.statusCode}');
        return null;
      } finally {
        c.close(force: true);
      }
    } catch (e) {
      trace('pan.preview.err', 'fid=$fid $e');
      return null;
    }
  }

  /// 从直链里抠过期时间：`x-oss-expires` / `Expires` 都是 unix 秒。
  /// 抠不到就按 20 分钟估（夸克实测几十分钟，估早了只是多重取一次）。
  static DateTime _expireOf(String url) {
    final now = DateTime.now();
    try {
      final q = Uri.parse(url).queryParameters;
      for (final k in const ['x-oss-expires', 'Expires', 'expires']) {
        final v = int.tryParse(q[k] ?? '');
        if (v != null && v > 0) {
          final t = DateTime.fromMillisecondsSinceEpoch(v * 1000);
          // 留 60 秒余量，别卡着边界用
          final t2 = t.subtract(const Duration(seconds: 60));
          if (t2.isAfter(now)) return t2;
        }
      }
    } catch (_) {}
    return now.add(const Duration(minutes: 20));
  }
}
