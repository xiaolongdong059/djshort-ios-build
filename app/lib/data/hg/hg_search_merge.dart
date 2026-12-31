// T139 · 线上搜索的纯逻辑（M1 归一化 / M2 翻页判据 / M4 分季补齐 / M5 详情合并）。
//
// 这里不碰网络、不碰 Flutter widget。凡是「能纯逻辑化」的判断都放这里，
// 单测直接吃；local_source / search_page 只做调用与 IO。
library;

import '../../domain/models/vod.dart';

/// 查询归一化：NFKC 等价的小写 + 去空白 / 标点（与旧 `LocalSource._norm` 一致）。
///
/// T134 实测：带标点「大乾毒士，千古第三阳谋！」探针 p1 只 1 个视频；
/// 剥标点后 p1 回 3 个视频，与 App trace n=3 一致。带标点 / 不带标点必须
/// 落到同一个 k（M1 回归项）。
String normalizeSearchKeyword(String raw) =>
    raw.toLowerCase().replaceAll(RegExp(r'[\s\p{P}]', unicode: true), '');

// ───────────────────────── M4 · 季号解析 ─────────────────────────

final RegExp _seasonRe =
    RegExp(r'第\s*([零〇一二两三四五六七八九十百0-9]+)\s*([季部期])');

/// B15：标题末尾的裸季号（无「季/部」）：「大乾毒士，千古第三阳谋！十二」。
///
/// 只在标点/空白之后匹配，避免把「第三阳谋」这类剧名里的数字当成季号。
/// `第十二` 也吃；数字仍交给 [parseSeasonNumber] 解析（十二=12）。
final RegExp _bareSeasonRe = RegExp(
  r'(?:^|[\s\p{P}])((?:第)?([零〇一二两三四五六七八九十百]+))$',
  unicode: true,
);

/// 一个标题里拆出来的季号信息。
class SeasonTitle {
  const SeasonTitle({
    required this.base,
    required this.baseRaw,
    required this.season,
    required this.unit,
    required this.hasSeason,
    required this.matched,
  });

  /// 去掉季号并归一化后的 base（分组键）。
  final String base;

  /// 去掉季号但保留原标点的 base（只用于显示/调试）。
  final String baseRaw;

  /// 季号；无季号时按方案视为第 1 季。
  final int season;

  /// `季` / `部`；无季号时为空串。
  final String unit;

  final bool hasSeason;

  /// 命中的原文（如「第三季」）。
  final String matched;
}

String _titleOf(Map<String, dynamic> card) =>
    '${card['name'] ?? card['title'] ?? ''}';

/// 数字 / 中文数字 → int（支持 零〇一二两三四五六七八九十百）。
int parseSeasonNumber(String text) {
  final plain = int.tryParse(text);
  if (plain != null) return plain;
  const digits = <String, int>{
    '零': 0,
    '〇': 0,
    '一': 1,
    '二': 2,
    '两': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };
  var total = 0;
  var number = 0;
  for (final ch in text.split('')) {
    if (ch == '百') {
      total += (number == 0 ? 1 : number) * 100;
      number = 0;
    } else if (ch == '十') {
      total += (number == 0 ? 1 : number) * 10;
      number = 0;
    } else if (digits.containsKey(ch)) {
      number = digits[ch]!;
    }
  }
  return total + number;
}

