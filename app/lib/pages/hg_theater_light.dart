/// 红果剧场 · 日间流媒体版（2026-12-17 龙哥拍板的改版方案）
///
/// 取代旧的红果排行榜皮肤（深绿头图 + 类型行 + 榜单胶囊 + 白底列表）。
/// 只在「红果源 + 浅色模式」下启用；黄果 / 影视 / 网盘 / 深色模式继续走原
/// `rank_page.dart` 的旧界面（入口在 `theater_gate.dart` 的按源分派里）。
///
/// 页面结构（对齐评审稿 `artifacts/theater-ui/theater-light-streaming.html`）：
/// 1. 顶栏：剧场 + 日期；右上搜索 / 分享两颗白圆按钮；
/// 2. 白色搜索框（右端漏斗 = 类型筛选，弹六宫格）；
/// 3. 榜单胶囊：9 个榜横向滑动，选中橙底白字；
/// 4. 大卡横滑：NO.1 暖橙淡彩卡 / NO.2 淡紫淡彩卡 / 其余白卡，封面斜压右下；
/// 5. 两条海报栏：「本周热榜」（点「共 N 部 ›」进完整榜单）与
///    「新剧上线」（没有「新」角标数据时退化成「更多热剧」）；
/// 6. 完整榜单页：每条剧一张独立白卡（1px 边线 + 卡间距），带原创热度条。
///
/// 交互（龙哥 12-17 确认）：
/// - 点卡片 / 大卡 / 海报 → 半屏预览卡（立即播放 / 收藏 / 分享）；
/// - 长按 → 直接开播（保持旧版「红果点卡片直接播」的快捷路径）；
/// - 类型筛选走搜索框右端漏斗，不再铺一排文字；
/// - 下拉刷新重拉当前榜；返回键回首页 tab（外层 main 的 PopScope 兜底）。
library;

import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/net/api.dart';
import '../data/net/source_store.dart';
import '../data/store/fav_store.dart';
import '../domain/models/vod.dart';
import '../domain/util/text_clean.dart';
import '../infra/trace.dart';
import '../presentation/common/share_helper.dart';
import '../presentation/common/ui_metrics.dart';
import '../widgets/error_view.dart';
import 'hg_entry.dart';
import 'search_page.dart';

// ── 色板（取自评审稿） ──
const Color _kBg = Color(0xFFF4F5F8);
const Color _kInk = Color(0xFF12151C);
const Color _kSub = Color(0xFF8A90A0);
const Color _kOrange = Color(0xFFFF5A2E);
const Color _kOrangeText = Color(0xFFFF5A1F);
const Color _kBorder = Color(0xFFE4E7EF);
const Color _kMetaBold = Color(0xFF5F6675);
const Color _kBrief = Color(0xFF858C9C);

