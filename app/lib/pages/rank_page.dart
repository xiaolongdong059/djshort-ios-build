import '../xpg/pages/rank_page.dart' as xpg;
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../data/net/api.dart';
import '../domain/util/text_clean.dart';
import '../presentation/common/ui_metrics.dart';
import '../data/net/source_store.dart';
import '../app/ui_family.dart';
import '../infra/trace.dart';
import '../domain/models/vod.dart';
import '../theme/app_theme.dart';
import '../widgets/error_view.dart';
import 'detail_page.dart';
import 'hg_detail_logic.dart';
import 'hg_entry.dart';

/// 排行榜 —— 底部导航第 2 项（红果「剧场-排行榜」页 1:1，v6）
///
/// v6（2026-11-24 红果真机 com.phoenix.read 逐像素重测）：
/// - 头图：绿渐变 207dp→收起 134dp（相对缩放），返回键 24×24@(20,51.3)、
///   分享 24×24@(366.7,51.3)、标题 26sp@(16,93.3)→收起居中 20sp、副标题 13sp@(16,130.3) 淡出。
/// - 类型行（全部/系列剧/漫剧/真人剧/AI剧/角色，16sp/22dp）在绿底内、收起上移到 y=103。
/// - 榜单行：5 榜横向滚动 + 最右侧固定「分类」下拉胶囊（chips 70×30、内边距 14/5、间距 6）。
/// - 内容：白色一体面板（顶部圆角），项无独立卡片、白底无分隔线。
class RankPage extends StatefulWidget {
  const RankPage({super.key, this.onBack});
  final VoidCallback? onBack;

  @override
  State<RankPage> createState() => _RankPageState();
}

/// 榜单行 tab → 首页 tagId（后端 TAG_MAP）。
/// 9 榜顺序照红果协议夹具实测（Codex #676 挖自 short-rank-actors.json）。
const _hgRankTabs = [
  (label: '推荐榜', tagId: 111),
  (label: '热播榜', tagId: 108),
  (label: '臻果榜', tagId: 106),
  (label: '预约榜', tagId: 113),
  (label: '新剧榜', tagId: 109),
  (label: '热搜榜', tagId: 107),
  (label: '追更榜', tagId: 110),
  (label: '必看榜', tagId: 112),
  (label: '收藏榜', tagId: 114),
];

/// 黄果没有真正的榜单体系（只有 cate 24 短剧 / 25 漫剧），
/// 但上游支持 `sort=hot|new` 两种排序、各 90 页。
///
/// 2026-11-26：从 2 个榜扩到 7 个 —— 用「排序 × 页码错开」造出不同名次，
/// 全部映射在 `HySource._rankRoute` 里。以前只有短剧/漫剧两榜，
/// 用户看到的剧场页等于只有一张表。
const _hyRankTabs = [
  (label: '短剧榜', tagId: 24), // hot p1
  (label: '漫剧榜', tagId: 25), // cate25 hot p1
  (label: '新剧榜', tagId: 111), // new p1
  (label: '精选榜', tagId: 106), // hot p4
  (label: '口碑榜', tagId: 113), // new p4
  (label: '宝藏榜', tagId: 107), // hot p7
  (label: '飙升榜', tagId: 110), // new p7
  // 2026-12-27（龙哥「榜单太少，展示的全一点」）：接上游官方真榜 3 个
  // （`/api/ranks/:type`，20 部带名次/指数）+ 专题合集 9 个（`/api/topics/:slug`，可翻页）。
  (label: '热力榜', tagId: 201), // /api/ranks/hot
  (label: '推荐榜', tagId: 202), // /api/ranks/recommend
  (label: '潜力榜', tagId: 203), // /api/ranks/potential
  (label: '原创爆款', tagId: 301), // 专题：黄果短剧原创爆款专辑
  (label: '精品高分', tagId: 302), // 专题：精品高分AI短剧专辑
  (label: '家庭伦理', tagId: 303), // 专题：家庭伦理AI短剧专辑
  (label: '灵异诡事', tagId: 304), // 专题：灵异诡事AI短剧专辑
  (label: '异界后宫', tagId: 305), // 专题：异界后宫AI短剧专辑
  (label: '校园青春', tagId: 306), // 专题：校园青春AI短剧专辑
  (label: '末世重生', tagId: 307), // 专题：末世重生AI短剧专辑
  (label: '百合女同', tagId: 308), // 专题：百合女同AI短剧专辑
  (label: '田园乡村', tagId: 309), // 专题：田园乡村AI短剧专辑
];

/// 类型行（#506 c）：客户端过滤。当前后端无对应 cate 字段，先只「全部」可用、其余置灰。
const _typeLabels = ['全部', '系列剧', '漫剧', '真人剧', 'AI剧', '角色'];

/// 黄果没有类型筛选维度，只留「全部」。
const _hyTypeLabels = ['全部'];

/// 类型行 → 后端 type 参数（compat.RANK_TYPE_BOARD 的 key，红果 cell_selector 实测）。
/// 「角色」= 演员/剧星榜（ranklist_series_actor，条目仍是剧）。
const _typeKeys = ['all', 'series', 'comic', 'human', 'ai', 'actor'];

