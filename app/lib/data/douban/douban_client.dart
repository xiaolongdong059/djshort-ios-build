/// 豆瓣数据源（2026-11-28）—— 纯客户端，只用来补**海报 / 简介 / 评分 / 演员**，
/// 不放播放地址。
///
/// ## 为什么需要
///
/// 采集站自己的封面 CDN 在手机上 HTTPS 握手会挂死（`p.lzp261118.com` 这批，
/// TCP 通、请求不返回），海报一屏全空；简介也只有量子给全，非凡的
/// `vod_content` 是空的。豆瓣这边：海报是官方竖版（1080×1544），简介完整，
/// 还有评分和演员，而且 `img3.doubanio.com` 在手机上**实测可达**。
///
/// ## 三个接口（都实测过，2026-11-28）
///
/// | 用途 | 地址 | 实测 |
/// |---|---|---|
/// | 按片名找 id | `m.douban.com/rexxar/api/v2/search?q=` | 200 / 0.3s |
/// | 详情（简介/海报/评分） | `m.douban.com/rexxar/api/v2/{movie,tv}/<id>` | 200 / 0.4s |
/// | 榜单 | `movie.douban.com/j/chart/top_list?type=` | 200 / 0.23s |
///
/// ## 老 suggest 接口为什么不用了（2026-11-28 实测）
///
/// `movie.douban.com/j/subject_suggest?q=` 现在对**所有非浏览器请求**一律
/// 返 `[]`（Content-Length: 2），而且是 200 + 合法 JSON 的软封：
///
/// · 补 `Cookie: bid=<11位>` → 仍 `[]`；
/// · 换 UA / 带 Referer / 带 Accept → 仍 `[]`；
/// · 同 IP 打 `j/chart/top_list` → 200 有数据，所以不是 IP 封。
///
/// 结论：这个接口按 TLS/请求指纹过滤，客户端侧绕不过去。
/// 换 `rexxar` 搜索接口，同 IP 同 UA 直接 200，`subjects.items` 里就是影视条目。
///
/// ## 注意
///
/// · 豆瓣对**没有 Referer** 的请求会 403，两个域名各自要带自己的 Referer；
/// · `rexxar` 详情用 `/movie/<id>` 打电视剧会 301 到 `/tv/<id>`，必须跟随重定向
///   （Dart 默认跟随），所以这里直接按 kind 拼对路径，少一跳；
/// · `search` 的 `type=` 参数**不生效**（传 `type=tv` 仍会返回图书），
///   条目类型自己筛：`target_type` 为 `movie` / `tv`；
/// · 别高频打 —— 一部剧只查一次，结果进 30 分钟缓存。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../infra/trace.dart';
import 'douban_index.dart';

class DoubanItem {
  const DoubanItem({
    required this.id,
    required this.title,
    this.kind = 'movie',
    this.year = 0,
    this.poster = '',
    this.intro = '',
    this.rate = 0,
    this.genres = const <String>[],
    this.actors = const <String>[],
    this.director = '',
    this.country = '',
  });

  final String id;
  final String title;

  /// 条目类型，决定详情接口走 `/movie/` 还是 `/tv/`。取值 `movie` / `tv`。
  final String kind;
  final int year;

  /// 竖版官方海报（`m_ratio_poster` 规格，约 400×600）。
  final String poster;
  final String intro;
  final double rate;
  final List<String> genres;
  final List<String> actors;
  final String director;
  final String country;
}

class DoubanClient {
  DoubanClient._();

  static const String _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  static final Map<String, DoubanItem?> _cache = <String, DoubanItem?>{};
  static final Map<String, DateTime> _at = <String, DateTime>{};

  /// 没命中的保留时长。
  static const Duration _ttl = Duration(minutes: 30);

  /// 命中（拿到 id）的保留时长。豆瓣 id 是稳定主键，没必要反复 search。
  static const Duration _hitTtl = Duration(days: 7);

