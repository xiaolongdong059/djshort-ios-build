import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/net/api.dart';
import '../domain/models/vod.dart';
import '../domain/util/text_clean.dart';
import '../presentation/common/ui_metrics.dart';
import '../widgets/error_view.dart';
import '../xpg/pages/detail_page.dart' as xpg;
import '../xpg/pages/search_page.dart' as xpg_search;

/// 影视源剧场 · 方案 B「影院热榜」（2026-12-18 龙哥选定）。
///
/// 结构对齐评审稿 `docs/mockups/film-theater-options-20261218.html` 的方案 B：
///   1. 顶栏「影视剧场 / 每日更新 · 正在热播」+ 搜索圆钮；
///   2. 大字榜单 Tab：剧集 / 电影 / 综艺 / 动漫（选中加粗 + 橙色短横线）；
///   3. NO.1 主推大图（封面做底、压暗、标题 + 年份/分类/备注 + 评分）；
///   4. 「XX热榜」列表：排名号 + 海报 + 片名 + 评分 + 年份/地区/类型 + 2 行简介。
///
/// 数据走 `/api/j/list?id=<tagId>&vodOrderBy=hot`，与旧影视榜同一条接口
/// （LocalSource._cmsHotRank / CmsSource）。
const Color _kBg = Color(0xFFF7F3EC);
const Color _kInk = Color(0xFF231C15);
const Color _kSub = Color(0xFF8A7D6D);
const Color _kAccent = Color(0xFFC8553D);
const Color _kCard = Color(0xFFFFFDF9);

const List<({String label, int tagId})> _kTabs = [
  (label: '剧集', tagId: 3013),
  (label: '电影', tagId: 3011),
  (label: '综艺', tagId: 3025),
  (label: '动漫', tagId: 3029),
];

class CmsTheaterPage extends StatefulWidget {
  const CmsTheaterPage({super.key});

  @override
  State<CmsTheaterPage> createState() => _CmsTheaterPageState();
}

class _CmsTheaterPageState extends State<CmsTheaterPage> {
  int _index = 0;
  final Map<int, List<VodCard>> _cache = {};
  final Map<int, String> _errors = {};
  bool _loading = false;

  int get _tagId => _kTabs[_index].tagId;

  @override
  void initState() {
    super.initState();
    _load(_index);
  }

