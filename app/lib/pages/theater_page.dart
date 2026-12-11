/// 剧场页（沃TV 式五频道容器）—— 2026-12-03 步骤 3。
///
/// ## 结构（对齐沃TV 实测形态，任务书 §4.4）
///
/// ```
/// [顶部横向 tab：短剧 ｜ 剧集 ｜ 电影 ｜ 动漫 ｜ 综艺]
/// [chips 横滑（当前频道的子分类）]
/// [2 列网格（横图或竖版海报）]
/// ```
///
/// ## 短剧频道（步骤 4 已接真数据）
///
/// · 三档 chips（真人剧 / 漫剧 / 排行榜）= 红果 `/api/j/list` 换参数，
///   参数表与缓存在 `lib/data/theater/hongguo_channel.dart`；
/// · 网格是 2 列竖版海报（`poster_grid.dart`），卡片下带热度文案；
/// · 只有红果源有短剧频道；黄果 / 采集源下一行灰字「当前源暂无短剧频道」。
///
/// ## 点卡片的口径
///
/// 阶段 1 **不响应**（不弹提示，龙哥 12-03 去掉占位 SnackBar），
/// **阶段 2 步骤 6 之后**才接搜索页（阶段 1 没有新搜索源，点了只会用
/// uuuka 搜短剧库出 0 条，用户会以为坏了）。
///
/// ## 交互约定（main.dart 已保留 _SwipeBackToHome）
///
/// 右滑回首页由 main.dart 的父级 GestureDetector 接管（11/24 定的既有交互，
/// 龙哥 12-03 修正 ④：不能丢）；本页不自己处理。
library;

import 'package:flutter/material.dart';

import '../data/douban/douban_client.dart';
import '../data/douban/douban_collections.dart';
import '../data/net/api.dart';
import '../data/net/source_store.dart';
import '../data/theater/hongguo_channel.dart';
import '../domain/models/vod.dart';
import '../infra/trace.dart';
import '../theme/app_theme.dart';
import '../widgets/channel_grid.dart';
import '../data/store/channel_order_store.dart';
import '../widgets/channel_sheet.dart';
import 'search_page_v2.dart';
import 'settings_page.dart';
import '../widgets/poster_grid.dart';

class TheaterPage extends StatefulWidget {
  const TheaterPage({super.key, this.onBack, this.onOpenMine});

  /// 右滑/返回键回首页（main.dart 传，语义同 RankPage.onBack）。
  final VoidCallback? onBack;

  /// 右上角账号图标 → 切到「我的」（2026-12-05 龙哥：原来点了提示"还没接"）。
  final VoidCallback? onOpenMine;

  @override
  State<TheaterPage> createState() => _TheaterPageState();
}

class _TheaterPageState extends State<TheaterPage> {
  /// 当前频道下标（`_channels` 的 index）。
  int _channel = 0;

  /// 实际展示的频道（顺序 / 显示由「调整频道顺序与显示」决定，默认 = 编译期表）。
  List<ChannelSpec> _channels = kTheaterChannels;

  /// 顺序表的原始条目（改顺序时要连隐藏项一起提交，否则隐藏项会被丢掉）。
  List<ChannelOrderEntry> _order = const <ChannelOrderEntry>[];

  /// 当前 chip 下标（频道内 chips 的 index）。
  int _chip = 0;

  final List<DoubanItem> _items = <DoubanItem>[];
  bool _loading = false;
  bool _hasMore = true;
  int _start = 0;
  static const int _limit = 20;

  /// 短剧频道（红果）独立的列表/状态 —— **刻意不与豆瓣那套共用** `_loading`：
  /// 两个分支的请求互不相干，共用一个布尔会出现「切走再切回来」时
  /// A 的 finally 把 B 的 loading 清掉（或反过来卡死在转圈）的竞态。
  final List<VodCard> _hgItems = <VodCard>[];
  bool _hgLoading = false;
  String? _hgError;

  /// 正在加载的「频道+chip」指纹：换 tab/chip 时旧响应回来不进场
  ///（豆瓣串行队列慢，竞争窗口真实存在）。
  int _epoch = 0;

  @override
  void initState() {
    super.initState();
    _loadOrder();
    _reload();
  }