  /// 片名 → 豆瓣条目。命中不了返回 null（调用方用采集站自己的数据）。
  static Future<DoubanItem?> match(String title, {int year = 0}) async {
    final key = '$title|$year';
    final at = _at[key];
    if (at != null) {
      // 命中的条目（id 已经拿到）缓存 7 天 —— 豆瓣 id 不会变，一部剧
      // 一辈子只该 search 一次；没命中的只记 30 分钟，给它翻身的机会。
      final ttl = _cache[key] != null ? _hitTtl : _ttl;
      if (DateTime.now().difference(at) < ttl) {
        return _cache[key];
      }
    }
    // 先查本地索引（列表接口批量建的，见 `douban_index.dart`）：命中就直接
    // 返回，一次网络都不用发。
    //
    // 索引没命中就**不再碰 search**（2026-11-28 真机）：那个接口连续 5~6 次
    // 就整片 403，而 miss 的又多是豆瓣压根没收录的短剧 —— 白等 1.8 秒换 6%
    // 的额外命中，还加深 IP 风控，不值。search 只留给「索引压根没建起来」
    // 这种兜底场景。
    final hit = DoubanIndex.lookup(title, year: year) ??
        (DoubanIndex.ready ? null : await _search(title, year));
    // 冷却期的 null 不进缓存：一次 403 不该把整屏钉死 30 分钟，
    // 等冷却过去还能再查。
    if (hit != null || !_cooling) {
      _cache[key] = hit;
      _at[key] = DateTime.now();
    }
    return hit;
  }

  /// 片名 → 条目。走 `rexxar` 搜索接口，结果在 `subjects.items` 里，
  /// 每条 `target_type` 是 `movie` / `tv` / `book` / `music`，只留前两种。
  static Future<DoubanItem?> _search(String title, int year) async {
    final q = _norm(title);
    if (q.isEmpty) return null;
    final js = await _getJsonMap(
      'https://m.douban.com/rexxar/api/v2/search'
      '?q=${Uri.encodeQueryComponent(q)}&type=movie&count=15',
      referer: 'https://m.douban.com/',
    );
    if (js == null) return null;
    final box = js['subjects'];
    if (box is! Map) return null;
    final items = box['items'];
    if (items is! List || items.isEmpty) return null;

    // 挑最像的那个：片名归一化后相等优先，其次年份最接近。
    Map? best;
    var bestScore = -1;
    for (final e in items) {
      if (e is! Map) continue;
      final t = e['target'];
      if (t is! Map) continue;
      final kind = _kindOf(e, t);
      if (kind == null) continue; // 图书 / 音乐 / 舞台剧，跳过
      final tt = _norm('${t['title'] ?? ''}');
      if (tt.isEmpty) continue;
      final y = int.tryParse('${t['year'] ?? ''}') ?? 0;
      var score = 0;
      if (tt == q) {
        score += 100;
      } else if (tt.startsWith(q) || q.startsWith(tt)) {
        score += 60;
      } else if (tt.contains(q) || q.contains(tt)) {
        score += 30;
      } else {
        continue; // 完全不像，别硬凑
      }
      if (year > 0 && y > 0) {
        final d = (y - year).abs();
        if (d == 0) {
          score += 20;
        } else if (d <= 1) {
          score += 10;
        } else if (d > 3) {
          score -= 15;
        }
      }
      if (score > bestScore) {
        bestScore = score;
        best = <String, Object?>{'t': t, 'kind': kind};
      }
    }
    if (best == null || bestScore < 30) return null;
    final t = best['t'] as Map;
    final id = '${t['id'] ?? ''}';
    if (id.isEmpty) return null;
    // 搜索已经给了海报、年份、评分，先用着；要简介再去查详情。
    return DoubanItem(
      id: id,
      title: '${t['title'] ?? ''}',
      kind: (best['kind'] ?? 'movie') as String,
      year: int.tryParse('${t['year'] ?? ''}') ?? 0,
      poster: _posterOf('${t['cover_url'] ?? ''}'),
      rate: _rateOf(t['rating']),
    );
  }

