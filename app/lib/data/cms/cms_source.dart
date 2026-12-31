/// 苹果CMS（MacCMS V10）采集源 —— 纯客户端直连，不经过我们自己的后端。
///
/// ## 为什么有这个
///
/// 红果源只覆盖短剧。用户要电视剧/电影/综艺/动漫，这些在公开采集站上现成，
/// 接口就是 `GET .../api.php/provide/vod/?ac=xxx`，返回 JSON，手机直连即可。
///
/// ## 源怎么选的
///
/// 2026-11-28 实测（本机 Windows，`docs/CMS-源检测-20261128.md` 有完整数据）：
///
/// | 源 | 搜索 | 画质 | 码率 |
/// |---|---|---|---|
/// | 非凡 | 0.65s / 8 条 | 1920×1080 | **4193 kbps** |
/// | 电影天堂 | 0.66s / 7 条 | 1920×1080 | 3953 kbps |
/// | 量子 | 0.47s / **1000 条** | 1080×608 | 1427 kbps |
/// | 暴风 | 0.58s / 1000 条 | 抽 6 部全 404 | — |
///
/// 结论：**搜索靠量子（索引全），播放靠非凡/电影天堂（快、清晰）**。
/// 暴风库最大但片源质量差，排在最后兜底。
///
/// ## 跟痞帅兔（xpg）的关系
///
/// 源清单、id 编码、去重规则、中文 URL 编码这些坑，都是从
/// `D:\tmp\xpg\.tmp\cms_client.online.py`（1900 行 Python）搬过来的经验。
/// 那套跑在服务端，本文件是等价逻辑的 Dart 版 —— 纯客户端，不依赖后端。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../domain/models/playback.dart';
import '../../domain/ports/drama_source.dart';
import '../../infra/trace.dart';
import '../local/local_hls_server.dart';
import '../douban/douban_client.dart';
import '../douban/douban_index.dart';
import 'cms_prefetch.dart';
import 'cms_probe.dart';

/// 一个采集站。
class CmsSite {
  const CmsSite(this.name, this.api, {required this.pref});

  final String name;

  /// `.../api.php/provide/vod`（末尾斜杠统一在拼 URL 时处理）
  final String api;

  /// 越小越优先（播放选源、同片去重都用它）。
  final int pref;
}

class CmsSource {
  CmsSource._();

  /// 源表。**下标即 id 编码里的「源位」**（`vodId * 100 + 下标`），
  /// 所以数组顺序**绝对不要动** —— 一改，用户收藏/历史里存的旧 id 就指到
  /// 别的站去了。要调取源优先级，用 `pref`（越小越优先），别改顺序。
  ///
  /// ## 2026-11-28 实测：**国内直连这批采集源基本不通**
  ///
  /// 用 `ops/probe_sources.py`（已强制禁用系统代理，见脚本头注释）直连测：
  ///
  /// | 源（直连） | 结果 |
  /// |---|---|
  /// | 红牛 | 89.2 KB/s ✓ |
  /// | 360 | 81.8 KB/s ✓（但格式不兼容：加密 + 1029 片） |
  /// | 魔都 | 72.8 KB/s ✓ |
  /// | 量子 / 非凡 / 电影天堂 / 如意 / 优质 / 极速 / 暴风 / 百度 / U酷 / 爱坤 | **URLError 连不上** |
  /// | 天涯 | Timeout |
  ///
  /// 18 个源里 15 个不通，通的 3 个也在 72~89 KB/s，**低于 800kbps 码率
  /// 所需的 100KB/s**。结论：换国内直连源这条路走不通（C 方案否决）。
  ///
  /// **域名必须保持手机能连的那个**：`api.ffzyapi.com` 手机 ping 通 245ms，
  /// 而 `cj.ffzyapi.com` / `cj.lziapi.com` 手机侧 100% 丢包。一度改成 cj.*
  /// 系列，结果分类页直接空白（`cms.race.dead n=5`）。
  static const List<CmsSite> sites = <CmsSite>[
    // idx 0 —— 历史 id 依赖，不能挪；域名回到手机实测可通的那个
    CmsSite('非凡', 'http://api.ffzyapi.com/api.php/provide/vod/', pref: 10),
    // idx 1
    CmsSite('电影天堂', 'http://caiji.dyttzyapi.com/api.php/provide/vod', pref: 40),
    // idx 2 —— 域名同样回到手机可通的那个（lzizy.com 而非 cj.lziapi.com）
    CmsSite('量子', 'http://lzizy.com/api.php/provide/vod/', pref: 80),
    // idx 3
    CmsSite('极速', 'https://jszyapi.com/api.php/provide/vod/', pref: 97),
    // idx 4
    CmsSite('暴风', 'https://bfzyapi.com/api.php/provide/vod/', pref: 98),
    // idx 5 —— 直连不通（URLError），仅作极端兜底
    CmsSite('如意', 'https://cj.rycjapi.com/api.php/provide/vod/', pref: 99),
    // idx 6 —— 直连能通（81.8KB/s）但格式不兼容（加密 + 1029 片）
    CmsSite('360', 'https://360zy.com/api.php/provide/vod/', pref: 93),
    // idx 7 —— 直连不通
    CmsSite('优质', 'https://api.yzzy-api.com/inc/api_mac10.php/provide/vod/', pref: 96),
    // idx 8 —— 直连能通（72.8KB/s，API 892~1197ms）
    CmsSite('魔都', 'https://www.mdzyapi.com/api.php/provide/vod/', pref: 94),
    // ── 以下 2026-11-28 23:15 新增，来自「手机直连可用清单」27 源实测 ──
    // idx 9 —— **实测 670.1 KB/s，首块 276ms**，全场最快（码率只要 100KB/s）。
    //           缺点：索引偏小（关键词只回 2 条），不能单靠它。
    CmsSite('爱奇艺', 'https://iqiyizyapi.com/api.php/provide/vod', pref: 95),
    // idx 10 —— 173.3 KB/s，索引 16 条，速度与覆盖都不错
    CmsSite('155', 'https://155api.com/api.php/provide/vod', pref: 90),
    // idx 11 —— 197.2 KB/s（用的是 ffzy5.tv 这个域名，比 api.ffzyapi.com 快）
    CmsSite('非凡5', 'https://ffzy5.tv/api.php/provide/vod/', pref: 0),
    // idx 12 —— 124.0 KB/s
    CmsSite('虎牙', 'https://huyazy.net/api.php/provide/vod/', pref: 20),
    // idx 13 —— 100.5 KB/s
    CmsSite('番茄', 'https://fqzy.me/api.php/provide/vod/', pref: 92),
    // idx 14 —— 手机实测 126.6 KB/s，API 0.06s（最快）
    CmsSite('桃花', 'https://thzy1.me/api.php/provide/vod/', pref: 25),
    // idx 15 —— 手机实测 115.5 KB/s
    CmsSite('速播', 'https://subocj.com/api.php/provide/vod/', pref: 30),
  ];

  /// 按取源优先级排好的活站（`pref` 小的在前）。
  ///
  /// 为什么单独抽出来：`sites` 的顺序被 id 编码锁死，而「先试哪个站」
  /// 要看速度。这两件事必须解耦，否则每次调优先级都得动 id。
  static List<CmsSite> _byPref(Iterable<CmsSite> src) {
    final list = src.where(_alive).toList()
      ..sort((a, b) => a.pref.compareTo(b.pref));
    return list;
  }

  /// 搜索打前几个源。4 个并发约 0.7~1.3s，再多的源只多 3~11 条索引，不值。
  static const int searchFanout = 4;

  static const String _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  // ---------------------------------------------------------------- id

  /// 全局 id：`vodId * 100 + 源下标`。
  ///
  /// 为什么 ×100 而不是痞帅兔的 ×10：那个写法有 10 源上限，加第 11 个源就
  /// 溢出到下一条 vod_id 上。×100 留足余量。
  static int encodeId(int vodId, int siteIdx) => vodId * 100 + siteIdx;