  /// 读频道顺序/显示（U2）。没存过就是编译期表原样，全显示。
  Future<void> _loadOrder() async {
    final labels = kTheaterChannels.map((c) => c.label).toList();
    final entries = await ChannelOrderStore.instance.load(labels);
    if (!mounted) return;
    _applyOrder(entries);
  }

  void _applyOrder(List<ChannelOrderEntry> entries) {
    final byLabel = <String, ChannelSpec>{
      for (final c in kTheaterChannels) c.label: c,
    };
    final list = <ChannelSpec>[
      for (final e in entries)
        if (e.visible && byLabel.containsKey(e.label)) byLabel[e.label]!,
    ];
    setState(() {
      _order = entries;
      _channels = list.isEmpty ? kTheaterChannels : list;
      if (_channel >= _channels.length) _channel = 0;
      if (_chip >= _spec.chips.length) _chip = 0;
    });
    trace('theater.channels',
        'n=${_channels.length} order=${_channels.map((c) => c.label).join('>')}');
  }

  ChannelSpec get _spec => _channels[_channel];
  ChipSpec get _chipSpec => _spec.chips[_chip];

  void _selectChannel(int i) {
    if (i == _channel) return;
    setState(() {
      _channel = i;
      _chip = 0;
    });
    _reload();
  }

  void _selectChip(int i) {
    if (i == _chip) return;
    setState(() => _chip = i);
    _reload();
  }

  void _reload() {
    _epoch++;
    _items.clear();
    _hgItems.clear();
    _hgError = null;
    _start = 0;
    if (_chipSpec.source == ChannelSource.hongguo) {
      _hasMore = false; // 红果一榜一次拉完，没有下一页
      _loadHongguo();
      return;
    }
    _hasMore = true;
    _loadMore();
  }

  Future<void> _loadMore() async {
    if (_loading || !_hasMore) return;
    setState(() => _loading = true);
    final epoch = _epoch;
    final start = _start;
    try {
      final chip = _chipSpec;
      // 2026-12-05：新增 tagRecommend（`{tv|movie}/recommend?tags=`）。
      // 集合（collection）总量只有 18~50 条，tag 接口每个都是 500 条
      // —— 这是龙哥说的「数量不全」的根因。
      final got = await switch (chip.source) {
        ChannelSource.recentHot => DoubanClient.recentHot(chip.category,
            start: start, limit: _limit),
        ChannelSource.collection => DoubanClient.collection(chip.value,
            start: start, limit: _limit),
        ChannelSource.tagRecommend => DoubanClient.tagRecommend(
            chip.kind, chip.tag,
            sort: chip.sort, start: start, limit: _limit),
        ChannelSource.hongguo =>
          Future<List<DoubanItem>>.value(const <DoubanItem>[]),
      };
      // 换了 tab/chip 之后的迟到响应：丢弃。
      if (epoch != _epoch || !mounted) return;
      setState(() {
        _items.addAll(got);
        _start = start + got.length;
        // 返回不足一页 = 到底了（豆瓣集合返回体量 18~250 不等，
        // 按条数判比猜总数稳）。
        if (got.length < _limit) _hasMore = false;
      });
      trace('theater.page',
          '${_spec.label}/${chip.label} start=$start n=${got.length}');
    } finally {
      if (mounted && epoch == _epoch) setState(() => _loading = false);
    }
  }

  /// 红果源才有短剧频道（黄果 / 采集源没有这条数据链路）。
  ///
  /// 为什么直接比 id 而不是 `UiFamily.isXpg`：那边只区分「采集源 vs 其他」，
  /// 这里要的是「只有红果可用」—— 黄果同样得挡掉，粒度对不上。
  bool get _hongguoAvailable => SourceStore.current == SourceStore.hg;