/// ── 头图（红果真机 6e8015ce/1220×2712/dpr3 实测冻结 2026-11-24）──
/// 展开态绿色全宽到屏幕 y=162（白卡圆角 y=163 起）；收起后绿底仍钉顶 134dp、标题居中。
const double _kHeroMaxH = 163;
const double _kHeroMinH = 134;
/// 状态栏绿（红果 #513 实测 (119,194,156)）——黄果沿用。
const _kStatusGreen = Color(0xFF77C29C);

/// ── 红果头图底图（2026-12-09 换掉实拍抠图 rank_hero_bg.png）──
/// 深色双色渐变 + 右上轻径向高光 + 底部自下向上渐隐到页面白。
/// 纯静态绘制、不加载任何网络图：不存在「加载失败留白块」，也没有首帧抖动，
/// 头部不会因为等图而停住。黄果仍走原 rank_hero_bg.png，深色模式不画底图（原逻辑）。
const double _kHgHeroRadius = 10.7; // 项目既有卡片圆角口径（pan_home_page 同值）
/// 头图顶部＝状态栏同色（最暗段），标题与返回/分享图标都压在这一段上。
const _kHgHeroTop = Color(0xFF12211C);
const _kHgHeroBase = LinearGradient(
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
  colors: [_kHgHeroTop, Color(0xFF2C4B40)],
);
/// 轻径向高光：落在右上角（分享键那一侧），20% 白，不压标题所在的左上。
const _kHgHeroGlow = RadialGradient(
  center: Alignment(0.72, -0.35),
  radius: 1.1,
  colors: [Color(0x33FFFFFF), Color(0x00FFFFFF)],
);
/// 渐隐遮罩：贴在头图的「可见底边」上，固定 12dp、自下向上淡出到页面白。
/// 副标题在容器内 y≈130（下缘≈146），展开态下遮罩从 151 起，不会被冲淡。
const double _kHgHeroFadeH = 12;
const _kHgHeroFade = LinearGradient(
  begin: Alignment.topCenter,
  end: Alignment.bottomCenter,
  colors: [Color(0x00FFFFFF), Color(0xFFFFFFFF)],
);

double _lerp(double a, double b, double t) => a + (b - a) * t;

class _RankPageState extends State<RankPage> {
  int _rankIndex = 0;
  int _typeIndex = 0;

  final Map<String, List<VodCard>> _cache = {};
  final Map<String, String> _errors = {};
  bool _loading = false;

  // 2026-12-27：深色榜页也支持「滚到底自动加载更多」（同浅色页），只黄果源。
  final ScrollController _scroll = ScrollController();
  final Map<String, bool> _hasMore = {};
  final Map<String, int> _totals = {};
  final Map<String, bool> _loadingMore = {};
  final Set<String> _fetching = {};

  /// 当前源的榜列表。红果 9 个榜（推荐/热播/臻果…），黄果只有短剧/漫剧两个。
  List<({String label, int tagId})> get _rankTabs =>
      SourceStore.isHy ? _hyRankTabs : _hgRankTabs;

  List<String> get _typeLabelList =>
      SourceStore.isHy ? _hyTypeLabels : _typeLabels;

  /// 越界保护（2026-11-26）。
  ///
  /// 切源瞬间 `_rankTabs` 从 9 个变成 2 个，而 `_rankIndex` 可能还停在旧值
  /// （比如 2）—— 那一帧的 build 就会 `RangeError: 0..1: 2`，整页红屏。
  /// `_onSourceChanged` 会把 `_rankIndex` 归零，但它的 setState 与 rebuild
  /// 不在同一个同步段，中间那次 build 必须自己兜住。
  int get _safeRank => _rankIndex >= 0 && _rankIndex < _rankTabs.length
      ? _rankIndex
      : 0;

  @override
  void initState() {
    super.initState();
    _lastSource = SourceStore.current;
    SourceStore.changes.addListener(_onSourceChanged);
    _scroll.addListener(_onScroll);
    _load(_rankIndex);
  }

  void _onScroll() {
    if (!SourceStore.isHy) return;
    if (!_scroll.hasClients) return;
    final key = '${_typeKeys[_typeIndex]}:${_rankTabs[_safeRank].tagId}';
    if (_loadingMore[key] == true || _hasMore[key] != true) return;
    final pos = _scroll.position;
    if (pos.maxScrollExtent - pos.pixels < 360) _loadMore(key);
  }

