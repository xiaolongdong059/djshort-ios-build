// S1 本机视频代理（2026-11-30；S4 段缓存 2026-12-01；对照沃TV `HongguoVideoProxy`）。
//
// ## 干什么
//
// 播放器不再直连 CDN，而是永远开一条**本机固定形态**的地址：
//
//   mpv → http://127.0.0.1:<port>/v/<id>.mp4
//        └─ 代理按 Range 透传到源站（补 UA），密文流回给 ffmpeg 解密
//
// ## S4 段缓存（2026-12-01）
//
// **写透式**：不清空、不分块拉——上游原样流式回给 mpv 的**同一时刻**
// 追加写进磁盘缓存；下次同一 id 再来（重看/回拖/换实例）直接读盘。
//
// 为什么不分块：实测上游首字节 83~171ms（n=5），把 8MB 拆成 8 个 1MB
// 请求会多付 1 秒级延迟，起播直接变慢——违背 S1 的初衷。
// 写透零额外延迟，命中时又完全不回源。
//
// **id 用 `hg://` 原地址**（不含签名）：红果每次 open 都重新 mint 直链，
// 按 http 地址做键永远 miss；按 sid/集号/清晰度做键才跨签名稳定。
//
// ## 红线
//
//   · 只绑 `InternetAddress.loopbackIPv4`，外部不可达；
//   · 只接受本服务 publish 过的 id，不做任意 URL 开放代理（防 SSRF）；
//   · Range 语义完整透传：命中前缀 + 回源续接，Content-Range 自己算；
//   · 解密 key 不经过这一层（mpv 侧 demuxer-lavf-o 照旧，S2 才接管）；
//   · 缓存有上限（[_kCacheMaxBytes]），超了淘汰最旧的 id，不动正在用的那个。
//
// ## trace 约定
//
//   proxy.listen / publish / open / up / done / err   （S1）
//   proxy.cache.hit    纯缓存命中（不回源）
//   proxy.cache.part   前缀命中、剩余回源续接
//   proxy.cache.miss   未命中，回源 + 写透
//   proxy.cache.write  写透进度（每 4MB 一条，避免刷屏）
//   proxy.cache.evict  淘汰
//
// 网盘通道（2026-12-03，只加 /pan/，其余全部复用）：
//   pan.publish  登记路由（只打头名，不打值）
//   pan.open     进 /pan/ 请求（miss = 没 publish 过）
//   pan.range    透传回上游状态 + Content-Range（拖进度看这条）
//   pan.redirect 302 跳转（只打域名，跨域时 cookie=drop）
//   pan.auth.expired 上游 401 / code=31001 → 直接 401，不重试
//   pan.expire   直链过期，先刷新
//   pan.refresh  重取直链（ok / fail / err）
//   pan.cache.hit / pan.cache.partial  整段命中 / 只有半段（不算命中）
//   pan.done / pan.abort / pan.err
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../../infra/trace.dart';
import './cenc.dart';

/// S4 缓存开关（编译期）。关掉 = 纯 S1 透传，一行回滚。
const bool kProxyCacheEnabled = true;

/// S2 解密开关（编译期）。关掉 = 回到「mpv 自己用 demuxer-lavf-o 解密」。
const bool kCencDecryptEnabled = true;

/// 单 id 缓存上限 64MB（1080p 短剧单集 8~20MB，够放 3~4 集）。
const int _kCacheMaxBytes = 64 << 20;

/// 「整段缓存命中」的最小可信长度。
///
/// 2026-12-04 真机实证：`pan.cache.hit 0-11991/11992`（11992 B ≈ 12KB）
/// 之后 mpv 立刻报 `Failed to recognize file format` —— 那份 12KB 缓存是
/// 早期 `file/video/preview` 分支留下的 m3u8 分片列表，被当成「整段视频」
/// 直接吐给了播放器。用户看到的就是「点播放一直转圈、没有任何日志」。
///
/// 视频不可能只有几十 KB，低于这个门槛一律不算命中，宁可回源。
const int _kMinFullHitBytes = 1 << 20;

/// 网盘缓存键的版本前缀。
///
/// 换版本 = 旧网盘缓存全部作废（不清红果的：红果键不带这个前缀）。
/// 这次换是因为上面那批 m3u8 残骸必须彻底出局，只靠长度门槛不够干净。
const String _kPanCacheVer = 'p2_';

/// 写透进度打点粒度。
const int _kWriteTraceStep = 4 << 20;

/// 跨域跳转时 Referer 的处理方式（2026-12-03）。
///
/// 跨 origin（跳到 CDN）时 Cookie 一定要丢；Referer 有两种选择，
/// 哪个能过要看真机 trace：
/// · [PanRefererMode.toTarget]：换成目标域名（有些 CDN 防盗链要求 Referer 归属自己）
/// · [PanRefererMode.drop]：一起丢掉（不泄露来源，但可能被拒）
///
/// 真机上 `pan.redirect` 后面紧跟 403，就是这里选错了，改这一行再试。
enum PanRefererMode { toTarget, drop }

const PanRefererMode kPanCrossOriginReferer = PanRefererMode.toTarget;

/// B 路线（2026-12-01 晚）：解析 moov 时拉下来的头部密文，解密后落盘多少。
///
/// 为什么是 192KB：红果实测 moov 在前 160KB 内（`docs/S0-B-cenc-format.md`），
/// mpv 拿到完整 moov 就能建解码器。给 192KB 留 32KB 余量，一次 flush 就能
/// 把 moov 交出去；再多解纯 Dart AES 是白烧主线程（实测解密 CPU 占比 ~2%，
/// 但 1MB 一次解完要几十毫秒，没必要）。
const int _kSeedBytes = 192 << 10;

/// 首块 flush 阈值（B 路线）。
///
/// 原来攒够 1MB 才吐第一口，2.5MB/s 的链路上就是 **400ms 的纯等待**
/// （实测 `proxy.dec.ttfb` 727~1645ms 里占大头）。首块给 192KB 就吐，
/// 之后回落到 1MB 批量——总吞吐不变，起播快一截。
const int _kFirstFlush = 192 << 10;

/// 伪装头：与 `playback_session._mpvHeaders` 保持一致（Pixel 7 UA）。
const Map<String, String> kProxyUpstreamHeaders = <String, String>{
  'User-Agent': 'Mozilla/5.0 (Linux; Android 13; Pixel 7) '
      'AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/120.0.0.0 Mobile Safari/537.36',
};

/// 一条网盘路由（2026-12-03，双通道分流）。
///
/// 与 [_routes] 的区别：网盘直链**必须带 Cookie/Referer**，而且几十分钟就
/// 403 一次。所以这条路由里除了上游地址，还要存请求头和有效期，外加一个
/// 「过期/403 时重新取直链」的回调。
///
/// 红线不变：只有 [HgProxyServer.publishPan] 登记过的 id 能被访问。
class _PanRoute {
  _PanRoute({
    required this.upstream,
    required this.headers,
    required this.expireAt,
    this.refresh,
    this.refreshSession,
  });

  /// 网盘直链（带签名，会过期）。
  String upstream;

  /// Cookie / Referer / UA。**只在发上游请求时用，绝不进 trace**。
  ///
  /// 2026-12-09：不再是 final —— 会话刷新（换新 `__puus`）后要原地换掉整张表，
  /// 否则重试还会拿旧 Cookie，白试一次。
  Map<String, String> headers;

  DateTime expireAt;

  /// 重新取直链。返回 null = 取不到（Cookie 掉了 / 文件被删）。
  final Future<PanLink?> Function()? refresh;

  /// 换一份新的 `__puus`（会话刷新），返回新的媒体头表。
  /// 返回 null = 刷不到（`__pus` 那层也过期了 → 该重新登录）。
  final Future<Map<String, String>?> Function()? refreshSession;

  /// 并发去重：两路 Range 同时撞上过期，只该刷一次。
  Future<bool>? pendingRefresh;

  /// 并发去重：会话刷新同理，只该刷一次。
  Future<bool>? pendingSession;

  bool get expired => DateTime.now().isAfter(expireAt);
}

/// [PanLink] 是「重新取到的直链 + 它的有效期」，给 refresh 回调用。
class PanLink {
  const PanLink(this.url, this.expireAt);

  final String url;
  final DateTime expireAt;
}

/// 一次回源的结果（2026-12-03）。
///
/// 三态：拿到可用响应（[res] 非空）/ 普通失败（[status]）/ 登录失效
/// （[authExpired] = 需要 401，不重试）。
class _PanFetch {
  _PanFetch.res(this.res, this.status, this.sniff)
      : authExpired = false;

  _PanFetch.status(this.status)
      : res = null,
        sniff = null,
        authExpired = false;

  _PanFetch.auth(this.status)
      : res = null,
        sniff = null,
        authExpired = true;

  final HttpClientResponse? res;
  final int status;

  /// 200/206 时body 前若干字节已经被嗅探过（判 401 JSON），
  /// 转发时必须先把这段字节吐回去（见 [_Sniff.body]）。
  final _Sniff? sniff;
  final bool authExpired;

  /// 真正回给客户端的 body 流（含被嗅探吃掉的那段）。
  Stream<List<int>> body() {
    final s = sniff;
    if (s != null) return s.body();
    final r = res;
    return r ?? const Stream<List<int>>.empty();
  }

  /// 放弃这条响应（判定为 401 时用，避免订阅泄漏）。
  Future<void> discard() async {
    await sniff?.cancel();
    if (sniff == null) {
      try {
        await res?.drain<void>();
      } catch (_) {}
    }
  }
}

/// 响应体分类（见 [HgProxyServer._classifyBody]）。
enum _BodyKind {
  /// 不是 JSON（媒体流、HTML 等）
  notJson,

  /// 是 JSON，但不是登录失效
  json,

  /// 登录失效（status 401 / code 31001）
  auth,

  /// 像 JSON（以 `{` 开头）但 2KB 窗口内没解析出来 → 放行 + 打 trace
  unparsed,
}

/// 把 `HttpClientResponse` 前 [max] 字节「先读出来看一眼，再原样转发」。
///
/// 为什么必须自己管订阅：`HttpClientResponse` 是单订阅流，
/// `await for (...) break` 会取消订阅，剩下的数据直接丢掉 —— 那就没法转发了。
/// 这里的做法是：攒够 [max] 就 `pause()`，把攒到的字节存下来，
/// 调用方决定放行后 [body] 里先吐这段、再 `resume()` 续读剩余部分。
class _Sniff {
  _Sniff._(this.head, this._out, this._sub);

  final Uint8List head;
  final StreamController<List<int>> _out;
  final StreamSubscription<List<int>> _sub;
  bool _taken = false;

  static Future<_Sniff> of(HttpClientResponse r, int max) async {
    final head = BytesBuilder(copy: false);
    final out = StreamController<List<int>>();
    final done = Completer<void>();
    var decided = false;
    late StreamSubscription<List<int>> sub;

    void finish() {
      if (done.isCompleted) return;
      done.complete();
    }

    sub = r.listen((d) {
      // 流的元素声明是 List<int>，实际几乎总是 Uint8List（零拷贝视图）；
      // 万一不是，退化成一次复制。
      final b = d is Uint8List ? d : Uint8List.fromList(d);
      if (!decided) {
        final need = max - head.length;
        if (b.length < need) {
          head.add(b);
          return;
        }
        head.add(Uint8List.sublistView(b, 0, need));
        decided = true;
        sub.pause();
        finish();
        final rest = Uint8List.sublistView(b, need);
        if (rest.isNotEmpty) out.add(rest);
        return;
      }
      out.add(b);
    }, onDone: () {
      decided = true;
      finish();
      if (!out.isClosed) out.close();
    }, onError: (Object e) {
      finish();
      if (!out.isClosed) {
        out.addError(e);
        out.close();
      }
    });

    await done.future;
    return _Sniff._(head.takeBytes(), out, sub);
  }

  Stream<List<int>> body() {
    final s = _out.stream;
    if (!_taken) {
      _taken = true;
      _sub.resume();
    }
    return (() async* {
      if (head.isNotEmpty) yield head;
      yield* s;
    })();
  }

  Future<void> cancel() async {
    try {
      await _sub.cancel();
    } catch (_) {}
    try {
      if (!_out.isClosed) await _out.close();
    } catch (_) {}
  }
}

/// 一个 id 的连续缓存段 `[start, end)`。
///
/// 只维护**一段连续区间**：mpv 的读取天然是「从头顺着来」，
/// 回拖时走的也是区间内部；真跳到区间之前就当作未命中重新开始
/// （把旧段丢掉）——简单模型够用，复杂区间树是过度设计。
class _SegCache {
  _SegCache(this.file);

  final File file;
  int start = 0;
  int end = 0;

  /// 远端总字节数（从 Content-Range 学到的，-1 = 未知）。
  int total = -1;

  /// 有请求正在写这个 id（避免两路并发写同一个文件）。
  bool busy = false;

  bool covers(int pos) => end > start && pos >= start && pos < end;
}

/// D10（2026-12-06）：一块预取数据，覆盖连续区间 `[off, off+len)`。
///
/// 为什么不复用 `_SegCache`：段缓存是「单连续区间 + 写盘」，
/// 而预取是多块并发的内存数据，落盘口径还没定（乱序 append 会错位），
/// 先做成内存块，测通了再决定要不要落盘。
class _PfChunk {
  _PfChunk(this.off, this.data, this.total);

  final int off;
  final Uint8List data;
  final int total;

  int get len => data.length;
}

class HgProxyServer {
  HgProxyServer._();

  static final HgProxyServer instance = HgProxyServer._();

  HttpServer? _srv;
  int _port = 0;

  /// id → 上游真实地址。只有 publish 过的 id 能被代理，别的请求 404。
  final Map<String, String> _routes = <String, String>{};