/// 拆标题：`大乾毒士，千古第三阳谋！第四季` → base=`大乾毒士千古第三阳谋`、
/// season=4、unit=`季`。没有季号时 season=1、hasSeason=false。
SeasonTitle parseSeasonTitle(String title) {
  final matches = _seasonRe.allMatches(title).toList();
  if (matches.isEmpty) {
    // 2026-12-28：「烬九州二十六季」这种省了「第」字的写法（官方数据里真有）。
    // 标题末尾 <数字><季/部/期>，且基名非空、季号 > 1 才算。
    final noDi =
        RegExp(r'([零〇一二两三四五六七八九十百0-9]+)\s*([季部期])\s*$')
            .firstMatch(title);
    if (noDi != null) {
      final rawBase = title.substring(0, noDi.start).trim();
      var season = parseSeasonNumber(noDi.group(1) ?? '');
      if (season <= 0) season = 1;
      if (rawBase.isNotEmpty && season > 1) {
        return SeasonTitle(
          base: normalizeSearchKeyword(rawBase),
          baseRaw: rawBase,
          season: season,
          unit: noDi.group(2) ?? '季',
          hasSeason: true,
          matched: noDi.group(0) ?? '',
        );
      }
    }
    // B15：没有「第N季/部」时，再看标题末尾有没有裸季号。
    final bare = _bareSeasonRe.firstMatch(title);
    if (bare != null) {
      final suffix = bare.group(1) ?? '';
      final numText = bare.group(2) ?? '';
      final rawBase = title.substring(0, bare.end - suffix.length).trim();
      var season = parseSeasonNumber(numText);
      if (season <= 0) season = 1;
      if (rawBase.isNotEmpty) {
        return SeasonTitle(
          base: normalizeSearchKeyword(rawBase),
          baseRaw: rawBase,
          season: season,
          // 没有单位字，按「季」归组（短剧/漫剧的通行写法）。
          unit: '季',
          hasSeason: true,
          matched: suffix,
        );
      }
    }
    return SeasonTitle(
      base: normalizeSearchKeyword(title),
      baseRaw: title.trim(),
      season: 1,
      unit: '',
      hasSeason: false,
      matched: '',
    );
  }
  final m = matches.last;
  final rawBase = (title.substring(0, m.start) + title.substring(m.end)).trim();
  var season = parseSeasonNumber(m.group(1) ?? '1');
  if (season <= 0) season = 1;
  return SeasonTitle(
    base: normalizeSearchKeyword(rawBase),
    baseRaw: rawBase,
    season: season,
    unit: m.group(2) ?? '',
    hasSeason: true,
    matched: m.group(0) ?? '',
  );
}

/// 关键词本身带不带季号（M4：带季号的词直接搜，不触发补齐）。
bool keywordHasSeason(String keyword) => parseSeasonTitle(keyword).hasSeason;

class SeasonEntry {
  SeasonEntry(this.card, this.title);

  final Map<String, dynamic> card;
  final SeasonTitle title;
}

class SeasonGroup {
  SeasonGroup(this.base, this.unit);

  final String base;
  final String unit;
  final List<SeasonEntry> entries = <SeasonEntry>[];

  Set<int> get seasons => entries.map((e) => e.title.season).toSet();

  int get maxSeason =>
      seasons.isEmpty ? 0 : seasons.reduce((a, b) => a > b ? a : b);

  int get knownCount => seasons.length;

  /// 只处理「已知季数 ≥2 且 已知 < 最大季」的组（单季剧不补）。
  bool get needsFill => knownCount >= 2 && knownCount < maxSeason;
}

/// 分组：base 相同 + 单位相同 → 一个系列；无季号的条目归入该 base 的
/// 「季」组（没有季组就归「部」组，再没有就单独成组）并视为第 1 季。
List<SeasonGroup> groupBySeason(List<Map<String, dynamic>> cards) {
  final groups = <String, SeasonGroup>{};
  final order = <SeasonGroup>[];
  final unitless = <SeasonEntry>[];

  SeasonGroup obtain(String base, String unit) {
    final key = '$base\u0000$unit';
    final hit = groups[key];
    if (hit != null) return hit;
    final created = SeasonGroup(base, unit);
    groups[key] = created;
    order.add(created);
    return created;
  }

  for (final card in cards) {
    final title = parseSeasonTitle(_titleOf(card));
    final entry = SeasonEntry(card, title);
    if (title.base.isEmpty) continue;
    if (!title.hasSeason) {
      unitless.add(entry);
      continue;
    }
    obtain(title.base, title.unit).entries.add(entry);
  }
  for (final entry in unitless) {
    final base = entry.title.base;
    final g = groups['$base\u0000季'] ??
        groups['$base\u0000部'] ??
        groups['$base\u0000期'];
    if (g != null) {
      g.entries.add(entry);
    } else {
      obtain(base, '').entries.add(entry);
    }
  }
  return order.where((g) => g.entries.isNotEmpty).toList();
}

