/// 豆瓣「片名 → 条目」本地索引（2026-11-28）。
///
/// ## 为什么要有这个文件
///
/// 豆瓣的**搜索**接口对同一出口 IP 极不友好：`rexxar/api/v2/search` 连续
/// 5~6 次就 403，封禁窗口 ≥ 10 分钟（真机 14:51 打满、14:55 仍 403）。
/// 首页 4 个板块 × 8 部 = 32 部，一次开屏必然打满 —— 之前整屏海报全空就是
/// 这么来的。补 `bid` Cookie、换 UA、换 Referer 都绕不过去（都是实测）。
///
/// 但 `movie.douban.com/j/search_subjects`（豆瓣「选剧集 / 选电影」页的列表
/// 接口）**完全不限流**：连打 39 次全 200，一次 200 条，带
/// `id / title / rate / cover`。同一 IP、同一时刻，search 403 而它 200。
///
/// 所以：列表接口批量建索引 → 落盘 → 片名匹配走本地，全程不碰 search。
/// 索引没有的（多是豆瓣根本没收录的土味短剧）再走 search，那才是要排队的。
///
/// ## 实测覆盖率（2026-11-28）
///
/// 索引 4360 条，采样采集站首页 80 部（剧集/电影/综艺/动漫各 20）：
/// **命中 35 部 = 44%**。未命中的是《庶女2026》《神手皇子》这类短剧网剧。
///
/// ## 成本
///
/// 39 个请求 / 约 4MB / 12 秒左右，**后台跑**，不挡首屏。每拉完一批就落盘，
/// 中途被杀也不白跑。7 天过期，过期后台重拉。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../../infra/trace.dart';
import 'douban_client.dart';

class DoubanIndex {
  DoubanIndex._();

  /// 归一化片名 → 条目。归一化规则跟 [DoubanClient] 一致（去标点、去「第N季」）。
  static final Map<String, DoubanItem> _m = <String, DoubanItem>{};

  static bool _loading = false;
  static bool _ready = false;
  static int _version = 0;

  /// 索引是否可用（有一批数据就算）。
  static bool get ready => _ready;

  /// 条目数，调试桥用。
  static int get size => _m.length;

  /// 每加一批就 +1，方便调用方判断"要不要重新查一遍"。
  static int get version => _version;

  /// (类型, tag) 组合。
  ///
  /// 2026-11-28 实测覆盖率（采集站首页 80 部采样）：
  /// · 14 组合 × 3 排序（4360 条）→ **44%**
  /// · 25 组合 × 2 排序 + 两页（9230 条）→ **55%**
  ///
  /// 没覆盖到的基本是豆瓣压根没收录的土味短剧（《庶女2026》《神手皇子》）。
  /// 再加 tag 也就是把欧美 B 片补进来，收益开始递减，请求数却翻倍，先停在这。
  static const List<(String, String)> _plans = <(String, String)>[
    ('tv', '热门'),
    ('tv', '美剧'),
    ('tv', '英剧'),
    ('tv', '韩剧'),
    ('tv', '日剧'),
    ('tv', '国产剧'),
    ('tv', '港剧'),
    ('tv', '日本动画'),
    ('tv', '综艺'),
    ('tv', '纪录片'),
    ('movie', '热门'),
    ('movie', '最新'),
    ('movie', '豆瓣高分'),
    ('movie', '冷门佳片'),
    ('movie', '华语'),
    ('movie', '欧美'),
    ('movie', '韩国'),
    ('movie', '日本'),
    ('movie', '动作'),
    ('movie', '喜剧'),
    ('movie', '爱情'),
    ('movie', '科幻'),
    ('movie', '悬疑'),
    ('movie', '恐怖'),
    ('movie', '治愈'),
  ];

  /// 排序：`recommend`（热门）和 `rank`（评分）给的是两个几乎不重叠的子集；
  /// `time`（最新）再拉一遍收益不大，砍掉省一半请求。
  static const List<String> _sorts = <String>['recommend', 'rank'];

  /// 每个组合翻两页（0 / 200）。第三页基本都是空的（实测 start=400 只剩 100 条，
  /// start=600 直接 0）。
  static const List<int> _pages = <int>[0, 200];

  /// 索引有效期。豆瓣条目本身变化很慢，7 天足够。
  static const Duration _ttl = Duration(days: 7);

  static const String _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  /// 建索引（幂等，可重复调用）。已有磁盘索引就直接读，过期才重拉。
  static Future<void> ensure() async {
    if (_loading || _ready) return;
    _loading = true;
    final sw = Stopwatch()..start();
    try {
      if (await _loadFromDisk()) {
        trace('dbidx.disk', 'n=${_m.length} ${sw.elapsedMilliseconds}ms');
        return;
      }
      await _build();
      trace('dbidx.build',
          'n=${_m.length} ${sw.elapsedMilliseconds}ms');
    } catch (e) {
      trace('dbidx.err', '$e');
    } finally {
      _loading = false;
    }
  }

  /// 片名 → 条目。精确（归一化后相等）优先，其次「包含」兜底。
  ///
  /// 不做评分/年份打分 —— 索引里的条目本来就是豆瓣的官方条目，片名能对上
  /// 基本就是同一部；打分反而会把《三体》和《三体2》搞混。年份只在
  /// 多个候选时用来挑（同名不同年）。
  static DoubanItem? lookup(String title, {int year = 0}) {
    if (_m.isEmpty) return null;
    final q = _norm(title);
    if (q.isEmpty) return null;
    final exact = _m[q];
    if (exact != null) return exact;

    // 包含兜底：只在「索引 key 被 q 完整包含」时接受（q 更长 = 采集站带了
    // 副标题）。反过来（q 更短）容易误伤，比如「三体」命中「三体2」。
    DoubanItem? best;
    var bestLen = 0;
    for (final e in _m.entries) {
      if (e.key.length < 2 || e.key.length <= bestLen) continue;
      if (q.contains(e.key)) {
        best = e.value;
        bestLen = e.key.length;
      }
    }
    return best;
  }

