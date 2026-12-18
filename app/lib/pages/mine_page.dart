import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app/session/app_session.dart';
import '../data/local/catalog_store.dart';
import '../data/local/poster_resolver.dart';
import '../data/net/api.dart';
import '../data/store/fav_store.dart';
import '../data/store/history_store.dart';
import '../domain/models/history.dart';
import '../infra/trace.dart';
import '../theme/app_theme.dart';
import 'hg_detail_page.dart';
import 'hg_entry.dart';
import 'login_page.dart';
import 'player_page.dart';
import 'settings_page.dart';

// ── 我的页（2026-12-18 改版）─────────────────────────────────────────────
//
// 版式（效果图 mine-redesign-v6-20261218）：
//   顶栏「我的」+ 右上设置
//   账号卡（本地账号登录 / 已登录账号管理）
//   一级胶囊 Tab：收藏 / 历史 / 系列剧
//   二级胶囊筛选：全部 / 已看完 / 未看完
//   数量行（共 N 部/条，历史带「清空」）
//   三列竖版海报网格（2:3），海报下方写「当前集数/总集数」
//
// 网盘登录整个移除；收藏 / 历史 / 系列剧都从本机存储与内置目录读。

const String _kFollowKey = 'mine.series.follow.v1';

Color get _cardFill =>
    AppTheme.spec.isDark ? const Color(0x57FFFFFF) : AppTheme.card;

const List<BoxShadow> _kCardShadow = [
  BoxShadow(color: Color(0x14000000), blurRadius: 10, offset: Offset(0, 1)),
];

/// 主文字：白皮 #333，暗皮黑（沿用旧页在浅色卡片上的黑字约定）
Color get _ink => AppTheme.spec.isDark ? Colors.black : AppTheme.textMain;

/// 次要文字
Color get _inkSub => AppTheme.spec.isDark ? Colors.black : AppTheme.textSub;

/// 海报占位底
Color get _placeholderFill =>
    AppTheme.spec.isDark ? const Color(0x33FFFFFF) : AppTheme.chipGlass;

/// 选中文字色（胶囊 Tab）
Color get _activeInk => AppTheme.spec.isDark ? Colors.black : AppTheme.accent;

/// 未选中文字色
Color get _idleInk =>
    AppTheme.spec.isDark ? Colors.black54 : const Color(0xFF55646F);

/// 海报进度条 / 角标用色
const Color _kProgressColor = Color(0xFFFF7A4D);

enum _MTab { fav, his, series }

enum _MFilter { all, done, undone }

/// 系列剧分组（同一基名的多季 / 多部）
class _SeriesGroup {
  final String key;
  final String title;
  final String unit; // 季 / 部
  final List<_SeriesMember> members;

  const _SeriesGroup({
    required this.key,
    required this.title,
    required this.unit,
    required this.members,
  });
}

class _SeriesMember {
  final int id;
  final String title;
  final String cover;
  final int ep;
  final int season;

  const _SeriesMember({
    required this.id,
    required this.title,
    required this.cover,
    required this.ep,
    required this.season,
  });
}

/// 网格里一张卡要显示的所有内容，三种 Tab 共用同一套渲染。
class _CardVM {
  final String title;
  final String sub;
  final String cover;
  final String? topChip;
  final String? rightChip;
  final double progress;
  final bool showProgress;
  final VoidCallback onTap;

  const _CardVM({
    required this.title,
    required this.sub,
    required this.cover,
    this.topChip,
    this.rightChip,
    this.progress = 0,
    this.showProgress = false,
    required this.onTap,
  });
}

class MinePage extends StatefulWidget {
  const MinePage({super.key});

  @override
  State<MinePage> createState() => _MinePageState();
}

class _MinePageState extends State<MinePage> {
  _MTab _tab = _MTab.fav;
  _MFilter _filter = _MFilter.all;

  List<_SeriesGroup> _groups = const [];
  Map<String, int> _epByTitle = const {};
  Set<String> _followed = <String>{};
  bool _catalogReady = false;

  @override
  void initState() {
    super.initState();
    FavStore.ensureLoaded();
    AppSession.rev.addListener(_onChanged);
    FavStore.revision.addListener(_onChanged);
    HistoryStore.revision.addListener(_onChanged);
    unawaited(_loadCatalog());
    unawaited(_loadFollowed());
  }