/// 榜单 tab → 后端 tagId（与 `rank_page.dart` 的 `_hgRankTabs` 同源，9 榜）。
const List<({String label, int tagId})> _kHgTabs = [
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

/// 黄果 7 榜 + 3 官方真榜 + 9 专题（与 rank_page._hyRankTabs 同源）；
/// 黄果剧场直接复用红果日间剧场皮。
/// 2026-12-27（龙哥「榜单太少，展示的全一点」）：追加 201/202/203 真榜、
/// 301~309 专题合集（HySource 里映射到 /api/ranks 与 /api/topics）。
const List<({String label, int tagId})> _kHyTabs = [
  (label: '短剧榜', tagId: 24),
  (label: '漫剧榜', tagId: 25),
  (label: '新剧榜', tagId: 111),
  (label: '精选榜', tagId: 106),
  (label: '口碑榜', tagId: 113),
  (label: '宝藏榜', tagId: 107),
  (label: '飙升榜', tagId: 110),
  (label: '热力榜', tagId: 201),
  (label: '推荐榜', tagId: 202),
  (label: '潜力榜', tagId: 203),
  (label: '原创爆款', tagId: 301),
  (label: '精品高分', tagId: 302),
  (label: '家庭伦理', tagId: 303),
  (label: '灵异诡事', tagId: 304),
  (label: '异界后宫', tagId: 305),
  (label: '校园青春', tagId: 306),
  (label: '末世重生', tagId: 307),
  (label: '百合女同', tagId: 308),
  (label: '田园乡村', tagId: 309),
];

List<({String label, int tagId})> get _tabs =>
    SourceStore.isHy ? _kHyTabs : _kHgTabs;

/// 类型筛选项 → 后端 type 参数（同旧版 `_typeLabels` / `_typeKeys`）。
const List<String> _kHgTypeLabels = ['全部', '系列剧', '漫剧', '真人剧', 'AI剧', '角色'];
List<String> get _typeLabelsFor =>
    SourceStore.isHy ? const <String>['全部'] : _kHgTypeLabels;
const List<String> _kHgTypeKeys = [
  'all',
  'series',
  'comic',
  'human',
  'ai',
  'actor',
];
List<String> get _typeKeysFor =>
    SourceStore.isHy ? const <String>['all'] : _kHgTypeKeys;

// ────────────────────────────── 文案 / 数据小工具 ──────────────────────────────

/// 热度文案：沿用旧版口径（有描述词原样显示，否则补「推荐」；heat 空时用 heatNum）。
String _heatText(VodCard v) {
  const words = ['推荐', '期待', '收藏', '热度', '播放', '点赞', '追更', '在看'];
  final h = v.heat.trim();
  if (h.isNotEmpty) return words.any(h.contains) ? h : '$h推荐';
  final n = v.heatNum;
  if (n <= 0) return '';
  if (n >= 100000000) return '${(n / 100000000).toStringAsFixed(1)}亿推荐';
  if (n >= 10000) return '${(n / 10000).round()}万推荐';
  return '$n推荐';
}

/// 数字缩写（万 / 亿，保留一位小数）。
String _numText(int n) {
  if (n >= 100000000) return '${(n / 100000000).toStringAsFixed(1)}亿';
  if (n >= 10000) return '${(n / 10000).toStringAsFixed(1)}万';
  return '$n';
}

/// 点赞文案；无点赞数据返回空串。
String _likeLabel(VodCard v) => v.like > 0 ? '${_numText(v.like)}点赞' : '';

/// 类型 / 题材 / 演员（与旧版 `_RankItem._infoItems` 同口径，去重）。
List<String> _infoItems(VodCard v) {
  final actors = v.actor
      .split(RegExp(r'[,，、/ ]'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
  final seen = <String>{};
  return <String>[
    v.ctype.isNotEmpty ? v.ctype : v.cate,
    v.clazz,
    actors.isNotEmpty ? actors[0] : '',
    actors.length > 1 ? actors[1] : '',
  ].where((e) => e.isNotEmpty && seen.add(e)).toList();
}

String _typeLine(VodCard v) => _infoItems(v).take(2).join(' · ');

/// 网络封面（统一占位 / 失败样式，走 `Api.img` 代理，与旧页面一致）。
Widget _netCover(String cover, {BoxFit fit = BoxFit.cover}) {
  if (cover.trim().isEmpty) return const ColoredBox(color: Color(0xFFE9ECF2));
  return CachedNetworkImage(
    imageUrl: Api.img(cover),
    fit: fit,
    fadeInDuration: const Duration(milliseconds: 150),
    placeholder: (_, _) => const ColoredBox(color: Color(0xFFE9ECF2)),
    errorWidget: (_, _, _) => const ColoredBox(
      color: Color(0xFFE9ECF2),
      child: Center(
        child: Icon(Icons.movie_outlined, size: 22, color: Color(0xFFA7AEBB)),
      ),
    ),
  );
}

/// 顶栏白色圆按钮（搜索 / 分享 / 返回）。
Widget _circleIcon(IconData icon, VoidCallback onTap) {
  return GestureDetector(
    onTap: onTap,
    behavior: HitTestBehavior.opaque,
    child: Container(
      width: 36,
      height: 36,
      decoration: BoxDecoration(
        color: Colors.white,
        shape: BoxShape.circle,
        border: Border.all(color: _kBorder),
        boxShadow: const [
          BoxShadow(
            color: Color(0x0D141928),
            blurRadius: 6,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: Icon(icon, size: 17, color: const Color(0xFF232834)),
    ),
  );
}

/// 名次徽章配色（1 金 / 2 银 / 3 铜；其余返回 null → 深色玻璃底）。
List<Color>? _badgeGradient(int rank) {
  if (rank == 1) return const [Color(0xFFFFB03A), Color(0xFFFF5A2A)];
  if (rank == 2) return const [Color(0xFF9FB4CC), Color(0xFF6F8199)];
  if (rank == 3) return const [Color(0xFFE3A06F), Color(0xFFB96A3F)];
  return null;
}

/// 半屏预览卡 → 是否点了「立即播放」。
Future<void> _showVodPreview(BuildContext context, VodCard vod) async {
  trace(
    'hgtheater.preview',
    '${vod.id} ${vod.name.length > 12 ? '${vod.name.substring(0, 12)}…' : vod.name}',
  );
  final play = await showModalBottomSheet<bool>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (_) => _PreviewSheet(vod: vod),
  );
  if (play == true && context.mounted) {
    openHgPlayerPage(context, id: vod.id, name: vod.name, cover: vod.cover);
  }
}

void _directPlay(BuildContext context, VodCard vod) {
  trace('hgtheater.play', 'id=${vod.id} longpress=1');
  openHgPlayerPage(context, id: vod.id, name: vod.name, cover: vod.cover);
}

/// 类型筛选半屏（六宫格）→ 返回选中的下标。
Future<int?> _showTypeSheet(BuildContext context, int current) {
  return showModalBottomSheet<int>(
    context: context,
    backgroundColor: Colors.transparent,
    builder: (ctx) => Material(
      color: const Color(0xFFFDFDFE),
      borderRadius: const BorderRadius.vertical(top: Radius.circular(26)),
      clipBehavior: Clip.antiAlias,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 10, 18, 22),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 38,
                  height: 4,
                  decoration: BoxDecoration(
                    color: const Color(0xFFD9DEE8),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              const Text(
                '看哪种类型？',
                style: TextStyle(
                  fontFamily: 'DouYin',
                  fontWeight: FontWeight.w700,
                  fontSize: 18,
                  color: _kInk,
                ),
              ),
              const SizedBox(height: 2),
              const Text(
                '选完马上刷新当前榜，不会离开这个页面',
                style: TextStyle(fontSize: 11.5, color: _kSub),
              ),
              const SizedBox(height: 14),
              GridView.count(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                crossAxisCount: 3,
                mainAxisSpacing: 9,
                crossAxisSpacing: 9,
                childAspectRatio: 2.25,
                children: [
                  for (var i = 0; i < _typeLabelsFor.length; i++)
                    GestureDetector(
                      onTap: () => Navigator.of(ctx).pop(i),
                      behavior: HitTestBehavior.opaque,
                      child: Container(
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: i == current
                              ? const Color(0xFFFFECE1)
                              : const Color(0xFFF3F4F7),
                          borderRadius: BorderRadius.circular(13),
                          border: Border.all(
                            color: i == current
                                ? const Color(0xFFFF7A3D)
                                : Colors.transparent,
                            width: 1.5,
                          ),
                        ),
                        child: Text(
                          _typeLabelsFor[i],
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: i == current
                                ? FontWeight.w800
                                : FontWeight.w600,
                            color: i == current
                                ? const Color(0xFFE8501E)
                                : const Color(0xFF4F5666),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

// ────────────────────────────── 主页面 ──────────────────────────────

class HgTheaterLightPage extends StatefulWidget {
  const HgTheaterLightPage({super.key, this.onBack});
  final VoidCallback? onBack;

  @override
  State<HgTheaterLightPage> createState() => _HgTheaterLightPageState();
}

class _HgTheaterLightPageState extends State<HgTheaterLightPage> {
  int _rankIndex = 0;
  int _typeIndex = 0;

  final Map<String, List<VodCard>> _cache = {};
  final Map<String, String> _errors = {};
  // 2026-12-27：各榜/专题的总条数（黄果 `_list` 新加的 `total`）—— 头部「共 N 部」用真数，不再拿本页 20 条当总数。
  final Map<String, int> _totals = {};

  int get _safeRank =>
      _rankIndex >= 0 && _rankIndex < _tabs.length ? _rankIndex : 0;

  String _keyOf(int rank, int typeIdx) =>
      '${_typeKeysFor[typeIdx]}:${_tabs[rank].tagId}';

  List<VodCard>? get _list => _cache[_keyOf(_safeRank, _typeIndex)];
  String? get _err => _errors[_keyOf(_safeRank, _typeIndex)];

  @override
  void initState() {
    super.initState();
    _load(_rankIndex);
  }

  Future<void> _load(int i, {bool force = false}) async {
    final idx = i >= 0 && i < _tabs.length ? i : 0;
    final key = _keyOf(idx, _typeIndex);
    if (!force && _cache.containsKey(key)) return;
    setState(() {
      _errors.remove(key);
    });
    try {
      final data = await Api.get('/api/j/list', {
        'id': '${_tabs[idx].tagId}',
        'type': _typeKeysFor[_typeIndex],
        'vodOrderBy': 'hot',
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
        _cache[key] = list;
        if (tot > 0) {
          _totals[key] = tot;
        } else if (!_totals.containsKey(key)) {
          _totals[key] = list.length;
        }
      });
      trace(
        'hgtheater.page',
        '${_tabs[idx].label}/${_typeLabelsFor[_typeIndex]} n=${list.length}',
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errors[key] = Api.friendly(e);
      });
      trace(
        'hgtheater.page.err',
        '${_tabs[idx].label}/${_typeLabelsFor[_typeIndex]} ${e.runtimeType}',
      );
    }
  }

  void _switchRank(int i) {
    if (i == _rankIndex) return;
    setState(() => _rankIndex = i);
    _load(i);
  }

  void _switchType(int i) {
    if (i == _typeIndex) return;
    setState(() {
      _typeIndex = i;
      _errors.clear();
      _cache.clear();
    });
    _load(_rankIndex);
  }

  Future<void> _openTypeSheet() async {
    final picked = await _showTypeSheet(context, _typeIndex);
    if (!mounted || picked == null || picked == _typeIndex) return;
    _switchType(picked);
  }

  Future<void> _refresh() async {
    await _load(_rankIndex, force: true);
  }

  void _openSearch() {
    Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => const SearchPage()));
  }

  void _shareCurrentRank() {
    final label = _tabs[_safeRank].label;
    final brand = SourceStore.isHy ? '黄果' : '红果';
    ShareHelper.shareVod(
      context,
      name: '$brand$label',
      intro: '$brand热榜每天 12:00 更新，来看看今天哪部短剧最火',
    );
  }

  void _openFullList(List<VodCard> items) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _HgRankListPage(
          rankIndex: _safeRank,
          initialItems: items,
          initialTypeIndex: _typeIndex,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final topPad = statusBarHeight(context);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.dark,
        statusBarBrightness: Brightness.light,
      ),
      child: ColoredBox(
        color: _kBg,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            // 顶部淡暖橙 → 冷浅灰渐隐（延伸到状态栏后面）
            Positioned(
              top: -topPad,
              left: 0,
              right: 0,
              height: topPad + 260,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0xFFFFE9DC), Color(0xFFF8F3F1), _kBg],
                      stops: [0.0, 0.55, 1.0],
                    ),
                  ),
                ),
              ),
            ),
            Positioned.fill(
              child: RefreshIndicator(
                color: _kOrange,
                backgroundColor: Colors.white,
                onRefresh: _refresh,
                child: CustomScrollView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  slivers: [
                    SliverToBoxAdapter(child: _buildTopArea()),
                    ..._buildBodySlivers(),
                    const SliverToBoxAdapter(child: SizedBox(height: 24)),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopArea() {
    final now = DateTime.now();
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 10, 18, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '剧场',
                      style: TextStyle(
                        fontFamily: 'DouYin',
                        fontWeight: FontWeight.w700,
                        fontSize: 29,
                        height: 1.12,
                        letterSpacing: 1,
                        color: _kInk,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${now.month}月${now.day}日更新 · ${SourceStore.isHy ? '黄果热榜' : '红果热榜'}',
                      style: const TextStyle(fontSize: 11.5, color: _kSub),
                    ),
                  ],
                ),
              ),
              _circleIcon(Icons.search_rounded, _openSearch),
              const SizedBox(width: 8),
              _circleIcon(Icons.ios_share_rounded, _shareCurrentRank),
            ],
          ),
          const SizedBox(height: 12),
          // 搜索框（右端漏斗 = 类型筛选）
          GestureDetector(
            onTap: _openSearch,
            behavior: HitTestBehavior.opaque,
            child: Container(
              height: 38,
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(19),
                border: Border.all(color: _kBorder),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x0A141928),
                    blurRadius: 6,
                    offset: Offset(0, 2),
                  ),
                ],
              ),
              child: Row(
                children: [
                  const SizedBox(width: 14),
                  const Icon(
                    Icons.search_rounded,
                    size: 15,
                    color: Color(0xFF8D93A3),
                  ),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      '搜剧名、演员、类型',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: Color(0xFF8D93A3),
                      ),
                    ),
                  ),
                  if (_typeLabelsFor.length > 1)
                    GestureDetector(
                      onTap: _openTypeSheet,
                      behavior: HitTestBehavior.opaque,
                      child: Container(
                        width: 28,
                        height: 28,
                        margin: const EdgeInsets.only(right: 5),
                        decoration: const BoxDecoration(
                          color: Color(0xFFF1F3F8),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.tune_rounded,
                          size: 14,
                          color: Color(0xFF5C6373),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: 32,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: _tabs.length,
              separatorBuilder: (_, _) => const SizedBox(width: 6),
              itemBuilder: (_, i) => _rankPill(i),
            ),
          ),
        ],
      ),
    );
  }

  Widget _rankPill(int i) {
    final on = i == _rankIndex;
    return GestureDetector(
      onTap: () => _switchRank(i),
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: on ? _kOrange : Colors.white,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: on ? _kOrange : _kBorder),
          boxShadow: on
              ? const [
                  BoxShadow(
                    color: Color(0x40FF5A2E),
                    blurRadius: 10,
                    offset: Offset(0, 4),
                  ),
                ]
              : null,
        ),
        child: Text(
          _tabs[i].label,
          maxLines: 1,
          style: TextStyle(
            fontSize: 12.5,
            height: 1.2,
            fontWeight: on ? FontWeight.w700 : FontWeight.w600,
            color: on ? Colors.white : const Color(0xFF5C6373),
          ),
        ),
      ),
    );
  }

  List<Widget> _buildBodySlivers() {
    final list = _list;
    final err = _err;
    final label = _tabs[_safeRank].label;

    if (list == null && err == null) {
      // 首屏转圈（或切榜后还没缓存）
      return const [
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.only(top: 150),
            child: Center(
              child: SizedBox(
                width: 26,
                height: 26,
                child: CircularProgressIndicator(
                  strokeWidth: 2.4,
                  color: _kOrange,
                ),
              ),
            ),
          ),
        ),
      ];
    }
    if (err != null) {
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(top: 70),
            child: ErrorView(
              message: err,
              scrollable: false,
              onRetry: () => _load(_safeRank, force: true),
            ),
          ),
        ),
      ];
    }
    final items = list ?? const <VodCard>[];
    if (items.isEmpty) {
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(top: 120),
            child: Column(
              children: [
                const Icon(
                  Icons.leaderboard_outlined,
                  size: 34,
                  color: Color(0xFFB4BBC8),
                ),
                const SizedBox(height: 10),
                Text(
                  '$label暂无数据',
                  style: const TextStyle(fontSize: 13, color: _kSub),
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: () => _load(_safeRank, force: true),
                  child: const Text(
                    '重新加载',
                    style: TextStyle(
                      color: _kOrange,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ];
    }

    final second = _secondRail(items);
    return [
      SliverToBoxAdapter(child: _heroStrip(items)),
      SliverToBoxAdapter(
        child: _railSection(
          title: '本周热榜',
          meta: '共 ${_totals[_keyOf(_safeRank, _typeIndex)] ?? items.length} 部 ›',
          items: items,
          asNew: false,
          startRank: 1,
          onMore: () => _openFullList(items),
        ),
      ),
      if (second.items.isNotEmpty)
        SliverToBoxAdapter(
          child: _railSection(
            title: second.title,
            meta: '每天 12:00 更新 ›',
            items: second.items,
            asNew: second.asNew,
            startRank: 5,
            onMore: () => _openFullList(items),
          ),
        ),
    ];
  }

  /// 第二条海报栏：数据里有 ≥4 条带「新」角标的就用「新剧上线」，
  /// 否则退化成「更多热剧」（榜尾的 10 条）——不硬编假数据。
  ({String title, bool asNew, List<VodCard> items}) _secondRail(
    List<VodCard> list,
  ) {
    final newer = list.where((v) => v.badge.contains('新')).toList();
    if (newer.length >= 4) {
      return (title: '新剧上线', asNew: true, items: newer.take(12).toList());
    }
    final rest = list.length > 4 ? list.sublist(4) : const <VodCard>[];
    return (title: '更多热剧', asNew: false, items: rest.take(10).toList());
  }

  Widget _heroStrip(List<VodCard> items) {
    final n = items.length > 8 ? 8 : items.length;
    return Padding(
      padding: const EdgeInsets.only(top: 13),
      child: SizedBox(
        height: 172,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 18),
          itemCount: n,
          separatorBuilder: (_, _) => const SizedBox(width: 12),
          itemBuilder: (_, i) => _HeroCard(
            vod: items[i],
            index: i,
            onTap: () => _showVodPreview(context, items[i]),
            onLongPress: () => _directPlay(context, items[i]),
          ),
        ),
      ),
    );
  }

  Widget _railSection({
    required String title,
    required String meta,
    required List<VodCard> items,
    required bool asNew,
    required int startRank,
    required VoidCallback onMore,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: 15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontFamily: 'DouYin',
                    fontWeight: FontWeight.w700,
                    fontSize: 15,
                    letterSpacing: .3,
                    color: _kInk,
                  ),
                ),
                const Spacer(),
                GestureDetector(
                  onTap: onMore,
                  behavior: HitTestBehavior.opaque,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                      meta,
                      style: const TextStyle(fontSize: 11, color: _kSub),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 186,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 18),
              itemCount: items.length,
              separatorBuilder: (_, _) => const SizedBox(width: 10),
              itemBuilder: (_, i) => _PosterTile(
                vod: items[i],
                isNew: asNew,
                rank: startRank + i,
                onTap: () => _showVodPreview(context, items[i]),
                onLongPress: () => _directPlay(context, items[i]),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ────────────────────────────── 大卡 ──────────────────────────────

class _HeroCard extends StatelessWidget {
  const _HeroCard({
    required this.vod,
    required this.index,
    required this.onTap,
    required this.onLongPress,
  });

  final VodCard vod;
  final int index;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final warm = index == 0;
    final alt = index == 1;
    final tagColor = warm
        ? _kOrange
        : alt
        ? const Color(0xFF7C5CFF)
        : _kInk;
    final heatColor = alt ? const Color(0xFF6A55D9) : _kOrangeText;
    final Gradient grad = warm
        ? const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFFFFE4D3), Color(0xFFFFFAF6)],
          )
        : alt
        ? const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFFEDE7FF), Color(0xFFFBFAFF)],
          )
        : const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Colors.white, Colors.white],
          );
    final borderColor = warm
        ? const Color(0xFFFFD9C4)
        : alt
        ? const Color(0xFFDDD5FA)
        : _kBorder;
    final shadowColor = warm
        ? const Color(0x29FF783C)
        : alt
        ? const Color(0x267C5CFF)
        : const Color(0x12141928);
    final heat = _heatText(vod);

    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      behavior: HitTestBehavior.opaque,
      child: Container(
        width: 302,
        height: 172,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          gradient: grad,
          border: Border.all(color: borderColor),
          boxShadow: [
            BoxShadow(
              color: shadowColor,
              blurRadius: 26,
              offset: const Offset(0, 12),
            ),
          ],
        ),
        child: Stack(
          children: [
            // 封面斜压右下角
            Positioned(
              right: 8,
              bottom: -18,
              child: Transform.rotate(
                angle: 0.087,
                child: Container(
                  width: 120,
                  height: 162,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.95),
                      width: 2,
                    ),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x47281E19),
                        blurRadius: 24,
                        offset: Offset(0, 14),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: _netCover(vod.cover),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 15, 16, 15),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: tagColor,
                      borderRadius: BorderRadius.circular(7),
                    ),
                    child: Text(
                      'NO.${index + 1}',
                      style: const TextStyle(
                        fontFamily: 'DouYin',
                        fontWeight: FontWeight.w700,
                        fontSize: 10,
                        height: 1.2,
                        letterSpacing: .8,
                        color: Colors.white,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: 168,
                    child: Text(
                      vod.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontFamily: 'DouYin',
                        fontWeight: FontWeight.w700,
                        fontSize: 18,
                        height: 1.28,
                        color: Color(0xFF181B24),
                      ),
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    _typeLine(vod),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: warm
                          ? const Color(0xFF93837A)
                          : alt
                          ? const Color(0xFF8B87A3)
                          : _kSub,
                    ),
                  ),
                  const Spacer(),
                  if (heat.isNotEmpty)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.local_fire_department_rounded,
                          size: 12,
                          color: heatColor,
                        ),
                        const SizedBox(width: 3),
                        Flexible(
                          child: Text(
                            heat,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                              color: heatColor,
                            ),
                          ),
                        ),
                      ],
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

