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
    this.subtitle = '',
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

  /// rexxar 集合接口的 `card_subtitle` 原文
  /// （「2026 / 中国大陆 / 剧情 古装 / 张黎 / 成毅 林更新」）。
  /// 频道网格卡片直接展示它，不再二次拆字段。
  final String subtitle;
}

/// 豆瓣条目的**展示用**快照（片名 / 年份 / 类型 / 地区 / 时长 / 集数 /
/// 简介 / 首播 / 导演演员 / 两张图）。
///
/// 详情页的元信息行和「简介」面板只认这一份数据 —— 沃TV 那两处显示的就是
/// 豆瓣字段，不是网盘数据（2026-12-04 逐屏核对）。
class DoubanSubject {
  const DoubanSubject({
    required this.id,
    required this.title,
    required this.kind,
    required this.year,
    required this.countries,
    required this.genres,
    required this.directors,
    required this.actors,
    required this.duration,
    required this.episodes,
    required this.intro,
    required this.pubdate,
    required this.still,
    required this.poster,
  });

  final String id;
  final String title;

  /// `movie` / `tv`。
  final String kind;
  final int year;
  final List<String> countries;
  final List<String> genres;
  final List<String> directors;
  final List<String> actors;

  /// `144分钟` 式原文（豆瓣 `durations` 第一条）。
  final String duration;

  /// 剧集总集数（电影为 0）。
  final int episodes;
  final String intro;

  /// 首播 `2026-07-18(中国大陆)` 式原文。
  final String pubdate;

  /// 16:9 横图（预告片封面，可空）。
  final String still;

  /// 竖版海报（兜底）。
  final String poster;

  /// 是剧集还是电影：`tv` 或有集数就是剧集。
  /// 详情页靠它决定「6 列选集方格」还是「版本列表」（沃TV 两种形态，2026-12-04 实测）。
  bool get isTv => kind == 'tv' || episodes > 1;

  /// 详情页元信息行：`2026 · 喜剧 · 动画 · 奇幻 · 144分钟`
  /// （剧集末段换成 `26 集`）。沃TV 原样如此。
  String get metaLine {
    final parts = <String>[
      if (year > 0) '$year',
      ...genres,
      if (isTv && episodes > 0) '$episodes 集' else if (duration.isNotEmpty) duration,
    ];
    return parts.join(' · ');
  }

  /// 「简介」面板第二行：`2026 · 中国大陆 · 喜剧 · 动画 · 奇幻`
  /// （比元信息行多了地区、不显示时长）。
  String get sheetMetaLine {
    final parts = <String>[
      if (year > 0) '$year',
      ...countries,
      ...genres,
    ];
    return parts.join(' · ');
  }
}

/// 演职人员一条（`/credits` 接口）：头像 + 名字 + 职位。
class DoubanCast {
  const DoubanCast({required this.name, required this.role, required this.avatar});
  final String name;

  /// `导演` / `演员` / `编剧`…（取 `roles` 第一条）。
  final String role;

  /// 头像 URL（`view/personage/m` 规格，可能为空）。
  final String avatar;
}

/// 相关推荐一条（`/recommendations` 接口）。
class DoubanRec {
  const DoubanRec({
    required this.id,
    required this.title,
    required this.poster,
    required this.subtitle,
  });
  final String id;
  final String title;

  /// 竖版海报。
  final String poster;

  /// 第二段地区（`2025 / 中国大陆 / …` → `中国大陆`）。
  final String subtitle;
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

  /// 搜片名拿封面（**公开**，给搜索页结果卡片用）。
  ///
  /// 与 `match` 的区别：`match` 走索引（只有红果短剧），这个直接走 rexxar
  /// search 接口（覆盖长视频：八仙! 这种电影也能拿到封面）。只拿封面，
  /// 不挑年份（年份给 0 让它自己挑最像的）。
  ///
  /// 失败返回 null（豆瓣没条目 / 网络错 / 限流冷却）。调用方自己缓存。
  static Future<String?> searchPoster(String title) async {
    final q = _norm(title);
    if (q.isEmpty) return null;
    final js = await _getJsonMap(
      'https://m.douban.com/rexxar/api/v2/search'
      '?q=${Uri.encodeQueryComponent(q)}&type=movie&count=5',
      referer: 'https://m.douban.com/',
      // search 接口实测（11-28）用 Chrome UA 过，collection 才要 iPhone UA。
      ua: null,
    );
    if (js == null) return null;
    final box = js['subjects'];
    if (box is! Map) return null;
    final items = box['items'];
    if (items is! List || items.isEmpty) return null;
    // 拿第一个影视条目的封面（不挑年份，搜索页的海报就是「示意」，
    // 不需要精确到某一版）。
    for (final e in items) {
      if (e is! Map) continue;
      final t = e['target'];
      if (t is! Map) continue;
      final kind = _kindOf(e, t);
      if (kind == null) continue;
      final cover = '${t['cover_url'] ?? ''}';
      if (cover.isEmpty) continue;
      return _posterOf(cover);
    }
    return null;
  }