  @override
  void dispose() {
    AppSession.rev.removeListener(_onChanged);
    FavStore.revision.removeListener(_onChanged);
    HistoryStore.revision.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _loadFollowed() async {
    try {
      final p = await SharedPreferences.getInstance();
      final list = p.getStringList(_kFollowKey) ?? const <String>[];
      if (!mounted) return;
      setState(() => _followed = list.toSet());
    } catch (_) {}
  }

  Future<bool> _toggleFollow(String key) async {
    final next = <String>{..._followed};
    if (!next.add(key)) next.remove(key);
    try {
      final p = await SharedPreferences.getInstance();
      await p.setStringList(_kFollowKey, next.toList());
    } catch (_) {}
    if (mounted) setState(() => _followed = next);
    return next.contains(key);
  }

  Future<void> _loadCatalog() async {
    try {
      await CatalogStore.instance.ensureLoaded();
      final items = CatalogStore.instance.items;
      final epMap = <String, int>{};
      for (final it in items) {
        final t = it.title.trim();
        if (t.isEmpty || it.ep <= 0) continue;
        final prev = epMap[t] ?? 0;
        if (it.ep > prev) epMap[t] = it.ep;
      }
      final groups = _buildSeriesGroups(items);
      if (!mounted) return;
      setState(() {
        _epByTitle = epMap;
        _groups = groups;
        _catalogReady = true;
      });
    } catch (e) {
      trace('mine.catalog.err', '$e');
      if (mounted) setState(() => _catalogReady = true);
    }
  }

  // ── 系列剧分组（与 local_source 的系列判据同源）────────────────────────

  static final RegExp _seasonRe =
      RegExp(r'第\s*([0-9]+|[一二三四五六七八九十百两]+)\s*([季部])');

  static int _cnNum(String s) {
    final v = int.tryParse(s);
    if (v != null) return v;
    const d = <String, int>{
      '零': 0, '一': 1, '二': 2, '两': 2, '三': 3, '四': 4,
      '五': 5, '六': 6, '七': 7, '八': 8, '九': 9,
    };
    var total = 0;
    var current = 0;
    for (final ch in s.split('')) {
      if (ch == '百') {
        total += (current == 0 ? 1 : current) * 100;
        current = 0;
      } else if (ch == '十') {
        total += (current == 0 ? 1 : current) * 10;
        current = 0;
      } else {
        current = d[ch] ?? 0;
      }
    }
    return total + current;
  }

  static String _seriesKey(String title) {
    var t = title.trim();
    if (t.isEmpty) return '';
    t = t.replaceAll(_seasonRe, '');
    t = t.replaceAll(
      RegExp(r'[\s:：·,，、。．\.\-—_/\\|()（）\[\]【】\u0022\u0027“”‘’!！?？~～]'),
      '',
    );
    return t;
  }

  static String _cleanBaseTitle(String title) {
    var t = title.replaceAll(_seasonRe, '').trim();
    t = t.replaceAll(
      RegExp(r'[\s:：·,，、。．\.\-—_/\\|()（）\[\]【】\u0022\u0027“”‘’!！?？~～]+$'),
      '',
    );
    return t.trim();
  }

  static List<_SeriesGroup> _buildSeriesGroups(List<CatalogItem> items) {
    final buckets = <String, List<_SeriesMember>>{};
    final hasSeason = <String>{};
    final units = <String, String>{};
    for (final it in items) {
      final t = it.title.trim();
      if (t.isEmpty) continue;
      final key = _seriesKey(t);
      if (key.isEmpty) continue;
      final m = _seasonRe.firstMatch(t);
      final season = m == null ? 0 : _cnNum(m.group(1) ?? '');
      final isPart = m != null && m.group(2) == '部';
      final sid = int.tryParse(it.sid.trim()) ?? 0;
      buckets.putIfAbsent(key, () => <_SeriesMember>[]).add(
            _SeriesMember(
              id: sid,
              title: t,
              cover: it.cover,
              ep: it.ep,
              season: season,
            ),
          );
      if (m != null) {
        hasSeason.add(key);
        if (!isPart) units[key] = '季';
      }
    }
    final out = <_SeriesGroup>[];
    buckets.forEach((key, raw) {
      if (!hasSeason.contains(key)) return;
      // 同名去重
      final seen = <String>{};
      final members = <_SeriesMember>[];
      for (final m in raw) {
        if (seen.add(m.title)) members.add(m);
      }
      if (members.length < 2) return;
      members.sort((a, b) {
        final d = a.season.compareTo(b.season);
        if (d != 0) return d;
        return a.title.compareTo(b.title);
      });
      final disp = _cleanBaseTitle(members.first.title);
      out.add(
        _SeriesGroup(
          key: key,
          title: disp.isEmpty ? key : disp,
          unit: units[key] ?? '部',
          members: members,
        ),
      );
    });
    return out;
  }

  // ── 数据整理 ──────────────────────────────────────────────────────────

  Map<String, HistoryItem> _historyByName() {
    final m = <String, HistoryItem>{};
    for (final h in HistoryStore.aggregated()) {
      final k = h.name.trim();
      if (k.isNotEmpty) m.putIfAbsent(k, () => h);
    }
    return m;
  }

  int _totalEp(String name, {String remark = ''}) {
    final hit = _epByTitle[name.trim()];
    if (hit != null && hit > 0) return hit;
    if (remark.isNotEmpty) {
      final m = RegExp(r'(\d+)\s*集').firstMatch(remark);
      final v = int.tryParse(m?.group(1) ?? '');
      if (v != null && v > 0) return v;
    }
    return 0;
  }

  /// 系列剧当前进度：取系列内最近一条观看记录；没有记录时按「第 1 集 / 最新一季总集」。
  ({_SeriesMember active, int cur, int total, bool done}) _seriesProgress(
    _SeriesGroup g,
    Map<String, HistoryItem> hm,
  ) {
    HistoryItem? rec;
    _SeriesMember? recMember;
    for (final m in g.members) {
      final h = hm[m.title.trim()];
      if (h == null) continue;
      if (rec == null || h.updatedAt > rec.updatedAt) {
        rec = h;
        recMember = m;
      }
    }
    var active = g.members.last;
    for (final m in g.members) {
      if (m.title.trim() == active.title.trim()) {
        active = m;
        break;
      }
    }
    if (recMember != null) active = recMember;
    final total = active.ep;
    var cur = rec != null ? rec.epIndex + 1 : 1;
    if (total > 0) cur = cur.clamp(1, total);
    return (
      active: active,
      cur: cur,
      total: total,
      done: rec?.finished ?? false,
    );
  }

  List<_CardVM> _buildCards(BuildContext context) {
    final hm = _historyByName();
    final out = <_CardVM>[];

    if (_tab == _MTab.fav) {
      for (final it in FavStore.cached) {
        final name = it.name.trim();
        final rec = hm[name];
        final total = _totalEp(name, remark: it.remark);
        var cur = rec != null ? rec.epIndex + 1 : 1;
        if (total > 0) cur = cur.clamp(1, total);
        final done = rec?.finished == true;
        if (!_matchesFilter(done)) continue;
        final sub = total > 0
            ? '$cur集/$total集'
            : (it.remark.trim().isNotEmpty ? it.remark.trim() : '');
        out.add(
          _CardVM(
            title: it.name,
            sub: sub,
            cover: it.cover,
            onTap: () => _push(
              context,
              HgDetailPage(id: it.id, name: it.name, cover: it.cover),
            ),
          ),
        );
      }
      return out;
    }

    if (_tab == _MTab.his) {
      for (final it in HistoryStore.aggregated()) {
        final total = _totalEp(it.name);
        final rawCur = it.epIndex + 1;
        final cur = total > 0 ? rawCur.clamp(1, total) : rawCur;
        if (!_matchesFilter(it.finished)) continue;
        final sub = total > 0
            ? '$cur集/$total集'
            : (it.epTitle.trim().isNotEmpty ? it.epTitle.trim() : '第$cur集');
        final stamp = it.finished ? '已看完' : _fmtStamp(it.positionMs);
        final progress = it.finished ? 1.0 : it.progress;
        out.add(
          _CardVM(
            title: it.name,
            sub: sub,
            cover: it.cover,
            rightChip: stamp.isEmpty ? null : stamp,
            showProgress: true,
            progress: progress,
            onTap: () => _push(
              context,
              PlayerPage(
                vodId: it.id,
                title: it.name,
                cover: it.cover,
                epIndex: it.epIndex,
                startAt: it.positionMs > 0
                    ? Duration(milliseconds: it.positionMs)
                    : null,
              ),
            ),
          ),
        );
      }
      return out;
    }

    // 系列剧
    final favNames = FavStore.cached.map((e) => e.name.trim()).toSet();
    final hisNames = hm.keys.toSet();
    final groups = [..._groups];
    groups.sort((a, b) {
      final fa = _followed.contains(a.key) ? 0 : 1;
      final fb = _followed.contains(b.key) ? 0 : 1;
      if (fa != fb) return fa.compareTo(fb);
      bool rel(_SeriesGroup g) => g.members.any((m) {
            final t = m.title.trim();
            return favNames.contains(t) || hisNames.contains(t);
          });
      final ra = rel(a) ? 0 : 1;
      final rb = rel(b) ? 0 : 1;
      if (ra != rb) return ra.compareTo(rb);
      final c = b.members.length.compareTo(a.members.length);
      if (c != 0) return c;
      return a.key.compareTo(b.key);
    });
    for (final g in groups) {
      final p = _seriesProgress(g, hm);
      if (!_matchesFilter(p.done)) continue;
      final sub = p.total > 0 ? '${p.cur}集/${p.total}集' : '共${g.members.length}${g.unit}';
      out.add(
        _CardVM(
          title: g.title,
          sub: sub,
          cover: g.members.lastWhere(
            (m) => m.cover.trim().isNotEmpty,
            orElse: () => g.members.last,
          ).cover,
          topChip: '系列',
          rightChip: '${g.members.length}${g.unit}',
          onTap: () => _showSeriesSheet(g),
        ),
      );
    }
    return out;
  }

  bool _matchesFilter(bool done) {
    switch (_filter) {
      case _MFilter.all:
        return true;
      case _MFilter.done:
        return done;
      case _MFilter.undone:
        return !done;
    }
  }

  static String _fmtStamp(int ms) {
    if (ms <= 0) return '';
    final s = (ms / 1000).round();
    final h = s ~/ 3600;
    final m = (s % 3600) ~/ 60;
    final sec = s % 60;
    final mm = m.toString().padLeft(2, '0');
    final ss = sec.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  // ── 交互 ──────────────────────────────────────────────────────────────

  void _switchTab(_MTab t) {
    if (_tab == t) return;
    setState(() {
      _tab = t;
      _filter = _MFilter.all;
    });
  }

  void _switchFilter(_MFilter f) {
    if (_filter == f) return;
    setState(() => _filter = f);
  }

  Future<void> _openLogin() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const LoginPage()),
    );
    if (mounted) setState(() {});
  }

  Future<void> _showAccountSheet() async {
    final account = AppSession.account;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppTheme.spec.isDark ? AppTheme.card : Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (c) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                account.isEmpty ? '账号' : account,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: _ink,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                AppSession.member
                    ? AppSession.planLabel
                    : '本地账号 · 仅保存在本机',
                style: TextStyle(fontSize: 12, color: _inkSub),
              ),
              const SizedBox(height: 12),
              Container(height: 0.5, color: AppTheme.cardBorder),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.logout, size: 20),
                title: const Text('退出登录', style: TextStyle(fontSize: 14)),
                onTap: () async {
                  Navigator.of(c).pop();
                  await AppSession.logout();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _seasonLabel(_SeriesMember m, String unit) {
    final match = _seasonRe.firstMatch(m.title);
    if (match != null) return (match.group(0) ?? '').replaceAll(' ', '');
    return '第 1 $unit';
  }

  /// 系列剧抽屉：展示当前剧的全系列卡片 + 每季观看进度。
  Future<void> _showSeriesSheet(_SeriesGroup g) async {
    final hm = _historyByName();
    final screenH = MediaQuery.of(context).size.height;
    final screenW = MediaQuery.of(context).size.width;
    String activeName = '';
    var bestAt = -1;
    for (final m in g.members) {
      final h = hm[m.title.trim()];
      if (h != null && h.updatedAt > bestAt) {
        bestAt = h.updatedAt;
        activeName = m.title.trim();
      }
    }
    final dark = AppTheme.spec.isDark;
    final sheetBg = dark ? AppTheme.card : Colors.white;
    final cardW = (screenW - 32 - 20) / 3;
    final cardH = cardW * 1.5 + 46;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (c) => StatefulBuilder(
        builder: (c, setSheet) {
          final followed = _followed.contains(g.key);
          return Container(
            height: screenH * 0.76,
            decoration: BoxDecoration(
              color: sheetBg,
              borderRadius:
                  const BorderRadius.vertical(top: Radius.circular(20)),
            ),
            child: SafeArea(
              top: false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const SizedBox(height: 8),
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: const Color(0x33000000),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                g.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                  color: _ink,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '全系列 · 共 ${g.members.length}${g.unit}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: _inkSub,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        GestureDetector(
                          onTap: () async {
                            await _toggleFollow(g.key);
                            setSheet(() {});
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 7,
                            ),
                            decoration: BoxDecoration(
                              color: followed
                                  ? const Color(0xFFF2F4F6)
                                  : _ink,
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: Text(
                              followed ? '已追更' : '追更',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w500,
                                color: followed
                                    ? const Color(0xFF4D5C67)
                                    : Colors.white,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: GridView.builder(
                      padding: const EdgeInsets.fromLTRB(16, 2, 16, 20),
                      gridDelegate:
                          SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 3,
                        mainAxisSpacing: 12,
                        crossAxisSpacing: 10,
                        mainAxisExtent: cardH,
                      ),
                      itemCount: g.members.length,
                      itemBuilder: (_, i) {
                        final m = g.members[i];
                        final rec = hm[m.title.trim()];
                        final total = m.ep;
                        var cur = rec != null ? rec.epIndex + 1 : 0;
                        if (total > 0 && cur > total) cur = total;
                        final done = rec?.finished ?? false;
                        final pval = done
                            ? 1.0
                            : (rec?.progress ?? 0.0).clamp(0.0, 1.0);
                        final label = _seasonLabel(m, g.unit);
                        final sub = rec == null
                            ? (total > 0 ? '共 $total 集' : '未看')
                            : (done ? '已看完 · $total集' : '$cur集/$total集');
                        final isActive = activeName.isNotEmpty &&
                            m.title.trim() == activeName;
                        final accent = dark ? Colors.black : AppTheme.accent;
                        return GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            Navigator.of(c).pop();
                            openHgPlayerPage(
                              context,
                              id: m.id,
                              name: m.title,
                              cover: m.cover,
                            );
                          },
                          child: Container(
                            padding: const EdgeInsets.all(3),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: isActive ? accent : Colors.transparent,
                                width: 1.2,
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                AspectRatio(
                                  aspectRatio: 2 / 3,
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(8),
                                    child: Stack(
                                      fit: StackFit.expand,
                                      children: [
                                        _CoverImage(
                                          title: m.title,
                                          known: m.cover,
                                          radius: 8,
                                        ),
                                        if (isActive)
                                          Positioned(
                                            left: 4,
                                            top: 4,
                                            child: Container(
                                              padding: const EdgeInsets
                                                  .symmetric(
                                                horizontal: 4,
                                                vertical: 2,
                                              ),
                                              decoration: BoxDecoration(
                                                color: const Color(
                                                  0xEBFFFFFF,
                                                ),
                                                borderRadius:
                                                    BorderRadius.circular(3),
                                              ),
                                              child: Text(
                                                '在看',
                                                style: TextStyle(
                                                  fontSize: 8.5,
                                                  height: 1,
                                                  fontWeight: FontWeight.w600,
                                                  color: accent,
                                                ),
                                              ),
                                            ),
                                          ),
                                        if (rec != null && pval > 0)
                                          Positioned(
                                            left: 0,
                                            right: 0,
                                            bottom: 0,
                                            child: SizedBox(
                                              height: 3,
                                              child: LayoutBuilder(
                                                builder: (_, cbox) {
                                                  return Stack(
                                                    children: [
                                                      const Positioned.fill(
                                                        child: ColoredBox(
                                                          color:
                                                              Color(0x47FFFFFF),
                                                        ),
                                                      ),
                                                      Positioned(
                                                        left: 0,
                                                        top: 0,
                                                        bottom: 0,
                                                        width: cbox.maxWidth *
                                                            pval,
                                                        child:
                                                            const ColoredBox(
                                                          color:
                                                              _kProgressColor,
                                                        ),
                                                      ),
                                                    ],
                                                  );
                                                },
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13,
                                    height: 1.3,
                                    fontWeight: FontWeight.w600,
                                    color: _ink,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  sub,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    height: 1.3,
                                    color: isActive ? accent : _inkSub,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _confirmClearHistory() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        content: const Text('清空全部观看记录？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok == true) await HistoryStore.clear();
  }

  // ── 界面 ──────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final dark = AppTheme.spec.isDark;
    final cards = _buildCards(context);
    final screenW = MediaQuery.of(context).size.width;
    final cardW = (screenW - 32 - 20) / 3;
    final cardH = cardW * 1.5 + 40;

    return Scaffold(
      backgroundColor: dark ? Colors.transparent : AppTheme.surface,
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(
            child: Column(
              children: [
                const SizedBox(height: 4),
                _buildTopBar(),
                _buildAccountCard(),
                _buildTabs(),
                _buildSubtabs(),
                _buildInfoRow(cards.length),
              ],
            ),
          ),
          if (cards.isEmpty)
            SliverToBoxAdapter(child: _buildEmpty())
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 3,
                  mainAxisSpacing: 13,
                  crossAxisSpacing: 10,
                  mainAxisExtent: cardH,
                ),
                delegate: SliverChildBuilderDelegate(
                  (_, i) => _GridCard(vm: cards[i]),
                  childCount: cards.length,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildTopBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
      child: SizedBox(
        width: double.infinity,
        height: 42,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Text(
              '我的',
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w600,
                letterSpacing: 1,
                color: _ink,
              ),
            ),
            Positioned(
              right: 0,
              child: Semantics(
                button: true,
                label: '设置',
                child: IconButton(
                  icon: const Icon(Icons.settings_outlined, size: 22),
                  color: _ink,
                  onPressed: () => _push(context, const SettingsPage()),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAccountCard() {
    final logged = AppSession.loggedIn;
    final account = AppSession.account;
    final initial = account.trim().isEmpty
        ? '我'
        : account.trim().substring(0, 1).toUpperCase();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: Material(
        color: _cardFill,
        borderRadius: BorderRadius.circular(16),
        elevation: 0,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () {
            if (logged) {
              _showAccountSheet();
            } else {
              _openLogin();
            }
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              boxShadow: AppTheme.spec.isDark ? null : _kCardShadow,
            ),
            child: Row(
              children: [
                Container(
                  width: 46,
                  height: 46,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: logged
                        ? const LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [Color(0xFFFFB08A), Color(0xFFE8663C)],
                          )
                        : null,
                    color: logged
                        ? null
                        : (AppTheme.spec.isDark
                            ? const Color(0x33FFFFFF)
                            : const Color(0x2990A1B0)),
                  ),
                  alignment: Alignment.center,
                  child: logged
                      ? Text(
                          initial,
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        )
                      : Icon(
                          Icons.person_outline,
                          size: 24,
                          color: _inkSub,
                        ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              logged
                                  ? (account.isEmpty ? '已登录' : account)
                                  : '登录 / 注册',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 15.5,
                                fontWeight: FontWeight.w600,
                                color: _ink,
                              ),
                            ),
                          ),
                          if (logged && AppSession.member) ...[
                            const SizedBox(width: 6),
                            _VipTag(text: AppSession.planLabel),
                          ],
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        logged ? '已登录 · 点击管理账号' : '登录后可同步收藏与观看历史',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: _inkSub),
                      ),
                    ],
                  ),
                ),
                if (!logged) ...[
                  const SizedBox(width: 8),
                  GestureDetector(
                    onTap: _openLogin,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 13,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: _ink,
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: const Text(
                        '去登录',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTabs() {
    final nFav = FavStore.cached.length;
    final nHis = HistoryStore.aggregated().length;
    final nSeries = _groups.length;
    final items = <(_MTab, String, int)>[
      (_MTab.fav, '收藏', nFav),
      (_MTab.his, '历史', nHis),
      (_MTab.series, '系列剧', nSeries),
    ];
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: AppTheme.spec.isDark
            ? const Color(0x33FFFFFF)
            : const Color(0xB3FFFFFF),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: AppTheme.spec.isDark
              ? const Color(0x33FFFFFF)
              : Colors.white,
        ),
      ),
      child: Row(
        children: [
          for (final it in items)
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _switchTab(it.$1),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  height: 34,
                  decoration: BoxDecoration(
                    color: _tab == it.$1
                        ? (AppTheme.spec.isDark
                            ? const Color(0x66FFFFFF)
                            : const Color(0xF5FFFFFF))
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(11),
                    boxShadow: _tab == it.$1 && !AppTheme.spec.isDark
                        ? const [
                            BoxShadow(
                              color: Color(0x1A465A6A),
                              blurRadius: 8,
                              offset: Offset(0, 2),
                            ),
                          ]
                        : null,
                  ),
                  alignment: Alignment.center,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        it.$2,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: _tab == it.$1
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: _tab == it.$1 ? _activeInk : _idleInk,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '${it.$3}',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w500,
                          color: (_tab == it.$1 ? _activeInk : _idleInk)
                              .withOpacity(0.78),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildSubtabs() {
    const labels = <(_MFilter, String)>[
      (_MFilter.all, '全部'),
      (_MFilter.done, '已看完'),
      (_MFilter.undone, '未看完'),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Row(
        children: [
          for (final it in labels) ...[
            GestureDetector(
              onTap: () => _switchFilter(it.$1),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 13,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: _filter == it.$1
                      ? (AppTheme.spec.isDark
                          ? const Color(0x66FFFFFF)
                          : const Color(0xF5FFFFFF))
                      : (AppTheme.spec.isDark
                          ? const Color(0x22FFFFFF)
                          : const Color(0x70FFFFFF)),
                  borderRadius: BorderRadius.circular(15),
                  border: Border.all(
                    color: _filter == it.$1
                        ? (AppTheme.spec.isDark
                            ? const Color(0x55FFFFFF)
                            : Colors.white)
                        : const Color(0x66FFFFFF),
                  ),
                  boxShadow: _filter == it.$1 && !AppTheme.spec.isDark
                      ? const [
                          BoxShadow(
                            color: Color(0x1A465A6A),
                            blurRadius: 8,
                            offset: Offset(0, 2),
                          ),
                        ]
                      : null,
                ),
                child: Text(
                  it.$2,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight:
                        _filter == it.$1 ? FontWeight.w600 : FontWeight.w500,
                    color: _filter == it.$1 ? _activeInk : _idleInk,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
        ],
      ),
    );
  }

  Widget _buildInfoRow(int count) {
    final unit = _tab == _MTab.his ? '条' : '部';
    final showClear =
        _tab == _MTab.his && HistoryStore.aggregated().isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 10, 18, 8),
      child: Row(
        children: [
          Text(
            '共 $count $unit',
            style: TextStyle(fontSize: 11, color: _inkSub),
          ),
          const Spacer(),
          if (showClear)
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _confirmClearHistory,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(
                  '清空',
                  style: TextStyle(fontSize: 12, color: _inkSub),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildEmpty() {
    String text;
    if (_tab == _MTab.fav) {
      text = _filter == _MFilter.all
          ? '还没有收藏的剧，去首页逛逛吧'
          : (_filter == _MFilter.done ? '还没有已看完的' : '没有未看完的');
    } else if (_tab == _MTab.his) {
      text = _filter == _MFilter.all
          ? '还没有观看记录'
          : (_filter == _MFilter.done ? '还没有已看完的' : '没有未看完的');
    } else {
      if (!_catalogReady) {
        return const Padding(
          padding: EdgeInsets.symmetric(vertical: 48),
          child: Center(
            child: SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
        );
      }
      text = _filter == _MFilter.all
          ? '还没有系列剧'
          : (_filter == _MFilter.done ? '还没有已看完的' : '没有未看完的');
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 16),
      child: Center(
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 12, color: _inkSub),
        ),
      ),
    );
  }
}

class _VipTag extends StatelessWidget {
  const _VipTag({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFFBE7B6), Color(0xFFE9BE6B)],
        ),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        text,
        style: const TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: Color(0xFF8A5A12),
          height: 1.2,
        ),
      ),
    );
  }
}

/// 网格卡片：竖版海报（2:3）+ 片名 + 当前集/总集
class _GridCard extends StatelessWidget {
  const _GridCard({required this.vm});
  final _CardVM vm;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: vm.onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: 2 / 3,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(9),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _CoverImage(title: vm.title, known: vm.cover, radius: 9),
                  if (vm.topChip != null)
                    Positioned(
                      left: 5,
                      top: 5,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xEBFFFFFF),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          vm.topChip!,
                          style: const TextStyle(
                            fontSize: 9,
                            height: 1,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFF7A4A12),
                          ),
                        ),
                      ),
                    ),
                  if (vm.rightChip != null && vm.rightChip!.isNotEmpty)
                    Positioned(
                      right: 5,
                      bottom: 7,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0x99000000),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          vm.rightChip!,
                          style: const TextStyle(
                            fontSize: 9,
                            height: 1,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  if (vm.showProgress)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: SizedBox(
                        height: 3,
                        child: LayoutBuilder(
                          builder: (_, c) {
                            final p = vm.progress.clamp(0.0, 1.0);
                            return Stack(
                              children: [
                                const Positioned.fill(
                                  child: ColoredBox(
                                    color: Color(0x47FFFFFF),
                                  ),
                                ),
                                Positioned(
                                  left: 0,
                                  top: 0,
                                  bottom: 0,
                                  width: c.maxWidth * p,
                                  child: const ColoredBox(
                                    color: _kProgressColor,
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            vm.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              height: 1.3,
              fontWeight: FontWeight.w600,
              color: _ink,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            vm.sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              height: 1.3,
              color: _inkSub,
            ),
          ),
        ],
      ),
    );
  }
}

/// 卡片封面：拿不到 URL 时异步回填（目录 → 搜索索引 → 豆瓣），
/// 失败时用「渐变底 + 片名首字」占位。保留 2026-12-07 定的行为。
class _CoverImage extends StatefulWidget {
  const _CoverImage({
    required this.title,
    required this.known,
    this.radius = 6,
  });

  final String title;
  final String known;
  final double radius;

  @override
  State<_CoverImage> createState() => _CoverImageState();
}

class _CoverImageState extends State<_CoverImage> {
  String _url = '';
  bool _retried = false;

  @override
  void initState() {
    super.initState();
    _url = widget.known.trim();
    if (_url.isEmpty) _kick();
  }

  @override
  void didUpdateWidget(covariant _CoverImage old) {
    super.didUpdateWidget(old);
    if (widget.known.trim() != old.known.trim() ||
        widget.title.trim() != old.title.trim()) {
      _url = widget.known.trim();
      _retried = false;
      if (_url.isEmpty) _kick();
    }
  }

  void _kick() {
    final cached = PosterResolver.instance.peek(widget.title);
    if (cached.isNotEmpty) {
      setState(() => _url = cached);
      return;
    }
    unawaited(PosterResolver.instance
        .resolve(widget.title, known: widget.known)
        .then((u) {
      if (!mounted || u.isEmpty) return;
      setState(() => _url = u);
    }));
  }

  void _onLoadError(String failedUrl) {
    if (_retried || !mounted) return;
    final raw = _url;
    if (raw.isEmpty) return;
    _retried = true;
    unawaited(() async {
      unawaited(CachedNetworkImage.evictFromCache(failedUrl));
      await PosterResolver.instance.invalidate(widget.title);
      final fresh = await PosterResolver.instance
          .resolve(widget.title, force: true);
      if (!mounted) return;
      if (fresh.isEmpty || fresh == raw) {
        trace('poster.dead.giveup', 't="${widget.title}"');
        return;
      }
      unawaited(HistoryStore.replaceCover(widget.title, raw, fresh));
      trace('poster.dead.fixed', 't="${widget.title}"');
      if (mounted) setState(() => _url = fresh);
    }());
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.title.trim();
    final ch = t.isEmpty ? '影' : String.fromCharCode(t.runes.first);
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.radius),
      child: _url.isEmpty
          ? Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFF4A5568), Color(0xFF2D3748)],
                ),
              ),
              alignment: Alignment.center,
              child: Text(
                ch,
                style: TextStyle(
                  fontSize: widget.radius >= 8 ? 30 : 22,
                  fontWeight: FontWeight.w700,
                  color: Colors.white.withOpacity(0.85),
                ),
              ),
            )
          : CachedNetworkImage(
              imageUrl: Api.img(_url),
              fit: BoxFit.cover,
              placeholder: (_, _) => ColoredBox(color: _placeholderFill),
              errorWidget: (_, url, _) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  _onLoadError(url);
                });
                return ColoredBox(color: _placeholderFill);
              },
            ),
    );
  }
}

void _push(BuildContext context, Widget page) {
  Navigator.of(context).push(MaterialPageRoute(builder: (_) => page));
}
