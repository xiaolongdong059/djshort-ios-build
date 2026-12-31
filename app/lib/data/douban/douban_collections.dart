/// 剧场频道 → 豆瓣数据源的映射表（2026-12-05 按沃TV 补齐）。
///
/// ## 为什么从「集合」改成「tag 推荐」
///
/// 12-03 那版全用 `subject_collection/{id}`，实测**总量天花板极低**：
/// 国产剧 50 / 美剧 50 / 日剧 18 / 韩剧 27 / 动画 22 —— 这就是龙哥说的
/// 「视频数量不全」。而港剧/台剧/泰剧/英剧的集合 id **全部 404**。
///
/// 12-05 找到豆瓣分类页真正用的接口：
///
/// ```
/// GET m.douban.com/rexxar/api/v2/{tv|movie}/recommend
///     ?tags=<tag>&sort=U|T|S&start=0&count=20
/// ```
///
/// 实测每个 tag 都是 **total=500**，且 `sort=U` 是热度、`T` 是最新、`S` 是评分
/// —— 正好对上龙哥的「最热门 / 最新」。
///
/// | tag | total | tag | total |
/// |---|---|---|---|
/// | 国产剧 | 500 | 美国 | 500 |
/// | 美剧 | 500 | 欧洲 | 500 |
/// | 英剧 | 500 | 日本 | 500 |
/// | 韩剧 | 500 | 动作 | 501 |
/// | 日剧 | 500 | 喜剧 | 501 |
/// | 港剧 | 500 | 日本动画 | 500 |
/// | 台剧 | 500 | 国产动画 | 500 |
/// | 泰剧 | 500 | 综艺 | 500 |
/// | 纪录片 | 500 | 高分(movie_top250) | 250 |
///
/// 不适用的 tag（`大陆综艺` / `港台综艺` / `日韩综艺` / `欧美电影`）实测 0~1 条，
/// 已经换成上面这批能出量的。
library;

/// chip 的数据源类型。
enum ChannelSource {
  /// 豆瓣 `recent_hot`（近期热门，走 category 参数）。
  recentHot,

  /// 豆瓣 `subject_collection/{id}`（主题集合，量小但精）。
  collection,

  /// 豆瓣 `{tv|movie}/recommend?tags=`（2026-12-05 新增，量大可翻页）。
  tagRecommend,

  /// 红果（短剧频道专用，不碰豆瓣）。
  hongguo,
}

class ChipSpec {
  const ChipSpec({
    required this.label,
    required this.source,
    this.value = '',
    this.category = '',
    this.kind = 'tv',
    this.tag = '',
    this.sort = 'U',
    this.hongguoTab = 0,
  });

  /// chip 显示文案。
  final String label;

  final ChannelSource source;

  /// `collection` 的集合 id。
  final String value;

  /// `recentHot` 的 category（`tv` / `movie`）。
  final String category;

  /// `tagRecommend` 的条目类型：`tv` / `movie`。
  final String kind;

  /// `tagRecommend` 的标签（豆瓣 tag 原文，如 `国产剧`）。
  final String tag;

  /// 排序：`U` 热度（默认，对齐沃TV）/ `T` 最新 / `S` 评分。
  final String sort;

  /// `hongguo` 的内部档位：0 真人剧 / 1 漫剧 / 2 排行榜。
  final int hongguoTab;
}

class ChannelSpec {
  const ChannelSpec({
    required this.label,
    required this.horizontal,
    required this.chips,
  });

  /// 顶部 tab 文案。
  final String label;

  /// 卡片形态：true = 2 列横图（16:9 + 标题）；false = 2 列竖版海报 + 热度。
  final bool horizontal;

  final List<ChipSpec> chips;
}