  /// 片名 → **16:9 横图**（卡片横图用）。拿不到横图返回**竖版海报**。
  ///
  /// ## 横图从哪来（2026-12-03 实测，n=3）
  ///
  /// search 接口给的 `cover_url` 是竖版海报的缩略
  /// （`view/photo/large/public/p2934074566.jpg?...w/9999/h/120`）；
  /// 把 h/120 去掉拿原图是 **1080×1559 竖版**（本机 curl 实测），不是横图。
  /// 真正能拿到 16:9 的地方是**详情接口的 `trailers[].cover_url`**：
  ///
  /// ```
  /// movie/36882191（八仙！） → img/trailer/medium/2934165429.jpg  200 59KB 720×405
  /// tv/35465232（狂飙）      → img/trailer/medium/2886433127.jpg  （同样有）
  /// ```
  ///
  /// 所以链路是 **search（排队）→ detail（不排队）→ trailers[0].cover_url**。
  /// 详情按已有注释「不受搜索限流」，走 `direct: true` 不占 search 配额
  /// （`_quotaMax=16/60s` 是搜索侧的限制，加一次 detail 不会更容易 403）。
  ///
  /// 没预告片的条目（不少新剧没有）→ 返回 `_posterOf` 的竖版海报，
  /// `landscape=false`，调用方用 `BoxFit.cover` 居中裁切（龙哥 18:07 定）。
  ///
  /// 返回 `null` = 豆瓣压根没搜到条目（网盘独占资源），调用方画灰底占位。
  ///
  /// ## 为什么要返回整条而不是只返回图（2026-12-04）
  ///
  /// 沃TV 详情页的元信息行是 `2026 · 喜剧 · 动画 · 奇幻 · 144分钟`（电影）
  /// 或 `2026 · 剧情 · 古装 · 26 集`（剧集），「简介 >」面板里还有地区、
  /// 剧情简介、首播、片长、演职人员 —— **全是豆瓣条目字段**，不是网盘数据。
  /// 既然已经为横图打过详情接口了，就把这些字段一起带回来，
  /// 不再多发一次请求。
  /// 同 key 正在进行中的请求（single-flight）。
  ///
  /// **2026-12-05 为什么必须加**：结果改成「一条分享一行」后，搜「兰香如故」
  /// 一次渲染 149 张卡片，每张都调 `stillOf` → 缓存**全 miss** → 149 个请求
  /// 同时打豆瓣 search → 配额（16 次/60 秒）瞬间打爆 → 后面全 403 → 满屏灰底。
  /// 同一片名只允许一个请求在飞，其余等它回来（缓存也一起更新）。
  static final Map<String, Future<DoubanSubject?>> _subInflight = {};

  static Future<DoubanSubject?> subjectOf(String title) {
    final q = _norm(_cleanTitle(title));
    if (q.isEmpty) return Future.value(null);
    final key = 'subject|$q';
    final at = _subAt[key];
    if (at != null && DateTime.now().difference(at) < _ttl) {
      return Future.value(_subCache[key]);
    }
    final flying = _subInflight[key];
    if (flying != null) return flying;
    final fut = _subjectOfImpl(title, q, key);
    _subInflight[key] = fut;
    fut.whenComplete(() => _subInflight.remove(key));
    return fut;
  }

