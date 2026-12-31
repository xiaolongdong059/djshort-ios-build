/// 搜索页 v2（2026-12-03 阶段 2 步骤 6/5）：多源聚合搜索入口。
///
/// ## 与 search_page.dart 的关系
///
/// **完全独立**（龙哥 14:36 修正 ②）：search_page 是红果/CMS 的搜索链路，
/// 一行不改；这页只管网盘多源搜索（PanSou + uuuka + qixipan）。
///
/// ## 入口
///
/// · 剧场页点卡片（豆瓣卡片带片名自动搜，任务书核心链路）；
/// · 红果下架兜底（player_page._load 失败 → 带剧名跳进来，步骤 8）。
///
/// ## 形态（2026-12-03 18:xx 改为 1:1 沃TV）
///
/// 输入框 + 最近搜索 chips + **2 列网格**（16:9 横图 + 最多 3 行标题 +
/// 1 行 `来源 ｜ 清晰度 · N 组分享`）。点一张卡 → `PanDetailPage`。
library;

import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter/material.dart';

import '../app/ui_switches.dart';
import '../data/douban/douban_client.dart';
import '../data/pan/pan_account.dart';
import '../data/pan/quark_client.dart';
import '../data/search/search_aggregator.dart';
import '../infra/audio_route.dart';
import '../infra/trace.dart';
import '../theme/app_theme.dart';
import '../widgets/douban_image.dart';
import '../widgets/page_header.dart';
import '../widgets/skin_background.dart';
import 'pan_detail_page.dart';

/// 最近搜索（内存级：进程活着就记得，重启清零。
/// 持久化放 P1，避免本步引入新的存储迁移）。
final List<String> _recent = <String>[];

class SearchPageV2 extends StatefulWidget {
  const SearchPageV2({super.key, this.initialQuery, this.autoSearch = false});

  /// 进场就填好的关键词（点卡片/下架兜底场景）。
  final String? initialQuery;

  /// 进场自动发起搜索（任务书：点卡片 = 自动带片名搜 + 出结果）。
  final bool autoSearch;

  @override
  State<SearchPageV2> createState() => _SearchPageV2State();
}

class _SearchPageV2State extends State<SearchPageV2> {
  late final TextEditingController _kw;
  bool _searching = false;

  // ── 结果页探活（2026-12-05）────────────────────────────────────
  //
  // 热剧（兰香如故这类）的夸克分享被批量清理，171 条里可能只有十几条能看。
  // 搜索完成后后台并发探前 12 条，**失效的沉底标灰并折叠**，别让用户一条条点。
  /// index → 是否还有视频（不在表里 = 还没探）
  final Map<int, bool> _alive = {};

  /// index → 探到的视频数（判断集数够不够时用，暂只打点）
  final Map<int, int> _aliveN = {};

  /// 每次搜索自增，旧一轮的探测结果直接丢弃。
  int _probeToken = 0;

  /// 失效分组是否展开。
  bool _showDead = false;

  /// 探活上限：只探前 N 条（每条 1~4 次夸克请求）。
  ///
  /// 2026-12-05：12 → 24。《兰香如故》前 12 条实测全死，探到 12 就停
  /// 等于整页都是灰的；热剧活链常在十几条之后。
  ///
  /// **2026-12-07（D4）24 → 6**：一次搜索探 24 条，实测吃掉 8.22 秒、
  /// 16 次读闸等待（EXEC §8.29），而用户第一屏根本看不到第 7 条以后。
  /// 现在只探**首屏可见的 6 条**，其余标「未验证」（不灰、不排除），
  /// 点进详情页时那条会被现探一次（`probeShare` 本来就在详情页跑）。
  /// 回滚：把这个数改回 24 即旧行为。
  static const int _kProbeMax = 6;

  /// 同时探几条。
  static const int _kProbeParallel = 3;
  String? _err;
  List<PanSearchResult> _results = const [];

  /// 卡片化后的结果（2026-12-05 龙哥要求：按清晰度分档，一部剧一张卡）。
  ///
  /// `_results` 仍是扁平的原始行（探活按它的下标记），`_cards` 只用于渲染。
  List<SearchCard> _cards = const [];

  @override
  void initState() {
    super.initState();
    // 2026-12-08（用户：“从首页直接切到网盘搜索界面，后台还有声音”）：
    // 本页不播任何东西。进来就让当前音频 owner 暂停 + 放焦点（不是只暂停），
    // 退出时把 owner 还给它并自动续上。开关：`kAudioYieldOnPanOpen`。
    if (kAudioYieldOnPanOpen) {
      AudioRouteController.instance.yieldForPage('pan.search.open');
    }
    _kw = TextEditingController(text: widget.initialQuery ?? '');
    _loadRecent();
    if (widget.autoSearch && (widget.initialQuery ?? '').trim().isNotEmpty) {
      // 首帧后自动搜：setState 在 build 里不能同步调。
      WidgetsBinding.instance.addPostFrameCallback((_) => _search());
    }
  }