  Future<void> _load(int i, {bool force = false}) async {
    final tagId = _kTabs[i].tagId;
    if (!force && _cache.containsKey(tagId)) return;
    if (mounted) {
      setState(() {
        _loading = true;
        _errors.remove(tagId);
      });
    }
    try {
      final data = await Api.get('/api/j/list', {
        'id': '$tagId',
        'vodOrderBy': 'hot',
      });
      final secs = (data is Map ? data['sections'] : null) as List? ?? const [];
      final raw = secs.isEmpty
          ? const []
          : ((secs.first as Map)['items'] as List? ?? const []);
      final list = raw
          .map((e) => VodCard.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList();
      if (!mounted) return;
      setState(() {
        _cache[tagId] = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errors[tagId] = Api.friendly(e);
        _loading = false;
      });
    }
  }

  void _switchTab(int i) {
    if (i == _index) return;
    setState(() => _index = i);
    _load(i);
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
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          const Positioned.fill(child: ColoredBox(color: _kBg)),
          Positioned(
            top: -topPad,
            left: 0,
            right: 0,
            height: topPad + 120,
            child: const ColoredBox(color: _kBg),
          ),
          Positioned.fill(child: _buildContent()),
        ],
      ),
    );
  }

  Widget _buildContent() {
    final list = _cache[_tagId];
    final err = _errors[_tagId];
    final label = _kTabs[_index].label;
    return RefreshIndicator(
      color: _kAccent,
      backgroundColor: _kCard,
      onRefresh: () => _load(_index, force: true),
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverToBoxAdapter(child: _buildTop()),
          if (list == null && err == null && _loading)
            const SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: SizedBox(
                  width: 26,
                  height: 26,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.4,
                    color: _kAccent,
                  ),
                ),
              ),
            )
          else if (err != null)
            SliverFillRemaining(
              hasScrollBody: false,
              child: ErrorView(
                message: err,
                scrollable: false,
                onRetry: () => _load(_index, force: true),
              ),
            )
          else if (list == null || list.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: EmptyView(
                text: '$label暂无榜单数据',
                icon: Icons.movie_outlined,
              ),
            )
          else ...[
            SliverToBoxAdapter(child: _buildHero(list.first, label)),
            SliverToBoxAdapter(child: _buildSectionHeader(label)),
            if (list.length > 1)
              SliverPadding(
                padding: const EdgeInsets.only(bottom: 24),
                sliver: SliverList(
                  delegate: SliverChildBuilderDelegate(
                    (_, i) => Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: _RankRow(
                        vod: list[i + 1],
                        rank: i + 2,
                        onTap: () => _openDetail(list[i + 1]),
                      ),
                    ),
                    childCount: list.length - 1,
                  ),
                ),
              )
            else
              const SliverToBoxAdapter(child: SizedBox(height: 24)),
          ],
        ],
      ),
    );
  }

  void _openDetail(VodCard v) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => xpg.DetailPage(
          id: v.id,
          name: v.name,
          cover: v.cover,
        ),
      ),
    );
  }

  Widget _buildTop() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Row(
            children: [
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '影视剧场',
                      style: TextStyle(
                        fontSize: 21,
                        fontWeight: FontWeight.w700,
                        color: _kInk,
                        letterSpacing: .5,
                      ),
                    ),
                    SizedBox(height: 2),
                    Text(
                      '每日更新 · 正在热播',
                      style: TextStyle(fontSize: 11, color: _kSub),
                    ),
                  ],
                ),
              ),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const xpg_search.SearchPage(),
                  ),
                ),
                child: Container(
                  width: 34,
                  height: 34,
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: Color(0x146E5032),
                        blurRadius: 8,
                        offset: Offset(0, 2),
                      ),
                    ],
                  ),
                  child: const Icon(
                    Icons.search_rounded,
                    size: 18,
                    color: Color(0xFF7A6A58),
                  ),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              for (var i = 0; i < _kTabs.length; i++) ...[
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _switchTab(i),
                  child: Padding(
                    padding: const EdgeInsets.only(right: 18),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _kTabs[i].label,
                          style: TextStyle(
                            fontSize: i == _index ? 16 : 13.5,
                            fontWeight:
                                i == _index ? FontWeight.w700 : FontWeight.w500,
                            color: i == _index ? _kInk : const Color(0xFF847768),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Container(
                          width: 18,
                          height: 3,
                          decoration: BoxDecoration(
                            color:
                                i == _index ? _kAccent : Colors.transparent,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  String _metaOf(VodCard v) {
    return <String>[
      if (v.year > 0) '${v.year}',
      if (v.area.trim().isNotEmpty) v.area.trim(),
      if (v.cate.trim().isNotEmpty) v.cate.trim(),
      if (v.clazz.trim().isNotEmpty && v.clazz.trim() != v.cate.trim())
        v.clazz.trim(),
      if (v.remark.trim().isNotEmpty) v.remark.trim(),
    ].join(' · ');
  }

  Widget _buildHero(VodCard v, String tabLabel) {
    final score = v.stars > 0 ? v.stars.toStringAsFixed(1) : '';
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _openDetail(v),
      child: Container(
        height: 166,
        margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF7D2B1E), Color(0xFFC5522F), Color(0xFFE7A070)],
          ),
          boxShadow: const [
            BoxShadow(
              color: Color(0x33783C1E),
              blurRadius: 20,
              offset: Offset(0, 8),
            ),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (v.cover.trim().isNotEmpty)
              CachedNetworkImage(
                imageUrl: Api.img(v.cover),
                fit: BoxFit.cover,
                fadeInDuration: const Duration(milliseconds: 150),
                errorWidget: (_, _, _) => const SizedBox.shrink(),
                placeholder: (_, _) => const SizedBox.shrink(),
              ),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: [0.0, 0.45, 1.0],
                  colors: [
                    Color(0x22000000),
                    Color(0x55000000),
                    Color(0xCC000000),
                  ],
                ),
              ),
            ),
            Positioned(
              left: 14,
              top: 12,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: const Color(0x59000000),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  'NO.1 实时榜首 · $tabLabel',
                  style: const TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
            Positioned(
              left: 14,
              right: 70,
              bottom: 12,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    v.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                      height: 1.2,
                      shadows: [Shadow(color: Color(0x66000000), blurRadius: 6)],
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    _metaOf(v),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 10.5,
                      color: Color(0xD9FFFFFF),
                    ),
                  ),
                ],
              ),
            ),
            if (score.isNotEmpty)
              Positioned(
                right: 14,
                bottom: 12,
                child: Text(
                  score,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFFFD66B),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildSectionHeader(String label) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Text(
            '$label热榜',
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: _kInk,
            ),
          ),
          const Spacer(),
          const Text(
            '根据热度整理 · 不定时更新',
            style: TextStyle(fontSize: 11, color: _kSub),
          ),
        ],
      ),
    );
  }
}