  Future<void> _loadMore(String cacheKey) async {
    if (_loadingMore[cacheKey] == true || _hasMore[cacheKey] != true) return;
    if (_fetching.contains(cacheKey)) return;
    _fetching.add(cacheKey);
    final int nextPage = ((_cache[cacheKey]?.length ?? 0) ~/ 20) + 1;
    setState(() => _loadingMore[cacheKey] = true);
    try {
      final tagId = _rankTabs[_safeRank].tagId;
      final data = await Api.get('/api/j/list', {
        'id': '$tagId',
        'type': _typeKeys[_typeIndex],
        'vodOrderBy': 'hot',
        'page': '$nextPage',
      });
      final secs = (data is Map ? data['sections'] : null) as List? ?? const [];
      final raw = secs.isEmpty
          ? const []
          : ((secs.first as Map)['items'] as List? ?? const []);
      final more = raw
          .map((e) => VodCard.fromJson(e as Map<String, dynamic>))
          .toList();
      if (!mounted) return;
      setState(() {
        final cur = _cache[cacheKey] ?? const <VodCard>[];
        final have = <int>{for (final v in cur) v.id};
        _cache[cacheKey] =
            <VodCard>[...cur, ...more.where((v) => have.add(v.id))];
        _hasMore[cacheKey] = data is Map && data['hasMore'] == true;
        if (data is Map &&
            data['total'] is num &&
            (data['total'] as num) > 0) {
          _totals[cacheKey] = (data['total'] as num).toInt();
        }
      });
    } catch (_) {
      // 静默：滚到底会再试
    } finally {
      _fetching.remove(cacheKey);
      if (mounted) setState(() => _loadingMore[cacheKey] = false);
    }
  }

  /// 上一次 build 时看到的源。用于在 build 里检测源变化。
  String _lastSource = SourceStore.hg;