  static Future<DoubanSubject?> _subjectOfImpl(
      String title, String q, String key) async {

    // 豆瓣对**纯剧名**会先回图书（2026-12-03 实测）：
    // q=两京十五日 → 只有 book；q=两京十五日 剧 → tv 排第一。
    // 所以第一次没搜到影视条目时，短标题补一个「 剧」再试一次
    // （长标题多是网盘文件名的垃圾串，补了只会匹配错，不试）。
    Map? target;
    String? kind;
    var hit = false;
    final queries = <String>[q, if (q.length <= 10) '$q 剧'];
    for (final qq in queries) {
      final js = await _getJsonMap(
        'https://m.douban.com/rexxar/api/v2/search'
        '?q=${Uri.encodeQueryComponent(qq)}&type=movie&count=5',
        referer: 'https://m.douban.com/',
        ua: null,
      );
      // 搜不到 / 被 403 熔断：整条不进缓存（冷却过了要给下次机会）。
      if (js == null) return null;
      final box = js['subjects'];
      if (box is! Map) continue;
      final items = box['items'];
      if (items is! List) continue;
      hit = true;
      for (final e in items) {
        if (e is! Map) continue;
        final t = e['target'];
        if (t is! Map) continue;
        final k = _kindOf(e, t);
        if (k == null) continue;
        if ('${t['id'] ?? ''}'.isEmpty) continue;
        if ('${t['cover_url'] ?? ''}'.isEmpty) continue;
        target = t;
        kind = k;
        break;
      }
      if (target != null) break;
    }
    if (target == null || kind == null) {
      if (!hit) return null;
      _subCache[key] = null;
      _subAt[key] = DateTime.now();
      return null;
    }

    // 竖版兜底先算好（横图拿不到就用它）。
    final poster = _posterOf('${target['cover_url'] ?? ''}');
    String still = '';
    Map? det;
    try {
      det = await _getJsonMap(
        'https://m.douban.com/rexxar/api/v2/$kind/${target['id']}',
        referer: 'https://m.douban.com/',
        direct: true,
        ua: null,
      );
      final tr = det?['trailers'];
      if (tr is List) {
        for (final x in tr) {
          if (x is! Map) continue;
          final c = '${x['cover_url'] ?? ''}';
          if (c.isNotEmpty) {
            still = _https(c);
            break;
          }
        }
      }
    } catch (e) {
      trace('douban.still.err', '$q $e');
    }

    final durations = _strList(det?['durations']);
    final pubdates = _strList(det?['pubdate']);
    final out = DoubanSubject(
      id: '${target['id']}',
      title: '${det?['title'] ?? target['title'] ?? ''}',
      kind: kind,
      year: int.tryParse('${det?['year'] ?? target['year'] ?? ''}') ?? 0,
      countries: _strList(det?['countries']),
      genres: _strList(det?['genres']),
      directors: _namesOf(det?['directors']),
      actors: _namesOf(det?['actors']),
      duration: durations.isEmpty ? '' : durations.first,
      episodes: int.tryParse('${det?['episodes_count'] ?? 0}') ?? 0,
      intro: '${det?['intro'] ?? ''}'.trim(),
      pubdate: pubdates.isEmpty ? '' : pubdates.first,
      still: still,
      poster: poster,
    );
    _subCache[key] = out;
    _subAt[key] = DateTime.now();
    trace('douban.subject',
        '$q ${out.kind} year=${out.year} eps=${out.episodes} still=${still.isNotEmpty}');
    return out;
  }

  /// 只要图（搜索结果卡片用）：横图优先，没有就竖版海报。
  static Future<({String url, bool landscape})?> stillOf(String title) async {
    final s = await subjectOf(title);
    if (s == null) return null;
    return s.still.isNotEmpty
        ? (url: s.still, landscape: true)
        : (url: s.poster, landscape: false);
  }

