import 'dart:async';
import 'dart:ui' as ui;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/net/api.dart';
import '../data/store/fav_store.dart';
import '../data/store/history_store.dart';
import '../domain/models/vod.dart';
import '../domain/util/text_clean.dart';
import '../theme/app_theme.dart';
import 'hg_detail_logic.dart';
import 'hg_entry.dart';
import 'search_page.dart';

/// T142 · 红果源（hg）专属详情页。
///
/// 只给红果源用：搜索/剧场 → 直接开播（B 路线）→ 播放页 `onOpenDetail`
/// / 选集抽屉顶部剧名行 → 本页（二级页）。
///
/// 其它源（网盘/黄果/影视）继续走原 `DetailPage`，本文件零影响。
/// 外观与信息架构按 `docs/RESULTS/T140-红果双入口详情页测绘.md` §2 实测。
///
/// 本单不出包（STATUS: CODED）：页面未上真机，几何按 T140 实测 dp 值写死。
class HgDetailPage extends StatefulWidget {
  const HgDetailPage({
    super.key,
    required this.id,
    this.name = '',
    this.cover = '',
  });

  final int id;
  final String name;
  final String cover;

  @override
  State<HgDetailPage> createState() => _HgDetailPageState();
}

class _HgDetailPageState extends State<HgDetailPage> {
  final ScrollController _scroll = ScrollController();
  final Set<String> _followed = <String>{};

  VodDetail? _d;
  String? _error;
  bool _loading = true;
  bool _briefExpanded = false;
  bool _titleBarSolid = false;
  Color? _tint;
  List<VodCard> _recommend = const [];

  @override
  void initState() {
    super.initState();
    _load();
    _scroll.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    final solid = _scroll.hasClients && _scroll.offset > 32;
    if (solid != _titleBarSolid) setState(() => _titleBarSolid = solid);
  }