  /// 把搜索结果里的封面换成**竖版海报**。
  ///
  /// search 给的 `cover_url` 形如
  /// `qnmob3-sign.doubanio.com/view/photo/large/public/p2907968100.jpg?...h/120`
  /// —— 那是 120px 高的**横图缩略**，塞进竖版卡位（110×158 ≈ 0.70）就是一坨糊的。
  /// photo id 就在路径里，拼成
  /// `img3.doubanio.com/view/photo/m_ratio_poster/public/p<id>.jpg`
  /// 就是官方竖版（实测 540×809 / 0.667 / 63KB / 200），不需要签名也不会过期。
  /// 带 Referer 才能过豆瓣的 418 防盗链 —— 走本机图片代理时会自动带。
  static String _posterOf(String coverUrl) {
    final m = RegExp(r'/public/(p\d+)\.').firstMatch(coverUrl);
    if (m == null) return _https(coverUrl);
    return 'https://img3.doubanio.com/view/photo/m_ratio_poster/public/'
        '${m.group(1)}.jpg';
  }

  /// 条目类型：优先 `target_type`，缺失则从 `uri`（`douban://douban.com/tv/123`）抠。
  /// 不是影视返回 null。
  static String? _kindOf(Map e, Map t) {
    var k = '${e['target_type'] ?? ''}';
    if (k.isEmpty) {
      final uri = '${t['uri'] ?? ''}';
      final m = RegExp(r'douban\.com/(movie|tv)/').firstMatch(uri);
      k = m?.group(1) ?? '';
    }
    return (k == 'movie' || k == 'tv') ? k : null;
  }

  static double _rateOf(Object? rating) {
    if (rating is Map) {
      return (rating['value'] as num?)?.toDouble() ?? 0;
    }
    return 0;
  }

  /// 详情（简介 / 评分 / 演员 / 分类）。失败返回原条目。
  static Future<DoubanItem?> detail(DoubanItem base) async {
    final kind = base.kind == 'tv' ? 'tv' : 'movie';
    final js = await _getJsonMap(
      'https://m.douban.com/rexxar/api/v2/$kind/${base.id}',
      referer: 'https://m.douban.com/$kind/subject/${base.id}/',
      direct: true,
    );
    if (js == null) return base;
    final pic = js['pic'];
    var poster = base.poster;
    if (pic is Map) {
      final large = '${pic['large'] ?? ''}';
      final normal = '${pic['normal'] ?? ''}';
      if (large.isNotEmpty) {
        poster = _https(large);
      } else if (normal.isNotEmpty) {
        poster = _https(normal);
      }
    }
    final rating = js['rating'];
    var rate = 0.0;
    if (rating is Map) {
      rate = (rating['value'] as num?)?.toDouble() ?? 0;
    }
    final genres = <String>[];
    if (js['genres'] is List) {
      for (final g in js['genres'] as List) {
        final s = '$g'.trim();
        if (s.isNotEmpty) genres.add(s);
      }
    }
    final actors = <String>[];
    if (js['actors'] is List) {
      for (final a in (js['actors'] as List).take(6)) {
        if (a is Map) {
          final n = '${a['name'] ?? ''}'.trim();
          if (n.isNotEmpty) actors.add(n);
        }
      }
    }
    var director = '';
    if (js['directors'] is List && (js['directors'] as List).isNotEmpty) {
      final d = (js['directors'] as List).first;
      if (d is Map) director = '${d['name'] ?? ''}'.trim();
    }
    var country = '';
    if (js['countries'] is List && (js['countries'] as List).isNotEmpty) {
      country = '${(js['countries'] as List).first}'.trim();
    }
    return DoubanItem(
      id: base.id,
      title: '${js['title'] ?? base.title}',
      kind: base.kind,
      year: int.tryParse('${js['year'] ?? base.year}') ?? base.year,
      poster: poster,
      intro: '${js['intro'] ?? ''}'.trim(),
      rate: rate,
      genres: genres,
      actors: actors,
      director: director,
      country: country,
    );
  }