  // ---------------------------------------------------------------- 内部

  static String _norm(String s) => s
      .replaceAll(RegExp(r'[\[\]（）()·:：,，、\s]'), '')
      .replaceAll(RegExp(r'第[一二三四五六七八九十\d]+季'), '')
      .trim();

  static Future<File?> _file() async {
    try {
      final d = await getTemporaryDirectory();
      return File('${d.path}/dbidx.json');
    } catch (_) {
      return null;
    }
  }

  static Future<bool> _loadFromDisk() async {
    final f = await _file();
    if (f == null || !await f.exists()) return false;
    try {
      final js = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final at = DateTime.fromMillisecondsSinceEpoch((js['at'] as num).toInt());
      if (DateTime.now().difference(at) > _ttl) return false;
      final rows = js['rows'];
      if (rows is! List || rows.isEmpty) return false;
      for (final r in rows) {
        if (r is! List || r.length < 4) continue;
        final it = DoubanItem(
          id: '${r[0]}',
          title: '${r[1]}',
          kind: '${r[3]}',
          year: r.length > 4 ? (r[4] as num).toInt() : 0,
          poster: r.length > 5 ? '${r[5]}' : '',
          rate: r.length > 6 ? (r[6] as num).toDouble() : 0,
        );
        _m[_norm(it.title)] = it;
      }
      _ready = _m.isNotEmpty;
      _version++;
      return _ready;
    } catch (e) {
      trace('dbidx.read.err', '$e');
      return false;
    }
  }

  static Future<void> _build() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..userAgent = _ua
      ..autoUncompress = true
      ..maxConnectionsPerHost = 5;

    // 注意别写成「先把上百个 Future 全建出来再几个一批 wait」——那样所有请求
    // 从创建那刻就在排队，后面几批会等到 10s 超时。这里用 N 个 worker 抢活，
    // 每个 worker 串行跑自己那一列，天然就是池子。
    final jobs = <(String, String, String, int)>[
      for (final p in _plans)
        for (final sort in _sorts)
          for (final pg in _pages) (p.$1, p.$2, sort, pg),
    ];
    var next = 0;
    var done = 0;

    Future<void> worker() async {
      while (next < jobs.length) {
        final j = jobs[next++];
        await _pull(client, j.$1, j.$2, j.$3, j.$4);
        done++;
        if (done % 8 == 0 && _m.isNotEmpty) {
          // 每 8 个请求落一次盘：中途被杀也不白跑。
          _ready = true;
          _version++;
          await _save();
        }
      }
    }

    await Future.wait(<Future<void>>[
      for (var i = 0; i < 5; i++) worker(),
    ]);
    if (_m.isNotEmpty) {
      _ready = true;
      _version++;
      await _save();
    }
    client.close(force: true);
  }

  static Future<void> _pull(HttpClient client, String kind, String tag,
      String sort, int start) async {
    final url = 'https://movie.douban.com/j/search_subjects'
        '?type=$kind&tag=${Uri.encodeQueryComponent(tag)}'
        '&sort=$sort&page_limit=200&page_start=$start';
    try {
      final req = await client.getUrl(Uri.parse(url)).timeout(
            const Duration(seconds: 10),
          );
      req.headers.set('Referer', 'https://movie.douban.com/explore');
      req.headers.set('Accept', 'application/json, text/plain, */*');
      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) {
        trace('dbidx.http', '${res.statusCode} $kind/$tag/$sort');
        return;
      }
      final txt = await res.transform(utf8.decoder).join().timeout(
            const Duration(seconds: 10),
          );
      final js = jsonDecode(txt);
      final subs = (js is Map ? js['subjects'] : null);
      if (subs is! List) return;
      for (final s in subs) {
        if (s is! Map) continue;
        final title = '${s['title'] ?? ''}'.trim();
        final id = '${s['id'] ?? ''}'.trim();
        if (title.isEmpty || id.isEmpty) continue;
        final k = _norm(title);
        if (k.isEmpty || _m.containsKey(k)) continue;
        _m[k] = DoubanItem(
          id: id,
          title: title,
          kind: kind,
          poster: _poster('${s['cover'] ?? ''}'),
          rate: double.tryParse('${s['rate'] ?? ''}') ?? 0,
        );
      }
    } catch (e) {
      trace('dbidx.pull.err', '$kind/$tag/$sort $e');
    }
  }

  /// 列表接口给的封面是 `s_ratio_poster`（90px 宽的小图），换成同 id 的
  /// `m_ratio_poster`（中图，约 540×809）。实测同一 id 换规格照样 200。
  static String _poster(String cover) {
    final u = cover.trim();
    if (u.isEmpty) return '';
    return u.replaceFirst('/view/photo/s_ratio_poster/', '/view/photo/m_ratio_poster/');
  }

  static Future<void> _save() async {
    final f = await _file();
    if (f == null) return;
    try {
      final rows = <List<Object?>>[
        for (final it in _m.values)
          <Object?>[it.id, it.title, 0, it.kind, it.year, it.poster, it.rate],
      ];
      await f.writeAsString(jsonEncode(<String, Object?>{
        'at': DateTime.now().millisecondsSinceEpoch,
        'rows': rows,
      }));
    } catch (e) {
      trace('dbidx.save.err', '$e');
    }
  }
}