/// 五个频道的完整定义。顺序 = 顶部 tab 顺序。
///
/// 2026-12-05（龙哥）：**短剧挪到最后，剧集优先** —— 短剧只在红果源下有数据，
/// 放第一个反而让大多数人一进来看到空/无关内容。
const List<ChannelSpec> kTheaterChannels = <ChannelSpec>[
  ChannelSpec(
    label: '剧集',
    horizontal: true,
    chips: <ChipSpec>[
      ChipSpec(
          label: '近期热门', source: ChannelSource.recentHot, category: 'tv'),
      ChipSpec(
          label: '国产剧',
          source: ChannelSource.tagRecommend,
          kind: 'tv',
          tag: '国产剧'),
      ChipSpec(
          label: '美剧',
          source: ChannelSource.tagRecommend,
          kind: 'tv',
          tag: '美剧'),
      ChipSpec(
          label: '英剧',
          source: ChannelSource.tagRecommend,
          kind: 'tv',
          tag: '英剧'),
      ChipSpec(
          label: '韩剧',
          source: ChannelSource.tagRecommend,
          kind: 'tv',
          tag: '韩剧'),
      ChipSpec(
          label: '日剧',
          source: ChannelSource.tagRecommend,
          kind: 'tv',
          tag: '日剧'),
      ChipSpec(
          label: '港剧',
          source: ChannelSource.tagRecommend,
          kind: 'tv',
          tag: '港剧'),
      ChipSpec(
          label: '台剧',
          source: ChannelSource.tagRecommend,
          kind: 'tv',
          tag: '台剧'),
      ChipSpec(
          label: '泰剧',
          source: ChannelSource.tagRecommend,
          kind: 'tv',
          tag: '泰剧'),
    ],
  ),
  ChannelSpec(
    label: '电影',
    horizontal: true,
    chips: <ChipSpec>[
      ChipSpec(
          label: '近期热门',
          source: ChannelSource.collection,
          value: 'movie_showing'),
      ChipSpec(
          label: '国产电影',
          source: ChannelSource.tagRecommend,
          kind: 'movie',
          tag: '国产电影'),
      ChipSpec(
          label: '美国',
          source: ChannelSource.tagRecommend,
          kind: 'movie',
          tag: '美国'),
      ChipSpec(
          label: '日本',
          source: ChannelSource.tagRecommend,
          kind: 'movie',
          tag: '日本'),
      ChipSpec(
          label: '欧洲',
          source: ChannelSource.tagRecommend,
          kind: 'movie',
          tag: '欧洲'),
      ChipSpec(
          label: '动作',
          source: ChannelSource.tagRecommend,
          kind: 'movie',
          tag: '动作'),
      ChipSpec(
          label: '喜剧',
          source: ChannelSource.tagRecommend,
          kind: 'movie',
          tag: '喜剧'),
      ChipSpec(
          label: '豆瓣高分',
          source: ChannelSource.collection,
          value: 'movie_top250'),
    ],
  ),
  ChannelSpec(
    label: '动漫',
    horizontal: true,
    chips: <ChipSpec>[
      // 2026-12-06 龙哥：动漫下「热门」排最前，然后国产，最后日本。
      ChipSpec(
          label: '热门动画',
          source: ChannelSource.collection,
          value: 'tv_animation'),
      ChipSpec(
          label: '国产动画',
          source: ChannelSource.tagRecommend,
          kind: 'tv',
          tag: '国产动画'),
      ChipSpec(
          label: '日本动画',
          source: ChannelSource.tagRecommend,
          kind: 'tv',
          tag: '日本动画'),
    ],
  ),
  ChannelSpec(
    label: '综艺',
    horizontal: true,
    chips: <ChipSpec>[
      ChipSpec(
          label: '热门综艺',
          source: ChannelSource.collection,
          value: 'tv_variety_show'),
      ChipSpec(
          label: '综艺',
          source: ChannelSource.tagRecommend,
          kind: 'tv',
          tag: '综艺'),
      ChipSpec(
          label: '纪录片',
          source: ChannelSource.tagRecommend,
          kind: 'tv',
          tag: '纪录片'),
    ],
  ),
  ChannelSpec(
    label: '短剧',
    horizontal: false,
    chips: <ChipSpec>[
      ChipSpec(label: '真人剧', source: ChannelSource.hongguo, hongguoTab: 0),
      ChipSpec(label: '漫剧', source: ChannelSource.hongguo, hongguoTab: 1),
      ChipSpec(label: '排行榜', source: ChannelSource.hongguo, hongguoTab: 2),
    ],
  ),
];