String _cnNumber(int n) {
  const digits = <String>['零', '一', '二', '三', '四', '五', '六', '七', '八', '九'];
  if (n <= 0) return '$n';
  if (n < 10) return digits[n];
  if (n < 20) return '十${n % 10 == 0 ? '' : digits[n % 10]}';
  if (n < 100) {
    final tens = n ~/ 10;
    final ones = n % 10;
    return '${digits[tens]}十${ones == 0 ? '' : digits[ones]}';
  }
  final hundreds = n ~/ 100;
  final rem = n % 100;
  if (rem == 0) return '${digits[hundreds]}百';
  if (rem < 10) return '${digits[hundreds]}百零${digits[rem]}';
  final tens = rem ~/ 10;
  final ones = rem % 10;
  return '${digits[hundreds]}百${digits[tens]}十${ones == 0 ? '' : digits[ones]}';
}

/// 缺哪季的候选词：「剧名+第N季」「剧名+第N部」，数字 / 中文两种写法。
/// 先按已知季的写法偏好，再补另一种写法与另一种单位。
List<String> seasonCandidates({
  required String base,
  required int season,
  required String unit,
  bool preferChinese = true,
  bool includeOtherUnit = true,
}) {
  final cn = _cnNumber(season);
  final arabic = '$season';
  final units = <String>[unit];
  if (includeOtherUnit) {
    final other = unit == '季' ? '部' : '季';
    if (!units.contains(other)) units.add(other);
  }
  final out = <String>[];
  void add(String u, String num) {
    final c = '$base第$num$u';
    if (!out.contains(c)) out.add(c);
  }

  final first = preferChinese ? cn : arabic;
  final second = preferChinese ? arabic : cn;
  for (final u in units) {
    add(u, first);
    add(u, second);
  }
  return out;
}

class SeasonFillPlan {
  SeasonFillPlan({
    required this.base,
    required this.unit,
    required this.missing,
    required this.candidates,
  });

  final String base;
  final String unit;
  final List<int> missing;
  final List<String> candidates;
}

bool _preferChinese(SeasonGroup g) {
  var cn = 0;
  var ar = 0;
  for (final e in g.entries) {
    if (!e.title.hasSeason) continue;
    if (RegExp(r'[0-9]').hasMatch(e.title.matched)) {
      ar++;
    } else {
      cn++;
    }
  }
  return cn >= ar;
}

/// 按当前结果算出补季计划；总候选词不超过 [maxQueries]（预算）。
List<SeasonFillPlan> planSeasonFill(
  List<Map<String, dynamic>> cards, {
  int maxQueries = 10,
}) {
  final plans = <SeasonFillPlan>[];
  var budget = maxQueries;
  for (final g in groupBySeason(cards)) {
    if (!g.needsFill || budget <= 0) continue;
    final known = g.seasons;
    final missing = <int>[
      for (var n = 1; n <= g.maxSeason; n++)
        if (!known.contains(n)) n,
    ];
    if (missing.isEmpty) continue;
    final preferChinese = _preferChinese(g);
    final unit = g.unit.isEmpty ? '季' : g.unit;
    final candidates = <String>[];
    for (final n in missing) {
      for (final c in seasonCandidates(
        base: g.base,
        season: n,
        unit: unit,
        preferChinese: preferChinese,
      )) {
        if (!candidates.contains(c)) candidates.add(c);
      }
    }
    final take =
        candidates.length <= budget ? candidates : candidates.sublist(0, budget);
    budget -= take.length;
    plans.add(SeasonFillPlan(
      base: g.base,
      unit: unit,
      missing: missing,
      candidates: take,
    ));
  }
  return plans;
}

/// 同一个系列内按季号升序重排（其它卡位置不动）。
List<Map<String, dynamic>> sortCardsBySeason(List<Map<String, dynamic>> items) {
  final out = List<Map<String, dynamic>>.from(items);
  final indexOf = <Map<String, dynamic>, int>{};
  for (var i = 0; i < out.length; i++) {
    indexOf[out[i]] = i;
  }
  for (final g in groupBySeason(out)) {
    final slots = <int>[];
    for (final e in g.entries) {
      final idx = indexOf[e.card];
      if (idx != null) slots.add(idx);
    }
    if (slots.length < 2) continue;
    slots.sort();
    final sorted = List<SeasonEntry>.from(g.entries)
      ..sort((a, b) => a.title.season.compareTo(b.title.season));
    for (var i = 0; i < slots.length; i++) {
      out[slots[i]] = sorted[i].card;
    }
  }
  return out;
}