  @override
  void dispose() {
    SourceStore.changes.removeListener(_onSourceChanged);
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  /// 源变了：清空缓存并回到第一个榜重拉。
  void _onSourceChanged() {
    trace('rank.srcchange', 'to=${SourceStore.current} mounted=$mounted');
    if (!mounted) return;
    setState(() {
      _cache.clear();
      _errors.clear();
      _rankIndex = 0;
      _typeIndex = 0;
      _lastSource = SourceStore.current;
    });
    _load(0);
  }

  Future<void> _load(int i) async {
    // 切源后榜数变少，旧的 i 可能越界（同 `_safeRank` 的理由）
    final idx = i >= 0 && i < _rankTabs.length ? i : 0;
    final tagId = _rankTabs[idx].tagId;
    final typeKey = _typeKeys[_typeIndex];
    final cacheKey = '$typeKey:$tagId';
    if (_cache.containsKey(cacheKey)) return;
    setState(() {
      _loading = true;
      _errors.remove(cacheKey);
    });
    try {
      // 复用已有的首页端点：单 tag + 按热度排序，返回 sections[0].items
      final data = await Api.get('/api/j/list', {
        'id': '$tagId',
        'type': typeKey,
        'vodOrderBy': 'hot',
        if (SourceStore.isHy) 'page': '1',
      });
      final secs = (data is Map ? data['sections'] : null) as List? ?? const [];
      final raw = secs.isEmpty
          ? const []
          : ((secs.first as Map)['items'] as List? ?? const []);
      final list = raw
          .map((e) => VodCard.fromJson(e as Map<String, dynamic>))
          .toList();
      if (!mounted) return;
      final int tot = (data is Map && data['total'] is num)
          ? (data['total'] as num).toInt()
          : 0;
      setState(() {
        _cache[cacheKey] = list;
        _hasMore[cacheKey] = data is Map && data['hasMore'] == true;
        if (tot > 0) _totals[cacheKey] = tot;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errors[cacheKey] = Api.friendly(e);
        _loading = false;
      });
    }
  }

  void _switchRank(int i) {
    setState(() => _rankIndex = i);
    _load(i);
  }

  void _switchType(int i) {
    if (i == _typeIndex) return;
    // 类型变了，全量缓存失效（9 榜 × 6 类型，重新按 type 拉对应 board）
    setState(() {
      _typeIndex = i;
      _cache.clear();
      _errors.clear();
    });
    _load(_rankIndex);
  }

  @override
  Widget build(BuildContext context) {
    // 采集源没有「榜」的概念（接口里只有分类列表），剧场页也换成海报网格，
    // 默认落在「电影」这一档 —— 与首页（剧集）错开，两个入口看到的东西不同。
    if (UiFamily.isXpg) {
      // 同上：痞帅兔原版排行榜页（lib/xpg/pages/rank_page.dart）。
      return const xpg.RankPage();
    }
    // 源变化检测放这里而不是 `SourceStore.changes` 的 listener（2026-11-26）：
    // 本页在 IndexedStack 里，但切源发生在首页 —— listener 那版实测有时不触发
    // （trace 里 `source.set` 有、`local.req /api/j/list` 没有），
    // 而 build 一定会被调到，这里的比较是最可靠的触发点。
    if (_lastSource != SourceStore.current) {
      _lastSource = SourceStore.current;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() {
          _cache.clear();
          _errors.clear();
          _rankIndex = 0;
          _typeIndex = 0;
        });
        _load(0);
      });
    }
    final dark = AppTheme.spec.isDark;
    final topPad = statusBarHeight(context);
    // 红果新底图总开关（2026-12-09）：只红果 + 亮色模式为真，黄果/影视/网盘/深色模式全走原样。
    // 整轮回退只改这一行 → `final hgHero = false;`（头图/字色/圆角/垫底/状态栏一起回退）。
    final hgHero = !dark && !SourceStore.isHy;

    return Stack(
      // 负偏移会让背景层越界，默认 hardEdge 会裁掉
      clipBehavior: Clip.none,
      children: [
        // 页底白（红果实测全白），要实色盖掉壁纸
        if (!dark) Positioned.fill(child: const ColoredBox(color: Colors.white)),
        // 状态栏常绿（红果头图钉顶不滚走，状态栏始终绿）。
        if (!dark)
          Positioned(
            top: -topPad,
            left: 0,
            right: 0,
            height: topPad,
            child: ColoredBox(
              // 红果新头图顶部是深色，状态栏跟着变深才不成一条绿带；黄果仍绿。
              color: hgHero ? _kHgHeroTop : _kStatusGreen,
            ),
          ),
        _buildContent(dark, topPad, hgHero),
      ],
    );
  }

  Widget _buildContent(bool dark, double topPad, bool hgHero) {
    final tagId = _rankTabs[_safeRank].tagId;
    final cacheKey = '${_typeKeys[_typeIndex]}:$tagId';
    final list = _cache[cacheKey];
    final err = _errors[cacheKey];

    return RefreshIndicator(
      color: AppTheme.accent,
      backgroundColor: AppTheme.card,
      onRefresh: () async {
        setState(() => _cache.remove(cacheKey));
        await _load(_rankIndex);
      },
      child: CustomScrollView(
        controller: _scroll,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          // 头图（底图 + 标题/副标题 + 返回/分享）：收缩钉顶，标题收起居中。
          // 底图：红果=深色渐变（2026-12-09 换），黄果=原实拍抠图，深色模式不画。
          SliverPersistentHeader(
            pinned: true,
            delegate: _HeroDelegate(
              dark: dark,
              hgHero: hgHero,
              topPad: topPad,
              onBack: widget.onBack,
              title: '${SourceStore.currentName}${_rankTabs[_safeRank].label}',
            ),
          ),
          SliverPersistentHeader(
            pinned: true,
            delegate: _SwitchHeaderDelegate(
              hgHero: hgHero,
              typeRow: _buildTypeRow(),
              switchRow: _buildSwitch(),
            ),
          ),
          ..._buildListSlivers(list, err),
        ],
      ),
    );
  }

  /// 头图：绿渐变背景 + 大标题，作为第一个 sliver 跟滚。
  /// 榜单行单个 chip（推荐/热播/臻果/预约/新剧，红果 5 榜）。
  Widget _rankChip(int i) {
    final sel = _rankIndex == i;
    return GestureDetector(
      onTap: () => _switchRank(i),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: sel ? const Color(0xFFFCF1E7) : const Color(0xFFF7F7F7),
          borderRadius: BorderRadius.circular(15),
        ),
        child: Text(
          _rankTabs[i].label,
          maxLines: 1,
          style: TextStyle(
            fontSize: 14, // 红果实测：推荐榜宽 42dp（14sp/字）、chip 70×30
            height: 1.43, // 文字 20dp，chip 内上下各 5dp
            fontWeight: sel ? FontWeight.w600 : FontWeight.w400,
            color: sel ? const Color(0xFFE97E31) : const Color(0xFF929292),
          ),
        ),
      ),
    );
  }

  /// 「分类」下拉 chip：热搜/追更/必看/收藏 4 榜（红果 5 榜 + 分类）。
  ///
  /// 2026-12-09 起已不再调用（第 6 个及之后的榜改为平铺进横向 ListView）。
  /// 函数先留着方便回退：要退回旧形态，把 `_buildSwitch` 里的 ListView 换回
  /// `Row(Expanded(ListView(...i < 5)), _rankMoreChip())` 即可。
  // ignore: unused_element
  Widget _rankMoreChip() {
    final sel = _rankIndex >= 5;
    return PopupMenuButton<int>(
      onSelected: _switchRank,
      padding: EdgeInsets.zero,
      tooltip: '',
      itemBuilder: (_) => [
        for (var i = 5; i < _rankTabs.length && _rankTabs.length > 5; i++)
          PopupMenuItem(value: i, child: Text(_rankTabs[i].label)),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
        alignment: Alignment.center,
        // 龙哥 11/24：分类也要胶囊底，与榜单 chip 同款（米白底/圆角 15）
        decoration: BoxDecoration(
          color: sel ? const Color(0xFFFCF1E7) : const Color(0xFFF7F7F7),
          borderRadius: BorderRadius.circular(15),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              sel ? _rankTabs[_safeRank].label : '分类',
              maxLines: 1,
              style: TextStyle(
                fontSize: 14,
                height: 1.43,
                fontWeight: sel ? FontWeight.w600 : FontWeight.w400,
                color: sel ? const Color(0xFFE97E31) : const Color(0xFF4C4C4C),
              ),
            ),
            Icon(
              Icons.arrow_drop_down,
              size: 18,
              color: sel ? const Color(0xFFE97E31) : const Color(0xFF8E8E8E),
            ),
          ],
        ),
      ),
    );
  }

  /// 类型行（全部/系列剧/漫剧/真人剧/AI剧/角色，16sp/22dp）：在头图绿底内、随收起上移。
  Widget _buildTypeRow() {
    return SizedBox(
      height: 22,
      child: Row(
        children: [
          for (var i = 0; i < _typeLabelList.length; i++) ...[
            if (i > 0) const SizedBox(width: 20),
            GestureDetector(
              onTap: () => _switchType(i),
              child: Text(
                _typeLabelList[i],
                maxLines: 1,
                style: TextStyle(
                  fontSize: 16, // 红果实测：全部宽 32dp（16sp/字）、高 22dp（行高 1.375）
                  height: 1.375,
                  fontWeight: _typeIndex == i
                      ? FontWeight.w700
                      : FontWeight.w400,
                  color: _typeIndex == i
                      ? Colors.black
                      : const Color(0xFF999999),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 榜单行（#528）：全部榜横向滚动，白底。
  ///
  /// 2026-12-09：原来只铺前 5 个 chip、第 6 个及之后塞进最右侧「分类」
  /// PopupMenuButton，真机点不出菜单。改为全部 chip 平铺在横向 ListView 里，
  /// 头卡高度仍是 95dp（单行横向滚动，不换行），去掉了「分类」下拉。
  Widget _buildSwitch() {
    return ColoredBox(
      color: Colors.white,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 12, 16),
        child: SizedBox(
          height: 30,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.zero,
            children: [
              // 榜数按源来（红果 9 / 黄果 7），不再截断到 5，也不写死 5
              // （黄果榜数更少，写死会越界红屏）。
              for (var i = 0; i < _rankTabs.length; i++) ...[
                if (i > 0) const SizedBox(width: 6),
                _rankChip(i),
              ],
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _buildListSlivers(List<VodCard>? list, String? err) {
    if (list == null && err == null && _loading) {
      return const [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
          ),
        ),
      ];
    }
    if (err != null) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: ErrorView(
            message: err,
            onRetry: () => _load(_rankIndex),
            scrollable: false,
          ),
        ),
      ];
    }
    if (list == null || list.isEmpty) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: EmptyView(
            text: '${_rankTabs[_safeRank].label}暂无数据',
            hint: '下拉可以重新拉一次',
            icon: Icons.leaderboard_outlined,
          ),
        ),
      ];
    }
    return [
      SliverPadding(
        // 卡片左右边距 16dp、顶部 7dp（红果首卡距榜单行 13dp，龙哥 11/24）
        padding: const EdgeInsets.fromLTRB(16, 7, 16, 24),
        sliver: SliverList.builder(
          itemCount: list.length,
          itemBuilder: (_, i) => _RankItem(
            rank: i + 1,
            vod: list[i],
            onTap: () {
              // T142 改造一（B 路线）：只改红果源 —— 榜单卡直接开播。
              if (hgUsesDirectPlayer(SourceStore.current)) {
                openHgPlayerPage(context,
                    id: list[i].id,
                    name: list[i].name,
                    cover: list[i].cover);
                return;
              }
              // 黄果 / 影视 / 网盘：原调用链原样执行。
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => DetailPage(
                      id: list[i].id, name: list[i].name, cover: list[i].cover),
                ),
              );
            },
          ),
        ),
      ),
      // 2026-12-27：滚到底自动加载更多（只有黄果会翻页）
      SliverToBoxAdapter(
        child: Builder(builder: (_) {
          final key = '${_typeKeys[_typeIndex]}:${_rankTabs[_safeRank].tagId}';
          if (_loadingMore[key] != true && _hasMore[key] != true) {
            return const SizedBox(height: 0);
          }
          return Padding(
            padding: const EdgeInsets.only(bottom: 22),
            child: Center(
              child: _loadingMore[key] == true
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const SizedBox.shrink(),
            ),
          );
        }),
      ),
    ];
  }
}