  /// id → 网盘路由（2026-12-03）。和 [_routes] 分开存：
  /// 网盘那条要额外带 Cookie，处理顺序也不同（过期 → refresh → 重发），
  /// 混进 [_routes] 会把红果那条干净路径弄脏。
  final Map<String, _PanRoute> _panRoutes = <String, _PanRoute>{};

  /// D10（2026-12-06）：**并发预取片数**。1 = 关闭（行为与改造前一致）。
  ///
  /// 数字来自 §8.20 实测（同一 fid、真机、交叉两轮）：
  /// 单连接 0.16/0.37/0.35/0.33 MB/s（天花板极稳）；n=2 → 0.85/1.54；
  /// n=4 → 0.54/1.25（首轮 5.31）；n=8 → 0.51/4.46（波动最大、wall 62.7s）。
  /// ⇒ 甜点 2–4，默认保持 1（不改现有行为），要测再用 `/panprefetch?n=` 打开。
  /// D10：并行预取路数（`/prefetch?n=` 可改）。
  ///
  /// O2（2026-12-07）：默认 **1 → 2**。
  /// 依据：D10 真机实测慢窗口 `0.60 → 3.66MB/s`（6.1×），但那套代码线上一直是关的
  /// ——`prefetchN` 只有调试桥会写，出厂就是 1 ⇒ 播放器永远是单路上游。
  /// 只加一路：夸克读接口并发风险随路数上升，2 路最保守，失败还有 [_pfErr] 兜底降回。
  static int prefetchN = 2;

  /// O2：连续失败次数。3 次就把并行关回单路（本次会话不再升）。
  ///
  /// 为什么不重试升回去：夸克对同一 fid 的并发读有风控（401/31001），
  /// 降下来又升上去只会来回抖，用户看到的是「一会儿快一会儿卡」。
  static int _pfErrStreak = 0;

  /// 验证用注入：让每次网盘回源在写数据前先静默停 N 毫秒。
  ///
  /// 干什么用：O4 的「8 秒无数据 ⇒ 换连接」只能被**静默卡死**触发，
  /// 而断 Wi-Fi 是 RST（走 `pan.abort`，验不到）。`/panstall?ms=10000` 就是造这种卡死。
  /// 默认 0 = 关，只有调试桥能改写它。
  static int debugStallMs = 0;

  /// 注入还剩几次。默认 1 = 只卡第一次请求（否则每片都卡 10s，播放器永远起不来，
  /// 验出来的是「注入太狠」而不是「重建对不对」）。
  static int debugStallTimes = 1;

  static void _pfErr(String id, Object e) {
    _pfErrStreak++;
    trace('pan.prefetch.err', 'id=$id $e');
    if (_pfErrStreak >= 3 && prefetchN > 1) {
      prefetchN = 1;
      trace('pan.prefetch.downshift',
          'errs=$_pfErrStreak → 预取关回单路（本次会话不再升）');
    }
  }

  /// D10：id → 预取块（按 offset 索引）。
  final Map<String, Map<int, _PfChunk>> _pf = <String, Map<int, _PfChunk>>{};

  /// D10：id → 预取进行中，防止同一个 id 重复起一批。
  final Set<String> _pfBusy = <String>{};

  /// D10：单 id 最多留几块预取（每块 8MB ⇒ 峰值 24MB）。
  static const int _kPfKeep = 3;

  /// D9（2026-12-06）：**上游分片长度（MB）**，8 = 原值。
  ///
  /// 依据：§8.10 实测开区间 Range 被 CDN 限到 ~3.87MB/s，改闭区间 8MB 分片
  /// 才回到全速；但 8MB 在慢链路上单片要 11.5s（§8.18），起播等太久。
  /// 做成可调，用 `/panslice?mb=` 逐档量，别拍脑袋。
  static int sliceMb = 8;

  /// D8（2026-12-06）：网盘回源**共用一条 HttpClient**。
  ///
  /// 改造前每片都 `HttpClient()` 新建、用完 `close(force:true)` —— 等于
  /// 每 8MB 都要重做一次 DNS+TCP+TLS（真机 trace 里 `pan.range … +451ms`
  /// 有相当一部分就是握手；同机同 fid 复测 `+124~451ms` 抖动）。
  /// 复用之后 keep-alive 直接打在同一 socket 上，只有首片付握手。
  ///
  /// `maxConnectionsPerHost=6` 是给 D10 预取留的口子：预取最多 3 条并发，
  /// 加上主请求共 4 条，留 2 条余量；超了 Dart 会排队而不是报错。
  HttpClient? _panClient;

  HttpClient get _sharedPanClient => _panClient ??= HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..idleTimeout = const Duration(seconds: 30)
    ..maxConnectionsPerHost = 6;

  /// 片长字节数（跟随 [sliceMb]，预取与回源共用同一个值）。
  int get _sliceBytes => sliceMb << 20;

  /// D9（2026-12-06）：**起播前 24MB 用 [_kStartSliceMb]，之后回到 [sliceMb]**。
  ///
  /// 依据（同一 fid、真机、各 1 次，22:40–22:44）：
  /// `player.firstframe` = 4MB→**+1535ms**、8MB→+1688ms、16MB→**+3553ms**；
  /// 而吞吐不受片长影响（4MB 各片 1.8–2.2MBps、16MB 2.9–5.2MBps，链路主导）。
  /// ⇒ 片长只影响**首片到达时间**，所以起播段用小片、稳态用大片。
  static const int _kStartSliceMb = 4;

  /// 起播段边界：前 24MB（≈3 个 8MB 片）算起播。
  static const int _kStartBytes = 24 << 20;

  int _sliceBytesFor(int start) =>
      (start < _kStartBytes ? _kStartSliceMb : sliceMb) << 20;

  /// id → 缓存段（LRU 用插入序：`_cacheOrder` 里最前面的最旧）。
  final Map<String, _SegCache> _cache = <String, _SegCache>{};

  /// S2：id → 解密 key（32 hex）。有 key 的 id 才有 `/d/` 路由。
  final Map<String, String> _keys = <String, String>{};

  /// id → 已解析的 CENC 表（懒加载，首个请求时解析 moov）。
  final Map<String, _DecState> _dec = <String, _DecState>{};
  final List<String> _cacheOrder = <String>[];
  Directory? _cacheDir;

  /// 遗留④（2026-12-01）：缓存索引落盘，跨进程复用。
  /// 没有它，重开 App 后所有缓存都被当成不可信垃圾删掉。
  File? _indexFile;
  DateTime _indexSavedAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 起来一次就常驻。幂等，重复调用直接返回。
  Future<void> ensure() async {
    if (_srv != null) return;
    final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _srv = srv;
    _port = srv.port;
    if (kProxyCacheEnabled) {
      try {
        // 2026-12-01 目标④：缓存必须跨进程持久，用 files 目录（getApplicationSupportDirectory），
        // 不能用 getTemporaryDirectory()（= cache 目录，系统可随时清理，实测杀进程后
        // `proxy.cache.index restored=0` 缓存全丢）。files 目录系统不清，由我们自己的
        // 64MB 上限 + LRU 淘汰（_evictIfNeeded）管容量。
        final base = await getApplicationSupportDirectory();
        final d = Directory('${base.path}/hgproxy');
        if (!await d.exists()) await d.create(recursive: true);
        _cacheDir = d;
        _indexFile = File('${d.path}/index.json');
        await _loadIndex();
      } catch (e) {
        trace('proxy.cache.err', 'dir $e');
      }
    }
    trace('proxy.listen', 'port=$_port cache=${_cacheDir != null}');
    unawaited(srv.forEach(_handle).catchError((Object e) {
      trace('proxy.err', 'server-loop $e');
    }));
  }

  /// 登记一条 id → 上游，返回给播放器的本机地址。
  ///
  /// [cacheKey]：缓存键（传 `hg://` 原地址；缺省用真实地址，签名一变就 miss）。
  String publish(String id, String upstream, {String? cacheKey}) {
    assert(_srv != null, 'HgProxyServer.publish before ensure()');
    _routes[id] = upstream;
    if (kProxyCacheEnabled && cacheKey != null) {
      _aliasCacheKey(id, cacheKey);
    }
    trace('proxy.publish', 'id=$id n=${_routes.length}');
    return 'http://127.0.0.1:$_port/v/$id.mp4';
  }

  /// S2：登记一条**解密**路由（`/d/<id>.mp4`，出明文）。
  ///
  /// 和 [publish] 的区别：这里由代理自己解 CENC，播放器**不需要**
  /// `demuxer-lavf-o=decryption_key`。keyHex = play API 下发的 32 hex。
  String publishDecrypt(String id, String upstream, String keyHex) {
    assert(_srv != null, 'HgProxyServer.publishDecrypt before ensure()');
    _routes[id] = upstream;
    _keys[id] = keyHex;
    // 2026-12-01 晚（切剧 1s）：**不再因为换了签名就作废 moov 解析**。
    //
    // 原来是 `_dec.remove(id)`，理由是「上游换了 → 旧表作废」。但红果每次
    // open 都重新 mint 一条带签名的直链，id 是按 `hg://sid/ep?q=档` 算的稳定值
    // —— 签名变了文件没变，moov（sample 表/iv）完全一样。原来那行等于把
    // 预取阶段辛苦解析好的表**每播一次就扔一次**，冷开白付 0.4~1.4s
    // （实测 `proxy.dec.ready +378/+660/+1389ms`）。
    // 现在保留：同 id 同档 = 同一个文件，解析结果可复用。
    _parsedFor[id] = upstream;
    trace('proxy.publish.dec', 'id=$id key=${keyHex.length}');
    return 'http://127.0.0.1:$_port/d/$id.mp4';
  }

  /// `id → 上一次解析 moov 时用的上游`（只做观测，不参与判定）。
  final Map<String, String> _parsedFor = <String, String>{};

  /// 该地址是不是解密路由（会话据此决定要不要给 mpv 下 key）。
  bool isDecryptUrl(String url) => url.contains('/d/');

  /// 已登记的条数（观测泄漏用：换集后应稳定在个位数）。
  int get routeCount => _routes.length;

  void unpublish(String id) {
    _routes.remove(id);
  }

  // ─────────────────────────── 网盘通道（2026-12-03）───────────────────────
  //
  // 与红果那条**完全分开**：`kHgLocalProxyEnabled` 关着也照常能用，
  // 因为网盘不是「为了快而过代理」，是「不走代理就拿不到流」（要 Cookie）。
  // 回滚方式：把这个方法和 `/pan/` 分支删掉，红果一行不受影响。

  /// 登记一条网盘路由，返回给播放器的本机地址 `http://127.0.0.1:<port>/pan/<id>.mp4`。
  ///
  /// [cacheKey]：缓存键必须**跨签名稳定**（`quark://<fid>?q=<档>`），
  /// 不能用直链 —— 夸克每次取直链都换签名，用直链做键永远 miss。
  /// [ttl]：直链有效期。夸克实测给的是几十分钟量级，取保守的 20 分钟。
  /// [refresh]：过期或上游 403 时回调，返回新的直链；返回 null 视为彻底失效。
  String publishPan(
    String id,
    String upstream,
    Map<String, String> headers, {
    String? cacheKey,
    Duration ttl = const Duration(minutes: 20),
    Future<PanLink?> Function()? refresh,
    Future<Map<String, String>?> Function()? refreshSession,
  }) {
    assert(_srv != null, 'HgProxyServer.publishPan before ensure()');
    // 换地址时把旧条目替换掉（同一集重播不该越堆越多）
    _panRoutes.remove(id);
    _panRoutes[id] = _PanRoute(
      upstream: upstream,
      headers: Map<String, String>.unmodifiable(headers),
      expireAt: DateTime.now().add(ttl),
      refresh: refresh,
      refreshSession: refreshSession,
    );
    // 路由表上限：网盘按集 publish，一部 80 集全播完不能堆 80 条。
    while (_panRoutes.length > 64) {
      _panRoutes.remove(_panRoutes.keys.first);
    }
    if (kProxyCacheEnabled && cacheKey != null) {
      // 只给**网盘**键加版本前缀：红果那套 key 原样保留，
      // 免得一次改动把红果已预热的头部缓存全部作废（那是首播速度的命根子）。
      _aliasCacheKey(id, '$_kPanCacheVer${_safeCacheKey(cacheKey)}');
    }
    // 只打头名，不打值 —— Cookie 绝不出现在 trace 里（红线 5）。
    trace('pan.publish',
        'id=$id heads=${headers.keys.join(",")} ttl=${ttl.inMinutes}m');
    return 'http://127.0.0.1:$_port/pan/$id.mp4';
  }

  /// 已登记的网盘路由条数（观测泄漏用）。
  int get panRouteCount => _panRoutes.length;

  /// 取这条路由的**原文**上游 URL（诊断用；只含有时效的签名参数，不含 Cookie）。
  String rawPanUrl(String id) => _panRoutes[id]?.upstream ?? '-';

  void unpublishPan(String id) {
    _panRoutes.remove(id);
  }