// ────────────────────────────── 海报小卡 ──────────────────────────────

class _PosterTile extends StatelessWidget {
  const _PosterTile({
    required this.vod,
    required this.isNew,
    required this.rank,
    required this.onTap,
    required this.onLongPress,
  });

  final VodCard vod;
  final bool isNew;
  final int rank;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final heat = _heatText(vod);
    final like = _likeLabel(vod);
    final hasHeat = heat.isNotEmpty;
    final grad = isNew ? null : _badgeGradient(rank);
    final badge = isNew ? '新' : '$rank';
    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        width: 102,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Stack(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: SizedBox(
                    width: 102,
                    height: 143,
                    child: _netCover(vod.cover),
                  ),
                ),
                Positioned(
                  top: 6,
                  left: 6,
                  child: Container(
                    height: 20,
                    constraints: const BoxConstraints(minWidth: 20),
                    padding: const EdgeInsets.symmetric(horizontal: 5),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: isNew
                          ? _kOrange
                          : (grad == null ? const Color(0x9E0F1219) : null),
                      gradient: grad == null
                          ? null
                          : LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: grad,
                            ),
                      borderRadius: BorderRadius.circular(7),
                    ),
                    child: Text(
                      badge,
                      style: TextStyle(
                        fontFamily: 'DouYin',
                        fontWeight: FontWeight.w700,
                        fontSize: isNew ? 10 : 11,
                        height: 1.1,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              vod.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                height: 1.25,
                color: Color(0xFF161922),
              ),
            ),
            const SizedBox(height: 3),
            Row(
              children: [
                Icon(
                  hasHeat
                      ? Icons.local_fire_department_rounded
                      : Icons.favorite_border_rounded,
                  size: 10,
                  color: hasHeat ? _kOrangeText : const Color(0xFF9097A8),
                ),
                const SizedBox(width: 2),
                Expanded(
                  child: Text(
                    hasHeat ? heat : like,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      height: 1.2,
                      color: hasHeat ? _kOrangeText : const Color(0xFF9097A8),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ────────────────────────────── 半屏预览卡 ──────────────────────────────

class _PreviewSheet extends StatefulWidget {
  const _PreviewSheet({required this.vod});
  final VodCard vod;

  @override
  State<_PreviewSheet> createState() => _PreviewSheetState();
}

class _PreviewSheetState extends State<_PreviewSheet> {
  bool _busyFav = false;

  @override
  void initState() {
    super.initState();
    FavStore.ensureLoaded();
  }

  void _toast(String msg) {
    final sc = ScaffoldMessenger.maybeOf(context);
    if (sc == null) return;
    sc.hideCurrentSnackBar();
    sc.showSnackBar(
      SnackBar(
        content: Text(msg),
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _toggleFav() async {
    if (_busyFav) return;
    final v = widget.vod;
    setState(() => _busyFav = true);
    try {
      final now = await FavStore.toggle(
        id: v.id,
        name: v.name,
        cover: v.cover,
        remark: v.remark,
        year: v.year,
        area: v.area,
        stars: v.stars,
      );
      if (!mounted) return;
      _toast(now ? '已加入收藏' : '已取消收藏');
    } catch (_) {
      if (!mounted) return;
      _toast('收藏失败，稍后再试');
    } finally {
      if (mounted) setState(() => _busyFav = false);
    }
  }

  Widget _pill(String text, Color bg, Color fg) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        maxLines: 1,
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: fg),
      ),
    );
  }

  Widget _stat(String num, String label, {bool orange = true}) {
    return Padding(
      padding: const EdgeInsets.only(right: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            num,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w800,
              color: orange ? _kOrangeText : const Color(0xFF33302B),
            ),
          ),
          const SizedBox(height: 1),
          Text(
            label,
            style: const TextStyle(fontSize: 10.5, color: Color(0xFF9A9284)),
          ),
        ],
      ),
    );
  }

  Widget _roundAction({
    required IconData icon,
    required Color color,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        width: 50,
        height: 50,
        decoration: BoxDecoration(
          color: Colors.white,
          shape: BoxShape.circle,
          border: Border.all(color: const Color(0xFFE6DFD2)),
        ),
        child: Icon(icon, size: 20, color: color),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final v = widget.vod;
    final bottom = MediaQuery.of(context).padding.bottom;
    final heat = _heatText(v);
    final brief = cleanBrief(v.brief);
    final info = _infoItems(v);

    return Container(
      decoration: const BoxDecoration(
        color: Color(0xFFFDFDFE),
        borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
      ),
      padding: EdgeInsets.fromLTRB(18, 10, 18, 22 + bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Center(
            child: Container(
              width: 38,
              height: 4,
              decoration: BoxDecoration(
                color: const Color(0xFFD9DDE6),
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: Container(
                  width: 104,
                  height: 148,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x33190F08),
                        blurRadius: 20,
                        offset: Offset(0, 10),
                      ),
                    ],
                  ),
                  child: _netCover(v.cover),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      v.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontFamily: 'DouYin',
                        fontWeight: FontWeight.w700,
                        fontSize: 19,
                        height: 1.3,
                        color: _kInk,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        if (heat.isNotEmpty)
                          _pill(
                            '🔥 $heat',
                            const Color(0xFFFFECE3),
                            const Color(0xFFF0641E),
                          ),
                        for (final t in info.take(2))
                          _pill(
                            t,
                            const Color(0xFFF1F3F7),
                            const Color(0xFF5F6675),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        if (v.heatNum > 0) _stat(_numText(v.heatNum), '热度'),
                        if (v.like > 0)
                          _stat(_numText(v.like), '点赞', orange: false),
                        if (v.remark.trim().isNotEmpty)
                          Flexible(
                            child: _stat(v.remark.trim(), '状态', orange: false),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (brief.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 14),
              child: Text(
                brief,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12.5,
                  height: 1.7,
                  color: Color(0xFF6F695F),
                ),
              ),
            ),
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: GestureDetector(
                  onTap: () => Navigator.of(context).pop(true),
                  behavior: HitTestBehavior.opaque,
                  child: Container(
                    height: 50,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(25),
                      gradient: const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [Color(0xFFFF7A3D), Color(0xFFFF3B30)],
                      ),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x52FF4620),
                          blurRadius: 18,
                          offset: Offset(0, 10),
                        ),
                      ],
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.play_arrow_rounded,
                          size: 20,
                          color: Colors.white,
                        ),
                        SizedBox(width: 4),
                        Text(
                          '立即播放',
                          style: TextStyle(
                            fontFamily: 'DouYin',
                            fontWeight: FontWeight.w700,
                            fontSize: 16,
                            letterSpacing: .5,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 9),
              ValueListenableBuilder<int>(
                valueListenable: FavStore.revision,
                builder: (_, _, _) {
                  final faved = FavStore.isFaved(v.id);
                  return _roundAction(
                    icon: faved
                        ? Icons.favorite_rounded
                        : Icons.favorite_border_rounded,
                    color: faved
                        ? const Color(0xFFFF4D3D)
                        : const Color(0xFF4D473D),
                    onTap: _toggleFav,
                  );
                },
              ),
              const SizedBox(width: 9),
              _roundAction(
                icon: Icons.ios_share_rounded,
                color: const Color(0xFF4D473D),
                onTap: () => ShareHelper.shareVod(
                  context,
                  name: v.name,
                  remark: v.remark,
                  intro: brief,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ────────────────────────────── 完整榜单页 ──────────────────────────────

class _HgRankListPage extends StatefulWidget {
  const _HgRankListPage({
    required this.rankIndex,
    required this.initialItems,
    required this.initialTypeIndex,
  });

  final int rankIndex;
  final List<VodCard> initialItems;
  final int initialTypeIndex;

  @override
  State<_HgRankListPage> createState() => _HgRankListPageState();
}

class _HgRankListPageState extends State<_HgRankListPage> {
  late int _typeIndex;
  List<VodCard>? _items;
  String? _err;

  // 2026-12-27（龙哥「榜单太少，展示的全一点」→ 选「滚到底自动加载更多」）：
  // 完整榜单分页。只黄果源启用（`/api/j/list` 带 `page`；响应里新增的
  // `hasMore` / `total` 就是给这里用的）。红果路径保持原样（一次 20 条）。
  final ScrollController _scroll = ScrollController();
  int _page = 1;
  bool _hasMore = false;
  bool _totalKnown = false;
  int _total = 0;
  bool _loadingMore = false;
  bool _fetching = false;

  int get _tagId => _tabs[widget.rankIndex].tagId;
  String get _rankLabel => _tabs[widget.rankIndex].label;

  @override
  void initState() {
    super.initState();
    _typeIndex = widget.initialTypeIndex;
    _items = widget.initialItems;
    _scroll.addListener(_onScroll);
    if (SourceStore.isHy) {
      // 上一页只带过来 20 条 items，没带 total/hasMore —— 后台补拉第 1 页补齐
      unawaited(_fetchPage(1, replace: true, silent: true));
    }
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!SourceStore.isHy || _loadingMore || !_hasMore) return;
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    if (pos.maxScrollExtent - pos.pixels < 360) _loadMore();
  }

  Future<bool> _fetchPage(int page,
      {bool replace = false, bool silent = false}) async {
    if (_fetching) return false;
    _fetching = true;
    try {
      final data = await Api.get('/api/j/list', {
        'id': '$_tagId',
        'type': _typeKeysFor[_typeIndex],
        'vodOrderBy': 'hot',
        if (SourceStore.isHy) 'page': '$page',
      });
      final secs = (data is Map ? data['sections'] : null) as List? ?? const [];
      final raw = secs.isEmpty
          ? const []
          : ((secs.first as Map)['items'] as List? ?? const []);
      final list = raw
          .map((e) => VodCard.fromJson(e as Map<String, dynamic>))
          .toList();
      if (!mounted) return false;
      final bool more = data is Map && data['hasMore'] == true;
      final int? tot = (data is Map && data['total'] is num)
          ? (data['total'] as num).toInt()
          : null;
      setState(() {
        if (replace) {
          _items = list;
          _err = null;
        } else if (list.isNotEmpty) {
          final have = <int>{
            for (final v in _items ?? const <VodCard>[]) v.id
          };
          _items = <VodCard>[
            ...(_items ?? const <VodCard>[]),
            ...list.where((v) => have.add(v.id)),
          ];
        }
        _page = page;
        _hasMore = more;
        if (tot != null && tot > 0) {
          _total = tot;
          _totalKnown = true;
        } else if (!_totalKnown) {
          _total = _items?.length ?? 0;
        }
      });
      return true;
    } catch (e) {
      if (!mounted) return false;
      if (!silent) setState(() => _err = Api.friendly(e));
      return false;
    } finally {
      _fetching = false;
    }
  }

  Future<void> _loadMore() async {
    if (_loadingMore || !_hasMore || !SourceStore.isHy) return;
    setState(() => _loadingMore = true);
    await _fetchPage(_page + 1);
    if (mounted) setState(() => _loadingMore = false);
  }

  Future<void> _loadType({bool force = false}) async {
    if (!force && _items != null) return;
    if (SourceStore.isHy) {
      setState(() {
        _err = null;
        _page = 1;
        _hasMore = false;
        _totalKnown = false;
        _total = 0;
      });
      final ok = await _fetchPage(1, replace: true);
      if (!ok && mounted && _err == null) {
        setState(() => _err = '加载失败，下拉重试');
      }
      return;
    }
    setState(() {
      _err = null;
    });
    try {
      final data = await Api.get('/api/j/list', {
        'id': '$_tagId',
        'type': _typeKeysFor[_typeIndex],
        'vodOrderBy': 'hot',
      });
      final secs = (data is Map ? data['sections'] : null) as List? ?? const [];
      final raw = secs.isEmpty
          ? const []
          : ((secs.first as Map)['items'] as List? ?? const []);
      final list = raw
          .map((e) => VodCard.fromJson(e as Map<String, dynamic>))
          .toList();
      if (!mounted) return;
      setState(() {
        _items = list;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _err = Api.friendly(e);
      });
    }
  }

  Future<void> _openTypeSheet() async {
    final picked = await _showTypeSheet(context, _typeIndex);
    if (!mounted || picked == null || picked == _typeIndex) return;
    setState(() {
      _typeIndex = picked;
      _items = null;
      _err = null;
    });
    _loadType(force: true);
  }

  Future<void> _refresh() => _loadType(force: true);

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final items = _items;
    final int countTotal =
        (_totalKnown && _total > 0) ? _total : (items?.length ?? 0);
    final countText = items == null ? '' : ' · 共 $countTotal 部';
    final typeName = _typeLabelsFor[_typeIndex];
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.dark,
        statusBarBrightness: Brightness.light,
      ),
      child: Scaffold(
        backgroundColor: _kBg,
        body: SafeArea(
          bottom: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
                child: Row(
                  children: [
                    _circleIcon(
                      Icons.chevron_left_rounded,
                      () => Navigator.of(context).maybePop(),
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _rankLabel,
                            style: const TextStyle(
                              fontFamily: 'DouYin',
                              fontWeight: FontWeight.w700,
                              fontSize: 19,
                              height: 1.2,
                              letterSpacing: .4,
                              color: _kInk,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${now.month}月${now.day}日 12:00 更新$countText · 按热度排',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 10.5,
                              color: _kSub,
                            ),
                          ),
                        ],
                      ),
                    ),
                    _circleIcon(
                      Icons.search_rounded,
                      () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const SearchPage(),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 12, 18, 0),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    GestureDetector(
                      onTap: _openTypeSheet,
                      behavior: HitTestBehavior.opaque,
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(10, 6, 11, 6),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: const Color(0xFFFFD2BF)),
                          boxShadow: const [
                            BoxShadow(
                              color: Color(0x14FF6E3C),
                              blurRadius: 6,
                              offset: Offset(0, 2),
                            ),
                          ],
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.tune_rounded,
                              size: 13,
                              color: Color(0xFFE8501E),
                            ),
                            const SizedBox(width: 4),
                            Text(
                              typeName,
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFFE8501E),
                              ),
                            ),
                            const SizedBox(width: 1),
                            const Icon(
                              Icons.keyboard_arrow_down_rounded,
                              size: 15,
                              color: Color(0xFFFF8F66),
                            ),
                          ],
                        ),
                      ),
                    ),
                    Text(
                      '类型筛选 · 全部 ${_typeLabelsFor.length} 项',
                      style: const TextStyle(fontSize: 11, color: _kSub),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: RefreshIndicator(
                  color: _kOrange,
                  backgroundColor: Colors.white,
                  onRefresh: _refresh,
                  child: _buildList(items, countText),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildList(List<VodCard>? items, String countText) {
    if (items == null && _err == null) {
      return const Center(
        child: SizedBox(
          width: 26,
          height: 26,
          child: CircularProgressIndicator(strokeWidth: 2.4, color: _kOrange),
        ),
      );
    }
    if (_err != null) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 90),
            child: ErrorView(
              message: _err!,
              onRetry: () => _loadType(force: true),
            ),
          ),
        ],
      );
    }
    final list = items ?? const <VodCard>[];
    if (list.isEmpty) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 110),
            child: Column(
              children: [
                const Icon(
                  Icons.leaderboard_outlined,
                  size: 34,
                  color: Color(0xFFB4BBC8),
                ),
                const SizedBox(height: 10),
                const Text(
                  '该类型暂无数据',
                  style: TextStyle(fontSize: 13, color: _kSub),
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: () => _openTypeSheet(),
                  child: const Text(
                    '换个类型',
                    style: TextStyle(
                      color: _kOrange,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }
    // 热度条分母：当前列表里最大的 heatNum（全为 0 则按 heat 字符串不可比 → 不画条）
    var maxHeat = 0;
    for (final v in list) {
      if (v.heatNum > maxHeat) maxHeat = v.heatNum;
    }
    return ListView.builder(
      controller: _scroll,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 9, 16, 28),
      itemCount: list.length + ((_loadingMore || _hasMore) ? 1 : 0),
      itemBuilder: (_, i) {
        // 2026-12-27：列表底部加载条（滚到这儿自动拉下一页）
        if (i >= list.length) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 18),
            child: Center(
              child: _loadingMore
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: _kOrange),
                    )
                  : const SizedBox.shrink(),
            ),
          );
        }
        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _RankCard(
            vod: list[i],
            rank: i + 1,
            maxHeat: maxHeat,
            onTap: () => _showVodPreview(context, list[i]),
            onLongPress: () => _directPlay(context, list[i]),
          ),
        );
      },
    );
  }
}