/// VodCard 版本的季号升序重排（UI 用）。
List<VodCard> sortVodCardsBySeason(List<VodCard> items) {
  final wrapped = <Map<String, dynamic>>[
    for (final v in items) <String, dynamic>{'name': v.name, 'v': v},
  ];
  final sorted = sortCardsBySeason(wrapped);
  return <VodCard>[for (final m in sorted) m['v'] as VodCard];
}

/// 2026-12-28：搜索结果里「搜索词对应的那个系列」按季号 1→最新 连续排在最前，
/// 其它短剧全部挪到系列后面（不插在系列中间）。
///
/// 主系列判定：卡片 [SeasonTitle.base] 与搜索词 base 互相包含，且同 base
/// 出现 ≥2 次；多个候选取出现次数最多的（并列取先出现的）。
/// 找不到明确的多季系列 → 原样返回（不动其它搜索词的顺序）。
///
/// 季号优先取卡片里的 `seasonIndex`（官方系列行给的真实季号），没有就按
/// 标题的「第N季」解析；无季号的按第 1 季（系列第一部常不写「第一季」）。
List<Map<String, dynamic>> orderBySeasonForQuery(
  List<Map<String, dynamic>> cards,
  String query,
) {
  if (cards.length < 2) return cards;
  final q = normalizeSearchKeyword(query);
  if (q.isEmpty) return cards;
  final qBase = parseSeasonTitle(query).base;
  final titles = <Map<String, dynamic>, SeasonTitle>{
    for (final c in cards)
      c: parseSeasonTitle('${c['name'] ?? c['title'] ?? ''}'),
  };
  final count = <String, int>{};
  for (final c in cards) {
    final b = titles[c]!.base;
    if (b.isEmpty) continue;
    if (b == qBase || b.contains(qBase) || qBase.contains(b)) {
      count[b] = (count[b] ?? 0) + 1;
    }
  }
  String? mainBase;
  var best = 1;
  for (final c in cards) {
    final b = titles[c]!.base;
    final n = count[b] ?? 0;
    if (n > best) {
      best = n;
      mainBase = b;
    }
  }
  if (mainBase == null) return cards;
  final series = <Map<String, dynamic>>[];
  final rest = <Map<String, dynamic>>[];
  for (final c in cards) {
    if (titles[c]!.base == mainBase) {
      series.add(c);
    } else {
      rest.add(c);
    }
  }
  int seasonOf(Map<String, dynamic> c) =>
      (c['seasonIndex'] as num?)?.toInt() ?? titles[c]!.season;
  // 同一季只留一张：内置目录里可能残留旧系列组的同季条目（同名不同 id，
  // 例如《烬九州》旧组第 1 季），优先留非「本地」来源的卡（在线系列行
  // 才是官方最新组）。
  final dedup = <int, Map<String, dynamic>>{};
  for (final c in series) {
    final n = seasonOf(c);
    final cur = dedup[n];
    if (cur == null) {
      dedup[n] = c;
      continue;
    }
    final curLocal = '${cur['source'] ?? ''}' == '本地';
    final newLocal = '${c['source'] ?? ''}' == '本地';
    if (curLocal && !newLocal) dedup[n] = c;
  }
  final seriesOut = dedup.values.toList()
    ..sort((a, b) {
      final d = seasonOf(a).compareTo(seasonOf(b));
      if (d != 0) return d;
      return '${a['name'] ?? ''}'.compareTo('${b['name'] ?? ''}');
    });
  return <Map<String, dynamic>>[...seriesOut, ...rest];
}

/// [orderBySeasonForQuery] 的 VodCard 版本（搜索结果页 UI 用）。
List<VodCard> orderVodCardsBySeasonForQuery(
  List<VodCard> items,
  String query,
) {
  if (items.length < 2) return items;
  final wrapped = <Map<String, dynamic>>[
    for (final v in items)
      <String, dynamic>{'name': v.name, 'source': v.source, 'v': v},
  ];
  final ordered = orderBySeasonForQuery(wrapped, query);
  return <VodCard>[for (final m in ordered) m['v'] as VodCard];
}

// ───────────────────────── M2 · 合并 / 翻页判据 ─────────────────────────

/// 按 key 去重合并（保持 base 在前、more 在后）。
List<T> mergeByKey<T>(
  List<T> base,
  List<T> more,
  Object? Function(T) keyOf,
) {
  final seen = <Object?>{};
  final out = <T>[];
  for (final e in <T>[...base, ...more]) {
    if (seen.add(keyOf(e))) out.add(e);
  }
  return out;
}