  /// 诊断（2026-12-06）：对一条已登记的网盘路由，按「请求头组合」矩阵
  /// 各发一次带 Range 的 GET，把上游状态码原样吐回来。
  ///
  /// 起因：`/file/download` 每次都换签名、`pan.head hop=0 st=412` 只花 158ms，
  /// 说明不是「签名过期」而是**这份请求本身被 CDN 拒**。沃TV 用同一个
  /// `dl-pc-zb.drive.quark.cn` 地址能播（`TvboxPlaybackOpen endpoint=…`），
  /// 所以差别只能在请求头上。这个方法是把差别一格一格试出来。
  ///
  /// **不打印任何头值**（Cookie 红线）：只回状态码与 content-type。
  Future<String> probePanHeaders(String id) async {
    final r = _panRoutes[id];
    if (r == null) return 'no-route id=$id routes=${_panRoutes.length}';
    final ua = r.headers['User-Agent'];
    final ref = r.headers['Referer'] ?? 'https://pan.quark.cn/';
    final out = StringBuffer()
      ..writeln('id=$id host=${Uri.tryParse(r.upstream)?.host} '
          'ulen=${r.upstream.length} left=${r.expireAt.difference(DateTime.now()).inSeconds}s');
    // 2026-12-06：把 URL 的**结构**（路径 + query 键名，不含值）吐出来。
    // 用来判断「是不是少了某个签名参数」，值本身不进日志。
    final pu = Uri.tryParse(r.upstream);
    if (pu != null) {
      final keys = pu.queryParametersAll.keys.toList()..sort();
      out.writeln('path=${pu.path} qkeys=${keys.join("|")}');
      // 2026-12-06：`sp` 是 base64 的 JSON（里面有 fid/uid 和请求绑定信息），
      // 解开前 200 字符就能看出「这个签名是绑给谁/绑给什么」——
      // 全 412 且与请求头无关，最可能就是签名里绑了别的东西。
      final sp = pu.queryParameters['sp'];
      if (sp != null && sp.isNotEmpty) {
        try {
          final norm = sp.replaceAll('-', '+').replaceAll('_', '/');
          final pad = norm.length % 4 == 0 ? norm : norm + '=' * (4 - norm.length % 4);
          final js = utf8.decode(base64.decode(pad), allowMalformed: true);
          out.writeln('sp=${js.length > 220 ? js.substring(0, 220) : js}');
        } catch (e) {
          out.writeln('sp.decode.err=${e.runtimeType} len=${sp.length}');
        }
      }
      out.writeln('ud=${pu.queryParameters['ud']} ork=${pu.queryParameters['ork']} '
          'dfi=${pu.queryParameters['dfi']} filename=${pu.queryParameters['filename']}');
      // Cookie 只回**键名**，回值就是泄漏（红线）。
      final ckRaw = r.headers['Cookie'] ?? '';
      final ckNames = ckRaw
          .split(';')
          .map((e) => e.split('=').first.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      out.writeln('cookieLen=${ckRaw.length} cookieKeys=${ckNames.join(",")}');
    }
    // 变体名 → 头 + 是否开区间 Range
    final variants = <List<Object?>>[
      <Object?>['cookie+ref+ua r8M', <String, String>{...r.headers}, false],
      <Object?>['cookie+ref+ua rOpen', <String, String>{...r.headers}, true],
      <Object?>[
        'ua+ref r8M',
        <String, String>{if (ua != null) 'User-Agent': ua, 'Referer': ref},
        false
      ],
      <Object?>[
        'ua+ref rOpen',
        <String, String>{if (ua != null) 'User-Agent': ua, 'Referer': ref},
        true
      ],
      <Object?>[
        'ua-only r8M',
        <String, String>{if (ua != null) 'User-Agent': ua},
        false
      ],
      <Object?>[
        'ua-only rOpen',
        <String, String>{if (ua != null) 'User-Agent': ua},
        true
      ],
      <Object?>['bare r8M', <String, String>{}, false],
      <Object?>['bare rOpen', <String, String>{}, true],
      <Object?>['cookie-only r8M', <String, String>{'Cookie': r.headers['Cookie'] ?? ''}, false],
      // 2026-12-06 第三轮：换 Referer 源（PC 端接口域）+ 完全不带 Range。
      <Object?>[
        'cookie+refPC+ua r8M',
        <String, String>{
          'Cookie': r.headers['Cookie'] ?? '',
          'Referer': 'https://drive-pc.quark.cn/',
          if (ua != null) 'User-Agent': ua,
        },
        false
      ],
      <Object?>[
        'cookie+refPan+noRange',
        <String, String>{
          'Cookie': r.headers['Cookie'] ?? '',
          'Referer': 'https://pan.quark.cn/',
          if (ua != null) 'User-Agent': ua,
        },
        null
      ],
      // 2026-12-06 第四轮：阿里 CDN（Via: ens-cache…）的 auth_key 校验可能是
      // 「签名在发放时就绑了某个 UA」。把最常见的几种客户端 UA 各试一遍。
      for (final cua in const <String>[
        'Mozilla/5.0 (Linux; Android 14; 24069RA21C) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36 '
            'Quark/7.5.5.560 Mobile Safari/537.36',
        'okhttp/3.12.13',
        'Lavf/61.7.100',
        'libmdk/0.40.1',
      ])
        <Object?>[
          'cookie+ua=${cua.split(' ').first} r8M',
          <String, String>{'Cookie': r.headers['Cookie'] ?? '', 'User-Agent': cua},
          false
        ],
    ];
    for (final v in variants) {
      final name = v[0] as String;
      final h = (v[1] as Map<String, String>)..removeWhere((k, val) => val.isEmpty);
      final open = v[2] as bool?;
      final c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      final sw = Stopwatch()..start();
      try {
        final req = await c.getUrl(Uri.parse(r.upstream));
        req.followRedirects = false;
        h.forEach(req.headers.set);
        if (open != null) {
          req.headers.set(HttpHeaders.rangeHeader,
              open ? 'bytes=0-' : 'bytes=0-${(8 << 20) - 1}');
        }
        final resp = await req.close().timeout(const Duration(seconds: 12));
        final st = resp.statusCode;
        final ct = resp.headers.contentType?.toString() ?? '-';
        final cl = resp.headers.contentLength;
        final cr = resp.headers.value('content-range') ?? '-';
        out.writeln('$name → st=$st ct=$ct cl=$cl cr=$cr '
            '+${sw.elapsedMilliseconds}ms');
        // 412 那 262 字节到底写的什么：只有第一格抓正文（错误页，不含凭据）。
        if (st != 200 && st != 206 && name == 'cookie+ref+ua r8M') {
          try {
            final b = await resp
                .transform(const Utf8Decoder(allowMalformed: true))
                .join()
                .timeout(const Duration(seconds: 3));
            final one =
                b.replaceAll(RegExp(r'\s+'), ' ').trim();
            out.writeln('body=${one.length > 220 ? one.substring(0, 220) : one}');
          } catch (_) {}
        }
        // 一定要把 body 吞掉/断开，不然连接挂着影响下一格
        try {
          await resp.drain<void>().timeout(const Duration(seconds: 3));
        } catch (_) {}
      } catch (e) {
        out.writeln('$name → ERR ${e.runtimeType} '
            '+${sw.elapsedMilliseconds}ms');
      } finally {
        c.close(force: true);
      }
    }
    return out.toString();
  }

  /// 缓存文件名只能放 `[A-Za-z0-9_.-]`：`quark://abc?q=720P` 里的 `/` 和 `:`
  /// 在 Android 上会直接把路径切碎（文件建不出来，缓存永远 miss）。
  static String _safeCacheKey(String key) =>
      key.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');

  /// 刷新一次直链（并发去重）。true = 拿到可用新地址。
  Future<bool> _panRefresh(_PanRoute r, String id) {
    final inflight = r.pendingRefresh;
    if (inflight != null) return inflight;
    final f = r.refresh;
    if (f == null) return Future<bool>.value(false);
    final fut = () async {
      try {
        final link = await f();
        if (link == null || link.url.isEmpty) {
          trace('pan.refresh.fail', 'id=$id null');
          return false;
        }
        r.upstream = link.url;
        r.expireAt = link.expireAt;
        trace('pan.refresh', 'id=$id ok');
        return true;
      } catch (e) {
        trace('pan.refresh.err', 'id=$id $e');
        return false;
      } finally {
        r.pendingRefresh = null;
      }
    }();
    r.pendingRefresh = fut;
    return fut;
  }

  /// 刷新一次会话（换新 `__puus`，并发去重）。true = 拿到新的媒体头表。
  ///
  /// 2026-12-09：412 的真正开关是 Cookie 里 `__puus` 的新鲜度，不是 UA/Referer。
  /// 所以碰到 412 先换会话（一步 `/member`，180–250ms），再重试**同一条**上游地址 ——
  /// 实测（AUDIT §2.5）CDN 只看取流那一刻的 Cookie，旧链配新 Cookie 就是 206，
  /// 不必每次重新 mint 直链。
  Future<bool> _panSessionRefresh(_PanRoute r, String id) {
    final inflight = r.pendingSession;
    if (inflight != null) return inflight;
    final f = r.refreshSession;
    if (f == null) return Future<bool>.value(false);
    final fut = () async {
      try {
        final h = await f();
        if (h == null || h.isEmpty) {
          trace('pan.session.fail', 'id=$id null');
          return false;
        }
        r.headers = Map<String, String>.unmodifiable(h);
        trace('pan.session', 'id=$id ok');
        return true;
      } catch (e) {
        trace('pan.session.err', 'id=$id $e');
        return false;
      } finally {
        r.pendingSession = null;
      }
    }();
    r.pendingSession = fut;
    return fut;
  }

  /// 登录失效回调（2026-12-03）。由 `PanProxy` 注册，把账号标成「登录失效」。
  ///
  /// 用回调而不是直接 import 网盘层：这条代理只该认「上游怎么回」，
  /// 不该知道账号存在哪（也方便单测里不注册）。
  void Function()? onPanAuthExpired;

  /// `/pan/<id>.mp4` 的处理顺序（2026-12-03 收紧版）：
  ///
  /// 1. 白名单：没 publish 过的 id → 404（在 [_handle] 里）
  /// 2. 过期 → refresh，失败 410（播放器可提示重试，不是"服务坏了"）
  /// 3. 缓存**整段**命中（`[0, n)` 且 `n == 远端总长`）→ 直接读盘
  /// 4. 回源：手动跟随 301/302/303/307/308，**跨 origin 丢掉 Cookie**
  /// 5. 上游 401 / 4xx 体里 code=31001 → 立即 401，**不重试**，回调 onPanAuthExpired
  /// 6. 上游 403/404/410 → refresh 一次重发；412 先换会话再重试，仍失败 502
  /// 7. 200/206 原样回（Content-Range 一字不改）+ 写透缓存
  ///
  /// 与 [_serve] 不复用是故意的：这边没有「前缀拼接」的复杂度，
  /// 但多了「跳转 / 401 / 过期重取」这三条红果完全没有的路径。
  Future<void> _servePan(HttpRequest req, String id, int start, int? end,
      Stopwatch sw) async {
    final res = req.response;
    final route = _panRoutes[id]!;

    // 1. 过期 → 先刷新；刷不到直接 410
    var refreshed = false;
    // 本次请求是否已经试过「换会话」（412 救援第一步，最多一次）
    var sessionTried = false;
    if (route.expired) {
      trace('pan.expire', 'id=$id');
      refreshed = true;
      if (!await _panRefresh(route, id)) {
        res.statusCode = HttpStatus.gone;
        await res.close();
        trace('pan.done', 'id=$id 410 expired');
        return;
      }
    }

    // 2. 缓存整段命中就直接读盘。
    //
    // 判据必须同时满足三条，缺一条都算未命中：
    //   · 段从 0 起（`start == 0`）
    //   · 学到了远端总长（`total > 0`）
    //   · 段尾正好等于总长（`end == total`）
    // 只判「文件存在且非空」是不够的：被中断过的半段文件照样非空，
    // 回拖时就会拿到截断数据 —— 表现是花屏或直接卡死，极难查。
    final cached = await _cacheOf(id);
    final bool fullHit = cached != null &&
        cached.start == 0 &&
        cached.total >= _kMinFullHitBytes &&
        cached.end == cached.total;
    if (cached != null && !fullHit && cached.end > cached.start) {
      if (cached.start == 0 && cached.end == cached.total && cached.total > 0) {
        // 段是「完整」的，但短得不像视频 —— 几乎肯定是 m3u8 / 错误页残骸。
        // 这份缓存不能再用，直接作废重下（12KB 那份就是这么来的）。
        trace('pan.cache.bad',
            'id=$id ${cached.start}-${cached.end}/${cached.total} 短于 '
            '$_kMinFullHitBytes，作废');
        try {
          if (await cached.file.exists()) await cached.file.delete();
        } catch (_) {}
        cached.start = 0;
        cached.end = 0;
        cached.total = -1;
      } else {
        trace('pan.cache.partial',
            'id=$id ${cached.start}-${cached.end}/${cached.total} 不算命中'
            ' req=$start-${end ?? ''}');
      }
    }
    if (fullHit && start < cached.total) {
      final wantEnd =
          (end == null || end >= cached.total) ? cached.total - 1 : end;
      res.statusCode = HttpStatus.partialContent;
      res.headers.contentType = ContentType('video', 'mp4');
      res.headers.set('accept-ranges', 'bytes');
      res.headers.set('content-range', 'bytes $start-$wantEnd/${cached.total}');
      res.contentLength = wantEnd - start + 1;
      try {
        final f = await cached.file.open();
        try {
          await f.setPosition(start);
          var left = wantEnd - start + 1;
          while (left > 0) {
            final chunk = await f.read(left > 262144 ? 262144 : left);
            if (chunk.isEmpty) break;
            res.add(chunk);
            left -= chunk.length;
          }
        } finally {
          await f.close();
        }
        await res.flush();
        await res.close();
        trace('pan.cache.hit',
            'id=$id $start-$wantEnd/${cached.total} +${sw.elapsedMilliseconds}ms');
        return;
      } catch (e) {
        // 读盘失败（被淘汰/文件损坏）：头已经发出去了，只能断流让播放器重试，
        // 下一轮会走回源。
        trace('pan.err', 'id=$id cache-read $e');
        try {
          await res.close();
        } catch (_) {}
        return;
      }
    }

    // O1b（2026-12-07）：**前缀/子段命中**。
    //
    // 场景：预取只拉了首片 4MB（`0..4194303`），而文件有 600MB+，`fullHit`
    // 那条永远不成立；播放器第一条请求又是开区间 `bytes=0-`（`end == null`），
    // 于是这 4MB 白拉了（实测 `pan.cache.partial … 不算命中`）。
    // 这里补一条：请求起点落在已缓存段内，就按缓存**实际覆盖到的**部分回 206，
    // 字节数可以少于请求区间（HTTP 允许），播放器会接着要下一段 —— 这正是我们要的。
    //
    // 覆盖面（都是**精确对齐**，绝不做错位拼接）：
    //   · `end == null`（到结尾）→ 回 `start .. cached.end-1`
    //   · `end` 超出缓存尾 → 回 `start .. cached.end-1`
    //   · `end` 落在缓存内 → 整段都用缓存（省一次回源）
    // 起点在缓存段之前（`start < cached.start`）不接 —— 那样必须从头读，宁可回源。
    if (!fullHit &&
        cached != null &&
        cached.total > 0 &&
        start >= cached.start &&
        start < cached.end) {
      final to = (end == null || end >= cached.end) ? cached.end - 1 : end;
      final len = to - start + 1;
      // B（2026-12-09）：声明 contentLength 之前，先量盘确认「这段真有这么多字节」。
      // `cached.end` 是写者记的元数据，磁盘却可能被并发删/重开（1171-1176）、
      // LRU 淘汰（1670-1683）而变短。一旦盘上不够，就按**实际可用字节**夹短
      // （HTTP 允许 206 短于请求区间），绝不能再按 `len` 先声明——那正是
      // 「声明 8MB、实发 0 字节」的来源（960 先发头、968 读空只 break）。
      int diskLen;
      try {
        diskLen = await cached.file.length();
      } catch (_) {
        diskLen = 0;
      }
      final avail = diskLen - start;
      if (avail <= 0) {
        // 盘上这段已经没了：不谎报长度，直接落下去走回源重建。
        trace('pan.cache.prefix',
            'id=$id start=$start 盘上不足(len=$diskLen) 改回源');
      } else {
        final realLen = avail < len ? avail : len;
        final realTo = start + realLen - 1;
        res.statusCode = HttpStatus.partialContent;
        res.headers.contentType = ContentType('video', 'mp4');
        res.headers.set('accept-ranges', 'bytes');
        res.headers.set('content-range', 'bytes $start-$realTo/${cached.total}');
        res.contentLength = realLen;
        try {
          // `left` 提到外层 try：读循环之后还要用它判「实发 < 声明」。
          var left = realLen;
          final f = await cached.file.open();
          try {
            await f.setPosition(start);
            while (left > 0) {
              final chunk = await f.read(left > 262144 ? 262144 : left);
              if (chunk.isEmpty) break;
              res.add(chunk);
              left -= chunk.length;
            }
          } finally {
            await f.close();
          }
          if (left > 0) {
            // A（2026-12-09）：声明了 realLen 却只读到 realLen-left 字节——
            // 读的过程中盘被并发删/重开或截断。此时**不能** flush+正常 close
            // 留一个「头说 N、体只 M」的干净响应；要让这条响应作废、连接中断
            // （res.close 会因体短于 contentLength 抛 HttpException），播放器
            // 据此 reconnect，下一次请求重新量盘（B）后按真实长度回。
            // 若此刻没有写者在动（!busy），顺手把这份虚高元数据作废，好让
            // fullHit（878）能恢复；有写者时不动共享段，避免误删它刚重开的文件。
            if (!cached.busy) {
              try {
                if (await cached.file.exists()) await cached.file.delete();
              } catch (_) {}
              cached.start = 0;
              cached.end = 0;
              cached.total = -1;
            }
            trace('pan.err',
                'id=$id cache-prefix short 声明${realLen}B 实发${realLen - left}B');
            try {
              await res.close();
            } catch (_) {}
            return;
          }
          await res.flush();
          await res.close();
          trace('pan.cache.prefix',
              'id=$id $start-$realTo/${cached.total} '
              '(缓存 ${cached.start}-${cached.end} 共${cached.end - cached.start}B) '
              '+${sw.elapsedMilliseconds}ms');
          return;
        } catch (e) {
          trace('pan.err', 'id=$id cache-prefix $e');
        }
      }
    }

    // D10（2026-12-06）：预取命中就直接内存回，不再回源。
    //
    // 只认「完整覆盖这一片」的块：块内偏移对不上就不算命中（宁可回源，
    // 也不能把错位的数据喂给播放器 —— 那是花屏，不是慢）。
    if (prefetchN > 1) {
      final hit = _takePrefetch(id, start, end);
      if (hit != null) {
        final to = start + hit.bytes.length - 1;
        res.statusCode = HttpStatus.partialContent;
        res.headers.contentType = ContentType('video', 'mp4');
        res.headers.set('accept-ranges', 'bytes');
        if (hit.total > 0) {
          res.headers.set('content-range', 'bytes $start-$to/${hit.total}');
        }
        res.contentLength = hit.bytes.length;
        res.add(hit.bytes);
        await res.flush();
        await res.close();
        trace('pan.prefetch.hit',
            'id=$id $start-$to/${hit.total} +${sw.elapsedMilliseconds}ms');
        return;
      }
    }

    // 3. 回源
    //
    // 2026-12-04：原来这里是裸 `HttpClient()`，`connectionTimeout` 默认 0（无限）。
    // 真机上出现过「pan.open 打出来了，之后一条日志都没有」—— 就卡在建连，
    // 播放器只能干等。给一个硬超时，卡住也要能报出来。
    // D8（2026-12-06）：不再每片新建 —— 复用同一条连接（见 _sharedPanClient）。
    final client = _sharedPanClient;
    HttpClientResponse? up;
    _PanFetch? ok;
    // 缓存句柄提到 try 外：中断时 finally 也要关它（否则句柄泄漏 + 半截数据不落盘）
    _SegCache? cache = cached;
    var canWrite = false;
    RandomAccessFile? raf;
    var lastStatus = 0;
    // T49：回源建连重试（时延预算见 [fetchOnce]）。
    //
    // 问题（T35 定位、T31 现场）：`_panFetch` 的 `client.getUrl()` / `req.close()`
    // 抛的 SocketException / TimeoutException 直接冒到外层 catch ⇒ 502。
    // 下面 `for attempt` 那套只对 403/404/410/412/401 **状态码**重试，
    // 一次瞬断（T31：两路并发同时超时）等于没有任何重试机会。
    // T43 证实 CDN 超时是偶发、不可控，节点由服务端分配 —— 客户端唯一能做的是
    // 自己再试一次，而不是把一次瞬断当硬失败。
    //
    // 口径（方案 A：有限次 + 递增间隔，外加一个**时延预算闸**）：
    //   · 只重试建连/响应阶段的瞬发异常，最多 3 次，间隔 300 / 700 / 1500ms；
    //   · 首次尝试已经熬掉 ≥6s 的**不再重试**：那一档是「真死链」（建连硬超时
    //     12s 起），再试只是把用户多罚 6~12s —— 原来 10s 硬失败，改成 30s+
    //     才叫代价不可接受；
    //   · 不动下面 403/404/410/412/401 既有重试，也不占它的次数（独立计数）。
    final tConn = DateTime.now();
    var netRetry = 0;
    Future<_PanFetch> fetchOnce() async {
      while (true) {
        try {
          return await _panFetch(route, start, end, client);
        } catch (e) {
          final transient =
              e is SocketException || e is TimeoutException || e is HttpException;
          if (!transient) rethrow;
          final waited = DateTime.now().difference(tConn).inMilliseconds;
          if (netRetry >= 3 || waited >= 6000) {
            trace('pan.retry.give',
                'id=$id tries=${netRetry + 1} waited=${waited}ms $e');
            rethrow;
          }
          netRetry++;
          final ms = netRetry == 1 ? 300 : (netRetry == 2 ? 700 : 1500);
          trace('pan.retry',
              'attempt=$netRetry reason=${e.runtimeType} '
              'waited=${waited}ms delay=${ms}ms');
          await Future<void>.delayed(Duration(milliseconds: ms));
        }
      }
    }

    try {
      for (var attempt = 0; attempt < 3; attempt++) {
        final f = await fetchOnce();
        if (f.authExpired) {
          // 401 是**确定性**失败：刷多少次直链都没用，只会让用户看一直转圈。
          // 直接 401 + 回调标失效，UI 那边弹「重新登录」。
          trace('pan.auth.expired', 'id=$id status=${f.status}');
          onPanAuthExpired?.call();
          res.statusCode = HttpStatus.unauthorized;
          await res.close();
          trace('pan.done', 'id=$id 401 auth');
          return;
        }
        final r = f.res;
        if (r != null) {
          up = r;
          ok = f;
          break;
        }
        lastStatus = f.status;
        trace('pan.up',
            'id=$id status=${f.status} from=$start +${sw.elapsedMilliseconds}ms');
        // 412（Precondition Failed）也要重取：夸克 CDN 对**过期签名**回的就是
        // 412，不是 403。2026-12-04 真机：同一 id 的直链放 20 分钟后，
        // 代理回源拿到 412 → 直接 502 → 播放器 `Failed to open`，
        // 而用户看到的只是「播放卡住」。原来这条不在重试名单里，白丢一次机会。
        final retriable = f.status == 403 ||
            f.status == 404 ||
            f.status == 410 ||
            f.status == 412 ||
            f.status == 401; // 跳转后 CDN 的 401 = 签名问题，重取可解
        if (!retriable) break;
        // 412 的救援顺序（2026-12-09 实测定）：
        //   ① 先换会话（新 `__puus`）—— 同一 URL 直接重试。旧链配新 Cookie 实测 206；
        //   ② 会话换不到或仍 412，再重新 mint 直链（原来的 _panRefresh）。
        // 不先换会话就重 mint 是白试：签名新、凭据旧，照样 412（AUDIT §2.3 四条链全 412）。
        if (f.status == 412 && !sessionTried) {
          sessionTried = true;
          if (!await _panSessionRefresh(route, id)) break;
          continue;
        }
        if (refreshed) break;
        refreshed = true;
        if (!await _panRefresh(route, id)) break;
      }
      if (up == null || ok == null) {
        // 412 重取过一次还是 412 ⇒ 这份 Cookie 在 **CDN 侧**签名不认。
        //
        // 2026-12-04 查清：夸克有两层校验，`file/sort`、`file/download` 这些
        // 接口对旧 Cookie 宽容（照样 200、照样给直链），但 CDN（`dl-pc-zb.drive.quark.cn`）严格，
        // 同一份旧 Cookie 取到的直链一律 412。换一份新 Cookie，同一个 fid
        // 首段和尾段都是 206。所以这**不是**"文件太大"也不是"风控"，
        // 就是登录态该刷新了 —— 按 401 处理，让 UI 直接提示重贴 Cookie。
        //
        // 2026-12-09：走不到这里之前已经试过换会话（`_panSessionRefresh`）；
        // 能到这里 = 换 `__puus` 也没用（多半 `__pus` 那层也过期），那才是真“重新登录”。
        if (lastStatus == 412 || lastStatus == 401) {
          trace('pan.auth.stale', 'id=$id status=$lastStatus');
          onPanAuthExpired?.call();
          res.statusCode = HttpStatus.unauthorized;
          await res.close();
          return;
        }
        res.statusCode = HttpStatus.badGateway;
        await res.close();
        trace('pan.done', 'id=$id 502');
        return;
      }

      // 状态/头原样回（206 的 Content-Range 必须一字不改，否则 mpv 不知总长）
      res.statusCode = up.statusCode;
      // 别写死 mp4：视频预览地址可能是 m3u8（`preview` 302 过去的那种），
      // 写成 video/mp4 播放器会按整段 mp4 解，直接失败。
      //
      // 2026-12-04（P0-1）：上游对 mp4 有时回 `text/plain` /
      // `application/octet-stream`。前者会让 mpv 进 `demux_playlist`
      //（真机日志：`Reading plaintext playlist` → `avformat_open_input failed`），
      // 所以文本类/JSON 类型一律不照搬，按扩展名重写。
      final upType = up.headers.contentType;
      final badType = upType != null &&
          (upType.mimeType.startsWith('text/') ||
              upType.mimeType == 'application/json');
      res.headers.contentType = (!badType && upType != null)
          ? upType
          : (route.upstream.contains('.m3u8')
              ? ContentType('application', 'vnd.apple.mpegurl')
              : ContentType('video', 'mp4'));
      final cr = up.headers.value('content-range');
      if (cr != null) res.headers.set('content-range', cr);
      final ar = up.headers.value('accept-ranges');
      if (ar != null) res.headers.set('accept-ranges', ar);
      if (up.contentLength >= 0) res.contentLength = up.contentLength;
      // 这一步就是「拖进度能不能用」的铁证：206 + Content-Range。
      trace('pan.range',
          'id=$id status=${up.statusCode} from=$start-${end ?? ''} '
          'cr=${cr ?? '-'} +${sw.elapsedMilliseconds}ms');
      // D10（2026-12-06）：主请求已经在跑，顺手把后面几片也拉下来。
      // 不 await：预取失败绝不能影响主路径（客户端照样从这一片拿到数据）。
      if (prefetchN > 1 && up.statusCode == 206) {
        unawaited(_startPrefetch(id, route, start, cr));
      }
      // 2026-12-04 诊断：**回给播放器的那一份头**到底长什么样。
      //
      // 背景：mpv 和 MDK 都只发 `Range: bytes=0-`，从不发尾部请求 ⇒ 都判定
      // 「不可 seek」。ffmpeg 判可 seek 要看首响应里这三者是否自洽：
      // `Accept-Ranges: bytes` / `Content-Length` 是不是这一段 /
      // `Content-Range` 有没有写出总长。这条日志就是拿这个用的，
      // 定位完可以删（量很小，先留着）。
      trace(
          'pan.resp',
          'id=$id m=${req.method} out={st=${res.statusCode} '
          'cl=${res.contentLength} cr=${res.headers.value('content-range') ?? '-'} '
          'ar=${res.headers.value('accept-ranges') ?? '-'}} '
          'up={cl=${up.contentLength} ct=${up.headers.contentType} '
          'cr=${cr ?? '-'} ar=${ar ?? '-'} '
          'te=${up.headers.value('transfer-encoding') ?? '-'} '
          'conn=${up.headers.value('connection') ?? '-'}}');

      // 学总长（2026-12-03 补）：上游忽略 Range 回 200、又没有 Content-Range 时，
      // Content-Length 就是整文件长度。不学的话 `total` 永远是 -1，
      // 缓存判据（end == total）永远不成立 —— 缓存写了也白写，还不报错。
      if (cache != null &&
          cr == null &&
          up.statusCode == 200 &&
          up.contentLength > 0) {
        cache.total = up.contentLength;
        trace('pan.total', 'id=$id by-length=${up.contentLength}');
      }

      // 4. 写透缓存（回拖依赖它；上游限速时第二次能直接读盘）
      //
      // 只在「上游真给了 206」或「本来就从 0 要」时写：
      // 上游忽略 Range 回 200 时，body 是从 0 开始的整文件，按 start 记账
      // 会把缓存段错位（内容对不上 offset），宁可这次不缓存。
      final c = cache; // 第 2 步已经取过同一个 _SegCache，不用再查一次
      if (c != null && !c.busy && (up.statusCode == 206 || start == 0)) {
        canWrite = true;
        c.busy = true;
        final totalM = cr == null ? null : RegExp(r'/(\d+)').firstMatch(cr);
        if (totalM != null) {
          c.total = int.tryParse(totalM.group(1) ?? '') ?? c.total;
        } else if (up.statusCode == 200 && up.contentLength > 0) {
          c.total = up.contentLength;
        }
        // 写透只接「紧跟段尾」的续写。跳着来（回拖到中间/洞）就把旧段作废重开：
        // 直接 append 会把新区间的字节写到旧段末尾，缓存内容与 offset 错位，
        // 下次命中就是花屏 —— 那比不缓存严重得多。
        if (start != c.end) {
          c.start = start;
          c.end = start;
          try {
            if (await c.file.exists()) await c.file.delete();
          } catch (_) {}
        }
        try {
          raf = await c.file.open(mode: FileMode.append);
        } catch (e) {
          trace('pan.err', 'id=$id cache-open $e');
        }
      }

      var served = 0;
      var nextMark = 2000;
      // 2026-12-04：缓存落盘改成**攒批写**（4MB 或 1.5 秒一次）。
      //
      // 原来每个 chunk（16~64KB）都 `await raf.writeFrom` —— 真机实测整条
      // 转发链只有 **~100KB/s**（同一条链接 curl 拉 2MB 只要 0.75s ≈ 2.8MB/s），
      // 每块一次异步写盘把转发卡成了瓶颈。攒批后 await 次数降到 1/64。
      final pendBuf = BytesBuilder(copy: false);
      var lastFlush = sw.elapsedMilliseconds;
      Future<void> flushCache() async {
        if (raf == null || c == null || pendBuf.length == 0) return;
        final b = pendBuf.takeBytes();
        try {
          await raf!.writeFrom(b);
          c.end += b.length;
        } catch (e) {
          trace('pan.err', 'id=$id cache-write $e');
          try {
            await raf!.close();
          } catch (_) {}
          raf = null;
        }
        lastFlush = sw.elapsedMilliseconds;
      }

      // O4（2026-12-07）：**慢读会话重建**。
      //
      // 场景：CDN 那条 TCP 没断，但已经不出数据了（实测 `speed` 掉到 100KB/s 级、
      // `mpv.stats cachedur` 一直往下走）。会话侧的 `_recoverTick` 只会
      // `forceResume`（pause→play）重开**同一个 URL** —— TCP 已经半死，nudge 一万次也没用。
      // 真正的修法是**换一条连接、从当前 offset 续传**：这里用 8 秒无数据做判据，
      // 拆掉旧 body、按 `start + served` 重新发 Range，最多重建 2 次。
      // 只有上游明确回 206 才允许续（回 200 就是从 0 开始，接上去必然错位成花屏）。
      //
      // 注入必须落在**流内部**（订阅之后），否则 `.timeout` 还没挂上去，
      // 延迟只会让首字节晚到 10s，触发不了重建那条路径。
      var stallLeft = debugStallTimes;
      Stream<List<int>> bodyOf(_PanFetch f) async* {
        if (debugStallMs > 0 && stallLeft > 0) {
          stallLeft--;
          debugStallTimes = stallLeft;
          // 先吐第一块、再静默：真实卡死就是「连接还活着、数据停在半路」，
          // 这样重建时 `served > 0`，才验得到「按 start+served 续传」那条分支。
          var first = true;
          await for (final ch in f.body()) {
            yield ch;
            if (first) {
              first = false;
              trace('pan.stall.inject', 'id=$id ms=$debugStallMs');
              await Future<void>.delayed(Duration(milliseconds: debugStallMs));
            }
          }
          return;
        }
        yield* f.body();
      }

      try {
      var rebuilds = 0;
      while (true) {
        try {
          // ok.body() 里会先把「嗅探时读掉的那 2KB」吐回来，再续读上游
          await for (final chunk in bodyOf(ok!).timeout(const Duration(seconds: 8))) {
            res.add(chunk);
            served += chunk.length;
            // O3（2026-12-07）：首字节到达耗时（从本次请求进来开始算）。
            // 配合会话侧 `firstframe.spans`，把「首帧 32s」拆成「等首片 / 解码」。
            if (served == chunk.length) {
              trace('pan.tx.first',
                  'id=$id ms=${sw.elapsedMilliseconds} bytes=${chunk.length}');
            }
            // 2026-12-04 诊断：每 2 秒记一次「真的吐了多少」。
            // mpv 报 open 失败时，这条能分清「没收到数据」和「收到了但没认出来」。
            if (sw.elapsedMilliseconds >= nextMark) {
              trace('pan.tx',
                  'id=$id sent=$served +${sw.elapsedMilliseconds}ms');
              nextMark += 2000;
            }
            if (raf != null && c != null) {
              pendBuf.add(chunk);
              if (pendBuf.length >= (4 << 20) ||
                  sw.elapsedMilliseconds - lastFlush >= 1500) {
                await flushCache();
              }
            }
          }
          break;
        } on TimeoutException {
          if (rebuilds >= 2) rethrow;
          rebuilds++;
          final from = start + served;
          trace('pan.session.rebuild',
              'id=$id from=$from rebuilds=$rebuilds 上游 8s 无数据 ⇒ 换连接续传');
          final again = await _panFetch(route, from, end, client);
          if (again.res == null || again.status != 206) {
            trace('pan.session.rebuild.fail',
                'id=$id status=${again.status} 无法续传');
            rethrow;
          }
          ok = again;
        }
      }
      await flushCache();
      await res.flush();
      await res.close();
      trace('pan.done', 'id=$id sent=$served +${sw.elapsedMilliseconds}ms');
      } catch (e) {
        // 客户端中断（拖进度/退出）是常态，不是错误路径
        trace('pan.abort', 'id=$id $e');
        try {
          await res.close();
        } catch (_) {}
      } finally {
        // 中断路径也要把攒着的最后一段落盘（否则缓存少一截，下次判 partial）
        try {
          if (raf != null && c != null && pendBuf.length > 0) {
            final b = pendBuf.takeBytes();
            await raf!.writeFrom(b);
            c.end += b.length;
          }
        } catch (_) {}
        try {
          await raf?.close();
        } catch (_) {}
        if (canWrite && cache != null) {
          cache.busy = false;
          unawaited(_saveIndex(force: true));
        }
      }
    } catch (e) {
      trace('pan.err', 'id=$id $e');
      try {
        res.statusCode = HttpStatus.badGateway;
        await res.close();
      } catch (_) {}
    } finally {
      // D8：共用 client **不关**，关掉就等于放弃复用，下一片又要重握手。
      // 进程退出时由 OS 回收；idleTimeout=30s 会自动断开空闲连接。
    }
  }

  /// 发一次上游请求，**手动**跟随跳转（最多 4 跳）。
  ///
  /// 为什么不用 `followRedirects = true`：Dart 自动跟随会把原请求头**整份**
  /// 搬到新 host 上 —— Cookie 就这样被送到 CDN 的每一台机器，等于把登录态撒出去。
  /// 夸克 `file/download` 给的地址 302 到 `dl-*.quark.cn` 是常态，必须自己控。
  ///
  /// 跨 origin（scheme+host+port 任一不同）时：
  /// · Cookie 一定丢
  /// · Referer 按 [kPanCrossOriginReferer] 处理（默认换成目标域名）
  /// D10（2026-12-06）：取一块能覆盖 `[start, …)` 的预取数据，取到即移除。
  ///
  /// 返回 `null` = 没命中（调用方照旧回源）。
  ({Uint8List bytes, int total})? _takePrefetch(String id, int start, int? end) {
    final m = _pf[id];
    if (m == null || m.isEmpty) return null;
    for (final ch in m.values.toList()) {
      if (start < ch.off || start >= ch.off + ch.len) continue;
      final from = start - ch.off;
      final avail = ch.len - from;
      final want = end == null ? avail : (end - start + 1);
      final n = want < avail ? want : avail;
      m.remove(ch.off);
      if (m.isEmpty) _pf.remove(id);
      return (bytes: Uint8List.sublistView(ch.data, from, from + n), total: ch.total);
    }
    return null;
  }

  /// D10：起一批预取（共 `prefetchN - 1` 片，从 `start + 8MB` 起）。
  Future<void> _startPrefetch(
      String id, _PanRoute route, int start, String? cr) async {
    if (_pfBusy.contains(id)) return;
    final m = cr == null ? null : RegExp(r'/(\d+)').firstMatch(cr);
    final total = m == null ? -1 : (int.tryParse(m.group(1) ?? '') ?? -1);
    if (total <= 0) {
      trace('pan.prefetch.skip', 'id=$id 无总长');
      return;
    }
    _pfBusy.add(id);
    try {
      final jobs = <Future<void>>[];
      for (var i = 1; i < prefetchN; i++) {
        final off = start + i * _sliceBytes;
        if (off >= total) break;
        jobs.add(_fetchChunk(id, route, off, total));
      }
      if (jobs.isNotEmpty) await Future.wait(jobs);
    } catch (e) {
      _pfErr(id, e);
    } finally {
      _pfBusy.remove(id);
    }
  }

  /// D10：拉一片进内存。任何失败只记 trace，不抛给播放路径。
  Future<void> _fetchChunk(
      String id, _PanRoute route, int off, int total) async {
    // D8：预取也走同一条共用 client（D10 的并发才吃得满 keep-alive 池）。
    final c = _sharedPanClient;
    final sw = Stopwatch()..start();
    try {
      final req = await c.getUrl(Uri.parse(route.upstream));
      route.headers.forEach(req.headers.set);
      req.headers
          .set(HttpHeaders.rangeHeader, 'bytes=$off-${off + _sliceBytes - 1}');
      req.followRedirects = true;
      final r = await req.close();
      if (r.statusCode != 200 && r.statusCode != 206) {
        trace('pan.prefetch.skip', 'id=$id off=$off st=${r.statusCode}');
        try {
          await r.drain<void>();
        } catch (_) {}
        return;
      }
      final bb = BytesBuilder(copy: false);
      await for (final chunk in r) {
        bb.add(chunk);
      }
      final data = bb.takeBytes();
      if (data.isEmpty) return;
      final m = _pf.putIfAbsent(id, () => <int, _PfChunk>{});
      m[off] = _PfChunk(off, data, total);
      while (m.length > _kPfKeep) {
        var oldest = m.keys.first;
        for (final k in m.keys) {
          if (k < oldest) oldest = k;
        }
        m.remove(oldest);
      }
      trace('pan.prefetch.ok',
          'id=$id off=$off bytes=${data.length} +${sw.elapsedMilliseconds}ms');
      _pfErrStreak = 0;
    } catch (e) {
      _pfErr(id, e);
    }
  }

  Future<_PanFetch> _panFetch(
      _PanRoute route, int start, int? end, HttpClient client) async {
    var uri = Uri.parse(route.upstream);
    var withCookie = true;
    for (var hop = 0; hop < 4; hop++) {
      final tConn = DateTime.now();
      final req = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 12), onTimeout: () {
        trace('pan.conn.timeout', 'hop=$hop ${uri.host}');
        throw TimeoutException('网盘直链建连超时（${uri.host}）');
      });
      // 2026-12-04：上游卡住时原来是「一条日志都没有」，只能靠猜。
      trace('pan.conn', 'hop=$hop ${uri.host} '
          '+${DateTime.now().difference(tConn).inMilliseconds}ms');
      if (withCookie) {
        route.headers.forEach(req.headers.set);
      } else {
        final ua = route.headers['User-Agent'];
        if (ua != null) req.headers.set('User-Agent', ua);
        switch (kPanCrossOriginReferer) {
          case PanRefererMode.toTarget:
            // 留一个「同源」的 Referer：有些 CDN 拿它做防盗链判断
            req.headers.set('Referer', '${uri.scheme}://${uri.authority}/');
          case PanRefererMode.drop:
            break;
        }
      }
      // 2026-12-04（P0-1 吞吐）：开区间 Range（`bytes=0-`）被上游 CDN
      // **限速到 ~100KB/s**，而同一条链接 `bytes=0-4194303`（闭区间）实测
      // 3.87MB/s —— 同一端口、同一时刻，差别只在 Range 有没有结束值。
      // 所以开区间一律按 8MB 分片请求：上游回 `Content-Range: .../总长`，
      // 播放器（ffmpeg）知道总长，读完这段会自己再要 `bytes=8388608-`，
      // 天然形成分片续拉，速度回到全速。
      final int reqEnd = end ?? (start + _sliceBytesFor(start) - 1);
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$reqEnd');
      req.followRedirects = false;
      final tResp = DateTime.now();
      final r = await req.close().timeout(const Duration(seconds: 25),
          onTimeout: () {
        trace('pan.head.timeout', 'hop=$hop ${uri.host}');
        throw TimeoutException('网盘直链无响应（${uri.host}）');
      });
      final st = r.statusCode;
      trace('pan.head', 'hop=$hop st=$st '
          '+${DateTime.now().difference(tResp).inMilliseconds}ms');

      if (st == 200 || st == 206) {
        // 206 = 分段内容，正常播放/拖进度全是它。
        // **不嗅探**：这段路每次都要先攒 2KB 才开吐，等于每拖一次多等几十毫秒，
        // 纯亏性能；而 206 的 body 不可能是错误 JSON（错误不会带 206）。
        if (st == 206) {
          // 2026-12-04 诊断（P0-1 第二轮）：mpv 读 818KB 后
          // `avformat_open_input() failed` + `Reading plaintext playlist`。
          // 要区分两件事：① 数据本身不是 mp4；② content-type 让 mpv 判错。
          // 只在「首段 + 第一跳」抓 32 字节，代价一次性。
          if (start == 0 && hop == 0) {
            final probe = await _Sniff.of(r, 32);
            trace('pan.head.hex',
                'ct=${r.headers.contentType} cl=${r.headers.contentLength} '
                'hex=${_hexOf(probe.head)}');
            return _PanFetch.res(r, st, probe);
          }
          trace('pan.sniff', 'skip=206');
          return _PanFetch.res(r, st, null);
        }
        // 200 可能是「HTTP 码正常、body 是错误 JSON」（夸克会用 200 回 status:401）。
        final sniff = await _Sniff.of(r, 2048);
        trace('pan.sniff', 'n=${sniff.head.length} status=$st');
        switch (_classifyBody(_decodeText(sniff.head))) {
          case _BodyKind.auth:
            await sniff.cancel();
            return _PanFetch.auth(st);
          case _BodyKind.unparsed:
            // 窗口里看着像 JSON 但没解析出来：**放行**，别因为「没看懂」判死。
            // 以后出现新格式时靠这条 trace 发现。
            trace('pan.sniff.unparsed', 'n=${sniff.head.length} status=$st');
          case _BodyKind.notJson:
          case _BodyKind.json:
            break;
        }
        return _PanFetch.res(r, st, sniff);
      }

      if (st == 301 || st == 302 || st == 303 || st == 307 || st == 308) {
        final loc = r.headers.value('location');
        try {
          await r.drain<void>();
        } catch (_) {}
        if (loc == null || loc.isEmpty) return _PanFetch.status(st);
        final next = uri.resolve(loc);
        final same = _sameOrigin(uri, next);
        // 只打域名，不打完整 url（query 里有签名，不该进日志）
        trace('pan.redirect',
            'from=${uri.host} to=${next.host} cookie=${same ? 'keep' : 'drop'} '
            'ref=${same ? 'keep' : (kPanCrossOriginReferer == PanRefererMode.toTarget ? 'target' : 'drop')} '
            'hop=${hop + 1}');
        if (!same) withCookie = false;
        uri = next;
        continue;
      }

      // 非 200 的失败：读前 2KB 判是不是登录失效的 JSON（401 本身不用读）
      var text = '';
      if (st == 401) {
        try {
          await r.drain<void>();
        } catch (_) {}
      } else if (st >= 400 && st < 500) {
        text = await _readHeadText(r, 2048);
        trace('pan.sniff', 'n=${text.length} status=$st');
        if (_classifyBody(text) == _BodyKind.unparsed) {
          trace('pan.sniff.unparsed', 'n=${text.length} status=$st');
        }
      } else {
        try {
          await r.drain<void>();
        } catch (_) {}
      }
      if (_authExpiredOf(st, text)) {
        // 只有在**原始直链**（跳转前）上的 401 才算登录失效。
        // 跳到 CDN 之后回 401 通常是签名问题，重取一次直链就好 ——
        // 不然一次 CDN 抽风就把用户的账号标成「登录过期」，误报更烦人。
        if (st == 401 && hop > 0) return _PanFetch.status(st);
        return _PanFetch.auth(st);
      }
      return _PanFetch.status(st);
    }
    // 4 跳还没到终点：当失败处理（防跳转环）
    return _PanFetch.status(0);
  }

  /// 三条任一命中即「登录失效」（2026-12-03 口径写死）：
  ///   1. HTTP 状态码 401
  ///   2. body.status == 401
  ///   3. body.code == 31001
  ///
  /// 2/3 必须**按 JSON 字段**取，不能拿正文去搜 "31001" 字符串 ——
  /// 某集的文件 id 撞上这四个数字就会误判。
  static bool _authExpiredOf(int httpStatus, String text) {
    if (httpStatus == 401) return true;
    return _classifyBody(text) == _BodyKind.auth;
  }

  /// body 分类：不是 JSON / 看懂了但不是登录失效 / 登录失效 / 像 JSON 但没解析出来。
  ///
  /// 最后一类专门留出来：嗅探窗口只有 2KB，格式一变就可能解析失败。
  /// 那种情况**必须放行**（按正常响应处理），只打一条 trace 备查 ——
  /// 不能因为"看不懂"就把一条本来能播的流判死。
  static _BodyKind _classifyBody(String text) {
    final t = text.trimLeft();
    if (t.isEmpty || !t.startsWith('{')) return _BodyKind.notJson;
    try {
      final j = jsonDecode(t);
      if (j is! Map) return _BodyKind.unparsed;
      final s = j['status'];
      final sNum = s is num ? s.toInt() : int.tryParse('$s');
      final code = '${j['code'] ?? ''}';
      if (sNum == 401 || code == '31001') return _BodyKind.auth;
      return _BodyKind.json;
    } catch (_) {
      return _BodyKind.unparsed;
    }
  }

  /// 前 N 字节转 hex（诊断用：确认上游到底吐了什么）。
  static String _hexOf(Uint8List b) {
    final sb = StringBuffer();
    for (final x in b) {
      sb.write(x.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  static String _decodeText(Uint8List b) {    if (b.isEmpty) return '';
    try {
      return utf8.decode(b, allowMalformed: true);
    } catch (_) {
      return '';
    }
  }

  /// 读响应体前 [max] 字节后丢弃剩余（用于嗅错误 JSON）。
  static Future<String> _readHeadText(HttpClientResponse res, int max) async {
    final b = BytesBuilder(copy: false);
    var n = 0;
    try {
      await for (final c in res) {
        b.add(c);
        n += c.length;
        if (n >= max) break;
      }
    } catch (_) {}
    return _decodeText(b.takeBytes());
  }

  /// 同源 = scheme + host + port 全一致。任一不同就视为跨域（跳 CDN）。
  static bool _sameOrigin(Uri a, Uri b) =>
      a.scheme == b.scheme && a.host == b.host && a.port == b.port;

  /// id 换成稳定键：直接把缓存段挂在稳定键下，读的时候按稳定键找。
  ///
  /// 实现上就是「记 id → 稳定键」，避免每次 publish 都换文件。
  final Map<String, String> _stable = <String, String>{};

  void _aliasCacheKey(String id, String key) {
    _stable[id] = key;
  }

  Future<_SegCache?> _cacheOf(String id) async {
    if (!kProxyCacheEnabled || _cacheDir == null) return null;
    final key = _stable[id] ?? id;
    // 稳定键和 id 指向同一份缓存：先按稳定键找，找不到再看 id（重启恢复的条目
    // 是按稳定键存的）。`_stable` 在 publish 时登记，早于任何 cacheOf 调用。
    final hit = _cache[key];
    if (hit != null) {
      // LRU 提升
      _cacheOrder.remove(key);
      _cacheOrder.add(key);
      return hit;
    }
    try {
      final f = File('${_cacheDir!.path}/$key.bin');
      final c = _SegCache(f);
      if (await f.exists()) {
        // 走到这里说明索引里没有这个 key（有的话上面就命中了）——
        // 无元数据的旧文件不可信，清掉重来。
        try {
          await f.delete();
        } catch (_) {}
      }
      _cache[key] = c;
      _cacheOrder.add(key);
      await _evictIfNeeded(keep: key);
      return c;
    } catch (e) {
      trace('proxy.cache.err', 'open $e');
      return null;
    }
  }

  Future<void> _evictIfNeeded({required String keep}) async {
    final int before = _cache.length;
    int total = 0;
    for (final e in _cache.entries) {
      total += e.value.end - e.value.start;
    }
    while (total > _kCacheMaxBytes && _cacheOrder.length > 1) {
      final oldest = _cacheOrder.firstWhere((k) => k != keep,
          orElse: () => '');
      if (oldest.isEmpty) break;
      _cacheOrder.remove(oldest);
      final c = _cache.remove(oldest);
      if (c != null) {
        total -= c.end - c.start;
        try {
          await c.file.delete();
        } catch (_) {}
        trace('proxy.cache.evict', 'key=$oldest');
      }
    }
    // 淘汰过才同步索引（目标④：索引要反映磁盘真实状态，重开才能捡回剩下的）。
    if (_cache.length != before) unawaited(_saveIndex(force: true));
  }

  /// 遗留④：把磁盘上已有的缓存段捡回来。
  ///
  /// 索引格式：`{ "k": [start, end, total], ... }`，文件名为 `<k>.bin`，
  /// 文件长度必须等于 end-start，否则视为不可信（写一半被杀就会这样）。
  Future<void> _loadIndex() async {
    final f = _indexFile;
    if (f == null || !await f.exists()) return;
    try {
      final j = jsonDecode(await f.readAsString());
      if (j is! Map) return;
      var n = 0;
      var dropped = 0;
      for (final e in j.entries) {
        final key = '${e.key}';
        // 旧版网盘键（`quark_*` 且没带 `p2_` 前缀）= 早期 m3u8 残骸的来源，
        // 一次性清掉：索引里不留、磁盘上也删。
        if (key.startsWith('quark_')) {
          try {
            final old = File('${_cacheDir!.path}/$key.bin');
            if (await old.exists()) await old.delete();
          } catch (_) {}
          dropped++;
          continue;
        }
        final v = e.value;
        if (v is! List || v.length < 3) continue;
        final st = (v[0] as num).toInt();
        final en = (v[1] as num).toInt();
        final tot = (v[2] as num).toInt();
        if (en <= st) continue;
        final bf = File('${_cacheDir!.path}/$key.bin');
        if (!await bf.exists()) continue;
        final len = await bf.length();
        if (len != en - st) continue;
        final c = _SegCache(bf)
          ..start = st
          ..end = en
          ..total = tot;
        _cache[key] = c;
        _cacheOrder.add(key);
        n++;
      }
      trace('proxy.cache.index', 'restored=$n dropped=$dropped');
    } catch (e) {
      trace('proxy.cache.err', 'index load $e');
    }
  }

  /// 遗留④：索引落盘（节流 2 秒，写透期间不会狂写盘）。
  Future<void> _saveIndex({bool force = false}) async {
    final f = _indexFile;
    if (f == null) return;
    final now = DateTime.now();
    if (!force && now.difference(_indexSavedAt).inMilliseconds < 2000) return;
    _indexSavedAt = now;
    try {
      final m = <String, List<int>>{};
      for (final e in _cache.entries) {
        if (e.value.end > e.value.start) {
          m[e.key] = [e.value.start, e.value.end, e.value.total];
        }
      }
      await f.writeAsString(jsonEncode(m), flush: false);
    } catch (e) {
      trace('proxy.cache.err', 'index save $e');
    }
  }

  /// 遗留⑤（S2）：提前把 moov 解析好，首播不再付那 300+ms。
  ///
  /// 幂等；失败只是没预热，播放时还会再解析一次（不会更差）。
  Future<void> prepareDecrypt(String id) async {
    if (!kCencDecryptEnabled || _dec.containsKey(id)) return;
    if (_decPending.contains(id)) return;
    _decPending.add(id);
    final up = _routes[id];
    final key = _keys[id];
    if (up == null || key == null) return;
    try {
      await _decState(id, up);
    } catch (e) {
      trace('proxy.dec.prep.err', 'id=$id $e');
    } finally {
      _decPending.remove(id);
    }
  }

  /// 正在解析中的 id（防止 prepare 与首个请求并发重复解析）。
  final Set<String> _decPending = <String>{};

  /// 让代理把**文件头部 N 字节（明文）先落进本地缓存**（2026-12-01 晚）。
  ///
  /// 为什么不整集：整集 3~14MB 会把池预热的带宽抢光（实测 `pool.warm.ready`
  /// 8 次 0 次达成）。头部 1.5MB 只够 mpv 起播 + 缓冲十来秒，下完约 0.5~1.5s，
  /// 代价小一个量级；收益是冷开的 `proxy.dec.ttfb`（实测 727~1645ms）变成读盘。
  ///
  /// 做法是**请求自己的代理**而不是另写一套拉流：缓存写透、sample 分片解密、
  /// 边界处理全在 [_serveDecrypt] 里，重复实现只会多一处出错的地方。
  Future<void> prefetchHead(String id, {int bytes = 1500 * 1024}) async {
    if (!kCencDecryptEnabled || bytes <= 0) return;
    final up = _routes[id];
    final key = _keys[id];
    if (up == null || key == null) return;
    // moov 先解析好（幂等）：解析完才知道 sample 表，解密才有依据。
    await prepareDecrypt(id);
    final sw = Stopwatch()..start();
    final client = HttpClient();
    try {
      final req =
          await client.getUrl(Uri.parse('http://127.0.0.1:$_port/d/$id.mp4'));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${bytes - 1}');
      final res = await req.close();
      var got = 0;
      await for (final chunk in res) {
        got += chunk.length;
        if (got >= bytes) break;
      }
      trace('proxy.dec.prefetch',
          'id=$id got=$got +${sw.elapsedMilliseconds}ms');
    } catch (e) {
      // 主动 break 会让服务端写缓存中断，属预期；记录不抛。
      trace('proxy.dec.prefetch.end', 'id=$id +${sw.elapsedMilliseconds}ms $e');
    } finally {
      client.close(force: true);
    }
  }

  /// 解析 `bytes=a-b` / `bytes=a-`。返回 (start, end?)；end 含，null=到末尾。
  static (int, int?) _parseRange(String? header) {
    if (header == null) return (0, null);
    final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(header);
    if (m == null) return (0, null);
    final a = int.tryParse(m.group(1) ?? '') ?? 0;
    final bRaw = m.group(2) ?? '';
    final b = bRaw.isEmpty ? null : int.tryParse(bRaw);
    return (a, b);
  }

  /// 唯一的响应组装点：缓存前缀（可选）+ 上游续接，一个 206 响应发完。
  ///
  /// 为什么不再拆两个方法：`HttpResponse` 只能 close 一次，
  /// 「盘上给一段、网上续一段」必须写在同一个响应里。
  /// 唯一的响应组装点。
  ///
  /// 两种模式，**只有缓存能完整给出时自己写头**：
  ///
  ///   A 透传（无缓存前缀 / 总长未知）：完全照抄上游的 status + Content-Range
  ///     + Content-Length，边回传边写透。这保证冷开与 S1 完全一致——
  ///     自己拼头会错（2026-12-01 事故：冷开时总长未知，拼出
  ///     `content-range: bytes 0-0/*` 且没有 Content-Length，mpv 直接不起播）。
  ///
  ///   B 前缀拼接：缓存能覆盖 [start, 某点]，剩余续接上游。此时总长在
  ///     写入时就学到了（cache.total），头部由我们按缓存事实生成。
  Future<void> _serve(
    HttpRequest req,
    String id,
    String upstream,
    _SegCache? cache,
    int start,
    int? end,
    Stopwatch sw,
  ) async {
    final res = req.response;
    // 只有「缓存覆盖 start 且总长已知」才走前缀模式
    final bool prefixMode =
        cache != null && cache.covers(start) && cache.total > 0;

    var from = start; // 尚未给出、需要回源的第一个字节
    var prefixEnd = start - 1;
    if (prefixMode) {
      final cacheEnd = cache.end; // 不含
      final wantEnd = end ?? cacheEnd - 1;
      prefixEnd = wantEnd < cacheEnd - 1 ? wantEnd : cacheEnd - 1;
      from = prefixEnd + 1;
      final pure = (end != null && prefixEnd >= end) ||
          (end == null && prefixEnd >= cache.total - 1);
      trace(
          pure ? 'proxy.cache.hit' : 'proxy.cache.part',
          'id=$id $start-$prefixEnd/${cache.total} '
          '+${sw.elapsedMilliseconds}ms');
    } else if (cache != null) {
      trace('proxy.cache.miss', 'id=$id $start-');
    }

    final covered = prefixMode &&
        ((end != null && prefixEnd >= end) ||
            (end == null && prefixEnd >= cache.total - 1));

    // ---- B 前缀模式：头部由缓存事实生成，后续续接不覆盖头 ----
    var served = 0;
    if (prefixMode) {
      res.statusCode = HttpStatus.partialContent;
      res.headers.contentType = ContentType('video', 'mp4');
      if (end != null) {
        res.headers.set('content-range', 'bytes $start-$end/${cache.total}');
        res.contentLength = end - start + 1;
      } else {
        res.headers.set(
            'content-range', 'bytes $start-${cache.total - 1}/${cache.total}');
        res.contentLength = cache.total - start;
      }
      try {
        final raf = await cache.file.open();
        try {
          await raf.setPosition(start);
          var left = prefixEnd - start + 1;
          while (left > 0) {
            final chunk = await raf.read(left > 262144 ? 262144 : left);
            if (chunk.isEmpty) break;
            res.add(chunk);
            served += chunk.length;
            left -= chunk.length;
          }
        } finally {
          await raf.close();
        }
      } catch (e) {
        trace('proxy.err', 'disk $e');
      }
      if (covered) {
        await res.flush();
        await res.close();
        trace('proxy.done',
            'id=$id sent=$served +${sw.elapsedMilliseconds}ms (cache)');
        return;
      }
    }

    // ---- 回源（A 模式从 start 起；B 模式从 prefixEnd+1 续接）----
    final canWrite = cache != null && !cache.busy;
    if (canWrite) {
      cache.busy = true;
      if (from < cache.start || from > cache.end) {
        // 回拖到区间前 / 中间有洞：连续模型作废，重开一段
        cache.start = from;
        cache.end = from;
        try {
          if (await cache.file.exists()) await cache.file.delete();
        } catch (_) {}
      }
    }
    RandomAccessFile? raf;
    var writeBytes = 0;
    var nextTraceAt = _kWriteTraceStep;
    final client = HttpClient();
    try {
      if (canWrite) {
        raf = await cache.file.open(mode: FileMode.append);
      }
      final upReq = await client.getUrl(Uri.parse(upstream));
      kProxyUpstreamHeaders.forEach(upReq.headers.set);
      upReq.headers.set(HttpHeaders.rangeHeader,
          end == null ? 'bytes=$from-' : 'bytes=$from-$end');
      upReq.followRedirects = true;
      final upRes = await upReq.close();
      // 学总长（bytes a-b/total）
      if (cache != null) {
        final cr = upRes.headers.value('content-range');
        final m = cr == null ? null : RegExp(r'/(\d+)').firstMatch(cr);
        if (m != null) {
          cache.total = int.tryParse(m.group(1) ?? '') ?? cache.total;
        }
      }
      trace('proxy.up',
          'id=$id status=${upRes.statusCode} from=$from '
          '+${sw.elapsedMilliseconds}ms');

      if (!prefixMode) {
        // A 模式：完全照抄上游（status/Content-Range/Content-Length）
        res.statusCode = upRes.statusCode;
        res.headers.contentType = ContentType('video', 'mp4');
        final cr = upRes.headers.value('content-range');
        if (cr != null) res.headers.set('content-range', cr);
        if (upRes.contentLength >= 0) {
          res.contentLength = upRes.contentLength;
        }
      }

      // 顺序消费：写盘也 await（同一 RAF 并发写会错序），64KB <1ms 无感。
      await for (final chunk in upRes) {
        res.add(chunk);
        served += chunk.length;
        if (raf != null && cache != null) {
          try {
            await raf.writeFrom(chunk);
            cache.end += chunk.length;
            writeBytes += chunk.length;
            if (writeBytes >= nextTraceAt) {
              nextTraceAt += _kWriteTraceStep;
              trace('proxy.cache.write', 'id=$id total=${cache.end}');
            }
          } catch (e) {
            trace('proxy.cache.err', 'write $e');
            try {
              await raf.close();
            } catch (_) {}
            raf = null;
          }
        }
      }
      await res.flush();
      await res.close();
      trace('proxy.done',
          'id=$id sent=$served +${sw.elapsedMilliseconds}ms'
          '${prefixMode ? ' (part)' : ''}');
    } catch (e) {
      trace('proxy.err', 'id=$id $e');
      try {
        await res.close();
      } catch (_) {}
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
      if (canWrite) {
        cache.busy = false;
        unawaited(_saveIndex());
      }
      client.close(force: true);
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final sw = Stopwatch()..start();
    // 只认 /v/<id>.mp4、/d/<id>.mp4、/pan/<id>.mp4；其余一律 404（不做开放代理）。
    final segs = req.uri.pathSegments;
    final isDec = segs.isNotEmpty && segs[0] == 'd';
    final isPan = segs.isNotEmpty && segs[0] == 'pan';
    if (req.method != 'GET' ||
        segs.length != 2 ||
        (!isDec && !isPan && segs[0] != 'v') ||
        !segs[1].endsWith('.mp4')) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final id = segs[1].substring(0, segs[1].length - 4);
    final range = req.headers.value(HttpHeaders.rangeHeader);
    final (int start, int? end) = _parseRange(range);
    // 网盘：白名单在 _panRoutes 里（和红果的 _routes 分开），没 publish 过就是 404。
    if (isPan) {
      final known = _panRoutes.containsKey(id);
      trace('pan.open',
          'id=$id m=${req.method} range=${range ?? '-'} '
          'ua=${req.headers.value('user-agent') ?? '-'}'
          '${known ? '' : ' miss'}');
      if (!known) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
      await _servePan(req, id, start, end, sw);
      return;
    }
    final upstream = _routes[id];
    if (upstream == null) {
      trace('proxy.open', 'id=$id miss');
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    trace('proxy.open', 'id=$id${isDec ? ' dec' : ''} range=${range ?? '-'}');
    if (isDec) {
      await _serveDecrypt(req, id, upstream, start, end, sw);
      return;
    }
    final cache = await _cacheOf(id);
    await _serve(req, id, upstream, cache, start, end, sw);
  }
  /// 从上游 Range 拉一段（解密路径专用，不走 S4 缓存：缓存里是密文，
  /// 而这条路径需要按 sample 边界随机读，模型不同，混用会把两边都搞复杂）。
  Future<Uint8List> _fetchRange(String upstream, int a, int b) async {
    final client = HttpClient();
    try {
      final r = await client.getUrl(Uri.parse(upstream));
      kProxyUpstreamHeaders.forEach(r.headers.set);
      r.headers.set(HttpHeaders.rangeHeader, 'bytes=$a-$b');
      r.followRedirects = true;
      final res = await r.close();
      if (res.statusCode != 200 && res.statusCode != 206) {
        throw CencException('upstream ${res.statusCode} for $a-$b');
      }
      final out = BytesBuilder(copy: false);
      await for (final c in res) {
        out.add(c);
      }
      return out.takeBytes();
    } finally {
      client.close(force: true);
    }
  }

  /// 懒解析：拉文件头 → 找 moov → 建 CENC 表。
  ///
  /// 并发去重：prepare 与首个播放请求会同时进来，两个都去拉 moov 是白费
  /// （真机 trace 里 `dec.ready` 一条打两次就是这个原因）。
  final Map<String, Future<_DecState>> _decFut = <String, Future<_DecState>>{};

  Future<_DecState> _decState(String id, String upstream) {
    final hit = _dec[id];
    if (hit != null) return Future<_DecState>.value(hit);
    final inflight = _decFut[id];
    if (inflight != null) return inflight;
    final f = _parseDec(id, upstream);
    _decFut[id] = f;
    return f.whenComplete(() => _decFut.remove(id));
  }

  Future<_DecState> _parseDec(String id, String upstream) async {
    final keyHex = _keys[id];
    if (keyHex == null || keyHex.length < 32) {
      throw CencException('no key for id=$id');
    }
    final sw = Stopwatch()..start();
    // 总长探测（0-0）与 moov 拉取**并行**：两者是独立请求，串起来会白付
    // 一次 RTT。大文件 moov 要 2~4 次顺序请求，实测 `dec.ready` 被拖到 8.3s。
    Future<int> probeTotal() async {
      var total = -1;
      try {
        final client = HttpClient();
        final r = await client.getUrl(Uri.parse(upstream));
        kProxyUpstreamHeaders.forEach(r.headers.set);
        r.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
        final res = await r.close();
        final cr = res.headers.value('content-range');
        final m = cr == null ? null : RegExp(r'/(\d+)').firstMatch(cr);
        if (m != null) total = int.tryParse(m.group(1) ?? '') ?? -1;
        else if (res.contentLength == 1) {
          // 服务器忽略了 Range，返回整文件长度
          total = res.contentLength;
        }
        await res.drain<void>();
        client.close(force: true);
      } catch (_) {}
      return total;
    }

    final Future<int> totalFut = probeTotal();
    // 先拉 512KB 探 moov（红果实测 moov 在前 160KB 内；大剧集 senc 表会把
    // moov 撑到 300~500KB，所以给 512KB 留量）。窗口不能贪大：慢网/被 CDN
    // 限速时（实测跌到 0.5MB/s），拉满 1MB 要 2 秒才返回，反而拖慢首帧。
    //
    // 2026-12-01 晚实测：1MB 窗口下 `proxy.dec.ready` 845~1311ms（n=4），
    // 是冷开 ttfb 的最大单块。收到 512KB 后跨境只要 ~200ms，不够再按
    // moov 实际长度补拉一次（本来就有这段逻辑）。
    var buf = await _fetchRange(upstream, 0, (512 << 10) - 1);
    // 顶层 box 走路：moov 可能超出这 4MB（超长剧集）
    var need = 0;
    var p = 0;
    while (p + 8 <= buf.length) {
      final size = ByteData.view(buf.buffer).getUint32(p);
      final type = String.fromCharCodes(buf.sublist(p + 4, p + 8));
      final boxSize = size == 0 ? -1 : size;
      if (boxSize < 0) break;
      if (type == 'moov') {
        need = p + boxSize;
        break;
      }
      p += boxSize;
    }
    if (need > buf.length) {
      buf = await _fetchRange(upstream, 0, need - 1);
    }
    final info = parseCenc(buf);
    if (info == null || !info.ok) {
      throw CencException('not cenc or unparsable (info=${info?.scheme})');
    }
    final int total = await totalFut;
    final key = <int>[];
    for (var i = 0; i + 1 < keyHex.length && key.length < 16; i += 2) {
      key.add(int.parse(keyHex.substring(i, i + 2), radix: 16));
    }
    final st = _DecState(info, AesCtr(key), total);
    _dec[id] = st;
    trace('proxy.dec.ready',
        'id=$id samples=${info.samples.length} iv=${info.ivSize} '
        'total=$total +${sw.elapsedMilliseconds}ms');
    // B 路线（2026-12-01 晚）：这段密文是**为了找 moov 已经付过带宽**拉下来的，
    // 原来解析完就扔，播放请求又从 `bytes=0-` 重下一遍（跨境 2.5MB/s ≈ 400ms）。
    // 现在直接解密写进缓存，冷开从「重下 1MB」变成「读盘 192KB」。
    //
    // 必须 **await** 而不是 unawaited：首个播放请求紧跟着 _decState 进来，
    // 若 seed 还在异步写盘，`cache.covers(0)` 仍是 false，照样回源 from=0，
    // 等于白做（20:36 实测：seed 成功但 `proxy.dec.up from=0` 仍出现）。
    // 代价只有 11~17ms（seed 自身耗时），换掉的是 400ms 的重复下载。
    await _seedHead(id, buf, st);
    return st;
  }

  /// 把解析 moov 时已拉下来的头部密文解密后写进缓存（B 路线）。
  ///
  /// 只做 0 字节起的一段连续前缀，写完 `cache.start=0 / cache.end=n`，
  /// [_serveDecrypt] 的前缀命中路径就能直接读盘，上游只从 n 往后续接。
  /// 失败只当没预热（播放时还会正常回源），不抛。
  Future<void> _seedHead(String id, Uint8List cipher, _DecState st) async {
    if (!kProxyCacheEnabled) return;
    final n0 = cipher.length < _kSeedBytes ? cipher.length : _kSeedBytes;
    if (n0 <= 0) return;
    final cache = await _cacheOf(id);
    if (cache == null || cache.busy) return;
    // 已有从 0 起的更完整段就别覆盖（播放请求可能先写进来了）
    if (cache.end > cache.start && cache.start == 0) return;
    cache.busy = true;
    final sw = Stopwatch()..start();
    RandomAccessFile? raf;
    try {
      final plain = Uint8List(n0);
      final samples = st.info.samples;
      var i = 0;
      while (i < n0) {
        final si = st.indexOf(i);
        if (si < 0) {
          // 明文区（box 头 / padding）：一直抄到下一个 sample 起点
          var lo = 0, hi = samples.length - 1, next = -1;
          while (lo <= hi) {
            final mid = (lo + hi) >> 1;
            if (samples[mid].off > i) {
              next = samples[mid].off;
              hi = mid - 1;
            } else {
              lo = mid + 1;
            }
          }
          var n = (next > i ? next : n0) - i;
          if (n > n0 - i) {
            n = n0 - i;
          }
          if (n <= 0) n = n0 - i; // 兜底防死循环
          plain.setRange(i, i + n, cipher, i);
          i += n;
        } else {
          final s = samples[si];
          var n = s.end - i;
          if (n > n0 - i) n = n0 - i;
          st.ctr.xorRange(cipher, i, i, plain, n, s.iv, i - s.off);
          i += n;
        }
      }
      if (await cache.file.exists()) await cache.file.delete();
      raf = await cache.file.open(mode: FileMode.write);
      await raf.writeFrom(plain);
      cache.start = 0;
      cache.end = n0;
      if (st.total > 0) cache.total = st.total;
      trace('proxy.dec.seed',
          'id=$id bytes=$n0 +${sw.elapsedMilliseconds}ms');
    } catch (e) {
      trace('proxy.dec.seed.err', 'id=$id $e');
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
      cache.busy = false;
      // 索引必须在句柄关掉之后再落盘：否则索引写着 192KB、文件还没落够，
      // 进程被杀后 `_loadIndex` 长度校验不过，白丢一段缓存。
      unawaited(_saveIndex(force: true));
    }
  }

  /// 解密模式：按字节区间流式输出明文。
  ///
  /// 数据面：一条上游连接（`bytes=a-`），边收边按 sample 表分片解密，
  /// **不额外加任何 RTT**（这是 S4 学到的教训：分块拉会被首字节延迟吃掉）。
  /// 落在 sample 之间的字节（box 头、padding）原样透传。
  Future<void> _serveDecrypt(HttpRequest req, String id, String upstream,
      int start, int? end, Stopwatch sw) async {
    final res = req.response;
    _DecState st;
    try {
      st = await _decState(id, upstream);
    } catch (e) {
      trace('proxy.dec.err', 'id=$id $e');
      res.statusCode = HttpStatus.badGateway;
      await res.close();
      return;
    }
    final total = st.total;
    if (total > 0 && start >= total) {
      res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      await res.close();
      return;
    }
    final reqEnd = end ?? (total > 0 ? total - 1 : null);
    // S2×S4 合并：解密路径缓存的是**明文**（同 id 的 _SegCache）。
    // 回看重播直接出盘，不再重解（否则每次回看都要 300ms 解析 + 首帧解码）。
    final cache = await _cacheOf(id);

    // B 路线（2026-12-01 晚）：**前缀命中也要吐出去，再从盘尾续接上游**。
    //
    // 原来只有「缓存覆盖整个请求」才出盘，部分覆盖时直接从 `start` 回源 ——
    // 于是 [_seedHead] 辛辛苦苦解好的 192KB 一次都用不上，冷开照旧重下。
    // 现在拼成同一个 206：先给盘上的 [start, prefixEnd]，再让上游从
    // prefixEnd+1 接着给，头只写一次。
    var fromNet = start;
    var prefixEnd = start - 1;
    var headerDone = false;
    void writeHead(int? endInclusive) {
      if (headerDone) return;
      headerDone = true;
      res.statusCode = HttpStatus.partialContent;
      res.headers.contentType = ContentType('video', 'mp4');
      res.headers.set('content-range',
          'bytes $start-${endInclusive ?? '*'}/${total > 0 ? total : '*'}');
      if (endInclusive != null) {
        res.contentLength = endInclusive - start + 1;
      }
    }

    if (cache != null && cache.covers(start) && cache.end > cache.start) {
      final cacheEnd = cache.end;
      final wantEnd = reqEnd ?? cacheEnd - 1;
      prefixEnd = wantEnd < cacheEnd - 1 ? wantEnd : cacheEnd - 1;
      final pure = prefixEnd >= wantEnd;
      trace(
          pure ? 'proxy.dec.cache.hit' : 'proxy.dec.cache.part',
          'id=$id $start-$prefixEnd/${total > 0 ? total : '?'} '
          '+${sw.elapsedMilliseconds}ms');
      writeHead(reqEnd);
      try {
        final raf = await cache.file.open();
        try {
          await raf.setPosition(start);
          var left = prefixEnd - start + 1;
          while (left > 0) {
            final b = await raf.read(left > 262144 ? 262144 : left);
            if (b.isEmpty) break;
            res.add(b);
            left -= b.length;
          }
        } finally {
          await raf.close();
        }
      } catch (e) {
        trace('proxy.dec.err', 'disk $e');
      }
      await res.flush();
      if (pure) {
        await res.close();
        return;
      }
      fromNet = prefixEnd + 1;
    }
    // 写透：只有从缓存末尾/空文件开始才连续
    final canWrite = cache != null && !cache.busy &&
        (cache.end == fromNet || cache.end == cache.start);
    if (canWrite) {
      cache.busy = true;
      if (cache.end != fromNet) {
        cache.start = fromNet;
        cache.end = fromNet;
        try {
          if (await cache.file.exists()) await cache.file.delete();
        } catch (_) {}
      }
    }
    writeHead(reqEnd);

    // 提升到 try 外：客户端中断（seek 走 / mpv 放弃）时 catch 里也要关掉它，
    // 否则缓存文件句柄泄漏、写了一半的数据不落盘（目标④续播场景实测无 cache.write）。
    RandomAccessFile? wraf0;
    final client = HttpClient();
    try {
      final upReq = await client.getUrl(Uri.parse(upstream));
      kProxyUpstreamHeaders.forEach(upReq.headers.set);
      upReq.headers.set(HttpHeaders.rangeHeader,
          reqEnd == null ? 'bytes=$fromNet-' : 'bytes=$fromNet-$reqEnd');
      upReq.followRedirects = true;
      final upRes = await upReq.close();
      trace('proxy.dec.up',
          'id=$id status=${upRes.statusCode} from=$fromNet '
          '+${sw.elapsedMilliseconds}ms');

      // 滚动的「当前绝对位置」+ 输出块缓冲（按 256KB 聚合解密）
      var abs = fromNet;
      var limit = reqEnd ?? -1;
      final out = BytesBuilder(copy: false);
      var outLen = 0;
      var decBytes = 0;
      var plainBytes = 0;
      // 解密 CPU 累计（精确回答「慢在 AES 还是慢在网络」）
      var decCpuUs = 0;
      final cpuSw = Stopwatch();

      RandomAccessFile? wraf;
      if (canWrite) {
        try {
          wraf = await cache!.file.open(mode: FileMode.append);
        } catch (e) {
          trace('proxy.dec.err', 'open cache $e');
        }
      }
      wraf0 = wraf;
      var wroteBytes = 0;
      var ttfbLogged = false;
      Future<void> flushOut() async {
        if (outLen == 0) return;
        final bytes = out.takeBytes();
        outLen = 0;
        if (wraf0 != null && cache != null) {
          try {
            await wraf0.writeFrom(bytes);
            wroteBytes += bytes.length;
            cache.end += bytes.length;
          } catch (e) {
            trace('proxy.dec.err', 'cache write $e');
            try {
              await wraf0.close();
            } catch (_) {}
          }
        }
        res.add(bytes);
        await res.flush();
        if (!ttfbLogged) {
          ttfbLogged = true;
          trace('proxy.dec.ttfb', 'id=$id +${sw.elapsedMilliseconds}ms');
        }
      }

      await for (final raw in upRes) {
        // 流里给的是 List<int>，统一成 Uint8List 才能零拷贝 sublistView
        final chunk = raw is Uint8List ? raw : Uint8List.fromList(raw);
        var i = 0;
        while (i < chunk.length) {
          if (limit >= 0 && abs > limit) break;
          final remainToLimit = limit >= 0 ? limit - abs + 1 : 1 << 30;
          final si = st.indexOf(abs);
          if (si < 0) {
            // 明文区：一直到下一个 sample 起点（或本块结束）
            var n = chunk.length - i;
            final samples = st.info.samples;
            // 找下一个 sample 的起点
            var lo = 0, hi = samples.length - 1, next = -1;
            while (lo <= hi) {
              final mid = (lo + hi) >> 1;
              if (samples[mid].off > abs) {
                next = samples[mid].off;
                hi = mid - 1;
              } else {
                lo = mid + 1;
              }
            }
            var room = next > 0 ? next - abs : 1 << 30;
            if (n > room) n = room;
            if (n > remainToLimit) n = remainToLimit;
            if (n <= 0) n = chunk.length - i; // 兜底防死循环
            out.add(Uint8List.sublistView(chunk, i, i + n));
            outLen += n;
            plainBytes += n;
            i += n;
            abs += n;
          } else {
            final s = st.info.samples[si];
            var n = s.end - abs;
            if (n > chunk.length - i) n = chunk.length - i;
            if (n > remainToLimit) n = remainToLimit;
            final src = Uint8List.sublistView(chunk, i, i + n);
            final dst = Uint8List(n);
            cpuSw
              ..reset()
              ..start();
            st.ctr.xorRange(src, 0, 0, dst, n, s.iv, abs - s.off);
            cpuSw.stop();
            decCpuUs += cpuSw.elapsedMicroseconds;
            out.add(dst);
            outLen += n;
            decBytes += n;
            i += n;
            abs += n;
          }
          // 2026-12-01：256KB 一刷 + 每刷一次写盘，实测把链路压到 1~3MB/s；
          // 放大到 1MB，写盘与 flush 次数降到 1/4。
          // B 路线：**首块例外**，给到 [_kFirstFlush] 就吐 —— 原来攒满 1MB
          // 才出第一口，2.5MB/s 上就是 400ms 的纯等待（`proxy.dec.ttfb` 大头）。
          if (outLen >= (ttfbLogged ? (1 << 20) : _kFirstFlush)) {
            await flushOut();
          }
        }
        if (limit >= 0 && abs > limit) break;
      }
      await flushOut();
      if (wraf0 != null && cache != null) {
        try {
          await wraf0.close();
        } catch (_) {}
        if (total > 0) cache.total = total;
        trace('proxy.dec.cache.write', 'id=$id bytes=$wroteBytes end=${cache.end}');
        // 写透一完成就立即落盘索引（force），别等 2s 节流 —— 用户看完随手划走
        // 再回来时进程可能已重建，索引必须在数据落盘后同步持久化（目标④）。
        unawaited(_saveIndex(force: true));
      }
      await res.close();
      final int el = sw.elapsedMilliseconds;
      final double mbps = el > 0 ? (servedMbps(decBytes + plainBytes, el)) : 0;
      final int cpuMs = decCpuUs ~/ 1000;
      final double cpuShare = el > 0 ? cpuMs * 100 / el : 0;
      trace('proxy.dec.done',
          'id=$id dec=$decBytes plain=$plainBytes total=${abs - start} '
          '+${el}ms ${mbps.toStringAsFixed(1)}MB/s cpu=${cpuMs}ms'
          '(${cpuShare.toStringAsFixed(0)}%)');
    } catch (e) {
      trace('proxy.dec.err', 'id=$id $e');
      try {
        await res.close();
      } catch (_) {}
      // 客户端中断（seek / mpv 放弃）也把写了一半的缓存收尾：
      // 关句柄 + 落盘索引，下次回看能命中已写入的前缀段（目标④续播场景）。
      try {
        if (wraf0 != null) await wraf0.close();
      } catch (_) {}
      if (cache != null && cache.end > cache.start) {
        unawaited(_saveIndex(force: true));
      }
    } finally {
      if (canWrite) cache?.busy = false;
      client.close(force: true);
    }
  }
}

/// 吞吐换算（MB/s，仅用于打点）。
double servedMbps(int bytes, int ms) =>
    ms <= 0 ? 0 : (bytes / 1048576) * 1000 / ms;

/// S2 解密状态（2026-12-01）：一个 id 的 CENC 表 + AES-CTR。
class _DecState {
  _DecState(this.info, this.ctr, this.total);
  final CencInfo info;
  final AesCtr ctr;
  int total;

  /// 二分找覆盖 [pos] 的 sample（返回下标；不在 sample 内返回 -1）。
  int indexOf(int pos) {
    final s = info.samples;
    var lo = 0, hi = s.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      final x = s[mid];
      if (pos < x.off) {
        hi = mid - 1;
      } else if (pos >= x.end) {
        lo = mid + 1;
      } else {
        return mid;
      }
    }
    return -1;
  }
}