/// 头图 delegate：207→134 收缩钉顶，标题左对齐→居中、副标题淡出（类型行已移到白卡第一行）。
/// 底图默认是实拍抠图；红果分支（hgHero）改画深色渐变，见 `_HgHeroBackdrop`。
class _HeroDelegate extends SliverPersistentHeaderDelegate {
  const _HeroDelegate({
    required this.dark,
    required this.topPad,
    required this.onBack,
    required this.hgHero,
    required this.title,
  });

  final bool dark;

  /// 是否画红果新底图（深色渐变）。只红果+亮色模式为真；
  /// 黄果、影视（自有页）、网盘（theater 页）与深色模式全部维持原渲染。
  final bool hgHero;
  final double topPad;
  final VoidCallback? onBack;

  /// 大标题（「红果推荐榜」/「黄果短剧榜」）。由页面按当前源拼好传进来 ——
  /// 这个类拿不到 State，不能自己读 `_rankIndex`。
  final String title;

  @override
  double get minExtent => _kHeroMinH - topPad; // 屏幕 134 → 滚动坐标
  @override
  double get maxExtent => _kHeroMaxH - topPad; // 屏幕 207 → 滚动坐标（头图顶到状态栏后）

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) {
    final t = (shrinkOffset / (maxExtent - minExtent)).clamp(0.0, 1.0);
    final w = MediaQuery.sizeOf(context).width;

    // 标题「红果推荐榜」实测宽：26sp=163.9 → 20sp=126；收起时居中（中心=屏中心）。
    final titleW = _lerp(163.9, 126.0, t);
    final titleLeft = _lerp(16.0, (w - titleW) / 2, t);
    final titleTop = _lerp(93.3, 52.3, t) - topPad;

    // 副标题里的日期必须是当天：每次 build 现算，不缓存、不挂定时器。
    // 跨天后重新进页（或滚动一帧）就是新日期；格式与原文一致「x月x日」。
    final now = DateTime.now();

    // 红果新底图是深色，标题/图标/副标题跟着翻白；黄果与深色模式保持原黑色。
    final fg = hgHero ? Colors.white : Colors.black;

    // 头图可见底边会随收缩上移（SliverPersistentHeader 把子层裁到当前 extent），
    // 渐隐遮罩按可见底边定位，展开/收起/滚动途中都贴在真正的底边上。
    final visibleH = minExtent + (maxExtent - minExtent) * (1 - t);
    final fadeBottomInset = maxExtent - visibleH;

    return SizedBox(
      height: maxExtent,
      child: ClipRRect(
        // 圆角沿用项目既有 10.7dp 口径；黄果原本就是直角，保持原样。
        borderRadius: hgHero
            ? const BorderRadius.vertical(
                bottom: Radius.circular(_kHgHeroRadius),
              )
            : BorderRadius.zero,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            // 底图：红果 = 纯静态绘制的深色渐变（无网络、无白块、无首帧抖动），
            // 黄果 = 原实拍抠图 rank_hero_bg.png 一字未改，深色模式不画底图（原逻辑）。
            Positioned.fill(
              child: hgHero
                  ? _HgHeroBackdrop(fadeBottomInset: fadeBottomInset)
                  : dark
                      ? const SizedBox.shrink()
                      // 龙哥 11/24：头图背景用红果实拍抠图（assets/icons/rank_hero_bg.png），
                      // 不是渐变——绿底 + 右侧金色装饰 + 横向纹理都保留。
                      : const DecoratedBox(
                          decoration: BoxDecoration(
                            image: DecorationImage(
                              image: AssetImage('assets/icons/rank_hero_bg.png'),
                              fit: BoxFit.cover,
                              alignment: Alignment.topCenter, // 头图变矮后仍取顶部绿色，不居中裁剪
                            ),
                          ),
                        ),
            ),
            // 返回键（左上，屏幕 y=51.3）
            Positioned(
              left: 20,
              top: 51.3 - topPad,
              child: _iconButton(Icons.arrow_back, onBack, color: fg),
            ),
            // 分享（右上，屏幕 y=51.3）
            Positioned(
              right: 16,
              top: 51.3 - topPad,
              child: _iconButton(Icons.share, null, color: fg),
            ),
            // 标题：无图标无麦穗，纯「红果推荐榜」，左对齐 26sp → 居中 20sp，无阴影（龙哥 11/24）
            Positioned(
              left: titleLeft,
              top: titleTop,
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.clip,
                style: TextStyle(
                  fontSize: _lerp(26, 20, t),
                  height: 1.2,
                  fontWeight: FontWeight.w700,
                  color: fg,
                  shadows: const [],
                ),
              ),
            ),
            // 副标题：收起淡出
            Positioned(
              left: 16,
              top: 130.3 - topPad,
              child: Opacity(
                opacity: (1 - t).clamp(0.0, 1.0),
                child: Text(
                  SourceStore.isHy
                      ? '黄果在线榜单 · 按热度排序'
                      : '${now.month}月${now.day}日已更新·基于红果观看/互动以及个人兴趣排序',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.2,
                    color: hgHero
                        ? const Color(0xCCFFFFFF)
                        : const Color(0xFF999999),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  bool shouldRebuild(covariant _HeroDelegate old) =>
      old.dark != dark ||
      old.hgHero != hgHero ||
      old.topPad != topPad ||
      old.onBack != onBack ||
      // 标题必须比：切源时榜单名会变（「红果推荐榜」→「黄果短剧榜」），
      // 不比的话 SliverPersistentHeader 认为没变化，标题就停在旧值。
      old.title != title;
}

/// 红果头图新底图：深色双色渐变 + 右上轻径向高光 + 底部自下向上渐隐到页面白。
///
/// 全静态绘制，不挂任何网络图：加载失败不可能留白块，也不会卡住头部首帧。
/// 高光落在右上（分享键一侧、20% 白），标题与副标题都压在 #12211C 深底上，
/// 白字对比度 ≥ 10:1；渐隐只吃可见底边上方 12dp，副标题不受影响。
class _HgHeroBackdrop extends StatelessWidget {
  const _HgHeroBackdrop({required this.fadeBottomInset});

  /// 可见底边距容器底的像素（头图收缩时同步上移），渐隐永远贴在可见底边。
  final double fadeBottomInset;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(gradient: _kHgHeroBase),
      child: Stack(
        children: [
          const Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(gradient: _kHgHeroGlow),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: fadeBottomInset,
            height: _kHgHeroFadeH,
            child: const DecoratedBox(
              decoration: BoxDecoration(gradient: _kHgHeroFade),
            ),
          ),
        ],
      ),
    );
  }
}

Widget _iconButton(
  IconData icon,
  VoidCallback? onTap, {
  Color color = Colors.black,
}) {
  return GestureDetector(
    onTap: onTap ?? () {},
    behavior: HitTestBehavior.opaque,
    child: SizedBox(
      width: 28,
      height: 28,
      child: Icon(icon, size: 24, color: color),
    ),
  );
}

/// 分类模块钉顶 delegate：白卡 = 类型行（第一行）+ 榜单行（第二行），顶部圆角 16。
class _SwitchHeaderDelegate extends SliverPersistentHeaderDelegate {
  const _SwitchHeaderDelegate({
    required this.hgHero,
    required this.typeRow,
    required this.switchRow,
  });
  final bool hgHero;
  final Widget typeRow;
  final Widget switchRow;

  @override
  double get minExtent => 95; // 13 top + 22 类型行 + 14 gap + 46 榜单行（红果 163→258 实测）
  @override
  double get maxExtent => 95;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) {
    // 分类模块 + 内容模块 = 一张顶部圆角卡片（龙哥 11/24）。
    // 圆角在类型行（第一行）上方，榜单行（第二行）是直角 —— 龙哥 11/24 修正：
    // 之前圆角压在榜单行上导致「推荐榜」两端出圆角，且类型行在绿底里被圆角遮挡。
    // 圆角镂空处垫底：红果新头图底部已渐隐成页面白，垫底也改白才接得上、不成一条亮绿硬边；
    // 黄果仍是原亮绿垫底（头图原样），深色模式不动。
    final padColor = hgHero ? Colors.white : const Color(0xFFA1E1C9);
    return Container(
      color: padColor,
      child: Material(
        color: Colors.white,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
        elevation: overlapsContent ? 1 : 0,
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 13),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 12, 0),
              child: typeRow,
            ),
            const SizedBox(height: 14),
            switchRow,
          ],
        ),
      ),
    );
  }

  @override
  bool shouldRebuild(covariant _SwitchHeaderDelegate oldDelegate) =>
      oldDelegate.hgHero != hgHero ||
      oldDelegate.typeRow != typeRow ||
      oldDelegate.switchRow != switchRow;
}

