/// T142 · 红果（hg）详情页的纯逻辑与常量。
///
/// 只放能被单测直接覆盖的判定：源分流、区块顺序、标签/人物拆分、
/// 收藏量读取、标题截断、降级常量。页面渲染在 `hg_detail_page.dart`。
library;

/// T140 §2.2 从顶到底的区块顺序（红果详情页唯一事实来源）。
enum HgDetailSection {
  appBar,
  hero,
  stats,
  basicInfo,
  people,
  reviewsHeader,
  ratingCard,
  reviewCards,
  relatedWorks,
  recommend,
  writeReview,
}

/// 顺序常量：改顺序必须同时改这里与页面，单测会拦住。
const List<HgDetailSection> hgDetailSectionOrder = <HgDetailSection>[
  HgDetailSection.appBar,
  HgDetailSection.hero,
  HgDetailSection.stats,
  HgDetailSection.basicInfo,
  HgDetailSection.people,
  HgDetailSection.reviewsHeader,
  HgDetailSection.ratingCard,
  HgDetailSection.reviewCards,
  HgDetailSection.relatedWorks,
  HgDetailSection.recommend,
  HgDetailSection.writeReview,
];

/// 本单实际渲染的区块（降级后）。
///
/// 缺失数据、无接口的区块**不渲染**（T142「宁可少区块，不许假数据」）：
/// 剧评头 / 剧评横滑卡 / 写剧评（无剧评接口）、相关作品（本机 detail 的
/// `novel` 恒为空，无独立相关作品接口）。
const Set<HgDetailSection> hgDetailRenderedSections = <HgDetailSection>{
  HgDetailSection.appBar,
  HgDetailSection.hero,
  HgDetailSection.stats,
  HgDetailSection.basicInfo,
  HgDetailSection.people,
  HgDetailSection.ratingCard,
  HgDetailSection.recommend,
};

/// 红果详情页**删除项**（T142 改造三）：播放源 / 下载 / 投屏 / 选集。
/// 新 widget 里没有这些区块；单测断言它们不在顺序表里。
const Set<String> hgDetailRemovedFeatures = <String>{
  '播放源',
  '下载',
  '投屏',
  '选集',
};

/// 入口分流：只有红果源（`SourceStore.hg`）走「直接开播 + 二级详情页」。
/// 网盘 / 黄果 / 影视一律 false → 原调用链（push DetailPage）原样执行。
bool hgUsesDirectPlayer(String currentSource) => currentSource == 'hg';

/// 题材标签 → 搜索词（点标签进搜索，T140 §2.1-5）。
String hgTagSearchQuery(String tag) => tag.trim();

/// 收藏量（`catalog_meta.favorite`，只在本机 hg 元数据里出现）。
/// 字段缺失或 <=0 返回 null → 三格里不画该格（不编造 0）。
int? hgFavoriteCountOf(Map<String, dynamic> raw) {
  final v = raw['favoriteCount'];
  if (v is! num) return null;
  final n = v.toInt();
  return n > 0 ? n : null;
}

/// 题材标签：detail 原始 map 的 `tags`，最多 4 颗（T140 §2.2）。
List<String> hgTagsOf(Map<String, dynamic> raw, {int max = 4}) {
  final t = raw['tags'];
  if (t is! List) return const <String>[];
  return t
      .map((e) => '$e'.trim())
      .where((e) => e.isNotEmpty)
      .take(max)
      .toList();
}

/// 人物串拆分：`ac` / `d` 是空格分隔的人名（红果 meta）。
List<String> hgPeopleOf(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return const <String>[];
  return s
      .split(RegExp(r'[\s,，、/]+'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
}

/// 顶栏滚动后的单行标题：先按 rune 预截断，Widget 再用 ellipsis 兜底。
String hgEllipsizeTitle(String title, {int maxRunes = 14}) {
  final r = title.runes.toList();
  if (r.length <= maxRunes) return title;
  return '${String.fromCharCodes(r.take(maxRunes))}…';
}

/// 简介折叠态 2 行 / 展开态 7 行（T140 §2.1-5，原地展开）。
const int hgBriefCollapsedLines = 2;
const int hgBriefExpandedLines = 7;

/// 收藏态切换（纯逻辑）：与 FavStore 的「点一次切一次」同口径。
bool hgNextFavoriteState(bool current) => !current;

/// 评分是否可展示（本地 meta 无 rating 字段，stars 恒 0 = 暂无评分）。
bool hgHasRating(double stars) => stars > 0;

/// 三格数据中收藏量是否成格。
bool hgShowFavoriteCell(int? favoriteCount) =>
    favoriteCount != null && favoriteCount > 0;

/// 把数字收藏量格式化成红果那种「24.1万」文案。
String hgFormatCount(int n) {
  if (n >= 100000000) {
    final v = n / 100000000;
    return '${v.toStringAsFixed(v >= 100 ? 0 : 1)}亿';
  }
  if (n >= 10000) {
    final v = n / 10000;
    return '${v.toStringAsFixed(v >= 100 ? 0 : 1)}万';
  }
  return '$n';
}