  /// 演职人员（带头像和职位）。
  ///
  /// 详情接口的 `actors` 只有名字（`roles` 实测为空），头像和职位在
  /// **`/credits`** 里 —— 沃TV 那个头像横排卡片就是这条数据
  /// （2026-12-04 探头验证：`{"avatar":{"large":…},"character":"导演 Director",
  /// "name":"牟正洋","roles":["导演","编剧"]}`）。
  static Future<List<DoubanCast>> creditsOf(String id, String kind,
      {int count = 10}) async {
    if (id.isEmpty) return const [];
    final key = 'credits|$kind|$id';
    final at = _castAt[key];
    if (at != null && DateTime.now().difference(at) < _ttl) {
      return _castCache[key] ?? const [];
    }
    // `/credits` 返回的是 `{"items":[…]}`（不是裸数组），别用 _getJsonList。
    final js = await _getJsonMap(
      'https://m.douban.com/rexxar/api/v2/$kind/$id/credits'
      '?start=0&count=$count',
      referer: 'https://m.douban.com/',
      ua: null,
    );
    final list = js?['items'];
    if (list is! List) return const [];
    final out = <DoubanCast>[];
    for (final e in list) {
      if (e is! Map) continue;
      final name = '${e['name'] ?? ''}'.trim();
      if (name.isEmpty) continue;
      final av = e['avatar'];
      var img = '';
      if (av is Map) img = '${av['large'] ?? av['normal'] ?? ''}';
      // 职位：`roles` 数组优先（['导演','编剧']），空格取第一个。
      var role = '';
      final roles = e['roles'];
      if (roles is List && roles.isNotEmpty) {
        role = '${roles.first}';
      } else {
        role = '${e['character'] ?? ''}'.split(' ').first;
      }
      out.add(DoubanCast(name: name, role: role, avatar: _https(img)));
    }
    _castCache[key] = out;
    _castAt[key] = DateTime.now();
    return out;
  }

  /// 相关推荐（沃TV 简介面板底部那排横滑海报）。
  ///
  /// `/recommendations` 直接给一组条目：`pic.large` 竖版海报 + `title` +
  /// `card_subtitle`（`2025 / 中国大陆 / 剧情 喜剧 / 於水 / …`）。
  static Future<List<DoubanRec>> recommendationsOf(String id, String kind,
      {int count = 12}) async {
    if (id.isEmpty) return const [];
    final key = 'rec|$kind|$id';
    final at = _recAt[key];
    if (at != null && DateTime.now().difference(at) < _ttl) {
      return _recCache[key] ?? const [];
    }
    final js = await _getJsonList(
      'https://m.douban.com/rexxar/api/v2/$kind/$id/recommendations',
      referer: 'https://m.douban.com/',
      ua: null,
    );
    if (js == null) return const [];
    final out = <DoubanRec>[];
    for (final e in js) {
      if (e is! Map) continue;
      final t = '${e['title'] ?? ''}'.trim();
      final pic = e['pic'];
      var img = '';
      if (pic is Map) img = '${pic['large'] ?? pic['normal'] ?? ''}';
      if (t.isEmpty || img.isEmpty) continue;
      final sub = '${e['card_subtitle'] ?? ''}';
      out.add(DoubanRec(
        id: '${e['id'] ?? ''}',
        title: t,
        poster: _https(img),
        subtitle: sub.split('/').length > 1 ? sub.split('/')[1].trim() : '',
      ));
      if (out.length >= count) break;
    }
    _recCache[key] = out;
    _recAt[key] = DateTime.now();
    return out;
  }

  static final Map<String, List<DoubanCast>> _castCache = {};
  static final Map<String, DateTime> _castAt = {};
  static final Map<String, List<DoubanRec>> _recCache = {};
  static final Map<String, DateTime> _recAt = {};

  /// 豆瓣 `['a','b']` → `List<String>`，空/异常一律空表。
  static List<String> _strList(Object? v) {
    if (v is! List) return const [];
    return [for (final x in v) if ('$x'.trim().isNotEmpty) '$x'.trim()];
  }

  /// `directors` / `actors` 是 `[{name: …}]`，只取名字。
  static List<String> _namesOf(Object? v) {
    if (v is! List) return const [];
    final out = <String>[];
    for (final x in v) {
      if (x is Map) {
        final n = '${x['name'] ?? ''}'.trim();
        if (n.isNotEmpty) out.add(n);
      }
    }
    return out;
  }

  /// `subjectOf` 的缓存（30 分钟，与 `match` 同一 TTL）。
  static final Map<String, DoubanSubject?> _subCache = {};
  static final Map<String, DateTime> _subAt = {};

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

  // ---- 沃TV 式频道片目（2026-12-03 实测打通，任务书 §4.1）----

  /// rexxar 集合/榜单接口用的 UA：iPhone Safari。
  /// 集合接口按任务书 12-03 实测必须 iPhone UA + `m.douban.com` Referer；
  /// search/detail 维持 11-28 实测过的 Chrome UA（`_ua`），互不干扰。
  static const String _mobileUa =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
      'Mobile/15E148 Safari/604.1';