  /// U3（2026-12-07）：最近搜索**落盘**。
  ///
  /// 沃TV 的「最近搜索」跨进程还在（实测杀掉重开仍有 10 条），
  /// 我们原来是纯内存 `_recent`，一重启就空 —— 这不是布局差异，是功能缺口。
  static const String _kRecentKey = 'search_recent_v2';

  Future<void> _loadRecent() async {
    try {
      final sp = await SharedPreferences.getInstance();
      final raw = sp.getStringList(_kRecentKey) ?? const <String>[];
      if (!mounted || raw.isEmpty) return;
      setState(() {
        _recent
          ..clear()
          ..addAll(raw.take(10));
      });
    } catch (e) {
      trace('search.recent.load.err', '$e');
    }
  }

  Future<void> _saveRecent() async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setStringList(_kRecentKey, _recent.take(10).toList());
      trace('search.recent.save', 'n=${_recent.length}');
    } catch (e) {
      trace('search.recent.save.err', '$e');
    }
  }

  @override
  void dispose() {
    // 让位结束：把音频还给进页前那个 owner（网盘播放器自己起播过就不抢）。
    if (kAudioYieldOnPanOpen) {
      AudioRouteController.instance.endPageYield('pan.search.close');
    }
    // D1（2026-12-06）：页面走了就把在跑的搜索作废，
    // 否则下次进来会看到上一个词的结果先闪一下（旧代 emit 到已死页面）。
    SearchAggregator.instance.cancel();
    _sub?.cancel();
    _kw.dispose();
    super.dispose();
  }

  /// 搜索（**流式**，2026-12-04）。
  ///
  /// 源之间差得极远：小强盘 0.8 秒回 25 条，盘搜搜 12 秒才回。原来要等所有源
  /// 都结束才上屏 —— 用户干瞪 18 秒。现在谁先回谁先显示，后面的源到了
  /// 再往列表里补（只重绘一次列表，不动搜索框）。
  StreamSubscription<List<PanSearchResult>>? _sub;

  Future<void> _search({bool force = false}) async {
    final kw = _kw.text.trim();
    if (kw.isEmpty) return;
    // D1（2026-12-06）：原来这里是 `|| _searching`，等于**搜索中不许换词**：
    // 用户改词再按一次，什么都不会发生，只能等上一轮跑完（最慢的源 8s）。
    // 现在允许重入：`searchStream` 领新代际号，旧代自动作废（见 search_aggregator）。
    await _sub?.cancel();
    setState(() {
      _searching = true;
      _err = null;
      _results = const [];
      _cards = const [];
      _alive.clear();
      _aliveN.clear();
      _showDead = false;
      _probeToken++;
    });
    _remember(kw);
    _sub = SearchAggregator.instance
        .searchStream(kw, force: force)
        .listen(
          (list) {
            if (!mounted) return;
            setState(() {
              _results = list;
              // 2026-12-05：把搜索词传进去 —— 只留「用户搜的那部剧」，
              // 番外/花胜秋宴这类衍生物、有声剧/小说一律剔掉。
              _cards = buildSearchCards(list, query: _kw.text.trim());
            });
          },
          onError: (Object e) {
            if (!mounted) return;
            setState(() {
              _searching = false;
              // A11/A16/A43（2026-12-09）：全源失败要说清「几个来源失败」，
              // 且与「真没搜到」用两句话区分开（后者见下面 onDone 那句）。
              // 原来这里是 `'$e'` —— 界面上直接显示
              // `TimeoutException after 0:00:08.000000` 之类的原文，用户看不懂。
              _err = e is AllSourcesFailed
                  ? '${e.failed} 个来源都失败了（共 ${e.attempted} 个），不是没有这部剧'
                  : '搜索出错了：$e';
            });
          },
          onDone: () {
            if (!mounted) return;
            setState(() {
              _searching = false;
              // 2026-12-09（A11）：**别覆盖失败文案**。
              // 流会在 `onError` 之后紧跟一次 `onDone`（聚合器收尾即 close），
              // 原来这里无条件写「没搜到」，把上面那句「N 个来源都失败了」冲掉了 ——
              // 真机实测（1.0.103/110，`searchfail=1` 搜「紫电青霜录」）：
              //   `/texts` → `没搜到，换个关键词试试 130.5 493.7 145.8 19.0`
              //   trace   → `10941ms agg.allfail kw=两京十五日 failed=14 attempted=14`
              // 现在：已有错误文案就保留，只有在「无错误且无结果」时才说「没搜到」。
              _err = _results.isEmpty ? (_err ?? '没搜到，换个关键词试试') : null;
            });
            unawaited(_probeResults());
          },
        );
  }

  /// 正在探的（去重用，避免同一格重复发请求）。
  final Set<int> _probing = <int>{};

  /// cookie 缓存：`_probeOne` 会被滚动手势高频触发，
  /// 每次都去读 SharedPreferences 太浪费。
  String? _cookieCache;

  /// 按需探一条（2026-12-05 龙哥要求：滚到哪探到哪）。
  ///
  /// 原来只在开头批量探前 24 条 —— 而卡片化之后，一个清晰度档的候选
  /// 可能排在第 100 多位，永远探不到，排序就退化成原序，
  /// 详情页只能靠 `_upgrade` 一条条硬试（这就是「点开要等好几秒」的根）。
  Future<void> _probeOne(int i) async {
    if (!mounted || i < 0 || i >= _results.length) return;
    if (_alive.containsKey(i)) return;
    final token = _probeToken;
    final cookie = _cookieCache ?? await PanAccount.instance.cookie();
    _cookieCache = cookie;
    if (cookie.isEmpty) return;
    try {
      final got = await probeShare(QuarkClient(cookie), _results[i], stopAt: 8);
      if (!mounted || token != _probeToken) return;
      setState(() {
        _alive[i] = got != null;
        if (got != null) _aliveN[i] = got.$1.length;
      });
    } catch (e) {
      trace('search.probe.err', 'i=$i $e');
    } finally {
      _probing.remove(i);
    }
  }

  /// 后台探活：前 [_kProbeMax] 条并发 [_kProbeParallel] 探测，
  /// 只判断「有没有视频」——`stopAt: 8` 收到 8 个就停，不为数清楚烧请求。
  ///
  /// 结果写进 [_alive]，UI 据此把失效的沉底标灰。
  Future<void> _probeResults() async {
    final cookie = await PanAccount.instance.cookie();
    if (cookie.isEmpty) return;
    if (_results.isEmpty) return;
    final c = QuarkClient(cookie);
    final token = _probeToken;
    final n = _results.length < _kProbeMax ? _results.length : _kProbeMax;
    var next = 0;

    Future<void> worker() async {
      while (true) {
        final i = next++;
        if (i >= n) return;
        if (!mounted || token != _probeToken) return;
        if (_alive.containsKey(i)) continue;
        try {
          final got = await probeShare(c, _results[i], stopAt: 8);
          if (!mounted || token != _probeToken) return;
          setState(() {
            _alive[i] = got != null;
            if (got != null) _aliveN[i] = got.$1.length;
          });
        } catch (e) {
          // 探测本身失败（网络/限流）不算「失效」，保持未知。
          trace('search.probe.err', 'i=$i $e');
        }
      }
    }

    await Future.wait(
        List.generate(_kProbeParallel, (_) => worker()));
    if (mounted && token == _probeToken) {
      final dead = _alive.values.where((v) => v == false).length;
      trace('search.probe.done', 'probed=${_alive.length} dead=$dead');
    }
  }

  void _remember(String kw) {
    _recent
      ..remove(kw)
      ..insert(0, kw);
    if (_recent.length > 10) _recent.removeLast();
    unawaited(_saveRecent());
  }

  void _openDetail(PanSearchResult r) {
    // 2026-12-05：把「后面几条」一起带进详情页做兜底。
    // 高热度剧（兰香如故这类）的夸克分享被批量清理，前十条常常全是空壳，
    // 让用户自己一条条点等于没有能看的。
    final idx = _results.indexOf(r);
    final rest = idx >= 0
        ? _results.skip(idx + 1).take(20).toList()
        : const <PanSearchResult>[];
    // 同片名的全部结果 = 详情页「视频源选择」弹层的列表（对齐沃TV 的
    // `不二尘 ｜ 夸克 ˅` → 20 个来源）。用 posterTitle（最短片名）匹配，
    // 避免「兰香如故 4K」和「兰香如故 1080P」被当成两部片。
    final same = _results
        .where((e) => e.posterTitle == r.posterTitle)
        .toList(growable: false);
    // D5（2026-12-07）：跳转时把「这部剧多少集」算好带过去 ——
    // 详情页拿到的 `result` 常常只有一个组、标题不带集数（实测 eps=0）。
    var eps = 0;
    for (final e in same) {
      final v = episodesOf(e);
      if (v > eps) eps = v;
    }
    if (eps == 0) eps = episodesOf(r);
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => PanDetailPage(
        result: r,
        fallbacks: rest,
        siblings: same,
        expectedEps: eps,
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return SkinBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              // U3（2026-12-07）：顶栏按沃TV 搜索页量出来的位置重画 ——
              // 返回键 x9 44×67、标题「搜索」居中（20sp，墨迹 26 高）。
              // 原来的 PageHeader 是左对齐 18sp，和沃TV 差一个居中。
              _header(),
              _searchBar(),
              // 2026-12-05：空态对齐沃TV —— 「最近搜索」（带标题 + ✕ 清除）
              // 下面再接「你可能在找」2 列海报。原来是光秃秃一排 chips。
              if (_idle) ...[
                if (_recent.isNotEmpty) _recentHeader(),
                if (_recent.isNotEmpty) _recentChips(),
                Expanded(child: _discover()),
              ] else
                Expanded(child: _body()),
            ],
          ),
        ),
      ),
    );
  }

  /// 顶栏（沃TV 实测）：返回键 44×67 靠左 9dp、标题居中 20sp w600。
  Widget _header() {
    return SizedBox(
      height: 67,
      child: Stack(
        children: <Widget>[
          Positioned(
            left: 9,
            top: 0,
            bottom: 0,
            child: SizedBox(
              width: 44,
              child: IconButton(
                padding: EdgeInsets.zero,
                iconSize: 22,
                tooltip: '返回',
                color: AppTheme.textMain,
                onPressed: () => Navigator.of(context).maybePop(),
                icon: const Icon(Icons.arrow_back),
              ),
            ),
          ),
          Center(
            child: Text(
              '搜索',
              style: TextStyle(
                fontSize: 20,
                height: 26 / 20,
                fontWeight: FontWeight.w600,
                color: AppTheme.textMain,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _searchBar() {
    // 沃TV 实测：输入框 x21..343.3（高 48、圆角 12、底色 #FCFDFE），
    // 右侧「搜索」是纯文字 14sp，点击区 48×48，右留白 12。
    return Padding(
      padding: const EdgeInsets.fromLTRB(21, 4, 12, 0),
      child: SizedBox(
        height: 48,
        child: Row(
          children: [
            Expanded(
              child: Container(
                height: 48,
                decoration: BoxDecoration(
                  color: const Color(0xFFFCFDFE),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: TextField(
                  controller: _kw,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _search(),
                  style: const TextStyle(fontSize: 15),
                  decoration: InputDecoration(
                    hintText: '搜索电影、剧集、演员',
                    hintStyle: TextStyle(
                        fontSize: 14, color: AppTheme.searchHint),
                    isDense: true,
                    border: InputBorder.none,
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 4, vertical: 15),
                    prefixIcon:
                        Icon(Icons.search, size: 20, color: AppTheme.textSub),
                    prefixIconConstraints:
                        const BoxConstraints(minWidth: 40, minHeight: 40),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 3),
            GestureDetector(
              onTap: _searching ? null : () => _search(),
              behavior: HitTestBehavior.opaque,
              child: SizedBox(
                width: 48,
                height: 48,
                child: Center(
                  child: _searching
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : Text('搜索',
                          style: TextStyle(
                              fontSize: 14, color: AppTheme.textMain)),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 最近搜索 chips（点一下 = 填入并搜）。
  ///
  /// 沃TV 实测：chip 高 48、圆角 8、底色 #E8EBEE、文字 14、水平内边距 16、
  /// 间距 8，**换行排布**（行距 56 = 48 + 8），左起 21。
  Widget _recentChips() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(21, 0, 21, 0),
      // 宽度撑满再排：Wrap 会缩到内容宽，被父 Column 一居中就整排飘到中间
      // （实测单个 chip 落在 x=168.3，沃TV 是 21）。
      child: SizedBox(
        width: double.infinity,
        child: Wrap(
        alignment: WrapAlignment.start,
        spacing: 8,
        runSpacing: 8,
        children: [
          for (var i = 0; i < _recent.length; i++)
            GestureDetector(
              onTap: () {
                _kw.text = _recent[i];
                _search();
              },
              behavior: HitTestBehavior.opaque,
              child: Container(
                height: 48,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                decoration: BoxDecoration(
                  color: const Color(0xFFE8EBEE),
                  borderRadius: BorderRadius.circular(8),
                ),
                // 注意：Container 一旦带 `alignment` 就会**撑满可用宽度**
                // （Wrap 里等于整行，实测 chip 被拉成 364.7dp）。
                // 用 Center(widthFactor: 1) 只包住文字。
                child: Center(
                  widthFactor: 1.0,
                  child: Text(
                    _recent[i],
                    style:
                        const TextStyle(fontSize: 14, color: Color(0xFF3A3F45)),
                  ),
                ),
              ),
            ),
        ],
        ),
      ),
    );
  }

  /// 空态（没在搜、没结果、没报错）—— 显示最近搜索 + 你可能在找。
  bool get _idle => !_searching && _results.isEmpty && _err == null;

  /// 「最近搜索」标题行 + 右侧 ✕ 清除（沃TV 实测：标题 21dp 起、17sp w600；
  /// ✕ 的点击区 44×44，右端对齐 385.7）。
  Widget _recentHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(21, 12, 21, 0),
      child: SizedBox(
        height: 44,
        child: Row(
          children: [
            const Text('最近搜索',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
            const Spacer(),
            SizedBox(
              width: 44,
              height: 44,
              child: IconButton(
                padding: EdgeInsets.zero,
                tooltip: '清空搜索记录',
                onPressed: () {
                  setState(_recent.clear);
                  unawaited(_saveRecent());
                },
                icon: Icon(Icons.close, size: 18, color: AppTheme.textSub),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 「你可能在找」：豆瓣近期热门前 6 部，2 列 16:9 海报。
  ///
  /// 进程内只拉一次（`_discoverCache`），失败给空列表不再重试 ——
  /// 沃TV 这块是固定推荐位，不值得为它反复打豆瓣配额。
  static List<DoubanItem>? _discoverCache;
  bool _discoverLoading = false;

  Widget _discover() {
    final list = _discoverCache;
    if (list == null) {
      _loadDiscover();
      return const SizedBox.shrink();
    }
    if (list.isEmpty) return const SizedBox.shrink();
    return ListView(
      // 沃TV 实测：标题与卡片都从 21dp 起、两列间距 12、行距 10。
      padding: const EdgeInsets.fromLTRB(21, 16, 21, 24),
      children: [
        const Text('你可能在找',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
        const SizedBox(height: 12),
        LayoutBuilder(builder: (context, c) {
          const gap = 12.0;
          final w = (c.maxWidth - gap) / 2;
          return Wrap(
            spacing: gap,
            runSpacing: 10,
            children: [
              for (final it in list.take(6))
                SizedBox(
                  width: w,
                  child: GestureDetector(
                    onTap: () {
                      _kw.text = it.title;
                      _search();
                    },
                    behavior: HitTestBehavior.opaque,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        AspectRatio(
                          aspectRatio: 16 / 9,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: _StillOf(title: it.title),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(it.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 14)),
                      ],
                    ),
                  ),
                ),
            ],
          );
        }),
      ],
    );
  }

  Future<void> _loadDiscover() async {
    if (_discoverLoading) return;
    _discoverLoading = true;
    try {
      final list = await DoubanClient.recentHot('tv', limit: 6);
      if (mounted) setState(() => _discoverCache = list.take(6).toList());
    } catch (e) {
      trace('search2.discover.err', '$e');
      if (mounted) setState(() => _discoverCache = const []);
    }
  }

  Widget _body() {
    if (_searching && _results.isEmpty) {
      return const Center(
        child: SizedBox(
          width: 26,
          height: 26,
          child: CircularProgressIndicator(strokeWidth: 2.4),
        ),
      );
    }
    if (_err != null && _results.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(_err!, style: TextStyle(fontSize: 13, color: AppTheme.textSub)),
            const SizedBox(height: 10),
            TextButton(onPressed: () => _search(force: true), child: const Text('重新搜索')),
          ],
        ),
      );
    }
    // 沃TV §3.1：状态行（搜索中也常驻）+ 结果头，然后才是 2 列网格。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _statusLine(),
        _resultHeader(),
        Expanded(child: _grid()),
      ],
    );
  }

  /// `🔍 搜索中，已找到 N 条`（12sp 灰）。
  ///
  /// 沃TV 实测：结果全出来了、数量也定了，这行**还写着「搜索中」**（`t1_03.png`）。
  /// 所以这里不跟 `_searching` 走，恒为「搜索中」。
  Widget _statusLine() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
      child: Row(
        children: [
          Icon(Icons.search, size: 14, color: AppTheme.textSub),
          const SizedBox(width: 4),
          Text('搜索中，已找到 ${_results.length} 条',
              style: TextStyle(fontSize: 12, color: AppTheme.textSub)),
        ],
      ),
    );
  }

  /// 左「搜索结果」右「N 个结果」，同款 13sp 灰（沃TV §3.1）。
  Widget _resultHeader() {
    final s = TextStyle(fontSize: 13, color: AppTheme.textSub);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
      child: Row(
        children: [
          Text('搜索结果', style: s),
          const Spacer(),
          Text('${_results.length} 个结果', style: s),
        ],
      ),
    );
  }

  /// 2 列网格：横向间距 12、纵向 12。
  ///
  /// 行高用 `mainAxisExtent` 算，不用 `childAspectRatio`——这是步骤 2
  /// `channel_grid.dart` 踩过的坑：文本行数固定但比例随列宽变，宽屏会
  /// 算出负余量。
  ///
  /// **2026-12-04 密度对齐沃TV（按截图逐张数出来的）**：同一台机器
  ///（1220×2712 / dpr 3）同一关键词，沃TV 一屏是 **4 行 8 张完整卡片 + 第 5 行露头**。
  ///
  /// `extent = 图102 + 8 + 标题2行40.5 + 4 + 标签14.3 + 6 ≈ 175`，
  /// 加纵向 12 后行距 187dp ≈ 212 显示px，(1084-240)/212 ≈ 4.0 行 ⇒ 8 张。
  /// 标题按 2 行预留（清洗后基本 1 行），多余空白由 `mainAxisExtent` 固定吸收。
  Widget _grid() {
    const margin = 16.0;
    const gap = 12.0;
    // 2026-12-05 三改（龙哥）：**只要能拿到图，就全部用那张图**，
    // 不再留灰底兜底。
    //
    // 成本不高：豆瓣剧照按片名走 30 分钟缓存（`_subCache`），
    // 「兰香如故」133 条同片名只花 1 次配额，第 2 条之后全是缓存命中。
    // 上一版限「前 4 张」是怕一屏 8 张一样看着像 bug —— 但一片灰更难分。
    final allowStill = List<bool>.filled(_results.length, true);
    // 2026-12-05：探活分组 —— 失效的沉底 + 标灰 + 折叠。
    // 2026-12-05：三组排序 —— **探到能播的排最前**，未知居中，失效沉底折叠。
    // 原来只有「失效/其它」两档，138 条里活的那 3 条散在中间，用户照样点空。
    // 卡片三组排序（2026-12-05 卡片化后仍按探活分）：
    // 某张卡里只要有一个档位探到能播 → 整卡进「能看」组。
    final ok = <SearchCard>[];
    final unknown = <SearchCard>[];
    final dead = <SearchCard>[];
    for (final c in _cards) {
      final states = c.options.map((o) => _canPlay(o.best)).toList();
      if (states.contains(true)) {
        ok.add(c);
      } else if (states.isNotEmpty && states.every((x) => x == false)) {
        dead.add(c);
      } else {
        unknown.add(c);
      }
    }
    final alive = <SearchCard>[...ok, ...unknown];
    return LayoutBuilder(builder: (context, c) {
      final cardW = (c.maxWidth - margin * 2 - gap) / 2;
      final imgH = cardW * 9 / 16;
      const titleH = 15 * 1.35; // 片名 1 行
      const chipsH = 26.0; // 清晰度档位 chips 1 行
      const metaH = 11 * 1.3; // 来源 · 网盘 1 行
      final extent = imgH + 8 + titleH + 4 + chipsH + 4 + metaH + 6;
      SliverGrid gridOf(List<SearchCard> cards, {bool dim = false}) =>
          SliverGrid(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              mainAxisSpacing: 12,
              crossAxisSpacing: gap,
              mainAxisExtent: extent,
            ),
            delegate: SliverChildBuilderDelegate(
              (ctx, i) => _cardTile(cards[i], allowStill, dead: dim),
              childCount: cards.length,
            ),
          );
      return CustomScrollView(
        slivers: [
          // 2026-12-05：折叠条放**顶部**。放末尾要滚 12 屏才看得到，
          // 等于没做（171 条里 7 条失效沉底，用户永远不知道）。
          if (dead.isNotEmpty)
            SliverToBoxAdapter(child: _deadBar(dead.length)),
          // 展开时失效卡片**就地**排在折叠条下方（放末尾等于展开也看不到）。
          if (dead.isNotEmpty && _showDead)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(margin, 4, margin, 12),
              sliver: gridOf(dead, dim: true),
            ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(margin, 4, margin, 0),
            sliver: gridOf(alive),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 24)),
        ],
      );
    });
  }

  /// 失效分组的分隔条（点击展开/收起）。
  Widget _deadBar(int n) {
    return InkWell(
      onTap: () => setState(() => _showDead = !_showDead),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
        child: Row(
          children: [
            Icon(_showDead ? Icons.expand_less : Icons.expand_more,
                size: 16, color: AppTheme.textSub),
            const SizedBox(width: 4),
            Text(
                '已探 ${_alive.length} 条，其中 $n 条失效（点${_showDead ? '收起' : '展开'}）',
                style: TextStyle(fontSize: 12, color: AppTheme.textSub)),
            const Spacer(),
            if (_showDead)
              Text('这些分享已取消或没视频',
                  style: TextStyle(fontSize: 11, color: AppTheme.textSub)),
          ],
        ),
      ),
    );
  }

  /// 首屏给几张卡片去豆瓣取横图。
  ///
  /// 豆瓣 search 接口是**滑动窗口限流**（实测 60 秒 ~15 次就开始 403，
  /// 见 DoubanClient 的 `_quota`），而一次搜索动辄 20~30 条结果 ——
  /// 全都去取图的话：前 16 张排队跑十几秒，剩下的一律 `douban.quota skip`
  /// 变成灰底，观感是「一半有图一半灰」。
  ///
  /// 但豆瓣结果有 **30 分钟缓存**（`_subAt`/`_subCache`），同一部剧的多个版本
  ///（`泥面人` / `泥面人 外挂` / `泥面人 更新`）走的是同一个短名，只花 1 次配额。
  /// 所以额度放到 30（≈全部），真正超出配额的卡片会被 `douban.quota` 挡掉变灰底，
  /// 不会触发 403。
  // 2026-12-05：_kStillBudget 已废弃（改成「有图就全用」）。

  /// 结果卡片：`[16:9 横图] / 标题(最多3行) / 来源 ｜ 清晰度 · 夸克 [· N 组分享]`。
  ///
  /// 沃TV 实测（`t1_03.png`）：
  /// · 单组 `盘小子 ｜ 4K · 夸克` —— 不带组数；
  /// · 多组 `海豚搜 ｜ 夸克 · 夸克 · 6 组分享` —— 尾段才加组数。
  /// 我们的分享全是夸克，所以网盘段固定写「夸克」，组数只在 >1 时出现。
  /// 这条分享探到能不能播（null = 还没探）。
  bool? _canPlay(PanSearchResult r) {
    final i = _results.indexOf(r);
    return i >= 0 ? _alive[i] : null;
  }

  /// 点某个清晰度档 → 进详情，并把这个档位的**所有**候选一起带去做兜底。
  ///
  /// 2026-12-05：这是「一键能播」的关键。之前点一条分享进去，它转存失败
  /// （夸克 41020 token 校验异常）用户就卡死了；现在同一清晰度下的候选
  /// 一起带进去，详情页可以一条条换。
  void _openOption(QualityOption o) {
    trace('search.open.option',
        'label=${o.label} n=${o.shares.length} idx=${_results.indexOf(o.best)}');
    final idx = _results.indexOf(o.best);
    // 2026-12-05 根因修复：按**探活到的真实集数**重排候选。
    //
    // 现场：兰香如故 4K 档有 22 条候选，其中 f92abe079279 实实在在是 47 集，
    // 但它的标题就叫「兰香如故」—— 不带集数，聚合时 `_episodesOf` 解析出 0，
    // 于是被排到最后一员，详情页的 `_upgrade` 试到第 21 条就没得试了，
    // 用户永远停在「10 集」。
    // 真实集数只有探活才知道（`_aliveN`），这里就用它重排。
    final cands = <PanSearchResult>[
      ...o.shares,
      if (idx >= 0) ..._results.skip(idx + 1).take(20),
    ];
    int realEps(PanSearchResult x) {
      final i = _results.indexOf(x);
      return i >= 0 ? (_aliveN[i] ?? 0) : 0;
    }

    cands.sort((a, b) {
      final ea = realEps(a), eb = realEps(b);
      if (ea != eb) return eb - ea; // 探到集数多的排前面
      return 0;
    });
    trace('search.option.order',
        'head=${realEps(cands.first)} eps=${cands.map(realEps).take(6).join(",")}');
    // 探到集数最多的那条当主源 —— 用户点进来就是全集。
    final r = cands.first;
    final rest = cands.skip(1).toList(growable: false);
    final same = _results
        .where((e) => e.posterTitle == r.posterTitle)
        .toList(growable: false);
    // D5：同上，第二个跳转点也要带集数。
    var eps = 0;
    for (final e in same) {
      final v = episodesOf(e);
      if (v > eps) eps = v;
    }
    if (eps == 0) eps = episodesOf(r);
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => PanDetailPage(
        result: r,
        fallbacks: rest,
        siblings: same,
        expectedEps: eps,
      ),
    ));
  }

  /// 一张剧卡：海报 + 剧名 + 清晰度档位 chips（2026-12-05 龙哥要求）。
  Widget _cardTile(SearchCard card, List<bool> allowStill, {bool dead = false}) {
    final head = card.options.isEmpty ? null : card.options.first;
    // 2026-12-05：整张卡都能点（点海报/剧名 = 进最优档）。
    // 配合下面 chips 的点击，保证「点哪儿都能进去」。
    // 这层 Listener 只打一条 pointer trace（定位手势问题用，正式包不输出）。
    final tile = Listener(
      onPointerDown: (e) => trace(
          'search.card.pointer', 'title=${card.title} at=${e.localPosition}'),
      child: GestureDetector(
      onTap: head == null
          ? null
          : () {
              trace('search.card.tap', 'title=${card.title}');
              _openOption(head);
            },
      behavior: HitTestBehavior.opaque,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: 16 / 9,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: _StillOf(
                  title: card.posterTitle, cover: card.cover, enabled: true),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            card.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style:
                TextStyle(fontSize: 15, height: 1.35, color: AppTheme.textMain),
          ),
          const SizedBox(height: 4),
          // 2026-12-05：**不能用横向 ListView**。
          // 实测：chips 放进 `ListView(scrollDirection: horizontal)` 后，
          // 它作为 Scrollable 参与手势竞争，点上去被当成「准备横滑」吞掉，
          // 表现为「标签点了没反应」。换成 Wrap。
          SizedBox(
            height: 26,
            child: Wrap(
              spacing: 6,
              runSpacing: 4,
              clipBehavior: Clip.hardEdge,
              children: [
                for (final o in card.options.take(3)) _qualityChip(o),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Text(
            head == null ? card.title : _sourceLineFor(head),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: AppTheme.textSub),
          ),
        ],
      ),
      ),
    );
    return dead ? Opacity(opacity: 0.45, child: tile) : tile;
  }

  String _sourceLineFor(QualityOption o) {
    final r = o.best;
    final parts = <String>[
      if (r.source.isNotEmpty) r.source,
      '夸克',
      if (r.groupCount > 1) '${r.groupCount} 组',
      // 2026-12-06：4K/2K 沉底后仍要能点，但得先告诉用户代价。
      // 夸克单连接实测 31Mbps，4K 原盘 30~60Mbps —— 选了大概率会卡。
      if (o.label == '4K' || o.label == '2K') '高码率·可能卡',
    ];
    return parts.join(' · ');
  }

  /// 清晰度档位小标签：`4K · 47集`；探到失效的置灰且不可点。
  ///
  /// ⚠️ 2026-12-05 踩坑：本来想用 `_aliveN`（探活结果）显示「真实集数」，
  /// 结果把 47 集的片子标成了「10集 ✓」—— 因为探活是 `stopAt: 8`，
  /// `_aliveN` 记的是「收了几个」而不是「总共几集」。**这个数不能当集数用。**
  /// 所以这里还是用标题解析出来的 `o.badge`，只把「是否探过」用勾表示。
  Widget _qualityChip(QualityOption o) {
    final on = _canPlay(o.best);
    final dead = on == false;
    final text = on == true ? '${o.badge} ✓' : o.badge;
    return GestureDetector(
      onTap: dead ? null : () => _openOption(o),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: dead
              ? AppTheme.textSub.withOpacity(0.12)
              : AppTheme.textMain.withOpacity(0.08),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: AppTheme.textSub.withOpacity(dead ? 0.3 : 0.5),
          ),
        ),
        child: Text(
          text,
          style: TextStyle(
            fontSize: 11,
            height: 1.3,
            color: dead ? AppTheme.textSub : AppTheme.textMain,
          ),
        ),
      ),
    );
  }

  Widget _resultCard(PanSearchResult r, int index, bool allowStill,
      {bool dead = false}) {
    final head = <String>[
      if (r.source.isNotEmpty) r.source,
      if (r.quality.isNotEmpty) r.quality,
    ].join(' ｜ ');
    final tail = <String>[
      '夸克',
      if (r.groupCount > 1) '${r.groupCount} 组分享',
    ].join(' · ');
    final meta = head.isEmpty ? tail : '$head · $tail';
    final spec = r.spec;
    final card = InkWell(
      onTap: () => _openDetail(r),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ── 上：16:9 横图（无图 = 灰底 + 描边播放图标，与有图卡等高）──
          AspectRatio(
            aspectRatio: 16 / 9,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: _StillOf(
                  title: r.posterTitle,
                  cover: r.cover,
                  enabled: allowStill),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            r.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                fontSize: 15, height: 1.35, color: AppTheme.textMain),
          ),
          const SizedBox(height: 3),
          // 规格行（2026-12-05）：`4K · 全47集` —— 补回清洗时丢掉的
          // 「哪条是全集、哪条只有 24 集」。没有规格就整行不占位。
          if (spec.isNotEmpty)
            Text(
              spec,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: AppTheme.textSub),
            )
          else
            const SizedBox(height: 11 * 1.3),
          const SizedBox(height: 3),
          Text(
            meta,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: AppTheme.textSub),
          ),
        ],
      ),
    );
    // 失效卡片：整体压暗，让用户一眼看出「这条点不开」。
    return dead ? Opacity(opacity: 0.45, child: card) : card;
  }
}