/// 翻页停止判据：`has_more=false` / 拿不到 next / 到上限（默认 16 页）都停。
bool shouldContinuePaging({
  required int pagesLoaded,
  required bool hasMore,
  required int nextOffset,
  int maxPages = 16,
}) =>
    hasMore && nextOffset > 0 && pagesLoaded < maxPages;

/// B13：翻页触发判据（滚动监听 + 内容变化后的 post-frame 检查共用）。
///
/// 旧实现只挂在 `ScrollController` 监听上：滑到底触发一次后，即便
/// `has_more` 仍为 true，只要内容追加后没有新的滚动事件，就不会再取下一页；
/// 列表短于视口时更是永远没有滚动事件。这里把「是否该续页」抽成纯函数：
/// 距底 ≤ [threshold]（或列表还没填满视口）就取。
bool shouldAutoLoadMore({
  required double pixels,
  required double maxScrollExtent,
  required bool hasMore,
  required bool loadingMore,
  required int pagesLoaded,
  required int nextOffset,
  int maxPages = 16,
  double threshold = 400,
}) {
  if (loadingMore ||
      !shouldContinuePaging(
        pagesLoaded: pagesLoaded,
        hasMore: hasMore,
        nextOffset: nextOffset,
        maxPages: maxPages,
      )) {
    return false;
  }
  if (maxScrollExtent <= 0) return true;
  return pixels >= maxScrollExtent - threshold;
}

// ───────────────────────── M5 · 详情合并 ─────────────────────────

/// 把批量详情结果并进一张卡：只补非空字段；详情失败/为空时原卡不动
/// （保证「修不好时不显示简介」）。集数只写进 remark，且只在卡上还是
/// 空 / 「需补全」时覆盖。
VodCard mergeDetailIntoVodCard(VodCard cur, Map<String, dynamic>? detail) {
  if (detail == null) return cur;
  final brief = '${detail['brief'] ?? ''}'.trim();
  final tags =
      (detail['tags'] as List?)?.map((e) => '$e').toList() ?? const <String>[];
  final actors =
      (detail['actors'] as List?)?.map((e) => '$e').toList() ?? const <String>[];
  final ep = int.tryParse('${detail['ep'] ?? ''}') ?? 0;
  final cover = '${detail['cover'] ?? ''}'.trim();
  final remarkIn = '${detail['remark'] ?? ''}'.trim();
  final hasAny = brief.isNotEmpty ||
      tags.isNotEmpty ||
      actors.isNotEmpty ||
      ep > 0 ||
      cover.isNotEmpty ||
      remarkIn.isNotEmpty;
  if (!hasAny) return cur;

  var remark = cur.remark;
  if (remark.isEmpty || remark == '需补全') {
    if (remarkIn.isNotEmpty) {
      remark = remarkIn;
    } else if (ep > 0) {
      remark = '全$ep集';
    }
  }
  return VodCard(
    id: cur.id,
    name: cur.name,
    cover: cur.cover.isEmpty && cover.isNotEmpty ? cover : cur.cover,
    brief: brief.isEmpty ? cur.brief : brief,
    remark: remark,
    year: cur.year,
    area: cur.area,
    actor: actors.isEmpty ? cur.actor : actors.join(' '),
    director: cur.director,
    stars: cur.stars,
    clazz: cur.clazz,
    cate: cur.cate,
    heat: cur.heat,
    heatNum: cur.heatNum,
    like: cur.like,
    ctype: cur.ctype,
    badge: cur.badge,
    tags: tags.isEmpty ? cur.tags : tags,
    source: cur.source,
  );
}

/// 搜索卡元信息行（M5：集数 / 来源一起显示在一行）。
String searchItemMeta(VodCard vod) {
  final cate = vod.cate.isNotEmpty ? vod.cate : vod.clazz;
  final parts = <String>[
    if (vod.year > 0) '${vod.year}',
    if (cate.isNotEmpty) cate,
    if (vod.area.isNotEmpty) vod.area,
    if (vod.remark.isNotEmpty) vod.remark,
    if (vod.source.isNotEmpty) vod.source,
  ];
  return parts.join('/');
}