  /// 豆瓣榜单：`type` 见 [chartTypes]，`start/limit` 分页。
  static Future<List<DoubanItem>> chart(String type,
      {int start = 0, int limit = 20}) async {
    final list = await _getJsonList(
      'https://movie.douban.com/j/chart/top_list'
      '?type=$type&interval_id=100:90&action=&start=$start&limit=$limit',
      referer: 'https://movie.douban.com/chart',
    );
    if (list == null) return const <DoubanItem>[];
    final out = <DoubanItem>[];
    for (final e in list) {
      if (e is! Map) continue;
      final rating = e['rating'];
      var rate = 0.0;
      if (rating is List && rating.isNotEmpty) {
        rate = double.tryParse('${rating.first}') ?? 0;
      }
      final genres = <String>[];
      if (e['types'] is List) {
        for (final g in e['types'] as List) {
          final s = '$g'.trim();
          if (s.isNotEmpty) genres.add(s);
        }
      }
      final regions = <String>[];
      if (e['regions'] is List) {
        for (final g in e['regions'] as List) {
          final s = '$g'.trim();
          if (s.isNotEmpty) regions.add(s);
        }
      }
      out.add(DoubanItem(
        id: '${e['id'] ?? ''}',
        title: '${e['title'] ?? ''}',
        poster: _https('${e['cover_url'] ?? ''}'),
        rate: rate,
        genres: genres,
        country: regions.isEmpty ? '' : regions.first,
        year: int.tryParse('${e['release_date'] ?? ''}'.split('-').first) ?? 0,
      ));
    }
    return out;
  }

  /// 豆瓣「分类排行榜」的类型 id（`chart` 接口的 type 参数）。
  static const Map<String, String> chartTypes = <String, String>{
    '剧情': '11',
    '喜剧': '24',
    '动作': '5',
    '爱情': '13',
    '科幻': '17',
    '悬疑': '10',
    '恐怖': '19',
    '动画': '25',
    '纪录片': '1',
  };

  // ---------------------------------------------------------------- 内部

  static String _norm(String s) => s
      .replaceAll(RegExp(r'[\[\]（）()·:：,，、\s]'), '')
      .replaceAll(RegExp(r'第[一二三四五六七八九十\d]+季'), '')
      .trim();

  static String _https(String u) =>
      u.startsWith('http://') ? 'https://${u.substring(7)}' : u;

  /// 随机 11 位 bid（豆瓣给每个访客发的匿名标识，格式就是 11 位大小写字母数字）。
  /// 实测对 `rexxar` 不是必需，但带上更接近浏览器，少一层变量。
  static String _bid() {
    const chars =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    final r = Random();
    return String.fromCharCodes(List<int>.generate(
      11,
      (_) => chars.codeUnitAt(r.nextInt(chars.length)),
    ));
  }

  /// 一条长连接，全程复用。
  ///
  /// 为什么不再每次 `HttpClient()` 新建（2026-11-28 真机实测）：豆瓣会对
  /// 「短时间大量新建 TLS 连接 + 请求」直接 403 —— 首页 8 并发、每批新建
  /// 8 条连接，**前 3 批命中 5 部，第 4 批开始整片 403**。改成单连接串行后
  /// 不再触发。
  static HttpClient? _http;
  static HttpClient get _client => _http ??= HttpClient()
    ..connectionTimeout = const Duration(seconds: 6)
    ..userAgent = _ua
    // 必须解压：`movie.douban.com` 的 `j/chart/top_list` 回 gzip，
    // 关掉这个就吃 FormatException。
    ..autoUncompress = true
    ..maxConnectionsPerHost = 4
    ..idleTimeout = const Duration(seconds: 15);

  /// 两次请求之间的最小间隔。豆瓣按「单位时间请求数」限流，不是按并发。
  /// 只对 `/search` 强制 —— `/detail` 实测不受限（同 IP 同一时刻 search 403、
  /// detail 200），别让它陪着一起慢。
  static const int _gapMs = 260;

  /// 吃到 403 后的冷却期。这段时间内直接跳过 search —— 接着打只会加深风控，
  /// 而且 warm 的卡片也已经够用（`给多少算多少`）。
  static const Duration _cooldown = Duration(seconds: 20);
  static DateTime _coolUntil = DateTime.fromMillisecondsSinceEpoch(0);
  static DateTime _lastAt = DateTime.fromMillisecondsSinceEpoch(0);
  static Future<void> _queue = Future<void>.value();

  static bool _isSearch(String url) => url.contains('/rexxar/api/v2/search');

