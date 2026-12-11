/// 网盘源首页 —— 沃TV「精选」页 1:1 复刻（2026-12-08 四源阶段 2 首批）。
///
/// ## 只做展示与跳转
///
/// 本页**没有任何播放逻辑**：点轮播 / 点片单 → 进聚合搜索（`SearchPageV2`，
/// 与 `theater_page.dart` 的卡片同一个去向）；点「最近观看」的卡 → 同样带片名
/// 进搜索；点「全部记录」→ 观看记录页。播放链路的入口不在这里。
///
/// ## 尺寸全部来自实测（`docs/PLAN-四源界面架构改造-20261208.md` 附录 B）
///
/// 素材：`.tmp_audit/w0.xml` + `wotv_01.png`（1220×2712，density 480，px÷3 = dp）。
///
/// | 块 | 实测 |
/// |---|---|
/// | 左右边距 | 63px = **21dp** |
/// | 顶部栏 | 高 44dp / 三颗 44×44 图标，右缘距屏右 9dp |
/// | 轮播 | 364.7 × 205dp 16:9、圆角 10.7、白胶囊指示器（见 `hero_banner_carousel.dart`） |
/// | 最近观看卡 | 300 × 104.7dp、白底 #FCFDFE、圆角 10.7、卡内 2:3 海报 48×72.3、文字 3 行 |
/// | 热门片单卡 | 176.3 × 126.3dp、2 列、列间距 12、封面 16:9、标题 12sp |
/// | 页底 | #F3F5F7（深色皮肤跟随皮肤底色） |
///
/// 竖向节奏（附录 B.3）：轮播底→最近观看标题 33.7、标题底→白卡 16.7、
/// 白卡底→热门片单标题 22、标题底→首行卡 18.7。
///
/// ## 数据填不满的三块（口径见 `data/pan/pan_home_feed.dart` 头注释）
///
/// · 「每日推荐」= 豆瓣近期热门**替身**（沃TV 是人工编排位）；
/// · 「热门片单」= 豆瓣条目卡（我们没有「一个片单 = 一组片」这个实体）；
/// · 「最近观看」= 网盘**还没写历史** → 空态文案（不留白框）。
///
/// 任何一块拉不到数据时给一行**可点击重试**的说明，不做无内容的空壳。
library;

import 'package:flutter/material.dart';

import '../app/ui_switches.dart';
import '../data/douban/douban_client.dart';
import '../data/net/source_store.dart';
import '../data/pan/pan_home_feed.dart';
import '../data/store/history_store.dart';
import '../domain/models/history.dart';
import '../infra/audio_route.dart';
import '../infra/trace.dart';
import '../theme/app_theme.dart';
import '../widgets/douban_image.dart';
import '../widgets/hero_banner_carousel.dart';
import '../widgets/retry_image.dart';
import '../widgets/source_drawer.dart';
import 'fav_page.dart';
import 'history_page.dart';
import 'search_page_v2.dart';
import 'settings_page.dart';
import 'theater_page.dart';

/// 页底（沃TV 实测 `#F3F5F7`）。深色皮肤下改用皮肤底色，避免白底页配亮字。
const Color kPanHomeBg = Color(0xFFF3F5F7);

/// 左右边距（沃TV 实测 63px = 21dp）。
const double kPanHomeMargin = 21;

/// 卡片圆角（沃TV 实测 ≈32px = 10.7dp）。
const double kPanHomeRadius = 10.7;

class PanHomePage extends StatefulWidget {
  const PanHomePage({super.key, this.onOpenMine});

  /// 顶栏头像 → 切到「我的」（由外层挂载点传，语义同 `TheaterPage.onOpenMine`）。
  final VoidCallback? onOpenMine;

  @override
  State<PanHomePage> createState() => _PanHomePageState();
}