  /// 解 id，返回 (vod_id, 源)。解不开返回 null。
  static (int, CmsSite)? decodeId(String gid) {
    final n = int.tryParse(gid);
    if (n == null || n <= 0) return null;
    final idx = n % 100;
    final vod = n ~/ 100;
    if (idx < 0 || idx >= sites.length || vod <= 0) return null;
    return (vod, sites[idx]);
  }

  // ---------------------------------------------------------------- 健康

  /// 源失败后的冷却（秒）。期间不再打它，避免每次都干等超时。
  static const Duration _cooldown = Duration(minutes: 2);
  static final Map<String, DateTime> _downUntil = <String, DateTime>{};

  static bool _alive(CmsSite s) {
    final at = _downUntil[s.name];
    if (at == null) return true;
    if (DateTime.now().isAfter(at)) {
      _downUntil.remove(s.name);
      return true;
    }
    return false;
  }

  static void _markFail(CmsSite s) {
    _downUntil[s.name] = DateTime.now().add(_cooldown);
    trace('cms.down', s.name);
  }

  // ---------------------------------------------------------------- 缓存

  static final Map<String, _Hit> _cache = <String, _Hit>{};
  static const Duration _ttl = Duration(minutes: 10);

  static Map<String, dynamic>? _cached(String k) {
    final h = _cache[k];
    if (h == null) return null;
    if (DateTime.now().difference(h.at) > _ttl) {
      _cache.remove(k);
      return null;
    }
    return h.v;
  }

  static void _put(String k, Map<String, dynamic> v) {
    if (_cache.length > 120) _cache.remove(_cache.keys.first);
    _cache[k] = _Hit(v, DateTime.now());
  }

  // ---------------------------------------------------------------- HTTP