class _RankRow extends StatelessWidget {
  const _RankRow({required this.vod, required this.rank, required this.onTap});
  final VodCard vod;
  final int rank;
  final VoidCallback onTap;

  String get _meta => <String>[
        if (vod.year > 0) '${vod.year}',
        if (vod.area.trim().isNotEmpty) vod.area.trim(),
        if (vod.cate.trim().isNotEmpty) vod.cate.trim(),
        if (vod.clazz.trim().isNotEmpty && vod.clazz.trim() != vod.cate.trim())
          vod.clazz.trim(),
        if (vod.remark.trim().isNotEmpty) vod.remark.trim(),
      ].join(' · ');

  @override
  Widget build(BuildContext context) {
    final score = vod.stars > 0 ? vod.stars.toStringAsFixed(1) : '';
    final hot = vod.heat.trim();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(9),
          decoration: BoxDecoration(
            color: _kCard,
            borderRadius: BorderRadius.circular(12),
            boxShadow: const [
              BoxShadow(
                color: Color(0x126E5032),
                blurRadius: 10,
                offset: Offset(0, 3),
              ),
            ],
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              SizedBox(
                width: 22,
                child: Center(
                  child: Text(
                    '$rank',
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: _kAccent,
                    ),
                  ),
                ),
              ),
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: SizedBox(
                  width: 58,
                  height: 82,
                  child: vod.cover.trim().isEmpty
                      ? const ColoredBox(color: Color(0xFFE9E1D6))
                      : CachedNetworkImage(
                          imageUrl: Api.img(vod.cover),
                          fit: BoxFit.cover,
                          fadeInDuration: const Duration(milliseconds: 150),
                          placeholder: (_, _) =>
                              const ColoredBox(color: Color(0xFFE9E1D6)),
                          errorWidget: (_, _, _) => const ColoredBox(
                            color: Color(0xFFE9E1D6),
                            child: Icon(
                              Icons.movie_outlined,
                              size: 22,
                              color: Color(0xFFB4A595),
                            ),
                          ),
                        ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            vod.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: _kInk,
                            ),
                          ),
                        ),
                        if (score.isNotEmpty || hot.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Text(
                            score.isNotEmpty ? score : hot,
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFFD97A2C),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _meta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 10, color: _kSub),
                    ),
                    if (cleanBrief(vod.brief).isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        cleanBrief(vod.brief),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 10,
                          height: 1.45,
                          color: Color(0xFF5F5548),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