/// 结果卡片的横图：豆瓣 16:9 剧照（取不到 → 竖版海报裁切 → 灰底占位）。
///
/// 取图/缓存/串行排队全在 [DoubanClient.stillOf] 里（那边已有 search 队列 +
/// 403 熔断 + 30 分钟缓存），这层只管「加载中 / 有图 / 没图」三态。
class _StillOf extends StatefulWidget {
  const _StillOf(
      {required this.title, this.cover = '', this.enabled = true});

  final String title;

  /// **源自带的封面**（2026-12-04 照抄沃TV）：非空就直接用，连豆瓣都不请求。
  final String cover;

  /// 是否允许去豆瓣取图（超出首屏预算的卡片传 false，直接灰底）。
  final bool enabled;

  @override
  State<_StillOf> createState() => _StillOfState();
}

class _StillOfState extends State<_StillOf> {
  String _url = '';
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 2026-12-04 修：**列表是分批刷新的**（流式搜索），`ListView` 会复用
  /// 同一位置的 State —— 只在 initState 里 `_load()` 的话，第 11 条变成
  /// 第 12 条时标题变了但图片永远不重新取，表现就是「后面的卡片全是灰底」。
  /// 标题或开关一变就重取。
  @override
  void didUpdateWidget(covariant _StillOf old) {
    super.didUpdateWidget(old);
    if (old.title != widget.title ||
        old.cover != widget.cover ||
        old.enabled != widget.enabled) {
      _url = '';
      _loading = widget.enabled;
      if (widget.enabled) _load();
    }
  }