  /// 拉一档红果短剧（真人剧 / 漫剧 / 排行榜）。
  ///
  /// 三条路径：
  /// · 有缓存 → 直接填，**不打点也不打网络**（验收 #3：二次进同一档 trace 不增加）；
  /// · 没缓存 → 走 [HongguoChannel.load]（同档并发合并）；
  /// · 非红果源 → 不请求，body 显示一行灰字。
  Future<void> _loadHongguo() async {
    if (!_hongguoAvailable) return;
    final chip = _chipSpec;
    final tab = chip.hongguoTab;
    final epoch = _epoch;

    final cached = HongguoChannel.cached(tab);
    if (cached != null) {
      setState(() {
        _hgItems
          ..clear()
          ..addAll(cached);
        _hgLoading = false;
      });
      return;
    }

    setState(() {
      _hgLoading = true;
      _hgError = null;
    });
    try {
      final list = await HongguoChannel.load(tab);
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _hgItems
          ..clear()
          ..addAll(list);
      });
      trace('theater.page', '${_spec.label}/${chip.label} n=${list.length}');
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() => _hgError = Api.friendly(e));
      trace('theater.page.err', '${_spec.label}/${chip.label} ${e.runtimeType}');
    } finally {
      if (mounted && epoch == _epoch) setState(() => _hgLoading = false);
    }
  }

  /// 阶段 2 步骤 5（龙哥修正 ① 后的落点）：点卡片 → 搜索页 v2
  /// 自动带片名自动搜（任务书核心链路）。
  void _onTapItem(DoubanItem item) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => SearchPageV2(
        initialQuery: item.title,
        autoSearch: true,
      ),
    ));
  }

  /// 短剧海报点击：同上，带剧名进搜索（红果这条是补充入口，
  /// 主播放路径仍是从 feed/详情进播放页）。
  void _onTapPoster(String title) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => SearchPageV2(
        initialQuery: title,
        autoSearch: true,
      ),
    ));
  }

  /// VodCard → PosterEntry：标题、封面、热度三件套（任务书 §3.2）。
  ///
  /// 封面传**原始地址**，由 `RetryNetworkImage` 内部经 `Api.img` 包成本机
  /// `/img` 代理（红果封面既有链路）—— 这里再包一次会套两层代理。
  List<PosterEntry> _posterEntries() {
    return <PosterEntry>[
      for (final vod in _hgItems)
        PosterEntry(
          title: vod.name,
          cover: vod.cover,
          heatText: HongguoChannel.heatTextOf(vod),
          onTap: () => _onTapPoster(vod.name),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final isHongguo = _chipSpec.source == ChannelSource.hongguo;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildBrandBar(),
            _buildTabs(),
            _buildChips(),
            // 红果也要 chips 行：短剧的三档（真人剧/漫剧/排行榜）本身就是 chips。
            Expanded(
              child: isHongguo ? _buildHongguoBody() : _buildGridBody(),
            ),
          ],
        ),
      ),
    );
  }

  /// 顶部品牌行（沃TV `w199_movie.png` 实测）：`▶ 名称` 22sp w700 在左，
  /// 右侧三颗图标（搜索 / 菜单 / 头像），左右边距 21dp。
  Widget _buildBrandBar() {
    // 沃TV 实测：状态栏 37 起、logo 中心 78 → 品牌行高 72。
    return SizedBox(
      height: 70,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 21),
        child: Row(
          children: [
            Icon(Icons.play_arrow_rounded,
                size: 24, color: AppTheme.textMain),
            const SizedBox(width: 4),
            Text(
              'HeiHei短剧',
              style: TextStyle(
                fontSize: 22,
                height: 1.1,
                fontWeight: FontWeight.w700,
                color: AppTheme.textMain,
              ),
            ),
            const Spacer(),
            GestureDetector(
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const SearchPageV2()),
              ),
              behavior: HitTestBehavior.opaque,
              child: SizedBox(
                width: 44,
                height: 44,
                child: Icon(Icons.search, size: 24, color: AppTheme.textMain),
              ),
            ),
            const SizedBox(width: 18),
            GestureDetector(
              onTap: _openMenu,
              behavior: HitTestBehavior.opaque,
              // 2026-12-05：热区放大到 44 —— 原来只有 24dp 的 Icon，
              // 手指点偏两三 dp 就落空（真机反复点不弹菜单就是这个）。
              child: SizedBox(
                width: 44,
                height: 44,
                child: Icon(Icons.menu, size: 24, color: AppTheme.textMain),
              ),
            ),
            const SizedBox(width: 18),
            GestureDetector(
              onTap: () {
                final f = widget.onOpenMine;
                if (f != null) {
                  f();
                } else {
                  _toast('账号入口没接上');
                }
              },
              behavior: HitTestBehavior.opaque,
              child: SizedBox(
                width: 44,
                height: 44,
                child: Center(
                  child: Container(
                    width: 26,
                    height: 26,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border:
                          Border.all(color: AppTheme.cardBorder, width: 1.2),
                    ),
                    child: Icon(Icons.person_outline,
                        size: 16, color: AppTheme.textMain),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 右上角菜单（2026-12-05）：设置 / 我的 / 关于。
  ///
  /// 原来点它只弹「菜单还没接」——龙哥明确点了这个问题。
  void _openMenu() {
    trace('theater.menu', 'open');
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(14))),
      builder: (c) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 10),
            ListTile(
              leading: const Icon(Icons.person_outline, size: 20),
              title: const Text('我的', style: TextStyle(fontSize: 15)),
              subtitle: const Text('夸克账号 / 观看历史',
                  style: TextStyle(fontSize: 12)),
              onTap: () {
                Navigator.pop(c);
                widget.onOpenMine?.call();
              },
            ),
            ListTile(
              leading: const Icon(Icons.search, size: 20),
              title: const Text('搜索资源', style: TextStyle(fontSize: 15)),
              subtitle: const Text('按片名找夸克分享',
                  style: TextStyle(fontSize: 12)),
              onTap: () {
                Navigator.pop(c);
                Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => const SearchPageV2()));
              },
            ),
            ListTile(
              leading: const Icon(Icons.settings_outlined, size: 20),
              title: const Text('设置', style: TextStyle(fontSize: 15)),
              onTap: () {
                Navigator.pop(c);
                Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => const SettingsPage()));
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  void _toast(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      duration: const Duration(seconds: 2),
    ));
  }

  /// 频道 tab（沃TV 实测）：15sp，选中 w700 黑 + 下方 **30×2** 黑短横，
  /// 未选 #8A8A8E；左起 21dp、间距 20dp。
  Widget _buildTabs() {
    // 沃TV 实测：频道行 110~165（55dp），文字中心 139。
    // U2（2026-12-07）：右侧加一个「全部频道」入口 —— 沃TV 那边在首页 ☰，
    // 我们按龙哥「只改剧场」的要求放在频道条右端，弹层几何与沃TV 逐像素对齐。
    return SizedBox(
      height: 53,
      child: Row(
        children: <Widget>[
          Expanded(child: _tabStrip()),
          SizedBox(
            width: 44,
            height: 44,
            child: IconButton(
              padding: EdgeInsets.zero,
              iconSize: 22,
              tooltip: '全部频道',
              onPressed: _openChannelSheet,
              icon: const Icon(Icons.grid_view_rounded,
                  color: Color(0xFF8A8A8E)),
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
    );
  }

  /// 弹「全部频道」：布局常量全在 [ChannelSheet] 里（都来自真机像素测量）。
  Future<void> _openChannelSheet() async {
    final labels = _channels.map((c) => c.label).toList();
    final picked = await ChannelSheet.show(context,
        labels: labels, current: _channel);
    if (!mounted) return;
    if (picked == null) return;
    if (picked < 0) {
      await _openAdjustSheet();
      return;
    }
    _selectChannel(picked);
  }

  /// 「调整频道顺序与显示」：改完才落盘，回来重排 tab。
  Future<void> _openAdjustSheet() async {
    final entries = _order.isEmpty
        ? await ChannelOrderStore.instance
            .load(kTheaterChannels.map((c) => c.label).toList())
        : _order;
    if (!mounted) return;
    final out = await ChannelAdjustSheet.show(context, entries: entries);
    if (out == null || !mounted) return;
    if (out.isEmpty) {
      // 恢复默认：清库后按编译期表重排
      await ChannelOrderStore.instance
          .load(kTheaterChannels.map((c) => c.label).toList());
      if (!mounted) return;
      _applyOrder(await ChannelOrderStore.instance
          .load(kTheaterChannels.map((c) => c.label).toList()));
      return;
    }
    await ChannelOrderStore.instance.save(out);
    if (!mounted) return;
    _applyOrder(out);
    _reload();
  }

  Widget _tabStrip() {
    return ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 21),
        itemCount: _channels.length,
        separatorBuilder: (_, _) => const SizedBox(width: 20),
        itemBuilder: (context, i) {
          final on = i == _channel;
          final ch = _channels[i];
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _selectChannel(i),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  ch.label,
                  style: TextStyle(
                    fontSize: 15,
                    height: 1.2,
                    fontWeight: on ? FontWeight.w700 : FontWeight.w400,
                    color: on
                        ? AppTheme.textMain
                        : const Color(0xFF8A8A8E),
                  ),
                ),
                const SizedBox(height: 6),
                // 未选也占位，避免选中时整行跳动。
                Container(
                  width: 30,
                  height: 2,
                  decoration: BoxDecoration(
                    color: on ? AppTheme.textMain : Colors.transparent,
                    borderRadius: BorderRadius.circular(1),
                  ),
                ),
              ],
            ),
          );
        },
    );
  }

  /// chips 胶囊行（沃TV 实测）：高 32、圆角 8、字号 13、左右 padding 14；
  /// 选中 #1A1A1A 底白字，未选 #E9EBEE 底黑字；间距 8、左边距 21。
  Widget _buildChips() {
    // 沃TV 实测：胶囊行 165~224（59dp），胶囊本身 32 居中。
    return SizedBox(
      height: 54,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 21),
        itemCount: _spec.chips.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, i) {
          final on = i == _chip;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _selectChip(i),
            child: Center(
              child: Container(
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: on ? const Color(0xFF1A1A1A) : const Color(0xFFE9EBEE),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  _spec.chips[i].label,
                  style: TextStyle(
                    fontSize: 13,
                    color: on ? Colors.white : AppTheme.textMain,
                    fontWeight: on ? FontWeight.w500 : FontWeight.w400,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildGridBody() {
    return CustomScrollView(
      key: ValueKey('$_channel-$_chip'),
      slivers: [
        if (_items.isEmpty && _loading)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: SizedBox(
                width: 26,
                height: 26,
                child: CircularProgressIndicator(strokeWidth: 2.4),
              ),
            ),
          )
        else if (_items.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text('加载失败或暂无内容',
                    style: TextStyle(fontSize: 13, color: AppTheme.textSub)),
                const SizedBox(height: 10),
                TextButton(
                  onPressed: _reload,
                  child: const Text('重新加载'),
                ),
              ],
            ),
          )
        else
          SliverPadding(
            // 与红果短剧网格对齐：两边都吃 pageMargin 左右边距
            //（步骤 4 复查时发现豆瓣分支漏了，2026-12-03 补）。
            padding: const EdgeInsets.fromLTRB(21, 8, 21, 0),
            sliver: ChannelGridSliver(
              items: _items,
              onTap: _onTapItem,
              onLoadMore: _loadMore,
              loading: _loading,
              hasMore: _hasMore,
            ),
          ),
        // 底部留出底栏高度（extendBody 不开启时网格不会钻进底栏）。
        const SliverPadding(padding: EdgeInsets.only(bottom: 12)),
      ],
    );
  }

  /// 短剧频道（红果）：2 列竖版海报 + 热度文案。
  ///
  /// 四态：非红果源（灰字）/ 首屏转圈 / 空态（失败或 0 条，给重新加载）/ 网格。
  Widget _buildHongguoBody() {
    if (!_hongguoAvailable) {
      return Center(
        child: Text(
          '当前源暂无短剧频道',
          style: TextStyle(fontSize: 13, color: AppTheme.textSub),
        ),
      );
    }
    if (_hgItems.isEmpty && _hgLoading) {
      return const Center(
        child: SizedBox(
          width: 26,
          height: 26,
          child: CircularProgressIndicator(strokeWidth: 2.4),
        ),
      );
    }
    if (_hgItems.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              _hgError ?? '暂无内容',
              style: TextStyle(fontSize: 13, color: AppTheme.textSub),
            ),
            const SizedBox(height: 10),
            TextButton(
              onPressed: () {
                // 失败态要丢掉缓存再拉，否则拿到的还是空榜。
                HongguoChannel.invalidate(_chipSpec.hongguoTab);
                _reload();
              },
              child: const Text('重新加载'),
            ),
          ],
        ),
      );
    }
    return CustomScrollView(
      key: ValueKey('hg-$_channel-$_chip'),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(21, 8, 21, 0),
          sliver: PosterGridSliver(
            entries: _posterEntries(),
            // 接口无分页参数：hasMore 固定 false，onLoadMore 传 null。
            onLoadMore: null,
            loading: false,
            hasMore: false,
          ),
        ),
        const SliverPadding(padding: EdgeInsets.only(bottom: 12)),
      ],
    );
  }
}