  /// 采集站统一 GET。失败返回 null（不抛）。
  static Future<String?> _get(String url, {Duration? timeout}) async {
    final t = timeout ?? const Duration(seconds: 8);
    final client = HttpClient()
      ..connectionTimeout = t
      ..idleTimeout = const Duration(seconds: 3);
    try {
      final req = await client.getUrl(Uri.parse(_ascii(url))).timeout(t);
      req.headers.set('User-Agent', _ua);
      req.headers.set('Accept', 'application/json, text/plain, */*');
      req.headers.set('Accept-Encoding', 'gzip');
      final resp = await req.close().timeout(t);
      if (resp.statusCode < 200 || resp.statusCode >= 300) return null;
      final raw = await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
      if (raw.isEmpty) return null;
      var plain = raw;
      final enc = (resp.headers.value('content-encoding') ?? '').toLowerCase();
      if (raw.length > 2 && raw[0] == 0x1f && raw[1] == 0x8b) {
        try {
          plain = gzip.decode(raw);
        } catch (_) {}
      } else if (enc.contains('gzip')) {
        try {
          plain = gzip.decode(raw);
        } catch (_) {}
      }
      return utf8.decode(plain, allowMalformed: true);
    } catch (e) {
      trace('cms.http', '$e');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 把 URL 里的非 ASCII 字符百分号编码。
  ///
  /// **必须做**：采集站的 m3u8 里带中文目录很常见
  /// （`.../video/xianni/第01集/index.m3u8`），Dart 的 `Uri.parse` 能过，
  /// 但部分源站会 400/直接断连。痞帅兔那边踩过同样的坑（`_ascii_url`）。
  static String _ascii(String url) {
    var ok = true;
    for (final c in url.codeUnits) {
      if (c > 127) {
        ok = false;
        break;
      }
    }
    if (ok) return url;
    final b = StringBuffer();
    for (final rune in url.runes) {
      if (rune <= 127) {
        b.writeCharCode(rune);
      } else {
        for (final byte in utf8.encode(String.fromCharCode(rune))) {
          b.write('%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}');
        }
      }
    }
    return b.toString();
  }

  static Future<Map<String, dynamic>?> _json(String url, {Duration? timeout}) async {
    final txt = await _get(url, timeout: timeout);
    if (txt == null) return null;
    final t = txt.trim();
    if (!t.startsWith('{')) return null;
    try {
      final v = jsonDecode(t);
      return v is Map ? Map<String, dynamic>.from(v) : null;
    } catch (_) {
      return null;
    }
  }

  static String _base(String api) =>
      api.endsWith('/') ? api.substring(0, api.length - 1) : api;

  // ---------------------------------------------------------------- 搜索

  /// 多源并行搜索，按片名去重。
  ///
  /// 去重规则与痞帅兔一致：**内容完整度 → 集数 → 源偏好**。
  /// 「更新至第 N 集」比「已完结」优先 —— 宁可要更新中的新版，也不要旧全集。
  static Future<List<Map<String, dynamic>>> search(String kw) async {
    final k = kw.trim();
    if (k.isEmpty) return const <Map<String, dynamic>>[];
    final key = 'S|$k';
    final hit = _cached(key);
    if (hit != null) return (hit['items'] as List).cast<Map<String, dynamic>>();

    // 按 pref 取（量子索引最全且最快，排第一），不是数组顺序
    final targets = _byPref(sites).take(searchFanout).toList();
    if (targets.isEmpty) return const <Map<String, dynamic>>[];
    final sw = Stopwatch()..start();
    // 到点收工：慢源不能拖住整条搜索。
    //   · 已经回来 2 个源 → 立刻算完（够用了）；
    //   · 否则最多等 2.5s（手机上量子实测要 1.5~4s，1.2s 会把它丢掉）。
    final results = <List<Map<String, dynamic>>>[];
    var done = 0;
    final gate = Completer<void>();
    void finish() {
      if (!gate.isCompleted) gate.complete();
    }

    for (final s in targets) {
      unawaited(_searchOne(s, k).then((r) {
        if (r.isNotEmpty) results.add(r);
        trace('cms.search.src', '${s.name} n=${r.length}');
        done++;
        if (done >= 2) finish();
      }).catchError((Object _) {
        done++;
        if (done >= 2) finish();
      }));
    }
    Future<void>.delayed(const Duration(milliseconds: 2500), finish);
    await gate.future;
    final merged = <String, Map<String, dynamic>>{};
    final order = <String>[];
    for (var i = 0; i < results.length; i++) {
      for (final v in results[i]) {
        final name = '${v['name']}'.trim();
        if (name.isEmpty) continue;
        // 解说/预告/速看不是正片，全站都不该出现在结果里（痞帅兔的 JUNK_TAGS）。
        if (_junk(name, '${v['clazz'] ?? ''}')) continue;
        final cur = merged[name];
        if (cur == null) {
          merged[name] = v;
          order.add(name);
        } else if (_better(v, cur)) {
          merged[name] = v;
        }
      }
    }
    final out = <Map<String, dynamic>>[for (final n in order) merged[n]!];
    // **不打乱源站自己的相关度顺序**（源站按 wd 相关度返回，量子的第一条
    // 就是《庆余年第二季》）。只把「粤语/国语/衍生」这类降权项挪到后面：
    //   正片（按源站原序）→ 语言版本 → 衍生
    // 之前试过按「是否更新中/是否 HD」全局重排，结果把毫不相干的
    // 《2019腾讯视频星光盛典》(HD) 顶到了第一条 —— 相关度比清晰度重要。
    final head = <Map<String, dynamic>>[];
    final lang = <Map<String, dynamic>>[];
    final spin = <Map<String, dynamic>>[];
    for (final v in out) {
      switch (_nameRank(v)) {
        case 2:
          head.add(v);
        case 1:
          lang.add(v);
        default:
          spin.add(v);
      }
    }
    final ordered = <Map<String, dynamic>>[...head, ...lang, ...spin];
    out
      ..clear()
      ..addAll(ordered);
    _put(key, <String, dynamic>{'items': out});
    trace('cms.search',
        'kw=$k sites=${targets.length} got=${results.map((e) => e.length).toList()} n=${out.length} ${sw.elapsedMilliseconds}ms');
    return out;
  }

  static bool _better(Map<String, dynamic> a, Map<String, dynamic> b) {
    final qa = _nameRank(a), qb = _nameRank(b);
    if (qa != qb) return qa > qb;
    final ra = _contentRank(a), rb = _contentRank(b);
    if (ra != rb) return ra > rb;
    final ea = _epNum(a), eb = _epNum(b);
    if (ea != eb) return ea > eb;
    return (a['_pref'] as int) < (b['_pref'] as int);
  }

  /// 片名本身的"正片程度"：2 正常 / 1 语言版本 / 0 衍生。
  ///
  /// 为什么要它：搜「庆余年」时非凡第一条是《庆余年第二季粤语》，
  /// 而用户要的是国语正片 —— 光按源偏好排，粤语版会顶到第一条。
  static int _nameRank(Map<String, dynamic> x) {
    final n = '${x['name'] ?? ''}';
    if (n.contains('粤语') || n.contains('国语') || n.contains('英语')) return 1;
    if (n.contains('之') || n.contains('番外') || n.contains('衍生')) return 0;
    return 2;
  }

  static const List<String> _junkTags = <String>['解说', '预告', '速看', '混剪', '片段'];

  static bool _junk(String name, String type) {
    final t = type + '|' + name;
    return _junkTags.any(t.contains);
  }

  static final RegExp _updating = RegExp(r'更新\s*(?:至|到)?\s*第?\s*\d+');
  static final RegExp _hd = RegExp(r'HD|1080|4K|高清|蓝光|正式版|完整版', caseSensitive: false);
  static final RegExp _epRe = RegExp(r'第\s*(\d{1,4})\s*集');

  /// 2 = 正在更新 / 1 = 有高清标记 / 0 = 其他（含已完结）
  static int _contentRank(Map<String, dynamic> x) {
    final r = '${x['remark'] ?? ''}';
    if (_updating.hasMatch(r)) return 2;
    if (_hd.hasMatch(r)) return 1;
    return 0;
  }

  static int _epNum(Map<String, dynamic> x) {
    final m = _epRe.firstMatch('${x['remark'] ?? ''}');
    return m == null ? 0 : int.tryParse(m.group(1)!) ?? 0;
  }

  static Future<List<Map<String, dynamic>>> _searchOne(CmsSite s, String k) async {
    final u = '${_base(s.api)}/?ac=list&wd=${Uri.encodeQueryComponent(k)}';
    final js = await _json(u);
    if (js == null) {
      _markFail(s);
      return const <Map<String, dynamic>>[];
    }
    final list = js['list'];
    if (list is! List) return const <Map<String, dynamic>>[];
    return <Map<String, dynamic>>[
      for (final v in list)
        if (v is Map) _card(v, s),
    ];
  }

  // ---------------------------------------------------------------- 列表

  /// 分类列表。
  ///
  /// [typeId] 必须是**叶子分类**：`t=1/2/3/4` 是父类，直属内容只有几条
  /// （实测 `t=2` 连续剧 total=3），真正的内容在 13 国产剧、11 剧情片这些子类里。
  ///
  /// 用 `ac=list` 而不是 `ac=detail`：前者只回标题/封面/备注（约 15KB，1.2s），
  /// 后者带完整播放地址（几百 KB，5~8s）—— 列表页用不上播放地址。
  /// 列表。[cls]/[area]/[year]/[order] 是分类页筛选（2026-11-28）：
  /// 直接映射到苹果CMS 的 `class` / `area` / `year` / `order` 查询参数，
  /// 对应的 `/api/j/filters` 由 `LocalSource` 按后端同款结构下发。
  static Future<Map<String, dynamic>> list(int typeId, int page,
      {bool full = false,
      String cls = '',
      String area = '',
      String year = '',
      String order = ''}) async {
    final key = 'L|$typeId|$page|${full ? 1 : 0}|$cls|$area|$year|$order';
    String extra() {
      final b = StringBuffer();
      if (cls.isNotEmpty && cls != '全部') {
        b.write('&class=${Uri.encodeQueryComponent(cls)}');
      }
      if (area.isNotEmpty && area != '全部') {
        b.write('&area=${Uri.encodeQueryComponent(area)}');
      }
      if (year.isNotEmpty && year != '全部') {
        b.write('&year=${Uri.encodeQueryComponent(year)}');
      }
      if (order.isNotEmpty && order != '最新') {
        final v = order == '最热'
            ? 'hits'
            : order == '好评'
                ? 'score'
                : 'time';
        b.write('&order=$v');
      }
      return b.toString();
    }

    final hit = _cached(key);
    if (hit != null) return hit;
    // 2026-11-28：实验过直接 take(5)，实测会让整体变慢到「像不能播」
    // （5 站串行 await，每站 5s 上限，第一个站挂了就要干等）。
    // 已回滚到 2。要扩站必须**先并发化再放大数量** —— 见下面的 `_listRace`。
    final out = await _listRace(typeId, page, full: full, extra: extra());
    if (out == null) {
      return <String, dynamic>{'items': const <Map<String, dynamic>>[], 'total': 0};
    }
    _put(key, out);
    return out;
  }

  /// 并发抢首（2026-11-28 扩源改造）。
  ///
  /// 原来是一个站一个站 `await`：前一个失败了才试下一个，5 个站全挂就是
  /// 25 秒的空白页。现在**分两波并发**，谁先回有效数据谁胜出：
  ///
  /// ```
  /// 波 1（0s）  : 站 1,2,3 并发
  /// 波 2（2.2s）: 站 4,5 并发（只在波 1 还没人赢时才发）
  /// ```
  ///
  /// 为什么不是 5 个一起打（2026-11-28 真机取证）：手机到采集站 RTT
  /// 245~434ms 且偶发 50% 丢包，5 个并发互相抢带宽，结果每个都超时 ——
  /// 日志里是 4 条 `TimeoutException after 0:00:03.000` 同时出现。
  /// 分波既保留了 5 站的覆盖，又保证第一波有足够带宽。
  ///
  /// 全灭时**不 markFail** —— 并发超时是拥塞形态，不是站死了，判死 2 分钟
  /// 会让详情/搜索连试都不试，比慢更糟。
  static Future<Map<String, dynamic>?> _listRace(
    int typeId,
    int page, {
    required bool full,
    required String extra,
    int fanout = 3,
  }) async {
    // 按 pref 取（量子 0 / 如意 10 / 电影天堂 20 …），不是数组顺序 ——
    // 数组顺序被 id 编码锁着，跟速度无关。
    final alive = _byPref(sites).take(5).toList();
    if (alive.isEmpty) return null;
    final done = Completer<Map<String, dynamic>?>();
    var left = alive.length;
    void fire(CmsSite s) {
      unawaited(() async {
        Map<String, dynamic>? r;
        try {
          final js = await _json(
              '${_base(s.api)}/?ac=${full ? 'detail' : 'list'}&t=$typeId&pg=$page$extra',
              timeout: Duration(seconds: full ? 8 : 5));
          final list = js?['list'];
          if (list is List && list.isNotEmpty) {
            r = <String, dynamic>{
              'items': <Map<String, dynamic>>[
                for (final v in list)
                  if (v is Map) _card(v, s),
              ],
              'total': js?['total'] ?? 0,
              'page': page,
            };
          }
        } catch (_) {}
        left--;
        if (r != null) {
          if (!done.isCompleted) done.complete(r);
        } else if (left == 0) {
          trace('cms.race.dead', 'n=${alive.length} t=$typeId pg=$page');
          if (!done.isCompleted) done.complete(null);
        }
      }());
    }

    final wave1 = alive.length < fanout ? alive.length : fanout;
    for (var i = 0; i < wave1; i++) {
      fire(alive[i]);
    }
    if (alive.length > wave1) {
      // 波 2：给第一波留 [waveDelay] 的独占带宽，还没人赢才补上后面的站。
      Future<void>.delayed(const Duration(milliseconds: 2200), () {
        if (done.isCompleted) return;
        for (var i = wave1; i < alive.length; i++) {
          fire(alive[i]);
        }
      });
    }
    // 兜底：理论上每站都有 timeout，这里再压一层，防止某个站既不回包也不报错。
    return done.future.timeout(
      Duration(seconds: full ? 11 : 8),
      onTimeout: () => null,
    );
  }

  // ---------------------------------------------------------------- 详情

  /// 批量补卡片字段（封面 / 简介 / 演员 / 年份）。
  ///
  /// 为什么需要（2026-11-28 鸭主④）：列表接口 `ac=list` **不回 `vod_pic`**，
  /// 首页海报只能靠豆瓣 —— 豆瓣索引覆盖 55%，剩下的卡片就是灰块（电影板块
  /// 尤其明显，全是冷门片）。而 `ac=detail&ids=1,2,3` 一次能取多部，
  /// **1 个请求换 8 张源站封面**，比逐部查便宜得多。
  ///
  /// 只回写这几个字段，不动其它（id / remark / tags 都保持列表接口的原值）。
  static Future<Map<int, Map<String, dynamic>>> cardsByIds(
      List<int> gids) async {
    final out = <int, Map<String, dynamic>>{};
    if (gids.isEmpty) return out;
    // 不同源的 vod_id 不能混在一个请求里，先按源分组。
    final bySite = <int, List<int>>{};
    for (final g in gids) {
      final vod = g ~/ 100;
      final si = g % 100;
      if (si < 0 || si >= sites.length || vod <= 0) continue;
      bySite.putIfAbsent(si, () => <int>[]).add(vod);
    }
    for (final e in bySite.entries) {
      final s = sites[e.key];
      final js = await _json(
          '${_base(s.api)}/?ac=detail&ids=${e.value.join(',')}',
          timeout: const Duration(seconds: 8));
      final list = js?['list'];
      if (list is! List) continue;
      for (final v in list) {
        if (v is! Map) continue;
        final vod = int.tryParse('${v['vod_id'] ?? 0}') ?? 0;
        if (vod <= 0) continue;
        out[encodeId(vod, e.key)] = <String, dynamic>{
          'cover': _cover('${v['vod_pic'] ?? ''}'),
          'brief': _cleanHtml('${v['vod_blurb'] ?? v['vod_content'] ?? ''}'),
          'actor': '${v['vod_actor'] ?? ''}',
          'director': '${v['vod_director'] ?? ''}',
          'year': int.tryParse('${v['vod_year'] ?? 0}') ?? 0,
          'area': '${v['vod_area'] ?? ''}',
        };
      }
    }
    return out;
  }

  /// 详情（含分集与播放地址）。
  static Future<Map<String, dynamic>?> detail(String gid) async {
    final dec = decodeId(gid);
    if (dec == null) return null;
    final (vodId, site) = dec;
    final key = 'D|$gid';
    final hit = _cached(key);
    if (hit != null) return hit;
    final js = await _json('${_base(site.api)}/?ac=detail&ids=$vodId');
    if (js == null) {
      _markFail(site);
      return null;
    }
    final list = js['list'];
    if (list is! List || list.isEmpty) return null;
    final v = list.first;
    if (v is! Map) return null;
    final out = _detailOf(v, site, gid);
    // 有的源详情里简介/演员是空的（实测「非凡」全空，「量子」齐全）。
    // 拿不到就跨源补一次同名条目 —— 只多一次请求，且只在缺的时候发。
    // **2026-11-28：也改成后台补** —— 它同样要打别的站，弱网下 3 秒起步，
    // 而「暂无简介」比「详情页转 3 秒圈」体验好得多。补好写回缓存，
    // 页面 3 秒后那次 `_linesRetryWaits` 重拉就会带上。
    if ('${out['brief'] ?? ''}'.isEmpty ||
        '${out['actor'] ?? ''}'.isEmpty) {
      unawaited(_fillMetaLater(site, out));
    }
    // 聚合其他站点（包1 的「高清·光速 / 高清·本站 / 高清·红牛」就是这么来的）。
    //
    // **2026-11-28：改成后台补，不再阻塞详情页。**
    // 真机实测：手机 → 采集站 RTT 245~434ms、偶发 50% 丢包，聚合 3 个站
    // 最坏要 5 秒，详情页就变成 6.1 秒（日志 `[perf] detail api @6169ms`）。
    // 而主站线路 1~2 秒就够用户点播放了，为了多出两条备选线路让首屏等 4 秒
    // 不划算。页面本身就有 `_linesRetryWaits`（3/7/15 秒）自动重拉，
    // 聚合结果写回缓存后，下一次 `_load()` 自然能看到。
    _put(key, out);
    if (!kDirectPlay) _warmFirst(out, gid);
    unawaited(_fillGroupsLater(key, out, site));
    return out;
  }

  /// 后台补简介/演员/导演，补到就写回同一个缓存对象（只填空字段）。
  static Future<void> _fillMetaLater(
      CmsSite site, Map<String, dynamic> out) async {
    try {
      final extra = await _borrowMeta(site, '${out['name'] ?? ''}');
      if (extra == null) return;
      if ('${out['brief'] ?? ''}'.isEmpty &&
          '${extra['brief'] ?? ''}'.isNotEmpty) {
        out['brief'] = extra['brief'];
      }
      if ('${out['actor'] ?? ''}'.isEmpty &&
          '${extra['actor'] ?? ''}'.isNotEmpty) {
        out['actor'] = extra['actor'];
      }
      if ('${out['director'] ?? ''}'.isEmpty &&
          '${extra['director'] ?? ''}'.isNotEmpty) {
        out['director'] = extra['director'];
      }
    } catch (e) {
      trace('cms.meta.err', '$e');
    }
  }

  /// 后台补聚合线路：结果直接写回同一个缓存对象（`out` 就是缓存里那一份）。
  ///
  /// 只往尾部追加，已有下标不动 —— 页面此刻可能正拿着这个对象在渲染，
  /// 追加不会让它索引错位。失败静默（聚合是加分项）。
  static Future<void> _fillGroupsLater(
      String key, Map<String, dynamic> out, CmsSite site) async {
    try {
      final gs = (out['groups'] as List?) ?? const <dynamic>[];
      if (gs.length >= 3) return;
      final extra = await _extraGroups(
          // 用户 2026-11-29 反馈「播放源都叫高清·非凡」：根因是主站自己
          // 就有 2 条线路（vod_play_from 两个标识），而聚合只补 3-2=1 条，
          // 常常补不到别的站。改成**固定补 3 条**，尽量凑出不同站名。
          '${out['name'] ?? ''}', site.api, 3);
      if (extra.isEmpty) return;
      // 期间缓存可能被 TTL 清掉或换了实例，确认还是同一份再写
      if (!identical(_cached(key), out)) {
        trace('cms.groups.stale', 'key=$key');
        return;
      }
      out['groups'] = <dynamic>[...gs, ...extra];
      // A 方案（2026-11-28）：聚合进来的线路也要写进 `_lines`，
      // 否则 playUrl 只在主站线路里测速 —— 主站挂了就全挂，
      // 界面上却显示三条源，用户点哪条都一样。
      final lines0 = (out['_lines'] as List?) ?? const <dynamic>[];
      final addLines = <dynamic>[];
      for (final g in extra) {
        final eps = g['eps'];
        if (eps is List && eps.isNotEmpty) {
          addLines.add(<String>[
            for (final e in eps) if (e is Map) '${e['url'] ?? ''}' else '',
          ]);
        }
      }
      out['_lines'] = <dynamic>[...lines0, ...addLines];
      // 同名去重：合并后同一站可能重复出「高清·XX」，加序号区分。
      final seen = <String>{};
      for (final g in (out['groups'] as List)) {
        if (g is! Map) continue;
        final cn = '${g['sourceCn']}';
        if (seen.add(cn)) continue;
        var n = 2;
        while (seen.contains('$cn$n')) {
          n++;
        }
        g['sourceCn'] = '$cn$n';
        seen.add('$cn$n');
      }
      trace('cms.groups.filled',
          'key=$key add=${extra.length} total=${(out['groups'] as List).length}');
    } catch (e) {
      trace('cms.groups.err', '$e');
    }
  }

  /// 跨站补线路（2026-11-28）：包1 的详情页能显示「高清·光速 / 高清·本站 /
  /// 高清·红牛」三条，是因为后端把**多个采集站**的线路聚合到一起；我们原来只用
  /// `gid` 里那一个站，所以永远只有一到两条。
  ///
  /// 这里按片名去另外两个活着的站点搜同名条目，把它们的播放线路并进来。
  /// 限制：
  ///  · 只补到 3 条为止（再多用户在详情页也懒得看）；
  ///  · 同名判定用片名归一化后完全相等，避免串剧；
  ///  · 失败静默 —— 聚合是加分项，不能因为它让详情页打不开。
  static Future<List<Map<String, dynamic>>> _extraGroups(
      String name, String excludeApi, int want) async {
    final out = <Map<String, dynamic>>[];
    if (name.trim().isEmpty || want <= 0) return out;
    // 2026-11-28 扩源改造：**并发**去各站找同名条目。
    // 原来是 for-await 串行，每站 5s 上限 —— 扩到 5 个站以后最坏等 20s，
    // 详情页白屏，用户看到的就是「不能播」。并发后总耗时 = 最慢那一站。
    final pool = _byPref(sites.where((x) => x.api != excludeApi)).take(4);
    if (pool.isEmpty) return out;
    final results = await Future.wait<Map<String, dynamic>?>(
      pool.map((s) => _groupsFromSite(s, name)),
      eagerError: false,
    ).timeout(
      // 2026-11-28 实测：详情页整体 6.1s，其中大头就是这里。
      // 改成后台补之后（`_fillGroupsLater`）这里不再影响首屏，
      // 所以把预算放宽到 5 秒 —— 弱网下 3 秒只够握手。
      const Duration(milliseconds: 5000),
      onTimeout: () => List<Map<String, dynamic>?>.filled(pool.length, null),
    );
    for (final g in results) {
      if (g == null) continue;
      out.add(g);
      if (out.length >= want) break;
    }
    return out;
  }

  /// 从一个站找同名片，返回它的**一条**线路（聚合只要一条，多了没意义）。
  /// 失败/没有同名/没地址 → null，不抛。
  static Future<Map<String, dynamic>?> _groupsFromSite(
      CmsSite s, String name) async {
    final norm =
        name.replaceAll(RegExp(r'[\s·:：\-—_]'), '');
    try {
      final js = await _json(
          '${_base(s.api)}/?ac=detail&wd=${Uri.encodeQueryComponent(name)}',
          timeout: const Duration(seconds: 5));
      final list = js?['list'];
      if (list is! List) return null;
      for (final v in list) {
        if (v is! Map) continue;
        final nm =
            '${v['vod_name'] ?? ''}'.replaceAll(RegExp(r'[\s·:：\-—_]'), '');
        if (nm != norm) return null;
        final froms = '${v['vod_play_from'] ?? ''}'.split(r'$$$');
        final groups = '${v['vod_play_url'] ?? ''}'.split(r'$$$');
        // 和主站详情一样按「直链优先」排：有的站第一条是 /share/ 播放页，
        // 直接取 first 会拿到一堆非 http 的地址，白白浪费这个站。
        final order = List<int>.generate(groups.length, (i) => i)
          ..sort((a, b) => _lineRank(groups[a]).compareTo(_lineRank(groups[b])));
        for (final gi in order) {
          final raw = groups[gi];
          if (raw.trim().isEmpty) continue;
          final eps = <Map<String, dynamic>>[];
          var i = 0;
          for (final piece in raw.split('#')) {
            final p2 = piece.trim();
            if (p2.isEmpty) continue;
            final at = p2.indexOf(r'$');
            final url = at > 0 ? p2.substring(at + 1) : p2;
            if (!url.startsWith('http')) continue;
            i++;
            eps.add(<String, dynamic>{
              'title': at > 0 ? p2.substring(0, at) : '第$i集',
              'url': url,
              'vertical': false,
            });
          }
          if (eps.isEmpty) continue;
          final label =
              gi < froms.length && froms[gi].trim().isNotEmpty
                  ? froms[gi].trim()
                  : '线路${gi + 1}';
          return <String, dynamic>{
            'source': 'cms_${s.name}_$label',
            'sourceCn': '高清·${s.name}',
            'quality': '1080P',
            'realRes': '',
            'hasAd': false,
            'eps': eps,
          };
        }
      }
    } catch (_) {}
    return null;
  }

  /// 详情拿到后**后台**预热第 1 集（用户还在看简介，正好把这 2~5 秒用起来）。
  /// 失败不影响任何事 —— 播放时会回落到源站地址。
  static void _warmFirst(Map<String, dynamic> d, String gid) {
    final lines = d['_lines'];
    if (lines is! List) return;
    for (final l in lines) {
      if (l is! List || l.isEmpty) continue;
      final u = '${l.first}';
      if (!u.startsWith('http') || u.contains('/share/')) continue;
      unawaited(CmsPrefetch.warm(gid, 1, u));
      return;
    }
  }

  /// 取第 [ep] 集的播放地址 —— **多线路测速选最快**（2026-11-28）。
  ///
  /// 同一部剧采集站常给 2~3 条线路（不同 CDN，速度能差 4 倍：
  /// 非凡 4.2 Mbps vs 量子 1.4 Mbps）。这里把每条线路的第 ep 集都拿出来，
  /// 用首字节时间挑一个；`/share/` 那种播放页不参与测速，直接解析成 m3u8。
  ///
  /// [line] = 用户手动指定的线路下标（来自 `cms://gid/ep/<线>``）。
  /// 为 -1 时走原来的「测速选快」；指定了就用那一条，不再测速 ——
  /// 用户点「播放源」面板就是在表达「我就要这条」，这时候还去测速
  /// 等于把他刚做的选择又推翻。
  static Future<String?> playUrl(String gid, int ep, {int line = -1}) async {
    final d = await detail(gid);
    if (d == null) return null;
    final lines = d['_lines'];
    final cands = <String>[];
    if (lines is List) {
      for (final l in lines) {
        if (l is List && ep > 0 && ep <= l.length) {
          final u = '${l[ep - 1]}';
          if (u.startsWith('http') && !u.contains('/share/')) cands.add(u);
        }
      }
    }
    // 用户指定的线路优先（2026-11-28）：只认这一条，取不到就回落测速，
    // 绝不因为「这条挂了」直接返回失败 —— 用户宁可看到降级，也不想看到黑屏。
    if (line >= 0 && lines is List && line < lines.length) {
      final l = lines[line];
      if (l is List && ep > 0 && ep <= l.length) {
        final u = '${l[ep - 1]}';
        if (u.startsWith('http') && !u.contains('/share/')) {
          trace('cms.line.pick', 'gid=$gid ep=$ep line=$line');
          // 第 0 条就是预热那条，仍然可以先吃预热缓存
          if (line == 0 && !kDirectPlay) {
            final w = CmsPrefetch.recall(gid, ep) ??
                await CmsPrefetch.pending(gid, ep);
            if (w != null) return w;
          }
          return await _viaLocal(gid, ep, u);
        }
      }
      trace('cms.line.miss', 'gid=$gid ep=$ep line=$line fallback=probe');
    }
    if (!kDirectPlay) {
      final warm0 = CmsPrefetch.recall(gid, ep);
      if (warm0 != null) return warm0;
    }
    if (cands.isEmpty) {
      // 全是没有直链的线路（只有 /share/ 播放页）→ 退回逐条解析
      final eps = d['_epurls'];
      if (eps is! List || ep <= 0 || ep > eps.length) return null;
      final u = '${eps[ep - 1]}';
      if (u.isEmpty) return null;
      if (u.contains('.m3u8')) return await _viaLocal(gid, ep, u);
      if (u.contains('/share/')) {
        final r = await _fromSharePage(u);
        return r == null ? null : await _viaLocal(gid, ep, r);
      }
      return u;
    }
    // 预热好的本机地址优先（毫秒级）；预热还在跑就等它最多 2.5 秒 ——
    // 等这 2.5 秒换来的是「起播 300ms」而不是「起播 9 秒」。
    if (!kDirectPlay) {
      final warm = await CmsPrefetch.pending(gid, ep);
      if (warm != null) {
        trace('cms.warm.hit', 'gid=$gid ep=$ep');
        return warm;
      }
    }
    if (cands.length == 1) return await _viaLocal(gid, ep, cands.first);
    // 2026-11-28 扩源：线路可能到 4~5 条。全送去测速会在弱网下互相抢带宽，
    // 5 条一起慢 → 集体超时 → 用户多等 1.9 秒还挑不出快的。
    // 只测前 3 条（主站线路天然排在前面），够用且不会自伤。
    final probe = cands.length > 3 ? cands.sublist(0, 3) : cands;
    final picked = await CmsProbe.pick('$gid/$ep', probe);
    return await _viaLocal(gid, ep, picked);
  }

  /// 播放链路：**直连 vs 本地代理**（2026-11-28 真机实测后切成直连）。
  ///
  /// 证据（同一台手机、同一个 CDN、同一时段）：
  ///
  /// | 链路 | 分片速度 |
  /// |---|---|
  /// | curl 直连源站（带浏览器 UA） | **366 ~ 498 KB/s** |
  /// | 走本机 loopback 代理 | **98 KB/s**（`seg.stream.ok t=9134ms/893376B`） |
  ///
  /// 差 3.7 倍。代理层（Flutter HttpClient + 每块 flush + 落盘 + 信号量）
  /// 自己成了瓶颈，而它存在的唯一理由是「mpv 不带 UA/Referer 被 CDN 拒」。
  /// 后来发现 `player.platform.setProperty('user-agent', ...)` 就能解决，
  /// 于是整层代理没有必要了。
  ///
  /// 留开关而不是删代码：某些源可能校验 Referer，代理层是唯一能补的地方。
  /// 真遇到那种源，把这里改回 false 即可（预热 + `/s/` 代拉完整保留）。
  static const bool kDirectPlay = false;

  /// 把源站 m3u8 包成本机代理地址（2026-11-28）。
  ///
  /// ## 为什么所有返回点都要过这一层
  ///
  /// 真机日志：`cms.warm.ok key=cms_10047400_1 segs=20/20 37245ms` ——
  /// 预热 20 片在弱网下要 **37 秒**，而用户 0.5 秒就点了播放。预热根本
  /// 赶不上时，原来直接把源站 m3u8 丢给 mpv，mpv 直连 CDN 拉分片**不带
  /// Referer/UA**，采集站全拒（`player.stall.zero reopen` 每 8 秒一次）。
  ///
  /// 包一层之后：mpv 永远连 `127.0.0.1`，playlist 由本机现拉，分片由本机
  /// 逐个代拉（补 UA、放宽证书、失败四级 Referer）。预热赶上了就自动走
  /// 磁盘（`_routes` 优先），没赶上就走代理 —— 两条路同一个 key，无缝切换。
  ///
  /// **[kDirectPlay] 为 true 时直接返回原地址**（mpv 已由
  /// `playback_session` 设好 user-agent，能直连）。
  ///
  /// 只包 `.m3u8`；mp4 直链走 `/vid` 或原地址，不在此列。
  static Future<String> _viaLocal(String gid, int ep, String url) async {
    if (kDirectPlay) return url;
    if (!url.contains('.m3u8')) return url;
    // 已经是本机地址（预热产物）就不要重复包
    if (url.startsWith('http://127.0.0.1:')) return url;
    try {
      final p = await LocalHlsServer.instance
          .publishRemote('cms_${gid}_$ep', url);
      if (p == null) return url;
      trace('cms.via.local', 'gid=$gid ep=$ep');
      return p;
    } catch (_) {
      return url;
    }
  }

  /// 从 `/share/<hex>` 播放页里抠出 m3u8。
  ///
  /// 量子和非凡都有这种线路：页面是一段 HTML/JS，真正的播放列表藏在
  /// `var main = "https://....m3u8"` 这类赋值里。抓不到就返回 null
  /// （上层会提示"该集没有可用地址"，比放个坏链给播放器好）。
  static Future<String?> _fromSharePage(String url) async {
    final html = await _get(url, timeout: const Duration(seconds: 10));
    if (html == null || html.isEmpty) return null;
    final m = RegExp(r'''(https?:\/\/[^"'\s]+?\.m3u8)''').firstMatch(html);
    if (m != null) {
      return m.group(1)!.replaceAll(r'\/', '/');
    }
    final m2 = RegExp(r'''(https?:\/\/[^"'\s]+?index\.m3u8)''').firstMatch(html);
    return m2?.group(1)?.replaceAll(r'\/', '/');
  }

  // ---------------------------------------------------------------- 映射

  static Map<String, dynamic> _card(Map v, CmsSite s) {
    final vodId = int.tryParse('${v['vod_id'] ?? 0}') ?? 0;
    final typeName = '${v['type_name'] ?? ''}';
    final year = int.tryParse('${v['vod_year'] ?? 0}') ?? 0;
    final tags = <String>[
      if (typeName.isNotEmpty) typeName,
      if (year > 0) '$year',
      if ('${v['vod_area'] ?? ''}'.isNotEmpty) '${v['vod_area']}',
    ];
    return <String, dynamic>{
      'id': encodeId(vodId, sites.indexOf(s)),
      'name': _cleanHtml('${v['vod_name'] ?? ''}'),
      'cover': _cover('${v['vod_pic'] ?? ''}'),
      'brief': _cleanHtml('${v['vod_blurb'] ?? v['vod_content'] ?? ''}'),
      'remark': '${v['vod_remarks'] ?? ''}'.trim(),
      'year': year,
      'area': '${v['vod_area'] ?? ''}',
      'actor': '${v['vod_actor'] ?? ''}',
      'director': '${v['vod_director'] ?? ''}',
      'stars': 0,
      'clazz': typeName,
      'cate': _cateOf(typeName),
      'ctype': _cateOf(typeName),
      'heat': '',
      'heatNum': 0,
      'like': 0,
      'badge': '',
      'tags': tags,
      'season': '',
      'vertical': false,
      'hg': 0,
      'recFrom': 0,
      // 源站的入库时间（`2026-11-28 13:14:21`）。首页推荐要按它倒序排，
      // 否则「剧集」板块会被国产剧一个子类的当天入库量占满。
      '_t': '${v['vod_time'] ?? ''}',
      // 采集站自己带的豆瓣主键：有它就能直接打详情，不用走那个会被限流的搜索。
      '_dbid': '${v['vod_douban_id'] ?? ''}',
      '_pref': s.pref,
    };
  }

  // ── 豆瓣补全（2026-11-28）────────────────────────────────────────────
  //
  // 采集站的封面 CDN 在手机上不可用（HTTPS 握手挂死），简介也只有部分源给。
  // 豆瓣的海报是官方竖版、简介完整、还有评分，且 `img3.doubanio.com` 手机可达。
  //
  // 策略：**给多少算多少**。每部并发去查，[_enrichBudget] 到点就收工，
  // 没查到的保留采集站原数据（空封面会显示剧名首字兜底）。
  static const Duration _enrichBudget = Duration(milliseconds: 3500);

  /// 片名 → 豆瓣条目缓存（跨屏复用，避免滚动时重复打豆瓣）。
  static final Map<String, DoubanItem?> _dbCache = <String, DoubanItem?>{};

  /// 就地补全一批卡片（海报 / 简介 / 评分 / 演员 / 题材）。
  ///
  /// [deep] = false（默认）：只做「片名 → id」的搜索，拿海报 / 年份 / 评分。
  ///   首页 4 个板块一次要 32 张海报，而豆瓣 60 秒内只容忍 ~15 次搜索 ——
  ///   再加上详情请求必被封。列表页只要能看的海报，简介是详情页的事。
  ///
  /// [deep] = true：再逐部拉详情（简介 / 演员 / 题材）。只给详情页用。
  static Future<void> enrich(List<Map<String, dynamic>> items,
      {bool deep = false}) async {
    if (items.isEmpty) return;
    // 索引还没建好（首次启动那 40 秒）：直接跳过。
    // 这会儿去碰 search 必 403，只会白等两秒多，海报一张也补不上。
    // 等后台把索引落盘后，下次进页面就是本地查表（~0ms）。
    if (!DoubanIndex.ready) {
      trace('cms.douban.skip', 'idx not ready');
      return;
    }
    final sw = Stopwatch()..start();
    var hit = 0;
    // 分批发：每批 [_enrichBatch] 个并发。
    // 真正的节流在 [DoubanClient] 内部（单连接串行 + 配额），这里只是别一次
    // 把几十个 Future 全塞进去。
    for (var i = 0; i < items.length; i += _enrichBatch) {
      if (sw.elapsedMilliseconds > _enrichBudget.inMilliseconds) break;
      final end = (i + _enrichBatch) > items.length ? items.length : i + _enrichBatch;
      final futs = <Future<void>>[];
      for (var j = i; j < end; j++) {
        final idx = j;
        futs.add(_enrichOne(items[j], deep: deep).then((v) {
          if (v != null) {
            items[idx] = v;
            hit++;
          }
        }).catchError((Object _) {}));
      }
      await Future.wait(futs);
    }
    trace('cms.douban.enrich',
        'n=${items.length} hit=$hit deep=$deep ${sw.elapsedMilliseconds}ms');
  }

  /// 每批并发数（豆瓣反爬比较敏感，8 是实测不触发 403 的上限）。
  static const int _enrichBatch = 8;

  static Future<Map<String, dynamic>?> _enrichOne(
    Map<String, dynamic> it, {
    bool deep = false,
  }) async {
    final name = '${it['name'] ?? ''}'.trim();
    if (name.isEmpty) return null;
    final year = (it['year'] as num?)?.toInt() ?? 0;
    DoubanItem? db = _dbCache[name];
    if (db == null) {
      db = await DoubanClient.match(name, year: year);
      // 查不到的**不缓存**：豆瓣 403 冷却期返回的也是 null，缓存了就再也
      // 补不上了（首屏一屏黑海报，等 30 分钟都还是黑的）。
      if (db != null) _dbCache[name] = db;
    }
    if (db == null) return null;
    // 海报 / 年份 / 评分搜索层就有，列表页到这儿就够了。
    if (!deep) {
      final out = Map<String, dynamic>.from(it);
      if (db.poster.isNotEmpty) out['cover'] = db.poster;
      if (db.rate > 0) out['stars'] = db.rate;
      if (db.year > 0) out['year'] = db.year;
      return out;
    }
    // 详情页：再要简介 / 演员 / 题材。
    final full = await DoubanClient.detail(db);
    if (full == null) return null;

    final out = Map<String, dynamic>.from(it);
    if (full.poster.isNotEmpty) out['cover'] = full.poster;
    if (full.intro.isNotEmpty) out['brief'] = full.intro;
    if (full.rate > 0) out['stars'] = full.rate;
    if (full.actors.isNotEmpty) out['actor'] = full.actors.join(' ');
    if (full.director.isNotEmpty) out['director'] = full.director;
    if (full.country.isNotEmpty) out['area'] = full.country;
    if (full.year > 0) out['year'] = full.year;
    final tags = <String>[
      ...full.genres,
      if (full.rate > 0) '豆瓣 ${full.rate.toStringAsFixed(1)}',
      if (full.year > 0) '${full.year}',
    ];
    if (tags.isNotEmpty) out['tags'] = tags;
    return out;
  }

  /// 封面地址：https → http。
  ///
  /// 为什么（2026-11-28 真机实测）：采集站的封面 CDN（`p.lzp261118.com` 这批）
  /// 在手机上 **TCP 通、但 HTTPS 握手一直挂**（请求既不成功也不报错，占位图
  /// 永远转；PC 上 curl/Dart 都正常 1 秒）。换成 http 之后立刻能出图。
  /// 封面是公开海报，明文传输没有敏感信息。
  static String _cover(String raw) {
    final u = raw.trim();
    if (u.isEmpty) return '';
    return u.startsWith('https://') ? 'http://${u.substring(8)}' : u;
  }

  /// 去标签 + 解 HTML 实体。
  ///
  /// 采集站的 `vod_content` 长这样：
  ///   `<p>&nbsp;&nbsp;《现在就出发》……
  /// 光去标签会留下 `&nbsp;` 变成可见乱码（真机上看到的 `&amp;nbsp;`）。
  static String _cleanHtml(String src) {
    if (src.isEmpty) return '';
    var s = src
        .replaceAll(RegExp(r'<[^>]+>'), ' ')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&ldquo;', '“')
        .replaceAll('&rdquo;', '”');
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return s;
  }

  /// 源站细分类型 → 项目的大类（详情页/分类 Tab 用）。
  static String _cateOf(String typeName) {
    if (typeName.contains('短剧')) return '短剧';
    if (typeName.contains('动漫') || typeName.contains('动画')) return '动漫';
    if (typeName.contains('综艺')) return '综艺';
    // 2026-12-18 修「电影分类显示成剧集」：先把纪录片、各种「X片」归到电影侧，
    // 再判「剧」——否则「剧情片」含「剧」字会先命中上一行被判成剧集。
    if (typeName.contains('记录')) return '纪录片';
    if (typeName.contains('电影') || typeName.contains('片')) return '电影';
    if (typeName.contains('剧')) return '剧集';
    return '其他';
  }

  static Map<String, dynamic> _detailOf(Map v, CmsSite s, String gid) {
    final card = _card(v, s);
    // vod_play_from: "ffm3u8$$$liangzi"  vod_play_url: "第1集$url#第2集$url$$$..."
    final froms = '${v['vod_play_from'] ?? ''}'.split(r'$$$');
    final groups = '${v['vod_play_url'] ?? ''}'.split(r'$$$');
    final eps = <Map<String, dynamic>>[];
    final epUrls = <String>[];
    final qgroups = <Map<String, dynamic>>[];
    // 每条线路各自的分集地址表（播放时用它做多线路测速）。
    final allLines = <List<String>>[];
    // 线路优先级：直接给 .m3u8 的排前面（一步可播）；
    // 只给 /share/<hex> 播放页的排后面（还得再解析一层 HTML）。
    // 实测同一个剧「非凡」有两条线路：liangzi 给 share 页、ffm3u8 给直链，
    // 不排序就会挑到慢的那条。
    final idxOrder = List<int>.generate(groups.length, (i) => i)
      ..sort((a, b) => _lineRank(groups[a]).compareTo(_lineRank(groups[b])));
    for (var oi = 0; oi < idxOrder.length; oi++) {
      final gi = idxOrder[oi];
      final raw = groups[gi];
      if (raw.trim().isEmpty) continue;
      final label = gi < froms.length ? froms[gi].trim() : '线路${gi + 1}';
      final list = <Map<String, dynamic>>[];
      final urls = <String>[];
      var i = 0;
      for (final piece in raw.split('#')) {
        final p = piece.trim();
        if (p.isEmpty) continue;
        final at = p.indexOf(r'$');
        final name = at > 0 ? p.substring(0, at) : '第${i + 1}集';
        final url = at > 0 ? p.substring(at + 1) : p;
        i++;
        if (!url.startsWith('http')) continue;
        urls.add(url);
        list.add(<String, dynamic>{
          'title': name,
          // 2026-11-28：带上线路下标。`_lines`/`groups` 是同一次循环里同步
          // 追加的，下标严格一致 —— 用户点「播放源」面板切线路时，这个
          // 下标让取流端能**直接锁定那条线路**，而不是再靠测速碰运气。
          'url': 'cms://$gid/$i/${qgroups.length}',
          'vertical': false,
        });
      }
      if (list.isEmpty) continue;
      allLines.add(urls);
      if (eps.isEmpty) {
        eps.addAll(list);
        epUrls.addAll(urls);
      }
      // 2026-11-28：命名对齐包1（痞帅兔）—— 它显示的是「高清·光速 / 高清·本站 /
      // 高清·红牛」，格式是 `{画质}·{站点名}`；原来我们拼的是
      // `{站点名} · {线路代号}`（"非凡 · ffm3u8"），观感完全不同。
      // 同一站点多条线路时用 ①② 区分（包1 里同名的情况用不同站点名区分）。
      final cn = '高清·${s.name}';
      final dup = qgroups.where((g) => '${g['sourceCn']}'.startsWith(cn)).length;
      const marks = ['', '②', '③', '④', '⑤'];
      final cnLabel = dup < marks.length ? '$cn${marks[dup]}' : '$cn(${dup + 1})';
      qgroups.add(<String, dynamic>{
        'source': 'cms_$label',
        'sourceCn': cnLabel,
        'quality': '1080P',
        'realRes': '',
        'hasAd': false,
        'eps': list,
      });
    }
    final n = eps.length;
    return <String, dynamic>{
      ...card,
      'remark': n > 0 ? (card['remark'] == '' ? '全$n集' : '${card['remark']} · $n集') : card['remark'],
      'episodes': eps,
      'groups': qgroups,
      'stats': <String, dynamic>{'like': 0, 'comment': 0, 'fav': 0},
      'heat': '',
      'vertical': false,
      '_epurls': epUrls,
      '_lines': allLines,
      '_site': s.name,
    };
  }

  /// 从**别的源**借同名片的信息（简介/演员/导演）。
  ///
  /// 为什么需要：采集站之间数据完整度差很远 —— 同一部《庆余年》，
  /// 「非凡」的 `vod_content`/`vod_actor` 是空的，「量子」齐全。
  /// 用户在非凡上点进去看到「暂无简介」，但数据其实在隔壁站。
  ///
  /// 只借这三样，不借播放地址（地址必须用当前源的，否则集数会对不上）。
  static Future<Map<String, dynamic>?> _borrowMeta(
      CmsSite self, String name) async {
    final n = name.trim();
    if (n.isEmpty) return null;
    // 按「元数据完整度」排：量子每条都有简介/演员，非凡经常是空的。
    // 2026-11-28 扩源改造：**并发**借元数据。
    // 原来是串行 for-await + 每站 10s 上限 —— 4 个站全慢就是 40 秒，
    // 详情页在此期间一直转圈。这就是「扩源后像不能播」最粗的那根管子。
    // 现在并发打前 3 个活站，谁先给出有效数据用谁，总兜底 5 秒。
    // 按 pref 并发借（量子最快所以排第一，它的简介最全）
    final order = _byPref(sites.where((e) => e.name != self.name)).take(3);
    if (order.isEmpty) return null;
    final done = Completer<Map<String, dynamic>?>();
    var left = order.length;
    for (final s in order) {
      unawaited(() async {
        Map<String, dynamic>? r;
        try {
          r = await _metaFrom(s, n);
        } catch (_) {}
        left--;
        if (r != null) {
          if (!done.isCompleted) done.complete(r);
        } else if (left == 0) {
          if (!done.isCompleted) done.complete(null);
        }
      }());
    }
    return done.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => null,
    );
  }

  /// 从一个站借元数据（简介/演员/导演）。没同名或全空 → null。
  static Future<Map<String, dynamic>?> _metaFrom(CmsSite s, String n) async {
    final js = await _json(
        '${_base(s.api)}/?ac=detail&wd=${Uri.encodeQueryComponent(n)}',
        timeout: const Duration(seconds: 5));
    final list = js?['list'];
    if (list is! List) return null;
    for (final v in list) {
      if (v is! Map) continue;
      if ('${v['vod_name'] ?? ''}'.trim() != n) continue;
      final brief = '${v['vod_blurb'] ?? v['vod_content'] ?? ''}'
          .replaceAll(RegExp(r'<[^>]+>'), '')
          .replaceAll(RegExp(r'&nbsp;|\s+'), ' ')
          .trim();
      final actor = '${v['vod_actor'] ?? ''}'.trim();
      if (brief.isEmpty && actor.isEmpty) return null;
      trace('cms.meta.borrow', 'from=${s.name} name=$n');
      return <String, dynamic>{
        'brief': brief,
        'actor': actor,
        'director': '${v['vod_director'] ?? ''}'.trim(),
      };
    }
    return null;
  }

  /// 线路排序权重：0 = 直链 m3u8，1 = 分享页，2 = 其他。
  static int _lineRank(String group) {
    final u = group.toLowerCase();
    if (u.contains('.m3u8')) return 0;
    if (u.contains('/share/')) return 1;
    return 2;
  }

  /// 详情里的 `_epurls` 是内部字段，出口前要剥掉（页面不认也不该认）。
  static Map<String, dynamic> stripInternal(Map<String, dynamic> d) {
    final out = Map<String, dynamic>.from(d);
    out.remove('_epurls');
    out.remove('_lines');
    out.remove('_site');
    out.remove('_pref');
    return out;
  }
}

class _Hit {
  const _Hit(this.v, this.at);
  final Map<String, dynamic> v;
  final DateTime at;
}

/// 取流插座：把 CMS 源接到 `DramaSources`。
class CmsDramaSource implements DramaSource {
  @override
  String get id => 'cms';