  static const Duration _listTtl = Duration(minutes: 30);

  /// 列表结果缓存：chip 列表是公共数据，同 url 30 分钟内不重复打。
  /// key = url（含 start/limit）。
  static final Map<String, List<DoubanItem>> _listCache =
      <String, List<DoubanItem>>{};
  static final Map<String, DateTime> _listAt = <String, DateTime>{};

  /// 近期热门（`recent_hot`）。
  ///
  /// [path] 是接口**路径段**：`tv` / `movie`（必填，服务端按它分库）。
  /// [filter] 是**豆瓣标签**（热门/最新 × 全部/华语/欧美/韩国/日本那批），
  /// 有值才作为 `category` / `type` 两个 query 参数发出去；留空 → 一个都不拼
  /// （= 不按标签过滤）。
  ///
  /// 2026-12-09 本机 curl 同头实测：标签只认合法值，非法值服务端**不报错、
  /// 干干净净回 `total=0`** ——
  /// · `recent_hot/movie?category=movie&type=movie` → 200 / total=0 / 0 条
  /// · `recent_hot/movie`（不拼这两个参数）    → 200 / total=332 / 12 条
  /// · `recent_hot/tv?category=tv&type=tv`     → 200 / total=216（`tv` 恰好合法）
  /// 所以路径段绝不能直接当标签用（旧写法就是这么埋出空列表的）。
  static Future<List<DoubanItem>> recentHot(
    String path, {
    String? filter,
    int start = 0,
    int limit = 20,
  }) =>
      _subjectList(
          recentHotUrl(path, filter: filter, start: start, limit: limit));

  /// 拼 `recent_hot` 的完整 URL。
  ///
  /// 抽成公开纯函数是为了**可核验**：不看请求日志也能把「改后到底发了什么」
  /// 打出来对照 curl（`filter` 为空 → 不带 `category` / `type`）。
  static String recentHotUrl(
    String path, {
    String? filter,
    int start = 0,
    int limit = 20,
  }) {
    final params = <String>['start=$start', 'limit=$limit'];
    final tag = (filter ?? '').trim();
    if (tag.isNotEmpty) {
      final q = Uri.encodeQueryComponent(tag);
      params
        ..add('category=$q')
        ..add('type=$q');
    }
    return 'https://m.douban.com/rexxar/api/v2/subject/recent_hot'
        '/$path?${params.join('&')}';
  }

  /// 主题集合（`subject_collection/{id}/items`）。id 见
  /// `douban_collections.dart` 的映射表（含英剧/电影那批替代集合）。
  static Future<List<DoubanItem>> collection(String id,
      {int start = 0, int limit = 20}) async {
    final url = 'https://m.douban.com/rexxar/api/v2/subject_collection'
        '/$id/items?start=$start&limit=$limit';
    return _subjectList(url);
  }

  /// 分类推荐（`{tv|movie}/recommend?tags=`）—— 2026-12-05 新增。
  ///
  /// 豆瓣分类页背后的接口：**任意 tag、能翻到 500 条**，还带排序：
  /// `U` 热度（默认，对齐沃TV）/ `T` 最新 / `S` 评分。
  ///
  /// 剧场页「数量不全」的根因是原来全用 `subject_collection`
  ///（国产剧 50 / 日剧 18 / 动画 22，港台泰剧集合直接 404）；
  /// 这个接口每个 tag 实测都是 total=500。
  static Future<List<DoubanItem>> tagRecommend(
    String kind,
    String tag, {
    String sort = 'U',
    int start = 0,
    int limit = 20,
  }) async {
    final q = Uri.encodeQueryComponent(tag);
    final url = 'https://m.douban.com/rexxar/api/v2/$kind/recommend'
        '?tags=$q&sort=$sort&start=$start&count=$limit';
    return _subjectList(url);
  }

  static Future<List<DoubanItem>> _subjectList(String url) async {
    final at = _listAt[url];
    if (at != null &&
        DateTime.now().difference(at) < _listTtl &&
        (_listCache[url]?.isNotEmpty ?? false)) {
      return _listCache[url]!;
    }
    final js = await _getJsonMap(url,
        referer: 'https://m.douban.com/', ua: _mobileUa);
    if (js == null) return const <DoubanItem>[];
    // 实测形状是 `subject_collection_items`；留 `items` 兜底防字段改名。
    final items = js['subject_collection_items'] ?? js['items'];
    final out = <DoubanItem>[];
    if (items is List) {
      for (final e in items) {
        if (e is! Map) continue;
        final item = _subjectOf(e);
        if (item != null) out.add(item);
      }
    }
    _listCache[url] = out;
    _listAt[url] = DateTime.now();
    if (out.isEmpty) trace('douban.list', 'empty $url');
    return out;
  }