/// 完整榜单的一条：独立白卡 + 1px 边线（龙哥 12-17：线条不能看不见）。
class _RankCard extends StatelessWidget {
  const _RankCard({
    required this.vod,
    required this.rank,
    required this.maxHeat,
    required this.onTap,
    required this.onLongPress,
  });

  final VodCard vod;
  final int rank;
  final int maxHeat;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  Color get _rankColor {
    if (rank == 1) return const Color(0xFFE89A1C);
    if (rank == 2) return const Color(0xFF8794A6);
    if (rank == 3) return const Color(0xFFC0764A);
    return const Color(0xFFA7AEBB);
  }

  @override
  Widget build(BuildContext context) {
    final items = _infoItems(vod);
    final heat = _heatText(vod);
    final like = _likeLabel(vod);
    final brief = cleanBrief(vod.brief);
    final frac = (maxHeat > 0 && vod.heatNum > 0)
        ? (vod.heatNum / maxHeat).clamp(0.06, 1.0)
        : null;

    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: _kBorder),
          boxShadow: const [
            BoxShadow(
              color: Color(0x0B141928),
              blurRadius: 6,
              offset: Offset(0, 2),
            ),
          ],
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox(
              width: 20,
              child: Center(
                child: Text(
                  '$rank',
                  style: TextStyle(
                    fontFamily: 'DouYin',
                    fontWeight: FontWeight.w700,
                    fontSize: 17,
                    color: _rankColor,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 9),
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: SizedBox(
                width: 56,
                height: 80,
                child: _netCover(vod.cover),
              ),
            ),
            const SizedBox(width: 11),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    vod.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: 'DouYin',
                      fontWeight: FontWeight.w700,
                      fontSize: 14.5,
                      height: 1.25,
                      color: _kInk,
                    ),
                  ),
                  const SizedBox(height: 3),
                  if (items.isNotEmpty)
                    Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: items.first,
                            style: const TextStyle(
                              color: _kMetaBold,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (items.length > 1)
                            TextSpan(
                              text: ' · ${items.skip(1).join(' · ')}',
                              style: const TextStyle(color: _kSub),
                            ),
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11, height: 1.3),
                    ),
                  if (brief.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      brief,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11.5,
                        height: 1.3,
                        color: _kBrief,
                      ),
                    ),
                  ],
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      if (frac != null) ...[
                        SizedBox(
                          width: 88,
                          height: 4,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(2),
                            child: ColoredBox(
                              color: const Color(0xFFFFE3D6),
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: FractionallySizedBox(
                                  widthFactor: frac,
                                  heightFactor: 1,
                                  child: const DecoratedBox(
                                    decoration: BoxDecoration(
                                      gradient: LinearGradient(
                                        colors: [
                                          Color(0xFFFF7A3D),
                                          Color(0xFFFF4A2E),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                      ],
                      if (heat.isNotEmpty) ...[
                        const Icon(
                          Icons.local_fire_department_rounded,
                          size: 10,
                          color: _kOrangeText,
                        ),
                        const SizedBox(width: 2),
                        Flexible(
                          child: Text(
                            heat,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w800,
                              color: _kOrangeText,
                            ),
                          ),
                        ),
                      ],
                      if (like.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        const Icon(
                          Icons.favorite_border_rounded,
                          size: 10,
                          color: Color(0xFF9097A8),
                        ),
                        const SizedBox(width: 2),
                        Flexible(
                          child: Text(
                            _numText(vod.like),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 10.5,
                              color: Color(0xFF9097A8),
                            ),
                          ),
                        ),
                      ],
                    ],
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