  Future<void> _load() async {
    // 源给了封面就直接用 —— 沃TV 全都有图就是因为这个，不用查豆瓣、不吃限流。
    if (widget.cover.isNotEmpty) {
      if (mounted) {
        setState(() {
          _url = widget.cover;
          _loading = false;
        });
      }
      return;
    }
    if (!widget.enabled) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    try {
      final still = await DoubanClient.stillOf(widget.title);
      if (!mounted) return;
      setState(() {
        _url = still?.url ?? '';
        _loading = false;
      });
    } catch (e) {
      trace('search2.poster.err', '${widget.title} $e');
      if (!mounted) return;
      setState(() {
        _url = '';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return ColoredBox(
        color: AppTheme.surface,
        child: const Center(
          child: SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 1.5),
          ),
        ),
      );
    }
    if (_url.isEmpty) {
      // 沃TV 占位（`t1_03.png` 放大确认）：浅灰底 + **胶片板**图标 24dp，
      // 不是播放圆。
      return ColoredBox(
        color: AppTheme.surface,
        child: Center(
          child: Icon(Icons.movie_outlined, color: AppTheme.textSub, size: 24),
        ),
      );
    }
    // DoubanImage 内部固定 BoxFit.cover：横图正好铺满 16:9，
    // 竖版兜底则居中裁掉上下（龙哥 18:07 定的降级口径）。
    return DoubanImage(url: _url);
  }
}