  Future<void> _load() async {
    try {
      final data = await Api.getDetail('${widget.id}');
      if (data is! Map) throw ApiException('详情返回格式不对');
      final d = VodDetail.fromJson(Map<String, dynamic>.from(data));
      if (!mounted) return;
      setState(() {
        _d = d;
        _loading = false;
      });
      unawaited(_loadRecommend());
      unawaited(_loadTint(d.cover.isNotEmpty ? d.cover : widget.cover));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = Api.friendly(e);
        _loading = false;
      });
    }
  }

  Future<void> _loadRecommend() async {
    try {
      final data = await Api.get('/api/j/recommend', {
        'id': '${widget.id}',
        'limit': '15',
      });
      if (!mounted) return;
      setState(() {
        _recommend = (data as List)
            .whereType<Map>()
            .map((e) => VodCard.fromJson(Map<String, dynamic>.from(e)))
            .where((v) => v.id != 0)
            .toList();
      });
    } catch (_) {
      // 猜你喜欢失败 → 区块不渲染（不弹错、不编数据）
    }
  }

  Future<void> _loadTint(String cover) async {
    final url = cover.isEmpty ? '' : Api.img(cover);
    if (url.isEmpty) return;
    final c = await _coverTintOf(url);
    if (!mounted || c == null) return;
    setState(() => _tint = c);
  }

  // ── 交互 ────────────────────────────────────────────────────────────

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(msg),
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
      ));
  }

  Future<void> _toggleFav(VodDetail d) async {
    final want = hgNextFavoriteState(FavStore.isFaved(d.id));
    try {
      await FavStore.toggle(
        id: d.id,
        name: d.name,
        cover: d.cover,
        remark: d.remark,
        year: d.year,
        area: d.area,
        stars: d.stars,
      );
      if (!mounted) return;
      _toast(want ? '收藏成功' : '已取消收藏');
    } catch (e) {
      if (!mounted) return;
      _toast('收藏失败：${Api.friendly(e)}');
    }
  }

  void _openPoster(VodDetail d) {
    final url = Api.img(d.cover.isNotEmpty ? d.cover : widget.cover);
    if (url.isEmpty) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _HgPosterPreview(url: url),
      ),
    );
  }

  void _openTag(String tag) {
    final q = hgTagSearchQuery(tag);
    if (q.isEmpty) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SearchPage(initialQuery: q),
      ),
    );
  }

  Future<void> _openSharePanel(VodDetail d) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(0, 14, 0, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('分享至',
                  style: TextStyle(
                    color: Color(0xFF222222),
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  )),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: [
                  _shareItem(ctx, '微信'),
                  _shareItem(ctx, '朋友圈'),
                  _shareItem(ctx, '海报分享'),
                  _shareItem(ctx, '复制链接', copyLink: true, d: d),
                  _shareItem(ctx, '更多'),
                ],
              ),
              const SizedBox(height: 14),
            ],
          ),
        ),
      ),
    );
  }

  Widget _shareItem(
    BuildContext sheetCtx,
    String label, {
    bool copyLink = false,
    VodDetail? d,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () async {
        Navigator.of(sheetCtx).pop();
        if (copyLink && d != null) {
          // 红果公开播放页 URL（catalog_meta.source 同构）
          final link = 'https://hongguoduanju.com/player/${d.id}';
          await Clipboard.setData(ClipboardData(text: link));
          _toast('链接已复制');
          return;
        }
        // 微信 / 朋友圈 / 海报分享 / 更多：本单未接分享 SDK
        _toast('该分享渠道尚未接入');
      },
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: const Color(0xFFF2F2F2),
              borderRadius: BorderRadius.circular(22),
            ),
            child: const Icon(Icons.share_outlined,
                size: 22, color: Color(0xFF444444)),
          ),
          const SizedBox(height: 6),
          Text(label,
              style: const TextStyle(color: Color(0xFF444444), fontSize: 11)),
        ],
      ),
    );
  }

  Future<void> _openMorePanel(VodDetail d) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            ListTile(
              title: const Text('屏蔽该作品',
                  style: TextStyle(color: Color(0xFF222222), fontSize: 15)),
              onTap: () {
                Navigator.of(ctx).pop();
                _toast('屏蔽功能尚未接入');
              },
            ),
            ListTile(
              title: const Text('举报',
                  style: TextStyle(color: Color(0xFF222222), fontSize: 15)),
              onTap: () {
                Navigator.of(ctx).pop();
                _toast('举报功能尚未接入');
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  // ── 渲染 ────────────────────────────────────────────────────────────

  int _epCountOf(VodDetail d) {
    if (d.episodes.isNotEmpty) return d.episodes.length;
    final m = RegExp(r'第?\s*(\d+)\s*集').firstMatch(d.remark);
    if (m != null) return int.tryParse(m.group(1) ?? '') ?? 0;
    final m2 = RegExp(r'^全\s*(\d+)\s*集$').firstMatch(d.remark.trim());
    return int.tryParse(m2?.group(1) ?? '') ?? 0;
  }

  @override
  Widget build(BuildContext context) {
    final d = _d;
    final colors = _backgroundOf(_tint ?? _fallbackTint(widget.id));
    return Scaffold(
      backgroundColor: colors[1],
      body: Stack(
        children: [
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: colors,
                ),
              ),
            ),
          ),
          if (_loading)
            const Center(child: CircularProgressIndicator(strokeWidth: 2.5))
          else if (d == null)
            _buildError()
          else
            _buildScroll(d),
          _buildTopBar(d),
          // 2026-12-30（龙哥）：从「我的 → 收藏」点进来时这页没有播放入口 ——
          // 底部补一颗「立即播放」（有观看史就接着上次那集）。
          if (!_loading && d != null)
            Positioned(
              left: 16,
              right: 16,
              bottom: MediaQuery.of(context).padding.bottom + 16,
              child: _buildPlayBar(d),
            ),
        ],
      ),
    );
  }

  /// 立即播放：观看史里有这部就从上次那集起（没有就第 1 集）。
  void _playNow(VodDetail d) {
    int ep = 0;
    for (final h in HistoryStore.cached) {
      if (h.id == widget.id) {
        ep = h.epIndex;
        break;
      }
    }
    openHgPlayerPage(
      context,
      id: widget.id,
      name: d.name.isNotEmpty ? d.name : widget.name,
      cover: d.cover.isNotEmpty ? d.cover : widget.cover,
      epIndex: ep,
    );
  }

  Widget _buildPlayBar(VodDetail d) {
    final double bottom = 0;
    return Padding(
      padding: EdgeInsets.only(bottom: bottom),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _playNow(d),
        child: Container(
          height: 48,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: AppTheme.accent,
            borderRadius: BorderRadius.circular(24),
            boxShadow: const [
              BoxShadow(color: Color(0x55000000), blurRadius: 10, offset: Offset(0, 4)),
            ],
          ),
          child: const Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.play_arrow_rounded, color: Colors.white, size: 24),
              SizedBox(width: 4),
              Text(
                '立即播放',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildError() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, color: Colors.white70, size: 36),
            const SizedBox(height: 10),
            Text(
              _error ?? '加载失败',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70, fontSize: 13),
            ),
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: () {
                setState(() {
                  _loading = true;
                  _error = null;
                });
                _load();
              },
              child: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  /// 顶栏：初始透明（只有图标），滚动后出实底 + 单行截断标题。
  Widget _buildTopBar(VodDetail? d) {
    final top = MediaQuery.of(context).padding.top;
    return Positioned(
      left: 0,
      right: 0,
      top: 0,
      child: Container(
        color: _titleBarSolid
            ? _backgroundOf(_tint ?? _fallbackTint(widget.id))[0]
                .withValues(alpha: 0.96)
            : Colors.transparent,
        padding: EdgeInsets.only(top: top),
        height: top + 56,
        child: Row(
          children: [
            IconButton(
              onPressed: () => Navigator.of(context).maybePop(),
              icon: const Icon(Icons.arrow_back_ios_new,
                  color: Colors.white, size: 22),
            ),
            Expanded(
              child: _titleBarSolid && d != null
                  ? Text(
                      hgEllipsizeTitle(d.name),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            IconButton(
              onPressed: d == null ? null : () => _openSharePanel(d),
              icon: const Icon(Icons.ios_share, color: Colors.white, size: 22),
            ),
            IconButton(
              onPressed: d == null ? null : () => _openMorePanel(d),
              icon: const Icon(Icons.more_vert, color: Colors.white, size: 22),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildScroll(VodDetail d) {
    final top = MediaQuery.of(context).padding.top;
    final tags = hgTagsOf(d.raw);
    final actors = hgPeopleOf(d.actor);
    final directors = hgPeopleOf(d.director);
    final favCount = hgFavoriteCountOf(d.raw);
    final epCount = _epCountOf(d);
    final brief = cleanBrief(d.brief);
    final hasStats = hgHasRating(d.stars) ||
        d.heat.isNotEmpty ||
        hgShowFavoriteCell(favCount);

    return CustomScrollView(
      controller: _scroll,
      slivers: [
        SliverToBoxAdapter(child: SizedBox(height: top + 56)),
        // ①/② hero：海报 + 剧名 + 全N集 + 收藏横条
        SliverToBoxAdapter(child: _buildHero(d, epCount)),
        const SliverToBoxAdapter(child: SizedBox(height: 16)),
        // ③ 三格数据
        if (hasStats)
          SliverToBoxAdapter(child: _buildStats(d, favCount)),
        // ④ 基本信息 + 简介 + 题材标签
        if (brief.isNotEmpty || tags.isNotEmpty)
          SliverToBoxAdapter(
              child: _buildBasicInfo(brief, tags)),
        // ⑤ 人物行（主演/导演；无演员的剧不渲染）
        if (actors.isNotEmpty || directors.isNotEmpty)
          SliverToBoxAdapter(
              child: _buildPeople(actors, directors)),
        // ⑦ 评分卡（只读：无评分提交接口）
        SliverToBoxAdapter(child: _buildRatingCard(d)),
        // ⑩ 猜你喜欢（/api/j/recommend，同系列；3 列小卡，片名两行完整显示季数）
        if (_recommend.length >= 2)
          SliverToBoxAdapter(child: _buildRecommend(d)),
        const SliverToBoxAdapter(child: SizedBox(height: 40)),
      ],
    );
  }

  Widget _buildHero(VodDetail d, int epCount) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(15.7, 8, 15.3, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          GestureDetector(
            onTap: () => _openPoster(d),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox(
                width: 97.7,
                height: 140.3,
                child: CachedNetworkImage(
                  imageUrl: Api.img(
                      d.cover.isNotEmpty ? d.cover : widget.cover),
                  fit: BoxFit.cover,
                  fadeInDuration: const Duration(milliseconds: 120),
                  placeholder: (_, _) =>
                      ColoredBox(color: Colors.white.withValues(alpha: 0.08)),
                  errorWidget: (_, _, _) => ColoredBox(
                    color: Colors.white.withValues(alpha: 0.08),
                    child: const Icon(Icons.movie_outlined,
                        color: Colors.white38, size: 28),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12.6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 剧名：20dp 粗体、两行；点无反应（T140 §2.1-2，n=2/2）
                Text(
                  d.name.isNotEmpty ? d.name : widget.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    height: 1.2,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  epCount > 0 ? '全$epCount集' : '',
                  style: const TextStyle(
                    color: Color(0xFFB7A9A9),
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 14),
                SizedBox(
                  height: 36,
                  width: double.infinity,
                  child: ValueListenableBuilder<int>(
                    valueListenable: FavStore.revision,
                    builder: (_, _, _) {
                      final on = FavStore.isFaved(d.id);
                      return FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: const Color(0xFF9A4642),
                          foregroundColor: Colors.white,
                          elevation: 0,
                          padding: EdgeInsets.zero,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                        onPressed: () => _toggleFav(d),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              on ? Icons.star_rounded : Icons.star_border_rounded,
                              size: 17,
                              color: on ? const Color(0xFFFFD54F) : Colors.white,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              on ? '已收藏' : '收藏',
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStats(VodDetail d, int? favCount) {
    final cells = <Widget>[
      _statCell(
        hgHasRating(d.stars) ? '★ ${d.stars.toStringAsFixed(1)} 分' : '暂无评分',
        '评分',
      ),
      if (d.heat.isNotEmpty) _statCell(d.heat, '红果热度值'),
      if (hgShowFavoriteCell(favCount))
        _statCell(hgFormatCount(favCount!), '累计收藏量'),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(15.7, 12, 15.3, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < cells.length; i++)
            Expanded(child: cells[i]),
        ],
      ),
    );
  }

  Widget _statCell(String value, String label) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 14.7,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          label,
          maxLines: 1,
          style: const TextStyle(color: Color(0xFFB7A9A9), fontSize: 11.5),
        ),
      ],
    );
  }

  Widget _buildBasicInfo(String brief, List<String> tags) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(15.7, 18, 15.3, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '基本信息',
            style: TextStyle(
              color: Colors.white,
              fontSize: 14,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (brief.isNotEmpty) ...[
            const SizedBox(height: 14),
            _HgExpandableBrief(
              text: brief,
              expanded: _briefExpanded,
              onToggle: () => setState(() => _briefExpanded = !_briefExpanded),
            ),
          ],
          if (tags.isNotEmpty) ...[
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final t in tags)
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _openTag(t),
                    child: Container(
                      padding:
                          const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.10),
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Text(
                        '$t ›',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.78),
                          fontSize: 11.3,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPeople(List<String> actors, List<String> directors) {
    return SizedBox(
      height: 108,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(15.7, 16, 15.3, 0),
        children: [
          for (final n in actors)
            _personCard(n, '主演'),
          for (final n in directors)
            _personCard(n, '导演'),
        ],
      ),
    );
  }

  Widget _personCard(String name, String role) {
    final followed = _followed.contains('$role:$name');
    return Padding(
      padding: const EdgeInsets.only(right: 18),
      child: SizedBox(
        width: 66,
        child: Column(
          children: [
            // 头像/名字 → 演员主页：无演员主页接口，先不跳页（T142 回执注明）
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {},
              child: Column(
                children: [
                  Container(
                    width: 43,
                    height: 43,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.16),
                      shape: BoxShape.circle,
                    ),
                    child: Text(
                      name.characters.isEmpty ? '?' : name.characters.first,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
              ),
            ),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {
                setState(() {
                  if (followed) {
                    _followed.remove('$role:$name');
                  } else {
                    _followed.add('$role:$name');
                  }
                });
              },
              child: Container(
                width: 42,
                height: 25.7,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: followed ? Colors.white : Colors.white,
                  borderRadius: BorderRadius.circular(13),
                ),
                child: Text(
                  followed ? '✓' : '+关注',
                  style: TextStyle(
                    color: followed ? const Color(0xFF9A4642) : Colors.black,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 5),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {},
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
            ),
            const SizedBox(height: 1),
            Text(
              role,
              maxLines: 1,
              style: const TextStyle(color: Color(0xFFB7A9A9), fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRatingCard(VodDetail d) {
    final filled = d.stars.clamp(0, 5).round();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 15.3, 0),
      child: Container(
        height: 48,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                hgHasRating(d.stars)
                    ? '${d.stars.toStringAsFixed(1)} 分 · 点击或滑动评分'
                    : '暂无评分 · 评分功能未接入',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.82),
                  fontSize: 12,
                ),
              ),
            ),
            // 只读 5 星：无评分提交接口 → 不挂手势（T142 降级注明）
            for (var i = 0; i < 5; i++)
              Padding(
                padding: const EdgeInsets.only(left: 3),
                child: Icon(
                  i < filled ? Icons.star_rounded : Icons.star_border_rounded,
                  size: 18,
                  color: i < filled
                      ? const Color(0xFFE8B34B)
                      : Colors.white.withValues(alpha: 0.35),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildRecommend(VodDetail d) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(13.6, 22, 13.6, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(left: 1),
            child: Text(
              '猜你喜欢',
              style: TextStyle(
                color: Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(height: 12),
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            padding: EdgeInsets.zero,
            itemCount: _recommend.length,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              crossAxisSpacing: 10,
              mainAxisSpacing: 14,
              childAspectRatio: 0.52,
            ),
            itemBuilder: (_, i) => _recommendCard(_recommend[i]),
          ),
        ],
      ),
    );
  }

  Widget _recommendCard(VodCard v) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      // B 路线同口径：红果源的推荐卡也直接开播，详情页走播放页二级入口
      onTap: () => openHgPlayerPage(context,
          id: v.id, name: v.name, cover: v.cover),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox(
                width: double.infinity,
                child: CachedNetworkImage(
                  imageUrl: Api.img(v.cover),
                  fit: BoxFit.cover,
                  placeholder: (_, _) =>
                      ColoredBox(color: Colors.white.withValues(alpha: 0.08)),
                  errorWidget: (_, _, _) => ColoredBox(
                    color: Colors.white.withValues(alpha: 0.08),
                    child: const Icon(Icons.movie_outlined,
                        color: Colors.white38, size: 28),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            v.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              height: 1.25,
            ),
          ),
          if (v.remark.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                v.remark,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    color: Color(0xFFB7A9A9), fontSize: 10.5),
              ),
            ),
        ],
      ),
    );
  }

  Color _fallbackTint(int id) =>
      HSLColor.fromAHSL(1, (id % 360).toDouble(), 0.30, 0.30).toColor();

  /// 底色：随封面变化的深色纵向渐变 + 白字（T140 §2.0）。
  List<Color> _backgroundOf(Color tint) {
    final hsl = HSLColor.fromColor(tint);
    final sat = (hsl.saturation * 0.55).clamp(0.0, 0.55);
    return [
      HSLColor.fromAHSL(1, hsl.hue, sat, 0.17).toColor(),
      HSLColor.fromAHSL(1, hsl.hue, sat, 0.27).toColor(),
    ];
  }
}

/// 简介：默认 2 行，点「展开」原地变 7 行；点「收起」回到 2 行。
class _HgExpandableBrief extends StatelessWidget {
  const _HgExpandableBrief({
    required this.text,
    required this.expanded,
    required this.onToggle,
  });

  final String text;
  final bool expanded;
  final VoidCallback onToggle;

  static const TextStyle _style = TextStyle(
    color: Color(0xE6FFFFFF),
    fontSize: 13,
    height: 22 / 13,
  );

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (_, cons) {
        final tp = TextPainter(
          text: TextSpan(text: text, style: _style),
          maxLines: hgBriefCollapsedLines,
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: cons.maxWidth);
        final needToggle = tp.didExceedMaxLines;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              text,
              maxLines:
                  expanded ? hgBriefExpandedLines : hgBriefCollapsedLines,
              overflow: TextOverflow.ellipsis,
              style: _style,
            ),
            if (needToggle)
              Align(
                alignment: Alignment.centerRight,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onToggle,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 2, left: 12),
                    child: Text(
                      expanded ? '收起' : '展开',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// 全屏海报预览（红果点海报 → PreviewImageActivity，T140 §2.1-2）。
class _HgPosterPreview extends StatelessWidget {
  const _HgPosterPreview({required this.url});

  final String url;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Positioned.fill(
            child: InteractiveViewer(
              minScale: 1,
              maxScale: 4,
              child: Center(
                child: CachedNetworkImage(
                  imageUrl: url,
                  fit: BoxFit.contain,
                  errorWidget: (_, _, _) => const Icon(
                    Icons.broken_image_outlined,
                    color: Colors.white38,
                    size: 48,
                  ),
                ),
              ),
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.only(left: 4),
              child: IconButton(
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.arrow_back_ios_new,
                    color: Colors.white, size: 22),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 封面主色提取（一次性，按 URL 缓存）。失败返回 null → 页面走 id 兜底色。
final Map<String, Future<Color?>> _tintCache = <String, Future<Color?>>{};

Future<Color?> _coverTintOf(String url) {
  return _tintCache.putIfAbsent(url, () {
    final completer = Completer<Color?>();
    final stream = NetworkImage(url).resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, _) {
        () async {
          try {
            final img = info.image;
            final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
            Color? c;
            if (bd != null) {
              final bytes = bd.buffer.asUint8List();
              var r = 0;
              var g = 0;
              var b = 0;
              var n = 0;
              final pixels = bytes.length ~/ 4;
              final step = (pixels ~/ 1500).clamp(1, 100000);
              for (var p = 0; p < pixels; p += step) {
                final i = p * 4;
                r += bytes[i];
                g += bytes[i + 1];
                b += bytes[i + 2];
                n++;
              }
              if (n > 0) {
                c = Color.fromARGB(255, r ~/ n, g ~/ n, b ~/ n);
              }
            }
            info.dispose();
            if (!completer.isCompleted) completer.complete(c);
          } catch (_) {
            if (!completer.isCompleted) completer.complete(null);
          }
          stream.removeListener(listener);
        }();
      },
      onError: (_, __) {
        if (!completer.isCompleted) completer.complete(null);
        stream.removeListener(listener);
      },
    );
    stream.addListener(listener);
    return completer.future;
  });
}