class _PanHomePageState extends State<PanHomePage> {
  PanHomeData _data = const PanHomeData();
  bool _loading = true;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    // 本页不播任何东西，进来就让当前音频 owner 暂停 + 放焦点（同 `pan_page.dart`，
    // 开关 `kAudioYieldOnPanOpen`；PLAN §8.3 要求网盘首页沿用这一套）。
    if (kAudioYieldOnPanOpen) {
      AudioRouteController.instance.yieldForPage('pan.home.open');
    }
    _boot();
  }

  @override
  void dispose() {
    if (kAudioYieldOnPanOpen) {
      AudioRouteController.instance.endPageYield('pan.home.close');
    }
    super.dispose();
  }

  /// 先上屏本地快照，再刷新（冷启不白屏）。
  Future<void> _boot() async {
    final cached = await PanHomeFeed.cached();
    if (!mounted) return;
    if (cached != null) {
      setState(() {
        _data = cached;
        _loading = false;
      });
    }
    await _refresh(silent: cached != null);
  }

  Future<void> _refresh({bool silent = false}) async {
    if (!silent) setState(() => _loading = true);
    try {
      final d = await PanHomeFeed.fetch();
      if (!mounted) return;
      setState(() {
        _data = d;
        _loading = false;
        _failed = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        // 已经有快照就不打整页错误态，模块级提示已够用。
        _failed = !_data.hasFeed;
      });
    }
  }

  // ── 跳转（都不落播放逻辑）──────────────────────────────────────

  void _openSearch(String title) {
    final t = title.trim();
    if (t.isEmpty) return;
    _openSearchPage(t);
  }

  /// 搜索页（`initialQuery` 为空 = 空搜索页，不自动发请求）。
  void _openSearchPage([String? query]) {
    final t = (query ?? '').trim();
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => SearchPageV2(
        initialQuery: t.isEmpty ? null : t,
        autoSearch: t.isNotEmpty,
      ),
    ));
  }

  void _openHistory() {
    Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => const HistoryPage()));
  }

  /// 「全部频道」快捷入口 —— 进 5 频道剧场网格。
  ///
  /// 沃TV 这里是「弹频道层 → 选频道 → 落到该频道」；`theater_page.dart` 本轮
  /// **一行不改**（没有 `initialChannel` 参数），所以先整页进剧场，
  /// 「选完直接落到该频道」留到下一批（需要给 TheaterPage 加一个可选入参）。
  void _openAllChannels() {
    final nav = Navigator.of(context);
    nav.push(MaterialPageRoute<void>(
      builder: (ctx) => TheaterPage(
        onBack: () => Navigator.of(ctx).pop(),
        onOpenMine: () {
          Navigator.of(ctx).pop();
          widget.onOpenMine?.call();
        },
      ),
    ));
  }

  void _toast(String msg) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    final bg = AppTheme.spec.isDark ? AppTheme.bgBottom : kPanHomeBg;
    return ColoredBox(
      color: bg,
      child: RefreshIndicator(
        color: AppTheme.accent,
        onRefresh: () => _refresh(),
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverToBoxAdapter(child: _brandBar()),
            if (_loading && !_data.hasFeed)
              SliverToBoxAdapter(child: _firstLoading())
            else if (_failed && !_data.hasFeed)
              SliverToBoxAdapter(child: _wholeError())
            else ...[
              SliverToBoxAdapter(child: _dailySection()),
              SliverToBoxAdapter(child: _recentSection()),
              SliverToBoxAdapter(child: _playlistHeader()),
              if (_data.playlists.isNotEmpty)
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: kPanHomeMargin),
                  sliver: _playlistGrid(_data.playlists),
                )
              else
                SliverToBoxAdapter(
                  child: _moduleNote(
                    '热门片单暂时没拉到数据（豆瓣近期热门）',
                    onRetry: () => _refresh(silent: true),
                  ),
                ),
            ],
            const SliverToBoxAdapter(child: SizedBox(height: 28)),
          ],
        ),
      ),
    );
  }

  // ── 顶部品牌栏（沃TV 实测：高 70 / 21dp 边距 / 三颗 44dp 图标）──────

  Widget _brandBar() {
    return SizedBox(
      height: 70,
      child: Padding(
        // 沃TV 实测：品牌墨迹左缘 25.7dp（我们 21dp）、右侧图标右缘距屏右 9dp。
        padding: const EdgeInsets.only(left: kPanHomeMargin, right: 9),
        child: Row(
          children: [
            // 2026-12-09：左上角原来是品牌名「▶ HeiHei短剧」，网盘源进去后没有
            // 任何切回其它源的入口（用户报的可用性缺陷）。改成「播放源」入口，
            // 点它走 `SourceDrawer.show` —— 与红果/黄果（`feed_page.dart:1252`）、
            // 影视（`xpg/pages/home_page.dart:228`）是同一个函数，不是另写一份。
            _sourceEntry(),
            const Spacer(),
            _barIcon(
              icon: Icons.search,
              tooltip: '搜索影视',
              onTap: _openSearchPage,
            ),
            _barIcon(
              icon: Icons.grid_view_rounded,
              tooltip: '全部频道',
              onTap: _openAllChannels,
            ),
            _barIcon(
              icon: Icons.person_outline,
              tooltip: '我的',
              onTap: () {
                final f = widget.onOpenMine;
                if (f != null) {
                  f();
                } else {
                  _toast('账号入口没接上');
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 左上角「播放源」入口（替代原品牌名）。
  ///
  /// 文案沿用抽屉里那一行的写法：「播放源」+ 当前源名，后者取
  /// `SourceStore.currentName`，与抽屉 trailing 同源，不写死字面量。
  /// 命中区高 44，与本栏右侧三颗 44×44 图标同高；横向吃满整段文字，
  /// 不做成「只有文字能点」。
  Widget _sourceEntry() {
    return GestureDetector(
      onTap: _openMenu,
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        height: 44,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.menu, size: 24, color: AppTheme.textMain),
            const SizedBox(width: 6),
            Text(
              '播放源',
              style: TextStyle(
                fontSize: 16,
                height: 1.1,
                fontWeight: FontWeight.w600,
                color: AppTheme.textMain,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              SourceStore.currentName,
              style: TextStyle(
                fontSize: 13,
                height: 1.1,
                color: AppTheme.textSub,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 「播放源」入口 → 抽屉。
  ///
  /// 与另外三个源同一套：抽屉本体是 `lib/widgets/source_drawer.dart` 那一份，
  /// 这里只给三个跳转回调。回调形状与 `feed_page.dart:_openMenu` /
  /// `xpg/pages/home_page.dart:_openMenu` 逐字同形（历史/收藏/设置）。
  void _openMenu() {
    SourceDrawer.show(
      context,
      // 本页已有 `_openHistory`（同一个 push），直接复用，不写第二份。
      onHistory: _openHistory,
      onFav: () => Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const FavPage()),
      ),
      onSettings: () => Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const SettingsPage()),
      ),
    );
  }

  Widget _barIcon({
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: SizedBox(
          width: 44,
          height: 44,
          child: Icon(icon, size: 24, color: AppTheme.textMain),
        ),
      ),
    );
  }

  // ── 每日推荐 ────────────────────────────────────────────────────

  Widget _dailySection() {
    final banners = _data.banners;
    return Padding(
      padding: const EdgeInsets.fromLTRB(kPanHomeMargin, 24, kPanHomeMargin, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle('每日推荐', 16),
          const SizedBox(height: 16),
          if (banners.isEmpty)
            _moduleNote('每日推荐暂时没拉到数据（豆瓣近期热门）',
                onRetry: () => _refresh(silent: true), padH: 0)
          else
            HeroBannerCarousel(
              items: banners,
              onTap: (i) => _openSearch(i.title),
            ),
        ],
      ),
    );
  }

  // ── 最近观看 ────────────────────────────────────────────────────

  Widget _recentSection() {
    // 2026-12-09：原来直接读 `_data.recent` —— 那是 `PanHomeFeed.fetch()` 那一刻的
    // 快照，播完一集回到首页还是老列表（页面不重挂就不会重新 fetch）。
    // `HistoryStore` 自带 `revision`（每次写盘自增，见 history_store.dart:44），
    // 这里挂上去：写入后这一块自己重读内存缓存，不用整页重新拉网。
    // 同一套写法与 `widgets/continue_watching.dart:23`、`pages/history_page.dart:23` 一致。
    return ValueListenableBuilder<int>(
      valueListenable: HistoryStore.revision,
      // 数量上限仍取 `PanHomeFeed.recentCount`（=4，本页原来就按这个数取）。
      builder: (_, _, _) {
        final recent = HistoryStore.continueWatching(
          limit: PanHomeFeed.recentCount,
        );
        return Padding(
          padding: const EdgeInsets.fromLTRB(
            kPanHomeMargin,
            34,
            kPanHomeMargin,
            0,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _titleRow('最近观看', 15, trailing: '全部记录', onTrailing: _openHistory),
              const SizedBox(height: 17),
              if (recent.isEmpty)
                _recentEmpty()
              else
                SizedBox(
                  height: 104.7,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    physics: const BouncingScrollPhysics(),
                    itemCount: recent.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 12),
                    itemBuilder: (_, i) => _recentCard(recent[i]),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  /// 空态：与卡片同尺寸的说明卡，**不留白框**。
  ///
  /// 网盘播放当前不写观看记录（`PLAN` 阶段 4 才做），所以这里恒空是预期状态，
  /// 文案必须让用户知道「不是坏了」。
  Widget _recentEmpty() {
    return Container(
      height: 104.7,
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: AppTheme.card,
        borderRadius: BorderRadius.circular(kPanHomeRadius),
      ),
      child: Row(
        children: [
          Icon(Icons.history_toggle_off, size: 26, color: AppTheme.textSub),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '暂无网盘观看记录',
                  style: TextStyle(
                    fontSize: 14.5,
                    height: 1.3,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.textMain,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '网盘里播放的内容目前还不会记录进度，这里暂时是空的',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.35,
                    color: AppTheme.textSub,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _recentCard(HistoryItem item) {
    final pct = (item.progress * 100).round();
    final ep = item.epTitle.isNotEmpty ? item.epTitle : '第${item.epIndex + 1}集';
    return GestureDetector(
      // 只跳转：拿片名进聚合搜索（本页不碰播放）。
      onTap: () => _openSearch(item.name),
      behavior: HitTestBehavior.opaque,
      child: Container(
        width: 300,
        height: 104.7,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        decoration: BoxDecoration(
          color: AppTheme.card,
          borderRadius: BorderRadius.circular(kPanHomeRadius),
        ),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: SizedBox(
                width: 48,
                height: 72.3,
                child: _cover(item.cover),
              ),
            ),
            const SizedBox(width: 13),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14.5,
                      height: 1.3,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.textMain,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '$ep · 看到 $pct%',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.3,
                      color: AppTheme.textSub,
                    ),
                  ),
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: LinearProgressIndicator(
                      value: item.progress,
                      minHeight: 3,
                      backgroundColor: const Color(0xFFE6EAEE),
                      valueColor: AlwaysStoppedAnimation<Color>(AppTheme.accent),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Icon(Icons.play_circle_outline, size: 22, color: AppTheme.textSub),
          ],
        ),
      ),
    );
  }

  /// 封面：豆瓣图带 Referer 直连；其它源（红果/采集站）走既有重试图。
  Widget _cover(String url) {
    if (url.trim().isEmpty) {
      return ColoredBox(
        color: AppTheme.surface,
        child:
            Center(child: Icon(Icons.movie_outlined, size: 20, color: AppTheme.textSub)),
      );
    }
    if (url.contains('doubanio.com')) return DoubanImage(url: url);
    return RetryNetworkImage(url: url, showIcon: true);
  }

  // ── 热门片单标题行 ───────────────────────────────────────────────

  Widget _playlistHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(kPanHomeMargin, 22, kPanHomeMargin, 19),
      child: _titleRow('热门片单', 13.5, trailing: '热门'),
    );
  }

  // ── 热门片单（沃TV 实测：卡 176.3 × 126.3、2 列、列间距 12、圆角 10.7）──

  /// 2 列横图卡网格。
  ///
  /// 没用 `ChannelGridSliver`：那份卡片圆角取 `AppTheme.posterRadius`（8dp）、
  /// 片名 15sp，与这里量到的 10.7dp / 12sp 对不上；1:1 优先，所以本页自画一张，
  /// 图片仍用同一个 `DoubanImage`（豆瓣防盗链要带 Referer）。
  Widget _playlistGrid(List<DoubanItem> items) {
    return SliverLayoutBuilder(
      builder: (context, c) {
        const gap = 12.0;
        final w = (c.crossAxisExtent - gap) / 2;
        // 卡高 = 16:9 封面 + 12dp 间隙 + 一行 12sp 片名（实测 176.3 × 126.3）。
        final cellH = w * 9 / 16 + 12 + 16;
        return SliverGrid.builder(
          itemCount: items.length,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            mainAxisSpacing: 16,
            crossAxisSpacing: gap,
            mainAxisExtent: cellH,
          ),
          itemBuilder: (context, i) => _playlistCard(items[i]),
        );
      },
    );
  }

  Widget _playlistCard(DoubanItem item) {
    return GestureDetector(
      onTap: () => _openSearch(item.title),
      behavior: HitTestBehavior.opaque,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          AspectRatio(
            aspectRatio: 16 / 9,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(kPanHomeRadius),
              child: item.poster.isEmpty
                  ? ColoredBox(
                      color: AppTheme.surface,
                      child: Center(
                        child: Icon(Icons.movie_outlined,
                            size: 24, color: AppTheme.textSub),
                      ),
                    )
                  : DoubanImage(url: item.poster),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            item.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              height: 1.3,
              fontWeight: FontWeight.w500,
              color: AppTheme.textMain,
            ),
          ),
        ],
      ),
    );
  }

  // ── 通用小件 ────────────────────────────────────────────────────

  Widget _sectionTitle(String text, double size) => Text(
        text,
        style: TextStyle(
          fontSize: size,
          height: 1.35,
          fontWeight: FontWeight.w700,
          color: AppTheme.textMain,
        ),
      );

  Widget _titleRow(String text, double size,
      {String? trailing, VoidCallback? onTrailing}) {
    final right = trailing == null
        ? const SizedBox.shrink()
        : GestureDetector(
            onTap: onTrailing,
            behavior: HitTestBehavior.opaque,
            child: Row(
              children: [
                Text(
                  trailing,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.3,
                    color: AppTheme.textSub,
                  ),
                ),
                // 有落点才画箭头（「热门」这一颗没有目标页，不能画成可点的样子）
                if (onTrailing != null)
                  Icon(Icons.chevron_right,
                      size: 16, color: AppTheme.textSub),
              ],
            ),
          );
    return Row(
      children: [
        _sectionTitle(text, size),
        const Spacer(),
        right,
      ],
    );
  }
  /// 模块级提示（不是空壳）：一句人话 + 可点重试。
  ///
  /// [padH]：调用点已经在外层给过边距时传 0，避免套成 42dp。
  Widget _moduleNote(String text,
      {VoidCallback? onRetry, double padH = kPanHomeMargin}) {
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: padH),
      child: GestureDetector(
        onTap: onRetry,
        behavior: HitTestBehavior.opaque,
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          decoration: BoxDecoration(
            color: AppTheme.card,
            borderRadius: BorderRadius.circular(kPanHomeRadius),
          ),
          child: Row(
            children: [
              Icon(Icons.info_outline, size: 18, color: AppTheme.textSub),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  onRetry == null ? text : '$text · 点此重试',
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.35,
                    color: AppTheme.textSub,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _firstLoading() {
    return Padding(
      padding: const EdgeInsets.symmetric(
          horizontal: kPanHomeMargin, vertical: 60),
      child: Column(
        children: [
          SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(
              strokeWidth: 2.2,
              color: AppTheme.accent,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            '正在取豆瓣热门…',
            style: TextStyle(fontSize: 12.5, color: AppTheme.textSub),
          ),
        ],
      ),
    );
  }

  Widget _wholeError() {
    return Padding(
      padding: const EdgeInsets.symmetric(
          horizontal: kPanHomeMargin, vertical: 50),
      child: Column(
        children: [
          Icon(Icons.cloud_off_outlined, size: 34, color: AppTheme.textSub),
          const SizedBox(height: 12),
          Text(
            '热门内容没拉到（豆瓣接口没有响应）',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: AppTheme.textMain),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: () {
              trace('pan.home', 'retry.tap');
              _refresh();
            },
            child: const Text('重试'),
          ),
        ],
      ),
    );
  }
}