  /// search 的滑动窗口配额。
  ///
  /// 实测（2026-11-28 真机）：60 秒内 ~15 次 search 正常，再多就是整片 403，
  /// 而 `/detail` 同 IP 同一时刻仍 200 —— 限流只打在 search 上。首页 4 个
  /// 板块 × 8 部 = 32 次 search，一次开屏就打满必然被封，所以在这里排队发牌。
  static final List<DateTime> _quota = <DateTime>[];
  static const int _quotaMax = 16;
  static const Duration _quotaWin = Duration(seconds: 60);

  static bool _takeQuota() {
    final now = DateTime.now();
    _quota.removeWhere((t) => now.difference(t) > _quotaWin);
    if (_quota.length >= _quotaMax) return false;
    _quota.add(now);
    return true;
  }

  /// 是否正处在 403 冷却里（`match` 用它决定 null 要不要进缓存）。
  static bool get _cooling => DateTime.now().isBefore(_coolUntil);

  /// 所有搜索请求串成一条队列：串行 + 间隔 + 403 熔断。
  static Future<dynamic> _raw(String url, String referer) {
    final done = Completer<dynamic>();
    _queue = _queue.then((_) async {
      try {
        done.complete(await _fetch(url, referer));
      } catch (e, st) {
        done.completeError(e, st);
      }
    });
    return done.future;
  }

  /// 不进队列，直接发。
  ///
  /// 为什么详情要绕开队列（2026-11-28 真机）：首页一次要排 30 多个 search，
  /// 详情请求排在后面就要等它们全部跑完 —— 实测点开一部剧 8 秒才出简介。
  /// 而 `/detail` 根本不受限流（同 IP 同刻 search 403、detail 200），
  /// 没有理由让它陪 search 排队。
  static Future<dynamic> _rawDirect(String url, String referer) =>
      _fetch(url, referer);

  static Future<dynamic> _fetch(String url, String referer) async {
    final search = _isSearch(url);
    final now = DateTime.now();
    if (search && now.isBefore(_coolUntil)) {
      trace('douban.cool', 'skip ${_coolUntil.difference(now).inSeconds}s');
      return null;
    }
    if (search) {
      if (!_takeQuota()) {
        trace('douban.quota', 'skip ${_quota.length}/$_quotaMax 60s');
        return null;
      }
      final gap = now.difference(_lastAt).inMilliseconds;
      if (gap < _gapMs) {
        await Future<void>.delayed(Duration(milliseconds: _gapMs - gap));
      }
      _lastAt = DateTime.now();
    }
    try {
      final req = await _client.getUrl(Uri.parse(url)).timeout(
            const Duration(seconds: 8),
          );
      req.headers.set('Referer', referer);
      req.headers.set('Accept', 'application/json, text/plain, */*');
      req.headers.set('Accept-Language', 'zh-CN,zh;q=0.9');
      req.headers.set('Cookie', 'bid=${_bid()}');
      final res = await req.close().timeout(const Duration(seconds: 8));
      if (res.statusCode == 403) {
        if (search) _coolUntil = DateTime.now().add(_cooldown);
        trace('douban.403', '${search ? 'cooldown' : 'pass'} $url');
        return null;
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        trace('douban.http', '${res.statusCode} $url');
        return null;
      }
      final txt = await res.transform(utf8.decoder).join().timeout(
            const Duration(seconds: 8),
          );
      if (txt.isEmpty) {
        trace('douban.empty', url);
        return null;
      }
      final v = jsonDecode(txt);
      // 软封：200 + 空容器，别当成"查不到"，留痕方便排查。
      if (v is List && v.isEmpty) trace('douban.softblock', url);
      return v;
    } catch (e) {
      trace('douban.err', '$e');
      return null;
    }
  }

  static Future<List?> _getJsonList(String url, {required String referer}) async {
    final v = await _raw(url, referer);
    return v is List ? v : null;
  }

  static Future<Map?> _getJsonMap(String url,
      {required String referer, bool direct = false}) async {
    final v = direct ? await _rawDirect(url, referer) : await _raw(url, referer);
    return v is Map ? v : null;
  }
}