  /// 集合条目 → [DoubanItem]。
  /// 字段（12-03 实测）：title / card_subtitle / pic.large / rating / id / uri。
  static DoubanItem? _subjectOf(Map e) {
    final id = '${e['id'] ?? ''}';
    if (id.isEmpty) return null;
    final uri = '${e['uri'] ?? ''}';
    final kind = uri.contains('/tv/') ? 'tv' : 'movie';
    var poster = '';
    // 封面字段：**不同集合形状不一样**（2026-12-03 双方实测）：
    // · `recent_hot/tv` / `tv_domestic` 等剧集集合 → `pic:{large,normal}`（龙哥复测）；
    // · `movie_showing` 等电影集合 → `cover:{url,...}`（实测首条
    //   cover.url=img2.doubanio.com/view/photo/m_ratio_poster/public/p2937582871.jpg，
    //   pic 为 null）。
    // 主字段按龙哥拍的口径 = `pic.large`，`cover.url` 只是兜底（电影集合用）。
    final pic = e['pic'];
    if (pic is Map) {
      poster = _https('${pic['large'] ?? pic['normal'] ?? ''}');
    }
    if (poster.isEmpty) {
      final cover = e['cover'];
      if (cover is Map) {
        poster = _https('${cover['url'] ?? cover['large'] ?? ''}');
      }
    }
    final sub = '${e['card_subtitle'] ?? ''}'.trim();
    return DoubanItem(
      id: id,
      title: '${e['title'] ?? ''}',
      kind: kind,
      // card_subtitle 首段通常是年份；解析失败不致命，字幕整体也带出去了。
      year: int.tryParse(sub.split('/').first.trim()) ?? 0,
      poster: poster,
      rate: _rateOf(e['rating']),
      subtitle: sub,
    );
  }

  /// 网盘分享标题 → 能拿去搜豆瓣的「干净片名」。
  ///
  /// 实测样本（真机搜索结果页，2026-12-03）：
  /// ```
  /// '📖 两京十五日（2026）【26集全】【IQ.4K】…'  → 两京十五日（2026）
  /// '两京十五日 更S1E26, 成毅/林更新/姜佩瑶'      → 原样（本来就有片名）
  /// 'epub两京十五日马伯庸2020年…小说.mobi'        → 原样（不是剧，clean 也救不了）
  /// ```
  /// 只做两件事：砍掉第一个【/[ 之后的装饰、去掉开头的 emoji/符号。
  /// **不做**「猜哪几个字是片名」——猜错会给整屏配错图，比没图更糟。
  static String _cleanTitle(String title) {
    var s = title;
    final cut = s.indexOf(RegExp(r'[【\[]'));
    if (cut > 0) s = s.substring(0, cut);
    s = s.replaceFirst(RegExp(r'^[^0-9A-Za-z\u4e00-\u9fa5]+'), '');
    return s.trim();
  }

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
  static Future<dynamic> _raw(String url, String referer, {String? ua}) {
    final done = Completer<dynamic>();
    _queue = _queue.then((_) async {
      try {
        done.complete(await _fetch(url, referer, ua: ua));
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
  static Future<dynamic> _rawDirect(String url, String referer, {String? ua}) =>
      _fetch(url, referer, ua: ua);

  static Future<dynamic> _fetch(String url, String referer,
      {String? ua}) async {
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
      if (ua != null) req.headers.set(HttpHeaders.userAgentHeader, ua);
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

  static Future<List?> _getJsonList(String url,
      {required String referer, String? ua}) async {
    final v = await _raw(url, referer, ua: ua);
    return v is List ? v : null;
  }

  static Future<Map?> _getJsonMap(String url,
      {required String referer, bool direct = false, String? ua}) async {
    final v = direct
        ? await _rawDirect(url, referer, ua: ua)
        : await _raw(url, referer, ua: ua);
    return v is Map ? v : null;
  }
}