/// 榜单项（v5，实测冻结 #528）。
/// 白底无分隔线、行高 118dp（封面 102 + 下边距 16）、封面 72×102 圆角 4。
class _RankItem extends StatelessWidget {
  final VodCard vod;
  final VoidCallback onTap;
  final int rank;

  const _RankItem({
    required this.rank,
    required this.vod,
    required this.onTap,
  });

  /// 类型行 4 独立段（红果 1:1 实测 #513）：类型/题材/演员1/演员2，中间「·」分隔。
  /// 上游 clazz/cate 同值（都下发「短剧」）时去重；导演上游恒空（数据源缺口，单独立项），
  /// 不再渲染导演，改按红果取 actor 前两名。
  List<String> get _infoItems {
    final actors = vod.actor
        .split(RegExp(r'[,，、/ ]'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    final seen = <String>{};
    return <String>[
      // 首段 = 内容类型（真人剧/漫剧/AI剧），拿不到退回 cate（短剧）。龙哥 11/24
      vod.ctype.isNotEmpty ? vod.ctype : vod.cate,
      vod.clazz,
      actors.isNotEmpty ? actors[0] : '',
      actors.length > 1 ? actors[1] : '',
    ].where((e) => e.isNotEmpty && seen.add(e)).toList();
  }

  /// 🔥 热度文案防重（#695 白名单）：描述词命中即原样显示，否则补「推荐」。
  /// heat 为空/纯空格时返回空串，🔥 整块不渲染。
  static const _heatDescWords = ['推荐', '期待', '收藏', '热度', '播放', '点赞', '追更', '在看'];

  String get _heatText {
    final heat = vod.heat.trim();
    if (heat.isEmpty) return '';
    final hasDesc = _heatDescWords.any((w) => heat.contains(w));
    return hasDesc ? heat : '$heat推荐';
  }

  /// 胶囊行：红果实测「4103万热度 / 6.5万次点赞」两颗数据胶囊（#717 裁定）。
  /// 热度优先取 series.heat（整数播放量 → 整数万），拿不到退回榜单 score（_heatText）。
  List<String> get _capsules {
    final out = <String>[];
    final heat = _heatCapsule;
    if (heat.isNotEmpty) out.add(heat);
    final like = _likeCapsule;
    if (like.isNotEmpty) out.add(like);
    return out;
  }

  /// 热度胶囊文案：heatNum（series.heat 整数播放量）→「4103万热度」；空则退回榜单 score。
  String get _heatCapsule {
    final n = vod.heatNum;
    if (n > 0) {
      if (n >= 100000000) return '${(n / 100000000).toStringAsFixed(1)}亿热度';
      if (n >= 10000) return '${(n / 10000).round()}万热度';
      return '$n热度';
    }
    return _heatText; // 兜底：榜单 score 文案（如「222万收藏」）
  }

  /// 点赞胶囊文案：like（种子底数 + 真实点赞）→「6.5万次点赞」。
  String get _likeCapsule {
    final n = vod.like;
    if (n <= 0) return '';
    if (n >= 10000) return '${(n / 10000).toStringAsFixed(1)}万次点赞';
    return '$n次点赞';
  }

  /// 角标 1/2/3 渐变（顶亮底暗，实测 #587/#588），4+ 走白底黑字分支。
  List<Color> get _rankColors {
    switch (rank) {
      case 1:
        return const [Color(0xFFF7D071), Color(0xFFEE8B51)]; // 橙金
      case 2:
        return const [Color(0xFF6AE2BA), Color(0xFF54B99A)]; // 青绿
      case 3:
        return const [Color(0xFF76B5F8), Color(0xFF4278E7)]; // 蓝
      default:
        return const [Color(0xFFFFFFFF), Color(0xFFFFFFFF)]; // 4+ 白底分支不用
    }
  }

  bool get _isGradientBadge => rank >= 1 && rank <= 3;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 102, // = 封面高
        margin: const EdgeInsets.only(bottom: 16), // 行高 118 - 102 = 16
        color: Colors.white, // 白底，无分隔线
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // ── 封面 72×102 + 序号角标 ──
            Stack(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: SizedBox(
                    width: 72,
                    height: 102,
                    child: vod.cover.isEmpty
                        ? ColoredBox(color: AppTheme.surface)
                        : CachedNetworkImage(
                            imageUrl: Api.img(vod.cover),
                            fit: BoxFit.cover,
                            fadeInDuration: const Duration(milliseconds: 150),
                            placeholder: (_, _) =>
                                ColoredBox(color: AppTheme.surface),
                            errorWidget: (_, _, _) => ColoredBox(
                              color: AppTheme.surface,
                              child: Icon(
                                Icons.movie_outlined,
                                color: AppTheme.textSub,
                                size: 24,
                              ),
                            ),
                          ),
                  ),
                ),
                // 序号角标（22×22 方形，左上半圆角；1/2/3 渐变、4+ 白底黑字）
                Positioned(
                  left: 0,
                  top: 0,
                  child: Container(
                    width: 22,
                    height: 22,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: _isGradientBadge ? null : Colors.white,
                      gradient: _isGradientBadge
                          ? LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: _rankColors,
                            )
                          : null,
                      borderRadius: const BorderRadius.only(
                        topLeft: Radius.circular(4),
                        bottomRight: Radius.circular(12),
                      ),
                    ),
                    child: Text(
                      '$rank',
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 10.5,
                        height: 1.0,
                        fontWeight: FontWeight.w700,
                        color: _isGradientBadge ? Colors.white : Colors.black,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(width: 12), // 封面→文字 gap（v4 冻结 12）
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 标题行：剧名 13dp 粗（左）+ 🔥热度（右对齐橙字）。
                  // 剧名 flex:3、热度 flex:1，两端都约束 + 省略号防长文案溢出（1.1.32 ③）。
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Expanded(
                        child: Text(
                          vod.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13, // 红果实测字高 12.67dp ≈ 13sp（14sp 仍偏大，龙哥 11/24）
                            height: 1.43, // 13×1.43≈18.6dp 行盒
                            fontWeight: FontWeight.w700,
                            color: Colors.black,
                          ),
                        ),
                      ),
                      if (_heatText.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        Text(
                          '🔥$_heatText',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13, // 红果实测高 16dp ≈ 13sp
                            height: 1.2,
                            fontWeight: FontWeight.w500,
                            color: Color(0xFFE97E31),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 6), // 行间 gap（v4 冻结 6）
                  // 类型行（4 独立段，固定占位 16dp，中间「·」分隔，红果 #513）
                  SizedBox(
                    height: 16,
                    child: Row(
                      children: [
                        for (var i = 0; i < _infoItems.length; i++) ...[
                          if (i > 0)
                            const Padding(
                              padding: EdgeInsets.symmetric(horizontal: 3.3),
                              child: Text(
                                '·',
                                style: TextStyle(
                                  fontSize: 12, // 红果实测 12sp/字
                                  height: 1.2,
                                  color: Color(0xFF999999),
                                ),
                              ),
                            ),
                          Flexible(
                            child: Text(
                              _infoItems[i],
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12, // 红果实测 12sp/字、高 16dp
                                height: 1.2,
                                color: Color(0xFF999999),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 6), // 行间 gap（v4 冻结 6）
                  // 推荐语（固定占位 16dp）
                  SizedBox(
                    height: 16,
                    child: vod.brief.isEmpty
                        ? null
                        : Text(
                            cleanBrief(vod.brief),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13, // 红果实测高 16dp ≈ 13sp
                              height: 1.2,
                              color: Color(0xFF999999),
                            ),
                          ),
                  ),
                  const SizedBox(height: 9), // 行间 gap（v4 冻结 9）
                  // 胶囊行（角标新剧 + 热度/点赞 2 颗、高 16dp、内边距 7、左对齐不摊开）。
                  // 配色红果：新剧=薄荷绿底 #EEF9F5+绿字 #4DAB86；热度/点赞=米白底 #FAF6F0+棕金 #CFA66B。
                  SizedBox(
                    height: 16,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        // 角标（新剧等），红果实测薄荷绿底 + 绿字（龙哥 11/24）
                        if (vod.badge.isNotEmpty) ...[
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7),
                            decoration: BoxDecoration(
                              color: const Color(0xFFEEF9F5),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              vod.badge,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 13,
                                height: 1.2,
                                color: Color(0xFF4DAB86),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        for (var i = 0; i < _capsules.length; i++) ...[
                          if (i > 0) const SizedBox(width: 6), // 间距（红果 6dp）
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFAF6F0),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              _capsules[i],
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 13, // 红果实测高 16dp ≈ 13sp
                                height: 1.2,
                                color: Color(0xFFCFA66B),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