  @override
  String get displayName => '采集源';

  /// 不需要预热：源站只有直连 JSON，没有域名探测/握手。
  @override
  Future<void> warmup() async {}

  @override
  Future<PlaybackResult?> resolve({
    required String dramaId,
    required int ep,
    String quality = '',
    int line = -1,
  }) async {
    if (ep <= 0) {
      return const PlaybackResult(ok: false, error: 'bad_request');
    }
    // 不是采集源的 id（比如切源前留下的红果 id）→ 返回 null 交回上层回落。
    if (CmsSource.decodeId(dramaId) == null) return null;
    try {
      final url = await CmsSource.playUrl(dramaId, ep, line: line);
      if (url == null || url.isEmpty) {
        return const PlaybackResult(
          ok: false,
          error: 'cms_no_url',
          msg: '该集没有可用地址',
          reason: PlaybackReason.fieldChanged,
        );
      }
      return PlaybackResult(
        ok: true,
        episodeId: '${dramaId}_$ep',
        streams: <PlaybackStream>[
          PlaybackStream(definition: '1080P', url: url),
        ],
        reason: PlaybackReason.ok,
      );
    } catch (e) {
      trace('cms.play.err', '$e');
      return PlaybackResult(
        ok: false,
        error: 'cms_error',
        msg: '$e',
      );
    }
  }
}
