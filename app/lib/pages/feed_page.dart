import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show FlutterView, ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/net/api.dart';
import '../data/local/boot_store.dart';
import '../data/local/detail_cache.dart';
import '../data/store/fav_store.dart';
import '../data/store/history_store.dart';
import '../data/local/local_source.dart';
import '../data/store/nope_store.dart';
import '../data/store/orient_store.dart';
import '../app/session/playback_session.dart';
import '../app/session/playback_scheduler.dart';
import '../app/license.dart';
import '../app/play_gate.dart';
import '../widgets/activate_dialog.dart';
import '../presentation/common/ref_metrics.dart';
import '../presentation/common/ui_metrics.dart';
import '../domain/ports/drama_source.dart';
import '../data/net/source_store.dart';
import '../app/ui_family.dart';
import '../widgets/source_drawer.dart';
import '../widgets/water_drop.dart';
import '../app/debug_bridge.dart';
import '../app/ui_switches.dart';
import '../data/store/settings.dart';
import '../infra/trace.dart';
import '../app/telemetry/probe.dart';
import '../domain/models/history.dart';
import '../domain/models/vod.dart';
import '../data/hg/hg_danmaku_client.dart';
import '../domain/models/danmu.dart';
import '../domain/models/home_series.dart';
import '../widgets/retry_image.dart';
import '../widgets/home_feed_overlays.dart';
import '../widgets/home_series_sheet.dart';
import '../widgets/marquee_text.dart';
import '../widgets/player_ep_sheet.dart';
import '../widgets/rec_reason_capsule.dart';
import '../widgets/video_player_view.dart';
import '../xpg/pages/home_page.dart' as xpg;
import 'detail_page.dart';
import 'fav_page.dart';
import 'history_page.dart';
import 'player_page.dart';
import 'search_page.dart';
import 'settings_page.dart';

/// 段 2（2026-11-25）：竖屏片压暗层的**上沿**不再写死 520，改成跟着信息区走。
/// scrimTop = infoTop − 63.5：904 上 585.5−63.5=522（原 520 因 inset 误判少 2dp）。

/// 剧名行的文字样式（原本内联在 Text 里，2026-11-24 抽成常量：
/// 跑马灯分支与静态分支必须**逐字段一致**，否则一滚就变字形宽/变粗细）。
///
/// 字号依据见下方剧名行的原始注释：红果字形高 14.7dp ⇒ 我们取 16sp。
const TextStyle _kTitleStyle = TextStyle(
  color: Colors.white,
  fontSize: 16,
  fontWeight: FontWeight.w700,
  shadows: [Shadow(color: Color(0x66000000), blurRadius: 4)],
);

/// 首页 = 红果那套**竖屏推荐流**（2026-11-19 用户定版）。
///
/// 形态：一进来就是全屏竖屏播放，上下滑换片；顶部三个分类 Tab
/// （真人剧 / 漫剧 / AI剧）+ 右上角搜索；左下角剧名 + 简介 + 标签；
/// 剧名上方一颗弹幕开关；底栏是 首页 / 剧场 / 我的。
///
/// 为什么不用 PageView + 每页一个播放器：媒体会话是**独占**的，
/// 同时活两个就会两路声音叠着响。这里只给「当前页」挂播放器，
/// 其它页只铺封面，翻页时再挂 —— 一页一个解码器，翻过去立刻释放。
class FeedPage extends StatefulWidget {
  /// 当前是否停在「首页」这一 tab。
  ///
  /// false 时**不挂播放器**（连会话一起销毁）——否则切到剧场/我的，
  /// 首页那部剧还在后台出声，两路音频同时响。
  final bool visible;

  const FeedPage({super.key, this.visible = true});

  @override
  State<FeedPage> createState() => _FeedPageState();
}

/// 一个分类页签：红果首页顶部那三个
class _FeedTab {
  const _FeedTab(this.label, this.listId);
  final String label;
  final String listId;
}

class _FeedPageState extends State<FeedPage>
    with
        AutomaticKeepAliveClientMixin,
        WidgetsBindingObserver,
        SingleTickerProviderStateMixin {
  /// 红果源的首页三个 tab（漫剧 / 真人剧 / 推荐）。
  ///
  /// `listId` 是 `/api/j/list` 的频道 id：101 真人剧 / 102 漫剧 / 103 AI剧 /
  /// 100 推荐（服务端混排，每张卡带 `recFrom`）。三个频道交集为 0。
  static const List<_FeedTab> _hgTabs = [
    _FeedTab('漫剧', '102'),
    _FeedTab('真人剧', '101'),
    _FeedTab('推荐', '100'),
  ];

  /// 黄果源的 tab（2026-11-26）。
  ///
  /// 实测黄果只有两个分类：`cate_id=24 短剧`（1783 部）、`cate_id=25 漫剧`
  /// （122 部）。它没有「真人剧 / AI剧」之分，也没有独立频道接口，
  /// 所以 tab 必须按它自己的分类来，不能沿用红果那三个。
  ///
  /// 索引 2 仍然是「推荐」，与红果一致 —— 整条链按下标取 tab 的地方都不用改。
  static const List<_FeedTab> _hyTabs = [
    _FeedTab('短剧', '24'),
    _FeedTab('漫剧', '25'),
    _FeedTab('推荐', '100'),
  ];

  /// 采集源的 tab（2026-11-28）。按采集站自己的叶子分类排：
  ///   13 国产剧（4577 部）/ 11 剧情片（1.4 万）/ 25 大陆综艺（2954）/ 29 国产动漫（2069）
  /// 不用 1/2/3/4 父类 —— 父类直属内容只有几条（实测 t=2 连续剧 total=3）。
  /// 这四个都是**横屏**长视频，`_isLandscapeTab` 在 cms 模式下恒为 true。
  static const List<_FeedTab> _cmsTabs = [
    _FeedTab('剧集', '13'),
    _FeedTab('电影', '11'),
    _FeedTab('综艺', '25'),
    _FeedTab('动漫', '29'),
  ];

  /// 当前源对应的 tab 列表。切源后 `setState` 即生效。
  List<_FeedTab> get _tabs {
    if (UiFamily.isXpg) return _cmsTabs;
    return SourceStore.isHy ? _hyTabs : _hgTabs;
  }

  final PageController _pc = PageController();
  final PlaybackScheduler _playbackScheduler = PlaybackScheduler();

  /// 默认落在「推荐」（下标 2）—— 红果首页也是先给推荐流。
  /// 采集源没有「推荐」，默认落第 0 个（剧集），见 `_alignTabToSource`。
  int _tab = 2;

  /// 顶部频道横滑的跟手位移（px，限幅 ±72）。
  /// 用 ValueNotifier 而不是 setState：拖动时每帧只重绘滑块和内容位移，
  /// 不重建整个首页（3 千多行的 build，每帧 setState 必定掉帧发涩）。
  final ValueNotifier<double> _tabDrag = ValueNotifier<double>(0.0);
  Offset? _tabDown;
  double _tabLastX = 0;
  int _tabLastMs = 0;
  double _tabVel = 0;

  /// 松手后的滑出 / 回弹动画（驱动 _tabDrag）
  late final AnimationController _tabAnim;
  double _tabAnimFrom = 0;
  double _tabAnimTo = 0;

  /// 换频道后的淡入（0 → 1），配合位移一起做滑出 / 滑入过渡，避免硬切。
  final ValueNotifier<double> _tabFade = ValueNotifier<double>(1.0);
  double _tabFadeFrom = 1.0;
  double _tabFadeTo = 1.0;
  int _page = 0;
  bool _loading = true;

  /// 本页是否停掉短剧链路（`_load` / `_syncLive` 直接早退）。
  ///
  /// 只在「切源进入 cms」时置 true：旧页面被 dispose 前先停手，新 cms 页面
  /// 也不再起那路无渲染器会话。**冷启时源已是 cms** 不在此列（保持原行为，
  /// 不碰影视源首页的 39 并发基线）。
  bool _feedSuppressed = false;

  /// 一次性交接：`_onSourceChanged` 写、下一帧新页面的 `initState` 读一次。
  static bool _pendingSuppressFeed = false;

  /// `_load()` 的序号（段 1 附带的时序保护）。
  ///
  /// `_switchTab` 现在是 async（要等旧引擎拆完），连点两个 tab 会出现两次
  /// 并发 `_load()`；不加序号时「先发的后到」会把列表刷回上一个分类。
  /// 只认最后一次。
  int _loadSeq = 0;
  String? _err;
  List<Map<String, dynamic>> _items = const [];

  // ── 无限下滑（2026-11-20 用户：「首页短剧要增加，不能只有那几部」）──
  //
  // 服务端 `/api/j/list` 本来就分页（每页 18 条 + `hasMore`，实测 101/102/103
  // 三页全是 `more=True`），是客户端只读了第 1 页 —— 所以三个分类各自只有 18 部。
  int _nextPage = 2;
  bool _hasMore = true;
  bool _loadingMore = false;

  /// 弹幕开关（2026-12-11 T91）：原来是硬编码 `true`，与详情页 / 全屏页的
  /// `Settings.danmakuOn` 两套真源 —— 用户在详情页关掉弹幕，回首页又是开的。
  /// 现在首页也读同一个全局值，切换时落盘（`Settings.setDanmakuOn`）。
  bool _danmuOn = Settings.danmakuOn;

  // ── 首页弹幕（2026-12-11 T91）──────────────────────────────────────────
  //
  // 数据源 `HgDanmakuClient.fetch(sid, ep0, totalMs)`：首页这三个参数全都现成
  //（sid = `_items[_page]['id']`、ep0 = `_epOf[id]`、totalMs = `_live.duration`），
  // 不需要 episodeId —— vid（19 位分集 id）由 client 内部用 `HgSeriesClient.vids`
  // 映射（与取流同源，命中内存/盘缓存时 0 网络）。
  //
  // 缓存纪律（任务书四条）：client 自己已经有「成功 5min / 0 条 5min / 失败 15s」，
  // 这里**不加时长**，只加**按键存时间轴**这一层 —— 目的是「滑走再滑回」立刻上屏，
  // 而不是等一次 await（否则回来那一瞬间是空的，用户看到的是「弹幕没了」）。
  /// 时间轴缓存：键 = `sid/ep0`。
  final Map<String, List<Danmaku>> _danmuCache = <String, List<Danmaku>>{};

  /// 已经用**真实时长**拉过的键（时长从 0 变已知时允许重拉一次）。
  final Set<String> _danmuWithDur = <String>{};

  /// 正在飞的键（并发去重：同一页两处触发只发一次）。
  final Set<String> _danmuBusy = <String>{};

  /// 当前上屏的时间轴。
  List<Danmaku> _danmu = const [];

  /// 当前页对应的键（响应回来时比一次，过期就丢）。
  String _danmuKey = '';

  /// 每部剧当前播到第几集（0 基）。首页连播会改它，切回来接着上次那集。
  final Map<String, int> _epOf = {};

  // P0-4 续播（2026-11-22）：杀进程重开后首页回到同一集却从 0 秒播，也没有
  // 任何「上次看到 01:35」的提示（红果有 chip）。历史早就落盘（HistoryStore，
  // 详情页那条路一直在用），缺的是首页这条路：首卡按历史选、首卡会话带 startAt、
  // 信息区给一颗 chip 让用户知道在续播并能一键从头。
  final Map<String, Duration> _resumePos = {};

  /// 每部剧的历史（卡片上写「上次看到 03:12 / 已看完」，红果同款）
  final Map<String, HistoryItem> _prog = {};

  /// 每部剧「实际画面是不是横的」（首帧后才有值，变化时触发一次重建）
  final Map<String, bool> _landOf = {};

  /// 每部剧「上次渲染时用到的实测尺寸」（2026-12-01）：胶囊显示条件改成
  /// 「实测确认横屏」后，vs 从 null→有值（首帧落地）时 land 可能不变
  ///（ctype 推断本来就判横屏），_landOf 的差分判不出变化 ⇒ feed 不重建 ⇒
  /// 胶囊永远停在「首帧前无胶囊」的状态。用这个 map 差分 vs 本身的变化。
  final Map<String, Size?> _vSizeSeen = {};

  /// 首帧前画幅判定的打点去重（id -> 上次判定值）
  final Map<String, bool?> _ovTrace = {};

  /// 完播只报一次（同一部剧反复进出播放页不该刷完成率）
  final Set<String> _doneSent = <String>{};
  String _resumeArmed = '';

  /// 首页看剧要写历史：原来**只有**详情页/全屏页写（HistoryStore.save 全仓两处），
  /// 首页刷 95 秒等于没记录 —— 追剧列表、续播全拿不到这本账。
  Timer? _histTimer;

  /// 位置每跨过 5 秒就落一次盘（seek 跳档也算跳 bucket）。
  int _histBucket = -1;
  DateTime _histAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 当前页的详情（拿播放地址 + 简介 + 集数），按 id 缓存
  final Map<String, Map<String, dynamic>> _detail = {};
  final Set<String> _detailBusy = {};
  final Map<String, List<HomeSeriesItem>> _homeSeries = {};
  final Map<String, int> _homeSeriesBusy = {};
  bool _homeSeriesOpen = false;

  /// 每部剧的「热评」一句（W4 · 首页 1:1）。
  ///
  /// 红果首页信息区第三行是**热评**（💧 热评：xxx），不是第 1 集简介。
  /// 数据走现成的 `/api/j/comment`，取 up 最高的一条，取不到就退回简介行
  /// （不画空行，红果在没有评论时也是退化成简介）。
  final Map<String, String> _hot = {};
  final Set<String> _hotBusy = {};

  @override
  bool get wantKeepAlive => true;

  /// 本页打开那一刻的播放源（内部字段，2026-12-08 修「切源瞬间串源」）。
  ///
  /// 只用来给落盘的观看记录**盖章**：告诉 `HistoryStore` 这条记录属于哪个源。
  /// 不参与任何判断、不进任何展示；切源后本页会被整体重建，所以值是可靠的。
  late final String _histSrc;

  @override
  void initState() {
    super.initState();
    _tabAnim =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 220),
          // 2026-12-18：本机 animator_duration_scale=0 会让 Flutter 把
          // AnimationController 时长压成 5%（220ms→11ms），过场等于没动画。
          // 转场自己管，按真实时长播。
          animationBehavior: AnimationBehavior.preserve,
        )..addListener(() {
          final double t = Curves.easeOutCubic.transform(_tabAnim.value);
          _tabDrag.value = _tabAnimFrom + (_tabAnimTo - _tabAnimFrom) * t;
          _tabFade.value = _tabFadeFrom + (_tabFadeTo - _tabFadeFrom) * t;
        });
    _histSrc = SourceStore.current;
    // 短剧链路只在「红果 / 黄果」上跑。影视源（`cms`）的首页是海报网格
    //（`build` 直接返回 `xpg.HomePage`），本页的 `_items/_live` 根本没人看 ——
    // 跑了只会白拉 `/api/j/list` + 详情，并起一路**没有渲染器**的会话。
    //
    // 2026-12-08 用户实测：「首页切到影视源，关掉 APP 后重启，默认进入影视源，
    // 这时候后台有声音」—— 那条声音就是冷启这条幽灵会话（冷启时源已经是 cms，
    // 上一轮的一次性交接只管「切源那一下」，冷启没被盖住）。
    // 源仍是上次的 cms 这件事**保留**（用户要求），只是不许连带自动起播。
    _feedSuppressed = _pendingSuppressFeed || SourceStore.isCms;
    _pendingSuppressFeed = false;
    if (_feedSuppressed) trace('feed.suppress', 'src=${SourceStore.current}');
    // 采集源没有「推荐」这一档（默认下标 2 会落在「综艺」上），
    // 冷启动时源已经是 cms 的话，直接落第 0 个（剧集）。
    if (UiFamily.isXpg) _tab = 0;
    // 跟着播放源走（2026-11-26）：切源后 tab、列表都要换。
    // 用 listener 而不是只在 `_switchSource` 里做，是为了让「从别处切源」
    // （比如调试端点 /source?set=）也能正确刷新 —— 之前那版只处理了抽屉那条路，
    // 端点切源后首页还是上一个源的列表，红果 tab 里显示黄果的剧。
    SourceStore.changes.addListener(_onSourceChanged);
    // 2026-11-20：首页**固定竖屏**。
    //
    // iOS 用户横过来时，系统把整页转成横屏，而首页是「竖屏满窗」布局
    // （顶栏 tab + 右侧四键 + 左下信息 + 底部导航都按竖屏算的），
    // 结果就是截图里那种：视频左右留黑边、tab 压在人身上、底部导航盖字幕。
    // 红果首页本身也不横屏 —— 横屏只在「进播放页 / 点全屏」之后才允许。
    _lockPortrait();
    WidgetsBinding.instance.addObserver(this);
    // 本页不跑短剧链路（红果/黄果之外的源）：不拉列表、不起会话。
    if (!_feedSuppressed) _load();
  }

  void _lockPortrait() {
    SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]);
  }

  /// 本页是不是**当前路由栈顶**（2026-12-11 T62 方案 A）。
  ///
  /// 用来给下面的生命周期补锁加闸：首页只在自己被看见的时候管方向。
  /// `ModalRoute.of(context) == null` 视为在顶（例如被拆出路由的测试场景），
  /// 保守起见照旧锁 —— 与改前行为一致。
  bool get _isCurrent {
    final r = ModalRoute.of(context);
    return r == null || r.isCurrent;
  }

  /// 2026-11-22 用户：「竖屏视频全屏被改成了横屏」。首页是竖屏布局，
  /// 从播放页/后台回来时方向可能已经被别处放开 —— 回前台、切回本 tab 都补锁一次。
  ///
  /// 2026-12-11（T62 方案 A，修 T60 的「切后台再回来播放页被弹掉」）：
  /// 回前台这一枪**只在首页自己是栈顶时**才补锁。
  ///
  /// T60 已证实：改前这里无条件 `_lockPortrait()`，于是播放页在后台被首页
  /// 锁成竖屏（feed_page.dart:258），而播放页把自己「被迫转竖」读成
  /// 「用户手动转屏」→ 直接 pop（player_page.dart:1836-1852），真机 14/14 复现。
  /// **首页不该管别的页面的方向**：播放页自己锁横屏、详情页有 `_applyOrientation`；
  /// 从播放页返回（pop）时由 `RootShell.didPopNext` → `_restoreBrowsingOrientation`
  /// 恢复竖屏（main.dart:573），根本不需要这里插手。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _isCurrent) _lockPortrait();
    // 退到后台/被系统杀之前先落一次进度：force-stop 不会走 dispose，
    // 只有这一枪能保证「杀进程重开还在原位置」。
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      _saveHist(force: true);
    }
  }

  @override
  void didUpdateWidget(covariant FeedPage old) {
    super.didUpdateWidget(old);
    // 2026-11-21 用户：「切到剧场，原首页推荐短剧还在后台播放」。
    // 首页被切走时 `visible` 变 false，`VideoPlayerView` 会被摘掉，
    // 但会话是本页持有的（渲染器只借用、不 dispose），引擎照常在跑 ——
    // 声音就一直从后台冒出来。这里显式暂停，回来再续。
    if (old.visible == widget.visible) return;
    // 2026-11-21 用户：「首页切到剧场，还有首页视频的声音」。
    // 只暂停 `_live` 不够 —— 本页还持有第二路引擎 `_pre`（下一集预加载），
    // 它被 `activate()` 过之后就在出声。两路都要停。
    if (!widget.visible) {
      _preTimer?.cancel();
      try {
        _pre?.pause();
      } catch (_) {}
    }
    if (widget.visible) {
      _syncLive();
      _preloadNext();
    }
    final s = _live;
    if (s == null || s.disposed) return;
    if (widget.visible) {
      if (!_ownsPage(_liveId)) return;
      _lockPortrait();
      s.allowAutoResume = true;
      s.play();
      trace('feed.visible.on', 'id=$_liveId');
    } else {
      // 2026-11-21 用户：切到剧场**还是有声音**。真机 trace：
      //   14098ms feed.visible.off id=… pre=false
      //   16680ms player.recover.unpause pos=12s buffering=false  ← 2.5s 后自己恢复
      //   16742ms player.playing
      // `pause()` 本身没错，是 `_recoverTick` 的「被系统悄悄暂停就自动恢复」
      // 在页面已经不可见时照样触发 —— 它把我们的主动暂停当成系统误暂停救了回来。
      // `allowAutoResume` 就是这条链的否决项，切走时必须关掉。
      s.allowAutoResume = false;
      s.pause();
      trace(
        'feed.visible.off',
        'id=$_liveId pre=${_pre != null} autor=${s.allowAutoResume}',
      );
    }
  }

  @override
  void dispose() {
    _liveGate?.cancel();
    _tabAnim.dispose();
    _tabFade.dispose();
    _tabDrag.dispose();
    SourceStore.changes.removeListener(_onSourceChanged);
    _pageSettle?.cancel();
    _pageSettle = null;
    // 走之前把最后一段进度落盘（切 tab / 退出首页时会话会被拆掉）。
    _saveHist(force: true);
    _histTimer?.cancel();
    try {
      _live?.positionOut.removeListener(_onPos);
      _pre?.positionOut.removeListener(_onPos);
      _live?.videoSizeOut.removeListener(_onPos);
      _pre?.videoSizeOut.removeListener(_onPos);
    } catch (_) {}
    WidgetsBinding.instance.removeObserver(this);
    // 首页是这两路会话的唯一持有者（渲染器只借用，不 dispose）。
    _preTimer?.cancel();
    try {
      _pre?.dispose();
    } catch (_) {}
    try {
      _live?.dispose();
    } catch (_) {}
    super.dispose();
  }

  /// 把本地观看史带给推荐流：服务端据此做「已看完剔除 / 看过降权 / 同类型理由」。
  /// 只发剧 id 和最近一部的剧名 —— 没有账号体系，也没别的东西可发。
  Future<Map<String, String>> _histQuery(String listId) async {
    if (listId != '100') return const <String, String>{};
    try {
      final hs = await HistoryStore.getAll();
      if (hs.isEmpty) return const <String, String>{};
      String ids(List<HistoryItem> xs) =>
          xs.map((e) => e.id).where((x) => x > 0).take(12).join(',');
      final q = <String, String>{};
      final h = ids(hs);
      if (h.isNotEmpty) q['h'] = h;
      final f = ids(hs.where((e) => e.finished).toList());
      if (f.isNotEmpty) q['f'] = f;
      final named = hs.where((e) => e.name.isNotEmpty);
      final hn = named.isEmpty ? '' : named.first.name;
      if (hn.isNotEmpty) q['hn'] = hn;
      return q;
    } catch (_) {
      return const <String, String>{};
    }
  }

  /// 源变了：清落盘缓存 + 重拉第一屏。
  ///
  /// `BootStore` 挡在 `LocalSource` 前面，不清会吐上一个源的列表/详情。
  void _onSourceChanged() {
    if (!mounted) return;
    // 切源交接：下一帧会重建本页。新页面只在「切到 cms」时停短剧链路；
    // 当前页先自己停手（它马上会被 dispose，别再起新会话）。
    _pendingSuppressFeed = SourceStore.isCms;
    _feedSuppressed = true;
    trace('feed.srcchange', 'to=${SourceStore.current}');
    unawaited(() async {
      try {
        await BootStore.clearAll();
      } catch (_) {}
      try {
        await DetailCache.clear();
      } catch (_) {}
      // 通过插座预热，不直接认识具体源（2026-11-27）。
      // 用 tryOf 而不是 of：预热是可选的，源还没注册时跳过就行，
      // 不该因为一次预热让首屏崩掉。
      if (SourceStore.isHy) {
        final src = DramaSources.tryOf(SourceStore.hy);
        if (src != null) unawaited(src.warmup());
      }
      if (!mounted) return;
      // 必须走 teardown：只 `_load()` 的话播放器还挂着上一个源的剧，
      // 首页第一条画面永远不换（用户 2026-11-26 反馈的就是这个）。
      // 采集源没有「推荐」这一档，落第 0 个 tab（剧集）。
      await _resetAndReload(UiFamily.isXpg ? 0 : 2, 'srcchange');
    }());
  }

  Future<void> _load({bool soft = false}) async {
    // 切源进入 cms：本页不承担首页（build 返回 xpg.HomePage）。
    // 必须停：否则会拉 /api/j/list、详情，并起一路无渲染器的会话。
    if (_feedSuppressed) return;
    final int mySeq = ++_loadSeq;
    setState(() {
      if (!soft || _items.isEmpty) _loading = true;
      _err = null;
    });
    try {
      // 服务端参数名是 `page`（`/api/j/list` 路由读的是 `g('page')`）。
      // 客户端原来发 `p` ⇒ 服务端一直按 page=1 返回，翻页等于原地打转，
      // 这也是「第 2 页和首页 9 条重复」的真正原因（不是上游漂移）。
      final q = <String, String>{'id': _tabs[_tab].listId, 'page': '1'};
      // 推荐流带上观看史（已看降权 / 看完剔除 / 「和《X》同类型」理由）
      // 黄果源的 id 体系与红果不同，带红果观看史过去既无意义也会串剧。
      // 只有红果带观看史（黄果/采集源的 id 体系不同，带了会串剧）。
      if (!SourceStore.isHy && !UiFamily.isXpg) {
        q.addAll(await _histQuery(_tabs[_tab].listId));
      }
      // 2026-11-25：再带一份「最近在看的 3 部」。
      // 服务端的已发窗口会把这些剧从第一页剔掉，`_applyResume` 就找不到了 →
      // 每次冷启都从第一条重播。服务端收到 last 会把它们补回列表最前面。
      // 红果 id 是 19 位长整型（7624008055360867352），黄果是 1~4 位小整数
      // （12 / 117）。历史是**跨源共用**的，不按这个过滤的话，切源后服务端会
      // 把另一个源的剧 `last=` 补回列表最前面 —— 用户看到的就是
      // 「切了采集源，首页第一条还是原来那部」。
      if (_tabs[_tab].listId == '100' && !SourceStore.isHy) {
        final String recent = HistoryStore.continueWatching(limit: 3)
            .map((h) => '${h.id}')
            .where((s) => s.isNotEmpty && s != '0' && _isRedGuoId(s))
            .join(',');
        if (recent.isNotEmpty) q['last'] = recent;
      }
      final d = await Api.get('/api/j/list', q);
      final sections = (d is Map ? d['sections'] : null) as List?;
      final items = <Map<String, dynamic>>[];
      for (final s in sections ?? const []) {
        final l = (s as Map)['items'];
        if (l is List) {
          for (final it in l) {
            if (it is Map) items.add(Map<String, dynamic>.from(it));
          }
        }
      }
      // 「不感兴趣」的剧不再出现（红果长按就能减权，我们本地记）
      // 推广/广告位先剔掉：红果列表里混排的「跳转微信」卡不是剧，
      // 落进 _items 会占一个滑动位、还会被拿去请求详情。
      items.removeWhere(_isAdItem);
      await NopeStore.init();
      items.removeWhere((e) => NopeStore.has(int.tryParse('${e['id']}') ?? 0));
      try {
        final hs = await HistoryStore.getAll();
        _prog.clear();
        for (final h in hs) {
          _prog['${h.id}'] = h;
        }
        // 共现：按时间序把最近看过的传上去，服务端据此算「一起看」相似度
        if (hs.length > 1) {
          final seq = hs
              .take(10)
              .map((e) => e.id)
              .where((x) => x > 0)
              .join(',');
          if (seq.contains(',')) Api.ev('seq', seq: seq);
        }
      } catch (_) {}
      if (!mounted || mySeq != _loadSeq) return;
      setState(() {
        _mergeLeadInPlace(items, _tab);
        _items = items;
        _page = 0;
        _loading = false;
        // 第 1 页到手后按服务端的 `hasMore` 决定还要不要继续拉
        final hm = (d is Map ? d['hasMore'] : null);
        _hasMore = hm == true;
        _nextPage = 2;
      });
      trace('feed.load', 'tab=${_tabs[_tab].label} n=${items.length}');
      // 画幅先落地：卡片自带的 `vertical` 立刻可用，精确值（分集接口）异步补。
      // 目的是**首帧之前**就知道横竖，别让 16:9 的漫剧先在竖屏满窗里黑一下。
      unawaited(
        OrientStore.absorb(items).then((_) {
          if (mounted) setState(() {});
        }),
      );
      if (items.isNotEmpty) {
        // 续播注入只在「推荐」做（2026-11-26）。
        //
        // 原来不分 tab 都注入：在漫剧看了 6 秒再切「真人剧」，历史里那部漫剧
        // 会被 `_applyResume` **插到真人剧列表第一位** —— 用户看到的就是
        // 「真人剧分类里还是那部短剧」，两个分类看起来一模一样。
        // 分类页是浏览片库，续播归推荐流的职责，所以这里只认 listId=100。
        if (_tabs[_tab].listId == '100' && !SourceStore.isHy) {
          _applyResume(items);
        }
        _mergeLeadInPlace(items, _tab);
        _pendingPage = _page;
        if (_liveHold) {
          _scheduleLive(_loadSeq, 0);
        } else {
          _syncLive();
        }
        _ensureDetail(_items[_page]);
        _ensureHot(_items[_page]);
        _prefetchItem(_page + 1);
        _prefetchItem(_page - 1);
        _prefetchNeighbors();
      }
    } catch (e) {
      if (!mounted || mySeq != _loadSeq) return;
      setState(() {
        _loading = false;
        _err = Api.friendly(e);
      });
    }
  }

  // ── 首页换剧：预载下一部（2026-11-20）───────────────────────────────
  //
  // 现状：滑到第 N+1 部才开始建 `PlaybackSession`（新 mpv + 新纹理 + open），
  // 真机量到 274ms，其中约 200ms 是构造 `Player()` 和挂纹理。
  // 红果首页的做法是**两个播放器交替**（feed 类应用的标准做法，ExoPlayer 侧
  // 就是 A/B 双实例）：下一个视频在后台 prepare 到「首帧就绪」，滑过去只是
  // 切 surface。我们照搬：`_live` 在播、`_pre` 预载（`play:false` + 静音 +
  // 不抢音频焦点），滑到它时 [PlaybackSession.activate] 转正，旧的延后 350ms 释放。
  PlaybackSession? _live;
  String _liveId = '';
  // 从全屏页回来要换一路新引擎，但 `VideoPlayerView` 的 `_s` 只在
  // `initState` 赋一次（`didUpdateWidget` 不换绑，因为详情页/播放页
  // 两者共用会话时那是正确行为）。所以这里给 key 加一代版本号，
  // 让这一屏的 State 整体重建 —— 新 State 的 initState 自然拿到新会话。
  int _liveGen = 0;

  /// 最近一次已知的播放位置（2026-12-06）。
  ///
  /// 为什么需要这个副本：会话被 dispose 之后再读 `old.position` 拿不到真值，
  /// `_restartLive` 就会从 0 开始 —— 用户看到的就是「全屏/退出后从头播」。
  /// 这个值在每次进/出视频页时刷新，作为重建时的最后兜底。
  Duration? _lastKnownPos;
  PlaybackSession? _pre;
  String _preId = '';
  Timer? _preTimer;
  int _preloadDirection = 1;

  // 2026-12-18：左右切频道的邻接候选（只记每个相邻频道的一条，不缓存整表）。
  // 切频道前先用它把新页/首屏顶住，同时后台 _load() 拉该频道完整列表。
  final Map<int, Map<String, dynamic>> _neighLead = {};
  final Set<int> _neighLeadBusy = {};
  // 切频道后延后起会话（避开滑入动画，b224：构造 Player 同步 ~200ms 把过场卡没）
  Timer? _liveGate;
  // 切频道：_liveHold 期间不起会话（等旧引擎拆完 + 滑入动画放完）
  bool _liveHold = false;
  int _liveHoldUntil = 0;

  /// 某一部剧「当前这一集」的播放地址（要详情到手才有）。
  String? _urlFor(String id) {
    final det = _detail[id];
    if (det == null) return null;
    final groups = ((det['groups'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => EpisodeGroup.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    if (groups.isEmpty) return null;
    final url = _urlOf(groups, _epOf[id] ?? 0).trim();
    return url.isEmpty ? null : url;
  }

  PlaybackSession _makeSess(
    String url, {
    bool preload = false,
    Duration? startAt,
    int? epIndex,
  }) {
    final mq = MediaQuery.of(context);
    final s = PlaybackSession(
      url: url,
      startAt: startAt,
      preload: preload,
      epIndex: epIndex,
      feedHandoff: true,
    );
    s.surfaceHint = mq.size;
    s.devicePixelRatio = mq.devicePixelRatio;
    // 续播要压掉「跳过片头」：它会把刚落到的续播点又拽回开头。
    if (startAt != null) s.skipHead = Duration.zero;
    // 位置驱动落盘：定时器在后台会被系统压，位置监听不会 ——
    // 而且 seek 之后也能立刻记一次（定时器要等下一拍）。
    _histBucket = -1;
    s.positionOut.addListener(_onPos);
    // 2026-12-03：尺寸一变就重排版式（不等 100ms 的位置轮询）。
    s.videoSizeOut.addListener(_onPos);
    s.start();
    return s;
  }

  /// 把首页当前这一路的进度写进 HistoryStore（每 5 秒一次，后台/退出时强写）。
  void _saveHist({bool force = false}) {
    final PlaybackSession? sess = _live;
    if (sess == null || sess.disposed || _items.isEmpty) return;
    final String id = _liveId;
    if (sess.url != _urlFor(id) || !sess.firstFrame) return;
    final int idx = _items.indexWhere((e) => '${e['id']}' == id);
    if (idx < 0) return;
    final Duration pos = sess.position;
    final Duration dur = sess.duration;
    if (pos.inMilliseconds < 3000) return;
    // T98（2026-12-12）：**进度不许写到片尾之外**。
    //
    // 现场：黑屏那几轮 `position` 被另一条流顶到 95s、而 `duration` 是 0，
    // 历史里就存下了 95s。下次从「观看记录」续播，起点直接越过片尾 ⇒ mpv 一
    // 打开就是 EOF / 立刻判完播 ⇒ 用户看到的正是「续播后提前好几秒就切下一集」。
    // 所以这里两条都夹：有真实时长就夹到「片尾 -5 秒」，时长未知（0）就**不写
    // 进度**（宁可从头播，也不要把用户扔到片尾去触发切集）。
    final int durMsNow = dur.inMilliseconds;
    if (durMsNow <= 0) return;
    final int posMsNow = pos.inMilliseconds > durMsNow - 5000
        ? (durMsNow - 5000).clamp(0, durMsNow)
        : pos.inMilliseconds;
    final DateTime now = DateTime.now();
    if (!force && now.difference(_histAt).inSeconds < 5) return;
    _histAt = now;
    final Map<String, dynamic> it = _items[idx];
    // 完播埋点：≥95% 算看完，同一部剧只报一次
    final int durMs = dur.inMilliseconds;
    if (durMs > 0 && pos.inMilliseconds >= durMs * 0.95 && _doneSent.add(id)) {
      Api.ev('done', ids: [id]);
    }
    // 2026-12-08 体检 A6-3：这一路也得把**线路名 + 集名**写进历史。
    //
    // 详情页续播是用 `d.groups.indexWhere((g) => g.source == h.source)` 认线路的
    //（`detail_page.dart` 的 `bySource`）：历史里 `source` 为 null 就找不到 →
    // 退回默认清晰度那条线，`epIndex` 会被当成**那条线**的第 N 集来用。
    // 而首页 `_urlOf` 走的是「第一条能给这集地址的线路」，两条线的集数/起始集
    // 往往不一样 —— 用户看到的就是「续播退回第一线路、集号错位」。
    // 这里补上实际在播的那条线路名与集名，详情页就能原线路原集号接上。
    final int epIdx = _epOf[id] ?? 0;
    final Map<String, dynamic>? det = _detail[id];
    final Map<String, dynamic>? grp = det == null
        ? null
        : _groupOfRaw(det, epIdx);
    final String srcName = grp == null ? '' : '${grp['source'] ?? ''}'.trim();
    final List<dynamic> grpEps = grp == null
        ? const []
        : ((grp['eps'] as List?) ?? const []);
    final String epTitle =
        (epIdx >= 0 && epIdx < grpEps.length && grpEps[epIdx] is Map)
        ? '${(grpEps[epIdx] as Map)['title'] ?? (grpEps[epIdx] as Map)['name'] ?? ''}'
        : '';
    unawaited(
      HistoryStore.save(
        HistoryItem(
          id: int.tryParse(id) ?? 0,
          name: '${it['name'] ?? ''}',
          cover: '${it['cover'] ?? ''}',
          epIndex: epIdx,
          epTitle: epTitle,
          source: srcName.isEmpty ? null : srcName,
          positionMs: posMsNow,
          durationMs: dur.inMilliseconds,
          updatedAt: now.millisecondsSinceEpoch,
          // 盖章：这条记录是「首页打开时那个源」产生的，不是「现在界面上的源」。
          src: _histSrc,
        ),
      ),
    );
  }

  String _pageResumeKey(String id, int ep) {
    final det = _detail[id];
    final group = det == null ? null : _groupOfRaw(det, ep);
    final source = '${group?['source'] ?? ''}'.trim();
    return '$id:$ep:$source';
  }

  Duration? _capturePageResume(String id) {
    final sess = _live;
    if (sess == null ||
        sess.disposed ||
        id != _liveId ||
        sess.url != _urlFor(id) ||
        !sess.firstFrame)
      return null;
    final ep = _epOf[id] ?? 0;
    final key = _pageResumeKey(id, ep);
    _playbackScheduler.rememberProgress(
      identity: key,
      position: sess.position,
      duration: sess.duration,
    );
    final position = _playbackScheduler.progressFor(key);
    if (position == null) return null;
    trace(
      'feed.resume.capture',
      'id=$id ep=${ep + 1} pos=${position.inMilliseconds}ms',
    );
    return position;
  }

  /// 位置监听：每跨一个 5 秒档就写一次历史。
  /// 上次记过 `feed.adj.on` 的 id（避免每帧刷屏）。
  String _adjTraceId = '';

  void _onPos() {
    final PlaybackSession? sess = _live;
    if (sess == null || sess.disposed) return;
    if (sess.url != _urlFor(_liveId) || !sess.firstFrame) return;
    // T91 · 任务书第 4 条（duration 到货后重拉一次）的落点。
    //
    // 这里**无条件**调一次 `_loadDanmu()`：它自己按 `(sid, ep0)` + 时长做幂等判定
    //（命中已有时间轴就直接上屏、不再发请求），一轮十几个 map 查询，比任何标志位都便宜。
    //
    // 为什么不用一次性标志位（第一版就是那么写的，真机验废了）：标志位一旦在
    // 「`_liveId` 还没对齐 / 时间轴还没建」的那一拍被置上，后面就再也不重试 ——
    // 实测冷启后 `feed.danmu.load ... dur=0` 之后再无第二次加载，等于第 4 条没做。
    if (kShowFeedDanmuUi) unawaited(_loadDanmu());
    // 2 秒一档：5 秒档会漏掉最后几秒（实测杀进程前那 4.4s 没落盘，重开差 4.4s，
    // 超出 DoD 的 3 秒容差）。2 秒档最差差 2s，落盘成本可忽略（一条 JSON）。
    // 首帧后才知道这条片子到底是横的还是竖的：比例一变就重建一次，
    // 让 16:9 的框（横屏）和满窗（竖屏）各就各位（2026-11-22 反馈①）。
    final Size? vs = sess.videoSize;
    if (vs != null && vs.width > 0 && vs.height > 0) {
      final bool land = vs.width > vs.height;
      if (_landOf[_liveId] != land || _vSizeSeen[_liveId] != vs) {
        _landOf[_liveId] = land;
        _vSizeSeen[_liveId] = vs;
        trace(
          'feed.orient',
          'id=$_liveId ${vs.width.toInt()}x${vs.height.toInt()} land=$land',
        );
        if (mounted) setState(() {});
        return;
      }
    }
    // 2026-12-03（龙哥反馈「切剧先一个画面、下一秒变大」）：
    // 预热那一路已经解出首帧 ⇒ **下一部剧的真实画幅其实是已知的**。
    // 提前写进 `_landOf` / `_vSizeSeen`，滑过去时第一帧版式就是对的，
    // 不用等 89ms 后 `feed.orient` 再纠正。
    final Size? sbs = sess.standbyBackend?.videoSize;
    if (sbs != null && sbs.width > 0 && sbs.height > 0) {
      final String? nu = _nextUrlOf(_page);
      final neighbor = _page + _preloadDirection;
      if (nu != null &&
          sess.warmUrlFor(nu) != null &&
          neighbor >= 0 &&
          neighbor < _items.length) {
        final String nid = '${_items[neighbor]['id']}';
        final bool nl = sbs.width > sbs.height;
        if (_landOf[nid] != nl || _vSizeSeen[nid] != sbs) {
          _landOf[nid] = nl;
          _vSizeSeen[nid] = sbs;
          if (mounted) setState(() {});
        }
      }
    }
    final int b = sess.position.inMilliseconds ~/ 2000;
    if (b == _histBucket) return;
    _histBucket = b;
    _saveHist(force: true);
  }

  void _startHistTick() {
    _histTimer ??= Timer.periodic(
      const Duration(seconds: 5),
      (_) => _saveHist(),
    );
  }

  /// P0-4：冷启按历史选首卡 + 记下续播点。
  ///
  /// 只认「还在首页列表里」的那部剧：不在列表里就退回推荐序，不能为了续播
  /// 硬塞一张列表外的卡（后面翻页、预取全按 _items 下标算，会错位）。
  /// 这个 id 是不是红果的（**19 位**长整型）。用来把黄果记录挡在红果链路外。
  ///
  /// 2026-12-11（T91 · 首页黑卡 2 行 a）：阈值原来写 `1e12`，注释却说 19 位 ——
  /// 实现和注释对不上，实测后果是**首页黑卡**：
  ///   · `/panplay`（调试桥）推 `PlayerPage` 时 `vodId` 用的是
  ///     `DateTime.now().millisecondsSinceEpoch` —— 13 位（≈1.79e12）；
  ///   · 13 位 > 1e12 ⇒ 这条假历史被当成红果记录 ⇒ `_applyResume` 把它插到首页
  ///     第一张卡；`LocalSource.cardForSid('1796…')` 又查不到目录卡 ⇒ 一张
  ///     没有 `id`/地址的空卡片顶在第一屏 ⇒ 纯黑、无声音。
  /// 真红果 sid 最小也是 19 位（≥1e18），13 位时间戳离它有 5 个数量级，
  /// 取 1e17 当下界：既能挡住 ms 时间戳（1.8e12）、也能挡住秒级时间戳与
  /// 「随手编的 12~16 位 id」，又给未来 18 位的 sid 留了余量。
  static bool _isRedGuoId(String id) =>
      (int.tryParse(id) ?? 0) > 100000000000000000;

  void _applyResume(List<Map<String, dynamic>> items) {
    if (!Settings.autoResume) {
      trace('feed.resume.skip', 'autoResume=off');
      return;
    }
    for (final h in HistoryStore.continueWatching(limit: 6)) {
      final id = '${h.id}';
      // 2026-12-11（T91 · 首页黑卡 2 行 c）：**来源闸**。
      //
      // 首页这条续播链只认红果桶里的记录（`HistoryStore` 已经按 `src` 分桶写盘，
      // 但内存缓存 / 老数据里仍可能混着别的源留下的条目）。`src` 为 null 的是
      // 老数据（分桶字段是 12-08 才加的），按原语义当 hg 处理。
      // 门放在 `_isRedGuoId` 之前：id 形状只能证明「像不像红果」，
      // 来源才是「该不该进红果链路」的判据，两道都在才挡得住
      // `/panplay` 那种「13 位 + 写着 hg 桶」以外的所有变体。
      if ((h.src ?? 'hg') != 'hg') continue;
      // 同 `q['last']` 的理由：别的源的 id 一律跳过，
      // 否则会被 `items.insert(0, ...)` 插到第一位（切源后第一条不变）。
      if (!_isRedGuoId(id)) continue;
      var idx = items.indexWhere((e) => '${e['id']}' == id);
      if (idx < 0) {
        // 2026-11-25：服务端的「已发窗口」会把这几天看过的剧从第一页剔掉，
        // 于是这里永远找不到 → 每次冷启都从第一条重播（用户反馈「每次打开
        // 又重新开始」就是这个）。本地历史里有片名和封面，直接补一张卡插到
        // 最前面，续播就还能落上；服务端 `last=` 注入是同一目的的另一半兜底。
        if (h.name.isEmpty) continue;
        // 2026-11-26：先问内置目录要一张完整卡片（标签/简介/类型/热度都在），
        // 要不到才退回历史里那三个字段 —— 否则注入卡是一屏空白，
        // 而它正好排第一，用户开 App 第一眼就是它。
        final full = LocalSource.cardForSid('$id');
        items.insert(
          0,
          full ??
              <String, dynamic>{
                'id': h.id,
                'name': h.name,
                'cover': h.cover,
                'remark': '',
                'brief': '',
                'hg': 1,
              },
        );
        idx = 0;
        trace('feed.resume.inject', 'id=$id full=${full != null}');
      }
      _resumePos[id] = Duration(milliseconds: h.positionMs);
      _resumeArmed = id;
      _epOf[id] = h.epIndex;
      _page = idx;
      trace(
        'feed.resume',
        'id=$id ep=${h.epIndex + 1} pos=${h.positionMs}ms page=$idx',
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_pc.hasClients) return;
        _pc.jumpToPage(idx);
      });
      return;
    }
    trace('feed.resume.none', 'history=${HistoryStore.cached.length}');
  }

  /// 当前页必须有一路「正在播」的会话；没有就现建（冷启动第一屏走这条）。
  bool get _singleFeed => RefMetrics.isAndroid && !kPlayerPoolEnabled;
  bool _inPlayer = false;

  /// T133：首页续播/连播撞到激活门时，避免同一时刻弹多个激活页。
  bool _gatePrompting = false;

  bool _ownsPage(String id) =>
      mounted &&
      widget.visible &&
      !_feedSuppressed &&
      !_inPlayer &&
      _page == _pendingPage &&
      _page >= 0 &&
      _page < _items.length &&
      '${_items[_page]['id']}' == id;

  void _syncLive() {
    // 双保险：即使有旧的 _items 残留，切源后的停手页也不许再起会话。
    if (_feedSuppressed) return;
    if (_items.isEmpty || _page >= _items.length) return;
    final id = '${_items[_page]['id']}';
    if (!_ownsPage(id)) return;
    if (_liveId == id && _live != null && !_live!.disposed) return;
    final old = _live;
    final url = _urlFor(id);
    if (url == null) {
      if (old != null && !old.disposed) {
        old.allowAutoResume = false;
        old.pause();
      }
      return;
    }
    final Duration? cachedAt = _playbackScheduler.progressFor(
      _pageResumeKey(id, _epOf[id] ?? 0),
    );
    // T133：首页续播/换页落到第 6 集及以后 → 停住并弹激活页，不建会话。
    final int epNow = _epOf[id] ?? 0;
    if (shouldBlockPlay(activated: License.activated, epIndex: epNow)) {
      trace('lic.block.feed.live', 'id=$id ep=$epNow');
      if (!_gatePrompting) {
        _gatePrompting = true;
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          if (!mounted) {
            _gatePrompting = false;
            return;
          }
          final ok = await ensurePlayAllowed(context, epNow);
          _gatePrompting = false;
          if (mounted && ok) _syncLive();
        });
      }
      return;
    }
    final Duration? resumeAt = _resumeArmed == id ? _resumePos[id] : cachedAt;
    if ((_singleFeed || kPlayerPoolEnabled) &&
        old != null &&
        !old.disposed &&
        old.error == null) {
      final hit =
          old.warmUrlFor(url) != null ||
          (old.queuedUrl == url && resumeAt == null);
      _capturePageResume(_liveId);
      final Duration? handoffResume = _resumeArmed == id
          ? _resumePos[id]
          : _playbackScheduler.progressFor(_pageResumeKey(id, _epOf[id] ?? 0));
      _saveHist(force: true);
      _lastKnownPos = null;
      _histBucket = -1;
      _liveId = id;
      _liveGen++;
      _resumeArmed = '';
      old.allowAutoResume = true;
      trace(
        'feed.handoff',
        'id=$id gen=$_liveGen hit=$hit resume=${handoffResume?.inMilliseconds ?? 0}ms',
      );
      final intent = PlaybackIntent(
        identity: _pageResumeKey(id, _epOf[id] ?? 0),
        url: url,
        kind: PlaybackIntentKind.feedSwitch,
        resumeAt: handoffResume,
        epIndex: _epOf[id] ?? 0,
      );
      final generation = _playbackScheduler.submit(intent);
      unawaited(
        _playbackScheduler.dispatch(
          old,
          intent,
          generation: generation,
          feedHandoff: true,
        ),
      );
      unawaited(_loadDanmu());
      return;
    }
    if (_singleFeed && old != null && !old.disposed) old.dispose();
    _live = _makeSess(url, startAt: resumeAt, epIndex: epNow);
    _liveId = id;
    if (resumeAt != null) {
      _resumeArmed = '';
      trace('feed.resume.open', 'id=$id pos=${resumeAt.inMilliseconds}ms');
    }
    trace('feed.live.new', 'id=$id');
    // T91：起播即拉（这一趟是 totalMs=0 的「先铺一层」；真时长到货后由 `_onPos` 补）
    unawaited(_loadDanmu());
    // S3（2026-11-30）：新会话起播后立刻把「下一集」暖进 standby 池。
    // `_autoNext` 里只补了「再下一集」，ep1→ep2 这一刀原来没人暖，必 miss。
    if (kPlayerPoolEnabled) {
      final det = _detail[id];
      final gs = ((det?['groups'] as List?) ?? const [])
          .whereType<Map>()
          .map((m) => EpisodeGroup.fromJson(Map<String, dynamic>.from(m)))
          .toList();
      // 2026-12-01：**这里不能再暖「本剧下一集」**。feed 是整条列表换会话，
      // 待机槽必须留给 `_preloadNext` 的「下一部剧」；两路都抢同一个槽，
      // 结果就是滑动时 miss（真机 trace：dispose who=pool.standby 反复出现）。
    }
    _startHistTick();
    if (old != null && !old.disposed) {
      // 给新画面一点时间上屏再拆旧引擎，避免中间黑一帧。
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 400), () {
          try {
            old.dispose();
          } catch (_) {}
        }),
      );
    }
  }

  // ── 首页弹幕 · 取数 ───────────────────────────────────────────────────

  /// 换页 / 换集：**先清空旧时间轴**，再按新键拉。
  ///
  /// 为什么必须先清：新时间轴要等网络（跨境 200ms~2s），这期间旧那一集的
  /// 弹幕还在飘 —— 用户看到的就是「下一部剧里飘着上一部剧的弹幕」。
  /// 清理只发生在「键真的变了」时，同一页的时长补拉不清。
  void _resetDanmu(String key) {
    if (_danmuKey == key) return;
    _danmuKey = key;
    if (_danmu.isEmpty) return;
    if (!mounted) {
      _danmu = const [];
      return;
    }
    setState(() => _danmu = const []);
  }

  /// 拉当前 active 页的弹幕时间轴。
  ///
  /// 只有 [FeedPage] 这一路的「当前页」会调它（相邻页也在 build，但不许跟着拉）：
  /// 入口三处 —— 翻页停稳（`_applyPage`）、起播（`_syncLive`）、位置回调（`_onPos`，
  /// 用来抓「时长到货」那一刻）。全部走同一把键，天然去重。
  Future<void> _loadDanmu() async {
    if (!kShowFeedDanmuUi) return;
    final PlaybackSession? sess = _live;
    if (sess == null || sess.disposed) return;
    if (_items.isEmpty || _page >= _items.length) return;
    final String id = '${_items[_page]['id']}';
    // ② 只拉当前 active 页：`_liveId` 还没切过来（翻页动画中）就等下一次
    if (_liveId != id) return;
    final int ep0 = _epOf[id] ?? 0;
    final String key = '$id/$ep0';
    _resetDanmu(key);

    final int totalMs = sess.url == _urlFor(id) && sess.firstFrame
        ? sess.duration.inMilliseconds
        : 0;
    // <=30 秒一定是脏值（与详情页 `_loadDanmu` 同一个门槛）
    final bool hasDur = totalMs > 30000;
    final List<Danmaku>? hit = _danmuCache[key];

    // ① 组合去重：这个 (sid, ep0) 已经有时间轴就直接上屏，不再发请求
    if (hit != null && (!hasDur || _danmuWithDur.contains(key))) {
      if (!identical(_danmu, hit) && mounted) setState(() => _danmu = hit);
      return;
    }
    if (hit != null && hasDur && !_danmuWithDur.contains(key)) {
      // 上一趟是「时长未知」跑的：先把它上屏（别让用户干等第二次网络），
      // 随后按真时长补拉一次 —— ④
      if (!identical(_danmu, hit) && mounted) setState(() => _danmu = hit);
    }
    if (_danmuBusy.contains(key)) return;
    _danmuBusy.add(key);
    try {
      // ④ duration 到货且之前 totalMs=0 ⇒ 这一趟就是那次重拉
      final List<Danmaku> list = await HgDanmakuClient.fetch(
        sid: id,
        ep0: ep0,
        totalMs: hasDur ? totalMs : 0,
      );
      _danmuCache[key] = list;
      if (hasDur) _danmuWithDur.add(key);
      if (!mounted) return;
      // 请求飞在路上时又换了页：这条响应已经过期，只留在缓存里
      if (_danmuKey != key) {
        trace('feed.danmu.stale', 'key=$key n=${list.length}');
        return;
      }
      setState(() => _danmu = list);
      trace(
        'feed.danmu.load',
        'sid=$id ep=$ep0 dur=${hasDur ? totalMs : 0} n=${list.length}',
      );
    } catch (e) {
      // 弹幕是锦上添花：失败不弹错、不阻塞播放
      trace('feed.danmu.fail', 'key=$key err=$e');
    } finally {
      _danmuBusy.remove(key);
    }
  }

  /// 预载下一部。延 600ms 再做：`Player()` 构造是同步的 ~200ms，
  /// 刚翻页就建会跟翻页动画抢主线程。
  /// 把下一部**预排进当前会话的 mpv 播放列表**（不是再开一路播放器）。
  ///
  /// 这是抖音/红果的做法：同一个 Player 里 `loadfile … append` 下一项，
  /// 滑到它时才 `playlist-next` —— 纹理、音频、解码器全都不重建，所以没有
  /// 「黑一下再出画面」。上一版用「另开一路会话」做预载，撞了 surface 尺寸和
  /// 音频焦点，回退了；这一版不新建任何解码器。
  void _preloadNext({bool immediate = false}) {
    // 2026-12-01：这里**必须保留**（我曾按「滑动=换会话」的旧认知把它跳过，
    // 结果换剧全部 miss → 冷开 2124ms）。池模式下它暖的是 standby，
    // 滑动时 `_promote` 认 `warmHits` 命中 → 走 pool.swap（~100ms）。
    _preTimer?.cancel();
    _preTimer = Timer(Duration(milliseconds: immediate ? 0 : 300), () {
      if (!_ownsPage(_liveId)) return;
      final url = _nextUrlOf(_page);
      if (url == null) return; // 详情还没到，等它到了再调一次
      // 2026-12-01（第四次，回到正解）：换剧不是新建会话，而是**同会话换池**。
      // 之前两版都错在对「池只有一个 standby」的假设上：`_syncLive` 会把待机
      // 目标改成「本剧下一集」，和这里的「下一部剧」互抢 → 滑过去必 miss。
      // 现在的分工是死的：**feed 里待机目标永远是下一部剧**（下一集的预热已删）。
      final s0 = _live;
      if (s0 == null || s0.disposed) return;
      // T133：下一部剧的当前集（可能是历史里的第 6 集）被门禁拦住 → 不暖。
      final neighbor = _page + _preloadDirection;
      final neighborId = (neighbor >= 0 && neighbor < _items.length)
          ? '${_items[neighbor]['id']}'
          : '';
      final neighborEp = _epOf[neighborId] ?? 0;
      if (shouldBlockPrefetch(
        activated: License.activated,
        epIndex: neighborEp,
      )) {
        trace(
          'lic.block.prefetch',
          'where=feed.preloadNext id=$neighborId ep=$neighborEp',
        );
        return;
      }
      unawaited(s0.enqueueNext(url, epIndex: neighborEp));
      trace('feed.queue.pre', 'page=$_page $url');
    });
  }

  /// 第 [i] 页的下一部地址（详情没到就是 null）。
  String? _nextUrlOf(int i) {
    final neighbor = i + _preloadDirection;
    if (neighbor < 0 || neighbor >= _items.length) return null;
    return _urlFor('${_items[neighbor]['id']}');
  }

  /// 换一路新引擎接当前这一条（**只在画面真的死了**时才用）。
  ///
  /// 为什么不复用旧的：全屏页盖住期间首页这路 mpv 的 surface 已经被释放，
  /// 会话对象还在、`disposed` 也是 false，但画面再也画不出来 —— 复用只会黑屏。
  ///
  /// 2026-11-29：`resumeAt` 是**必须**的入参。原来这里 `_makeSess(url)` 不带
  /// 位置，新引擎从 0 秒起播，600ms 后才补一次 `seek` —— 用户看到的就是
  /// 「退出视频页，首页这条片从头播」。现在直接把位置写进 mpv 的 `start`
  /// 属性（`Media(start:)`），起播第一帧就在原位，连那 600ms 都没有。
  void _restartLive({Duration? resumeAt}) {
    if (!mounted) return;
    final old = _live;
    final id = _liveId;
    // 详情可能已经不在（`_urlFor` 返回 null），退回会话自带的 url ——
    // 只要能重开，纹理就能重新拿到，不必依赖列表状态。
    final url = (_urlFor(id) ?? old?.url ?? '').trim();
    Duration? at = resumeAt;
    if (at == null) {
      try {
        final p = old?.position;
        if (p != null && p > const Duration(seconds: 2)) at = p;
      } catch (_) {}
    }
    // 2026-12-06 龙哥：「全屏或退出都会卡一下然后从头开始」。
    // 会话已经 dispose 时上面那段 `old.position` 读不到（或为 0），
    // 于是从 0 开 —— 这就是「从头播」。这里用进出视频页时留的副本兜住。
    if (at == null &&
        _lastKnownPos != null &&
        _lastKnownPos! > const Duration(seconds: 2)) {
      at = _lastKnownPos;
      trace('feed.restart.fromCache', 'at=${at!.inSeconds}s');
    }
    trace(
      'feed.live.restart.enter',
      'old=${old != null} disp=${old?.disposed} id=$id '
          'url=${url.isEmpty ? '-' : 'ok'} at=${at?.inSeconds ?? -1}s',
    );
    if (url.isEmpty) return;
    if (!_ownsPage(id)) return;
    // T133：重建会话同样过门禁（退出视频页/兜底重开不能绕过）。
    final int epNow = _epOf[id] ?? 0;
    if (shouldBlockPlay(activated: License.activated, epIndex: epNow)) {
      trace('lic.block.feed.restart', 'id=$id ep=$epNow');
      if (!_gatePrompting) {
        _gatePrompting = true;
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          if (!mounted) {
            _gatePrompting = false;
            return;
          }
          final ok = await ensurePlayAllowed(context, epNow);
          _gatePrompting = false;
          if (mounted && ok) _restartLive(resumeAt: resumeAt);
        });
      }
      return;
    }
    if (_singleFeed && old != null && !old.disposed) old.dispose();
    _live = _makeSess(url, startAt: at, epIndex: epNow);
    _liveId = id;
    _liveGen++;
    setState(() {});
    trace(
      'feed.live.restart',
      'id=$id gen=$_liveGen resume=${at?.inSeconds ?? -1}',
    );
    if (old != null && !old.disposed) {
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 400), () {
          try {
            old.dispose();
          } catch (_) {}
        }),
      );
    }
  }

  /// 从视频页回来：**先续**，续不上才重建（2026-11-29）。
  ///
  /// 现场：点画面进视频页，两边用的是**同一个会话**（`_openPlayer` 把 `_live`
  /// 传进去了），所以退出时那路 mpv 还在原位播。旧实现无条件
  /// `_restartLive()`：新 `Player()` + 重新取流（`_forceNextFetch`，
  /// 实测 846ms）+ 重新解码（640~2068ms），而且从 0 秒开始 —— 用户同时吃到
  /// 「退出卡一下」和「从头播」两条。
  ///
  /// 2026-11-29 二轮真机（1.0.12）：只要看见位置在 1.2 秒里没动就重建，
  /// **太急了** —— 被视频页盖住期间这块纹理没人合成，mpv 的 vo 会背压停住，
  /// 盖回来之后要一两拍才重新出帧。trace 实录：
  /// ```
  /// 252153ms pp.pop didPop=true
  /// 252153ms feed.return.warm pos=51s
  /// 253355ms feed.return.chk moved=false playing=true pos=51s   ← 误判
  /// 253360ms fs.mount playing=false + player.buffering.on        ← 于是白重建
  /// ```
  /// 那一下重建就是用户看到的「返回推荐页：暂停 + 转圈 + 播放键」。
  ///
  /// 现在分三级，越往后越重：
  ///   1. 立刻 `nudgeResume()`：只补 `play()`，800ms 内位置动了就结束；
  ///   2. 真不动 → 它内部自己上 `forceResume`（pause→play，全程在静默窗里）；
  ///   3. 到 2.2 秒还没动，才带当前位置重建会话。
  void _resumeFromPlayer() {
    final s = _live;
    if (s == null || s.disposed) {
      _restartLive();
      return;
    }
    s.allowAutoResume = true;
    final at = s.livePosition;
    // 2026-12-06：留一份位置副本，会话万一被 dispose，重建时还能续上。
    _lastKnownPos = at;
    // 返回动画这 1.6 秒里 mpv 抖什么都不许冒播放键/缓冲圈
    s.quietFor(const Duration(milliseconds: 1600));
    // 2026-11-29 七轮（mpv.stats 实测）：**健康的播放器不要碰**。
    //
    // 之前这里无条件 `nudgeResume()`：它先 `player.play()`（多余的一次
    // `set pause no`），800ms 内位置没走够 200ms 就升级成 `forceResume()`
    // ＝ pause→play。真机 trace 抓到退出瞬间走的正是这条路：
    //   366587ms pp.pop          （返回）
    //   367091ms pp.orient.exit.portrait
    //   369411ms mpv.stats drops=24 decdrops=0 pos=16s   ← 3 秒只走了 1 秒
    //   374631ms player.nudge.hammer pos=16s             ← 升级成重锤
    // 也就是「退出视频页卡一下」有一半是**我们自己锤出来的**：
    // 页面切换本来就要掉十来帧，位置在这期间走不满 800ms/200ms，
    // 于是看门狗把一次正常过渡误判成假播，补了一记 pause→play。
    // 判据改成正向健康检查：只要还在播且没在缓冲，就什么都不做。
    final bool healthy = s.playing && !s.buffering && s.error == null;
    if (healthy) {
      trace(
        'feed.return.skip',
        'healthy 不扰动 playing=${s.playing} buf=${s.buffering}',
      );
    } else {
      unawaited(s.nudgeResume(grace: const Duration(milliseconds: 800)));
    }
    if (mounted) setState(() {});
    trace('feed.return.warm', 'id=$_liveId pos=${at.inSeconds}s');
    final generation = _liveGen;
    final media = s.url;
    unawaited(
      Future<void>.delayed(const Duration(milliseconds: 2200), () {
        if (!_ownsPage(_liveId) || generation != _liveGen || s.url != media)
          return;
        final cur = _live;
        if (cur == null || cur.disposed || !identical(cur, s)) return;
        final moved =
            (cur.livePosition - at).abs() > const Duration(milliseconds: 400);
        trace(
          'feed.return.chk',
          'moved=$moved playing=${cur.playing} pos=${cur.livePosition.inSeconds}s',
        );
        if (!moved) _restartLive(resumeAt: cur.livePosition);
      }),
    );
  }

  /// 翻页只在**滑动停下来之后**才切播放器（2026-11-29）。
  ///
  /// 真机 trace（1.0.10）：`onPageChanged` 是在手指还在拖的时候触发的，
  /// 一触发就 `_promote` + 换 `_liveId` ⇒ 旧页的 `VideoPlayerView` 立刻被摘、
  /// 新页的立刻被挂 ⇒ mpv 在**翻页动画进行中**做 playlist-next + 重新协商
  /// 画面尺寸 ⇒ `firstframe.lost` + 重新解码 290~2068ms。
  /// 用户嘴里就是「翻片动画会卡一下」。
  ///
  /// 现在把「切播放器」整体延后到松手后 160ms（期间再来一次翻页就重新计时），
  /// 动画期间画面归旧页，停稳后一次性换过去。埋点/预取照旧在停稳时做。
  void _onPageChanged(int i) {
    if (i < 0 || i >= _items.length) return;
    if (i != _pendingPage) _preloadDirection = i > _pendingPage ? 1 : -1;
    _pendingPage = i;
    _preTimer?.cancel();
    trace('feed.target', 'list=$_loadSeq page=$i id=${_items[i]['id']}');
    _pageSettle?.cancel();
    // 2026-12-01 晚（切剧 1s）：**拖动中就先把下一条热起来**。
    //
    // `_applyPage` 要等松手 + 动画收尾（+160~450ms）才做预热，而池 warm 从
    // start 到 ready 实测要 1.9s —— 在「2.2s 一滑」的节奏下，这 0.3~0.5s
    // 的提前量就是赶上 / 赶不上的分界线（b31 实测 3/8 命中，差的就是这一截）。
    // 预取失败无害（拿不到等于没拿），所以提前是稳赚的。
    _ensureDetail(_items[i]);
    _prefetchItem(i + 1);
    _prefetchItem(i - 1);
    // 正常由 `ScrollEndNotification`（松手后动画收尾）先触发；
    // 这个定时器只是兜底：PageView 在极少情况下不发 end（手势被别的层吃掉）。
    _pageSettle = Timer(const Duration(milliseconds: 450), () {
      if (!mounted) return;
      _applyPage(_pendingPage);
    });
  }

  int _pendingPage = 0;
  Timer? _pageSettle;

  void _applyPage(int i) {
    if (!mounted || i != _pendingPage || i < 0 || i >= _items.length) return;
    _pageSettle?.cancel();
    _pageSettle = null;
    if (i == _page) {
      _syncLive();
      if (_ownsPage('${_items[i]['id']}')) {
        _ensureHomeSeries('${_items[i]['id']}');
      }
      _preloadNext();
      return;
    }
    setState(() => _page = i);
    trace(
      'feed.commit',
      'list=$_loadSeq page=$i id=${_items[i]['id']} old=$_liveId',
    );
    // 曝光埋点：服务端拿它算 CTR 做精排（红果就是靠这个回流）
    Api.ev('imp', ids: ['${_items[i]['id']}']);
    // 预载好的直接转正（换剧那一下的全部开销）
    _syncLive();
    // T91：翻页停稳 ⇒ 旧时间轴已清（`_loadDanmu` 里 `_resetDanmu`），按新键重拉，
    // 命中缓存的那一页（滑回来）是同步上屏、不发请求。
    unawaited(_loadDanmu());
    _ensureDetail(_items[i]);
    _ensureHot(_items[i]);
    // 当前页要播就顺带把「再下一部」的详情 + 首集也热起来
    _prefetchItem(i + 1);
    _prefetchItem(i - 1);
    _preloadNext();
    // 快到底了就补下一页（红果式无限下滑）。
    // 阈值取 6：每页 18 条、正常刷一条 ~1.5s，留 6 条 ≈ 9 秒的余量，
    // 下一页（跨境 300~800ms）足够在这个窗口内到货；取 3 只留 4.5 秒，
    // 手快的时候会撞上空窗。
    if (i >= _items.length - 6) unawaited(_loadMore());
  }

  /// 追加下一页。滚动到倒数第 3 部时触发（见 `onPageChanged`）。
  Future<void> _loadMore() async {
    if (_loadingMore || !_hasMore) return;
    _loadingMore = true;
    final tab = _tab;
    final list = _loadSeq;
    try {
      final q = <String, String>{
        'id': _tabs[tab].listId,
        'page': '$_nextPage', // 必须是 page，见上一条注释
      };
      q.addAll(await _histQuery(_tabs[tab].listId));
      final d = await Api.get('/api/j/list', q);
      if (!mounted || tab != _tab || list != _loadSeq) return;
      final sections = (d is Map ? d['sections'] : null) as List?;
      final add = <Map<String, dynamic>>[];
      for (final s in sections ?? const []) {
        final l = (s as Map)['items'];
        if (l is List) {
          for (final it in l) {
            if (it is Map) add.add(Map<String, dynamic>.from(it));
          }
        }
      }
      final seen = _items.map((e) => '${e['id']}').toSet();
      final fresh = add
          .where((e) => !_isAdItem(e))
          .where((e) => seen.add('${e['id']}'))
          .where((e) => !NopeStore.has(int.tryParse('${e['id']}') ?? 0))
          .toList();
      final hm = (d is Map ? d['hasMore'] : null);
      setState(() {
        _items = [..._items, ...fresh];
        _hasMore = hm == true && fresh.isNotEmpty;
        _nextPage += 1;
      });
      unawaited(
        OrientStore.absorb(fresh).then((_) {
          if (mounted) setState(() {});
        }),
      );
      trace(
        'feed.more',
        'p=${_nextPage - 1} add=${fresh.length} total=${_items.length} more=$_hasMore',
      );
    } catch (e) {
      trace('feed.more.err', Api.friendly(e));
    } finally {
      if (list == _loadSeq) _loadingMore = false;
    }
  }

  /// 拉当前片的详情（首集地址 + 分组），只对「要播的那一页」做
  void _ensureDetail(Map<String, dynamic> it) {
    final id = '${it['id']}';
    if (_ownsPage(id)) _ensureHomeSeries(id);
    if (_detail.containsKey(id) || _detailBusy.contains(id)) return;
    _detailBusy.add(id);
    final list = _loadSeq;
    unawaited(() async {
      try {
        final d = await Api.getDetail(id);
        if (!mounted || list != _loadSeq) return;
        if (d is Map) {
          _detail[id] = Map<String, dynamic>.from(d);
          if (mounted) setState(() {});
          // 详情到手就把「这一集 + 下一集」都热起来：
          //   - 这一集：用户可能马上划到这部（预热首集解析，1~3s → 0.2s）
          //   - 下一集：本集播完自动连播用
          final ep = _epOf[id] ?? 0;
          _prefetch(id, ep);
          if (!_singleFeed || _ownsPage(id)) _prefetch(id, ep + 1);
          // 详情一到，当前页的 live 与下一部的预载都能建了
          if (mounted) {
            _syncLive();
            _preloadNext();
          }
        }
      } catch (e) {
        trace('feed.detail.err', 'id=$id ${Api.friendly(e)}');
      } finally {
        if (list == _loadSeq) _detailBusy.remove(id);
      }
    }());
  }

  void _ensureHomeSeries(String id) {
    if (SourceStore.isHy ||
        UiFamily.isXpg ||
        _homeSeries.containsKey(id) ||
        _homeSeriesBusy.containsKey(id)) {
      return;
    }
    final sequence = _loadSeq;
    _homeSeriesBusy[id] = sequence;
    unawaited(() async {
      try {
        final response = await Api.get('/api/j/recommend', {
          'id': id,
          'limit': '30',
        });
        if (!mounted || sequence != _loadSeq) return;
        setState(
          () => _homeSeries[id] = HomeSeriesItem.fromRecommendations(response),
        );
      } catch (error) {
        trace('feed.series.err', Api.friendly(error));
      } finally {
        if (_homeSeriesBusy[id] == sequence) _homeSeriesBusy.remove(id);
      }
    }());
  }

  Future<void> _openHomeSeries(String id) async {
    final members = _homeSeries[id] ?? const <HomeSeriesItem>[];
    if (_homeSeriesOpen || members.isEmpty || !_ownsPage(id)) return;
    setState(() => _homeSeriesOpen = true);
    HomeSeriesItem? selected;
    var closing = false;
    void closeSheet(BuildContext sheetContext, [HomeSeriesItem? item]) {
      if (closing || ModalRoute.of(sheetContext)?.isCurrent != true) return;
      closing = true;
      Navigator.of(sheetContext).pop(item);
    }

    try {
      selected = await Navigator.of(context, rootNavigator: true)
          .push<HomeSeriesItem>(
            PageRouteBuilder<HomeSeriesItem>(
              opaque: false,
              barrierColor: Colors.transparent,
              transitionDuration: const Duration(milliseconds: 220),
              reverseTransitionDuration: const Duration(milliseconds: 180),
              pageBuilder: (sheetContext, animation, secondaryAnimation) =>
                  Material(
                    type: MaterialType.transparency,
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => closeSheet(sheetContext),
                          ),
                        ),
                        HomeSeriesSheet(
                          items: members,
                          novel: '${_detail[id]?['novel'] ?? ''}',
                          onClose: () => closeSheet(sheetContext),
                          onPlay: (item) => closeSheet(sheetContext, item),
                          onFavorite: (item) async {
                            await FavStore.toggle(
                              id: item.id,
                              name: item.name,
                              cover: item.cover,
                              remark: item.remark,
                            );
                          },
                          isFavorite: FavStore.isFaved,
                          imageUrl: Api.img,
                        ),
                      ],
                    ),
                  ),
              transitionsBuilder:
                  (context, animation, secondaryAnimation, child) =>
                      SlideTransition(
                        position:
                            Tween<Offset>(
                              begin: const Offset(0, 1),
                              end: Offset.zero,
                            ).animate(
                              CurvedAnimation(
                                parent: animation,
                                curve: Curves.easeOutCubic,
                              ),
                            ),
                        child: child,
                      ),
            ),
          );
    } finally {
      if (mounted) setState(() => _homeSeriesOpen = false);
    }
    if (!mounted) return;
    if (selected != null) {
      _openSeason(selected.id);
    } else if (_live?.completed == true && _ownsPage(id)) {
      _autoNext(id, const [], _epOf[id] ?? 0);
    }
  }

  /// 拉这一集的热评（W4）。失败静默：热评只是信息区的一行装饰，
  /// 拿不到就退回简介行，绝不能让首页卡住或弹错。
  void _ensureHot(Map<String, dynamic> it) {
    final id = '${it['id']}';
    if (id == 'null' || id.isEmpty) return;
    if (_hot.containsKey(id) || _hotBusy.contains(id)) return;
    _hotBusy.add(id);
    unawaited(() async {
      try {
        final r = await Api.get('/api/j/comment', {'id': id});
        final items = ((r as Map?)?['items'] as List?) ?? const [];
        String? best;
        int bestUp = -1;
        for (final e in items.whereType<Map>()) {
          final up = (e['up'] as num?)?.toInt() ?? 0;
          final t = '${e['text'] ?? ''}'.trim();
          if (t.isEmpty) continue;
          if (up > bestUp) {
            bestUp = up;
            best = t;
          }
        }
        if (best != null && mounted) {
          setState(() => _hot[id] = best!);
        }
      } catch (e) {
        trace('feed.hot.err', 'id=$id ${Api.friendly(e)}');
      } finally {
        _hotBusy.remove(id);
      }
    }());
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    // 采集源走海报网格首页（2026-11-28）。
    // 红果那套「全屏竖滑自动播放」是给竖屏短剧设计的，采集源是横屏长视频，
    // 套进去只会黑屏等 9~15 秒。这里整页换掉，见 `cms_home_page.dart` 注释。
    if (UiFamily.isXpg) {
      // **直接用痞帅兔原版首页**（lib/xpg/pages/home_page.dart 整份复制）。
      // 数据走同一个 `/api/j/cate/list` 契约，所以页面代码一行没改。
      // 不要在外面套深色底：原版首页自己会画顶部渐变带（推荐页）或纯白
      // 顶栏（分类页），外面套一层黑底会把渐变全盖住。
      return const xpg.HomePage();
    }
    // 多尺寸（2026-11-25，段 1）：信息区锚点不再写死 583.5，改成「从底部预算反推」。
    // 底部预算 = 底栏 46 + 系统底部安全区 + 12 呼吸；同一套公式在 904 上恰好还原
    // 583.5 / 76，所以手边这台机器零位移；矮屏/三键导航则自动上抬，不叠不压安全区。
    final MediaQueryData mq = MediaQuery.of(context);
    final double h = mq.size.height;
    // 不能用 mq.viewPadding.bottom：Scaffold 挂了 bottomNavigationBar 时，
    // body 已被 removePadding 把 padding 与 viewPadding 一起扣成 0（会少算 18/34）。
    final FlutterView view = View.of(context);
    final double insetBottom = view.viewPadding.bottom / view.devicePixelRatio;

    const double kNavH = 64; // bottom_nav_bar.dart：贴底通栏玻璃高 64（2026-12-17）
    const double kGap = 12; // 信息区底 ↔ 底组顶
    const double kBottomGroupH = 42; // 6 + 36
    // 段 3：槽高收进 RefMetrics（安卓 190.5 / iOS 155）；1.3× 字号时按补偿系数上抬锚点，
    // 吸收剧名/热评/声明这些自适应行随字号增高多出来的高度，避免压到底组。
    final double ts = mq.textScaler.scale(1.0);
    final double infoSlotH =
        RefMetrics.infoSlotH +
        RefMetrics.infoScaleComp * (ts - 1.0).clamp(0.0, 0.3);

    // 2026-12-18：观看完整短剧条和进度条整体下移，进度条落到最底栏上沿
    // 白色发光条那一条线上（原来比底栏高约 13dp）。底栏顶 = kNavH + insetBottom。
    final double reserve = kNavH + insetBottom + 8;
    final double infoTop = h - reserve - kBottomGroupH - kGap - infoSlotH;
    // 段 2：压暗层上沿 + 全屏胶囊跟着信息区走，一并在这里算好往下传。
    final double scrimTop = infoTop - 63.5;
    // 首页视频铺到状态栏后面，所以状态栏图标必须是白的（红果同款）。
    // 用 AnnotatedRegion 而不是全局 SystemChrome：切走这一页时框架会自动还原。
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        statusBarBrightness: Brightness.dark,
      ),
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          children: [
            if (_loading)
              const Center(
                child: CircularProgressIndicator(color: Colors.white70),
              )
            else if (_err != null)
              _errorView()
            else if (_items.isEmpty)
              const Center(
                child: Text(
                  '这个分类暂时没有内容',
                  style: TextStyle(color: Colors.white54),
                ),
              )
            else
              // 左右滑切频道（2026-12-18 v2）：用 Listener 直接听原始指针，
              // 不参加 GestureArena —— 播放器、视频层、任何子控件都抢不走。
              // 拖动每帧只写 ValueNotifier，不 setState 整页（丝滑的关键）。
              //
              // 2026-12-18（龙哥反馈「左右滑动的时候画面上下动」）：外面再套一颗
              // 只声明「横向」的拖动识别器。裸 Listener 不进手势竞技场，横滑时
              // 手指带一点竖向抖动就会被里层竖向 PageView 的拖动识别器接管 →
              // 画面边横移边上下动。横向识别器进竞技场后，横滑手势它先过阈值就赢，
              // PageView 的竖向拖动被驳回 —— 横滑只横移；竖滑仍是 PageView 赢。
              GestureDetector(
                behavior: HitTestBehavior.translucent,
                onHorizontalDragStart: (_) {},
                onHorizontalDragUpdate: (_) {},
                onHorizontalDragEnd: (_) {},
                child: Listener(
                behavior: HitTestBehavior.translucent,
                onPointerDown: (e) {
                  _tabDown = e.position;
                  _tabVel = 0;
                  _tabLastX = e.position.dx;
                  _tabLastMs = DateTime.now().millisecondsSinceEpoch;
                },
                onPointerMove: (e) {
                  final down = _tabDown;
                  if (down == null) return;
                  final double dxTotal = e.position.dx - down.dx;
                  final double dyTotal = e.position.dy - down.dy;
                  // 方向判定：横向要明显大于竖向才算翻频道（不抢竖向换剧）
                  if (_tabDrag.value == 0 && dxTotal.abs() < 12) return;
                  if (dxTotal.abs() <= dyTotal.abs() * 1.15) return;
                  final int now = DateTime.now().millisecondsSinceEpoch;
                  final int dt = now - _tabLastMs;
                  if (dt > 0) {
                    final double v =
                        (e.position.dx - _tabLastX) / (dt / 1000.0);
                    _tabVel = _tabVel * 0.5 + v * 0.5;
                  }
                  _tabLastX = e.position.dx;
                  _tabLastMs = now;
                  double dx = dxTotal.clamp(-150.0, 150.0);
                  final bool atEdge =
                      (_tab == 0 && dx < 0) ||
                      (_tab == _tabs.length - 1 && dx > 0);
                  _tabDrag.value = atEdge ? dx * 0.28 : dx;
                },
                onPointerUp: (_) => _endTabDrag(),
                onPointerCancel: (_) => _endTabDrag(),
                child: AnimatedBuilder(
                  animation: Listenable.merge([_tabDrag, _tabFade]),
                  // 2026-12-18（b224 真机反馈「左右滑卡成屎」）：
                  // 去掉整页 Opacity（每帧 saveLayer 整屏合成）+ 给内容套
                  // RepaintBoundary，拖动/过场只平移图层，不重绘视频区与整棵 PageView。
                  builder: (_, child) => Transform.translate(
                    offset: Offset(_tabDrag.value, 0),
                    child: child,
                  ),
                  child: RepaintBoundary(
                    child: NotificationListener<ScrollNotification>(
                    onNotification: (n) {
                      if (n is ScrollUpdateNotification &&
                          n.depth == 0 &&
                          n.dragDetails != null &&
                          (n.scrollDelta ?? 0).abs() > 1) {
                        final direction = n.scrollDelta! > 0 ? 1 : -1;
                        if (direction != _preloadDirection) {
                          _preloadDirection = direction;
                          _prefetchItem(_page + direction);
                          _preloadNext(immediate: true);
                        }
                      }
                      // 松手后动画收尾 = 真正停稳：这一刻才换播放器（见 `_onPageChanged`）
                      if (n is ScrollEndNotification && n.depth == 0) {
                        if (mounted && _pendingPage != _page)
                          _applyPage(_pendingPage);
                      }
                      return false;
                    },
                    child: PageView.builder(
                      controller: _pc,
                      scrollDirection: Axis.vertical,
                      // 2026-11-19 用户反馈②：「首页的剧上下滑动是换剧，不是切集」。
                      // 所以竖向滚动归 PageView（换剧），播放器不再抢竖向手势
                      //（见 `episodeSwipe: false`）；换集只在播放页/选集里做。
                      itemCount: _items.length,
                      onPageChanged: _onPageChanged,
                      itemBuilder: (_, i) => _buildItem(
                        i,
                        infoTop: infoTop,
                        reserve: reserve,
                        scrimTop: scrimTop,
                      ),
                    ),
                  ),
                  ),
                ),
              ),
              ),
            if (!_homeSeriesOpen) _buildTopBar(),
          ],
        ),
      ),
    );
  }

  Widget _errorView() => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(_err ?? '', style: const TextStyle(color: Colors.white70)),
        const SizedBox(height: 12),
        TextButton(onPressed: _load, child: const Text('重试')),
      ],
    ),
  );

  Widget _buildTopBar() {
    // 根壳把页面塞进 SafeArea 后 MediaQuery.padding.top 会被扣成 0，
    // 直接用平台视图的物理 padding（见 ui_metrics.statusBarHeight 注释）。
    // 再往下让 10dp，避免顶栏玻璃钮贴住状态栏/挖孔被挡住。
    final top = statusBarHeight(context);
    final double capW = 66.0 * _tabs.length + 6;
    return Positioned(
      left: 0,
      right: 0,
      top: 0,
      child: Padding(
        padding: EdgeInsets.only(top: top + 10, left: 15, right: 15),
        child: Stack(
          alignment: Alignment.center,
          children: [
            // 三个频道居中：外层 100% 透明（无底色、无模糊），只有选中项那颗水滴
            SizedBox(
              width: capW,
              height: 36,
              child: Padding(
                padding: const EdgeInsets.all(3),
                child: Stack(
                  children: [
                    // 选中滑块：无边框「水滴」玻璃（中间全透，靠上下沿高光勾形）。
                    // 注意：AnimatedPositioned 必须是 Stack 的直接子节点，位移动画
                    // 放在它里面 —— 套在 Transform 里会让整颗水滴被撑成整条胶囊。
                    AnimatedPositioned(
                      duration: const Duration(milliseconds: 280),
                      curve: Curves.easeOutCubic,
                      left: _tab * 66.0,
                      top: 0,
                      width: 66,
                      height: 28,
                      child: AnimatedBuilder(
                        animation: _tabDrag,
                        builder: (_, child) => Transform.translate(
                          offset: Offset(_tabDrag.value.clamp(-66.0, 66.0), 0),
                          child: child,
                        ),
                        child: const WaterDrop(radius: 14, dark: true),
                      ),
                    ),
                    Row(
                      children: [
                        for (int i = 0; i < _tabs.length; i++) _tabItem(i),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            // 搜索固定在右上角
            Align(
              alignment: Alignment.centerRight,
              child: _glassCircle(
                icon: Icons.search_rounded,
                size: 26,
                onTap: () => Navigator.of(
                  context,
                ).push(MaterialPageRoute(builder: (_) => const SearchPage())),
              ),
            ),
            // 左上角 ☰
            Align(
              alignment: Alignment.centerLeft,
              child: _glassCircle(
                icon: Icons.menu_rounded,
                size: 23,
                onTap: _openMenu,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 顶栏液态玻璃圆钮（2026-12-18）：配方对齐 WaterDrop 厚水珠——
  /// 白 20%→蓝 4%→深 14%→冰蓝 22% 主体渐变 + 底部冰蓝焦散 + 内圈亮边
  /// + 上下沿白色高光 + 背后模糊 12。
  Widget _glassCircle({
    required IconData icon,
    required double size,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        width: 38,
        height: 38,
        decoration: const BoxDecoration(
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
              color: Color(0x62000000),
              blurRadius: 16,
              offset: Offset(0, 6),
            ),
          ],
        ),
        child: ClipOval(
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
            child: Stack(
              fit: StackFit.expand,
              children: [
                // 主体渐变：上→下
                const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: [0.0, 0.34, 0.74, 1.0],
                      colors: [
                        Color(0x33FFFFFF), // 白 20%
                        Color(0x0A96C3FF), // 蓝 4%
                        Color(0x24081226), // 深 14%
                        Color(0x38BEE1FF), // 冰蓝 22%
                      ],
                    ),
                  ),
                ),
                // 底部焦散光
                const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: Alignment(0, 1.02),
                      radius: 0.9,
                      stops: [0.0, 0.7],
                      colors: [Color(0x4DBEE1FF), Color(0x00BEE1FF)],
                    ),
                  ),
                ),
                // 内圈 1px 亮边
                DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: const Color(0x3DFFFFFF), width: 1),
                  ),
                ),
                // 上沿高光
                Positioned(
                  top: 3,
                  left: 9,
                  right: 9,
                  height: 2,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(2),
                      gradient: LinearGradient(
                        colors: [
                          const Color(0x00FFFFFF),
                          const Color(0xD9FFFFFF),
                          const Color(0x00FFFFFF),
                        ],
                      ),
                    ),
                  ),
                ),
                // 下沿反光
                Positioned(
                  bottom: 4,
                  left: 11,
                  right: 11,
                  height: 1.5,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(2),
                      gradient: LinearGradient(
                        colors: [
                          const Color(0x00FFFFFF),
                          const Color(0x73FFFFFF),
                          const Color(0x00FFFFFF),
                        ],
                      ),
                    ),
                  ),
                ),
                Center(
                  child: Icon(
                    icon,
                    color: Colors.white,
                    size: size,
                    shadows: const [
                      Shadow(color: Color(0x66000000), blurRadius: 4),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 段 7：左上角 ☰ 的抽屉。
  ///
  /// 2026-11-28（S1）：抽屉本体抽到 `lib/widgets/source_drawer.dart`，两个界面族
  /// 共用一份（深色 + 播放源二级）。这里只负责给跳转回调，不再自己画 sheet。
  void _openMenu() {
    SourceDrawer.show(
      context,
      onHistory: () =>
          Navigator.of(context)
              .push(MaterialPageRoute(builder: (_) => const HistoryPage())),
      onFav: () =>
          Navigator.of(context)
              .push(MaterialPageRoute(builder: (_) => const FavPage())),
      onSettings: () =>
          Navigator.of(context)
              .push(MaterialPageRoute(builder: (_) => const SettingsPage())),
    );
  }

  Widget _tabItem(int i) {
    final bool sel = _tab == i;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _switchTab(i),
      child: SizedBox(
        width: 66,
        height: 28,
        child: Center(
          child: Text(
            _tabs[i].label,
            style: TextStyle(
              color: sel ? Colors.white : const Color(0xB8FFFFFF),
              fontSize: 14,
              fontWeight: sel ? FontWeight.w700 : FontWeight.w500,
              shadows: const [Shadow(color: Color(0x4D000000), blurRadius: 4)],
            ),
          ),
        ),
      ),
    );
  }

  /// 横滑松手：决定换不换频道，并播放滑出 → 淡入滑入过渡（2026-12-18 v4）。
  ///
  /// 方向（按龙哥手感，2026-12-18 明确「两个滑动都反了」后统一反过来）：
  ///   · 手指往右滑 → 切到**右边**那格（下标 +1），滑块/内容都跟着手指往右；
  ///   · 手指往左滑 → 切到**左边**那格（下标 -1）。
  /// 灵敏度：位移过 30px 或速度过 160px/s 就换。
  /// 过渡：旧内容顺着手指方向滑出 140ms（同时保持不透明）→ 换页瞬间新内容
  /// 从反方向 36px 外淡入滑回原位 240ms（不再硬切）。
  void _endTabDrag() {
    if (_tabDown == null) return;
    _tabDown = null;
    final double dx = _tabDrag.value;
    final double v = _tabVel;
    int next = _tab;
    if (v >= 160) {
      next = _tab + 1;
    } else if (v <= -160) {
      next = _tab - 1;
    } else if (dx >= 30) {
      next = _tab + 1;
    } else if (dx <= -30) {
      next = _tab - 1;
    }
    next = next.clamp(0, _tabs.length - 1);
    if (next != _tab) {
      // 2026-12-18 五版（龙哥反馈「左右滑动切 tab 反应太慢」）：
      // 旧版要先播 150ms 滑出 + Timer 到点才真正 setState 切换，加上拖动只跟
      // 0.45 倍、限幅 110px，整体像「等它反应」。现在：
      //   · 拖动 1:1 跟手（见上面 clamp/offset）；
      //   · 松手这一帧立刻 _switchTab（同步 setState 把新频道候选顶上），
      //     新页从反方向 120px 直接滑入归位（190ms）—— 像原生 PageView 吸附。
      final double dir = (dx >= 0 || v > 0) ? 1.0 : -1.0;
      _tabAnim.stop();
      _tabDrag.value = -dir * 120;
      _switchTab(next);
      _animateTabDrag(0, 190, toFade: 1.0);
    } else {
      _animateTabDrag(0, 200); // 不够阈值：弹回原位
    }
  }

  void _animateTabDrag(double to, int ms, {double? toFade}) {
    _tabAnim.stop();
    _tabAnimFrom = _tabDrag.value;
    _tabAnimTo = to;
    _tabFadeFrom = _tabFade.value;
    _tabFadeTo = toFade ?? _tabFade.value;
    _tabAnim.duration = Duration(milliseconds: ms);
    _tabAnim.forward(from: 0);
  }

  /// 切分类（点 Tab / 左右滑都用它）
  ///
  /// ★ 段 1（P0，2026-11-22）：这里原来是
  /// 「同步 dispose 旧会话 → 立刻 _load() → 新会话 open」，而
  /// `Player.dispose()` 走 native 是**异步收敛**的（mpv 要停 demux / decode /
  /// vo 三条线程）—— 旧 surface 还在拆、新 mediacodec 已经在 init，
  /// 原生层拿到的就是一张正在释放的 surface。证据
  /// `bench/ours-20261122/crash-1448.txt`：
  /// `ff_mediacodec_surface_ref → ff_mediacodec_dec_init → avcodec_open2 → SIGSEGV`，
  /// 之后系统把前台还给红果（`wm-events-1447.txt` 14:48:35 `am_proc_died`）。
  ///
  /// 现在的顺序是硬约束，五步不许换位：
  ///   1. 先摘引用 —— 这一刻起任何回调都不该再碰这两路；
  ///   2. 没出首帧 / 已报错的那一路先 `cancelOpen()`：它正卡在取流或建
  ///      surface 的中间态，等它自然失败要等超时，期间它还会和下一路抢解码器；
  ///   3. `dispose()` 把原生销毁登记进进程级 [PlaybackLifecycle]；
  ///   4. `await PlaybackLifecycle.settle()` 等旧引擎**真的拆完**；
  ///   5. 才 `_load()` 拉新流。
  Future<void> _switchTab(int i) async {
    if (i == _tab || i < 0 || i >= _tabs.length) return;
    await _resetAndReload(i, 'switchTab');
  }

  /// 换分类 / 换源的共同收尾。
  ///
  /// **顺序是硬约束，五步不许换位**（2026-11-22 crash-1448 的教训）：
  ///   1. 先摘引用 —— 这一刻起任何回调都不该再碰这两路；
  ///   2. 没出首帧 / 已报错的那一路先 `cancelOpen()`：它正卡在取流或建
  ///      surface 的中间态，等它自然失败要等超时，期间它还会和下一路抢解码器；
  ///   3. `dispose()` 把原生销毁登记进进程级 [PlaybackLifecycle]；
  ///   4. `await PlaybackLifecycle.settle()` 等旧引擎**真的拆完**；
  ///   5. 才 `_load()` 拉新流。
  ///
  /// 2026-11-26：切源原来只做 `setState + _load`，**漏了这套 teardown**，
  /// 结果是「列表换了、播放器还挂着上一个源的剧」—— 用户看到第一条永远不变。
  Future<void> _resetAndReload(int tab, String reason) async {
    // 换一批推荐（2026-11-29）：切 tab / 换源都从 page1 重新拉，
    // 顺手换个种子 —— 用户点回「推荐」看到的就是新一屏，
    // 而不是和刚才一模一样的那 40 条。只在本地离线目录源下有效，其他源无副作用。
    LocalSource.reseed();
    final reset = ++_loadSeq;
    _liveGate?.cancel();
    _liveGate = null;
    _pageSettle?.cancel();
    _pendingPage = 0;
    _detailBusy.clear();
    _resumeArmed = '';
    _lastKnownPos = null;
    _preTimer?.cancel();
    final PlaybackSession? oldPre = _pre;
    final PlaybackSession? oldLive = _live;
    _pre = null;
    _preId = '';
    _live = null;
    _liveId = '';
    _nextPage = 2;
    _hasMore = true;
    _loadingMore = false;

    void teardown(String tag, PlaybackSession? s) {
      if (s == null || s.disposed) return;
      if (!s.firstFrame || s.error != null) {
        try {
          s.cancelOpen('$reason:$tag');
        } catch (_) {}
      }
      try {
        s.dispose();
      } catch (_) {}
    }

    teardown('pre', oldPre);
    teardown('live', oldLive);
    if (!mounted) return;
    // 2026-12-18：左右切频道不再先清空成「这个分类暂时没有内容」。
    // 若左右邻接候选已记过，先用它当第 0 条顶上（有详情+首集地址），
    // 完整列表由 _load(soft: true) 回来后再合并（候选保持在首位）。
    final Map<String, dynamic>? lead = _neighLead[tab];
    final List<Map<String, dynamic>> seeded = lead == null
        ? <Map<String, dynamic>>[]
        : <Map<String, dynamic>>[Map<String, dynamic>.from(lead)];
    setState(() {
      _tab = tab;
      _page = 0;
      _pendingPage = 0;
      _items = seeded;
      // 没候选时显示加载圈而不是空态文字
      _loading = lead == null;
    });
    // 回到第 0 页：原来只把 `_page` 归零，PageView 的滚动位置还停在上一分类
    // 第 N 部 —— 换完分类画面不动，用户以为「漫剧和真人剧一样」。
    try {
      if (_pc.hasClients) _pc.jumpToPage(0);
    } catch (_) {}
    _homeSeries.clear();
    _homeSeriesBusy.clear();
    trace(
      'feed.reset',
      'reason=$reason tab=${_tabs[tab].label} '
          'hadPre=${oldPre != null} hadLive=${oldLive != null} lead=${lead != null}',
    );
    // 2026-12-18（b225 复测：有旧会话时 feed.load 仍 ~680ms ——
    // `await settle` 拆引擎 ~430ms 堵在列表请求之前；且动画被系统缩放压成 11ms）：
    //   ① 先发列表请求，再等旧引擎拆完；
    //   ② 新会话等 settle 完 + 滑入动画放完（_liveHoldUntil）才起；
    //   ③ 动画控制器用 preserve，不被系统 0 缩放吃掉。
    if (lead != null && seeded.isNotEmpty) {
      trace('feed.neigh.use', 'tab=${_tabs[tab].label} id=${lead['id']}');
      _ensureDetail(seeded.first);
      _ensureHot(seeded.first);
    }
    _liveHold = true;
    _liveHoldUntil = DateTime.now().millisecondsSinceEpoch + 450;
    _scheduleLive(reset, 0);
    await _load(soft: lead != null);
  }

  /// 等旧引擎 settle + 切频道动画时间窗过后再起新会话（五步顺序：先拆完再建）。
  void _scheduleLive(int reset, int minDelayMs) {
    _liveGate?.cancel();
    final int now = DateTime.now().millisecondsSinceEpoch;
    final int wait = math.max(minDelayMs, _liveHoldUntil - now);
    _liveGate = Timer(Duration(milliseconds: wait > 0 ? wait : 0), () async {
      try {
        await PlaybackLifecycle.settle();
      } catch (_) {}
      if (!mounted || reset != _loadSeq || _items.isEmpty) return;
      _liveHold = false;
      _syncLive();
      _ensureDetail(_items[_page]);
      _ensureHot(_items[_page]);
      if (mounted) setState(() {});
      unawaited(_loadDanmu());
    });
  }

  /// 这一条是不是横屏内容（漫剧 / AI剧）。
  ///
  /// 推荐流里竖屏和横屏混着，不能再按 tab 一刀切（以前是 `_tab != 0`，
  /// 现在 tab=2 会把整条流都当横屏）。优先看卡片自带的 `recFrom`，
  /// 没有（101/102 两个单频道 tab）才退回按当前 tab 判断。
  bool _lsOf(String id) {
    // 采集源全是横屏长视频（1920×1080），不按 tab 判。
    if (UiFamily.isXpg) return true;
    for (final it in _items) {
      if ('${it['id']}' != id) continue;
      final dynamic lan = it['landscape'];
      if (lan is bool) return lan;
      final dynamic f = it['recFrom'];
      final int? n = f is int ? f : int.tryParse('${f ?? ''}');
      // 实测：漫剧(102) 的流是 1920x1080 横屏；AI剧(103) 实测 1080x1920 竖屏
      // （12:35 在推荐流里各取样，见 bench/ab-20261122/rec-round2.json）。
      // 所以只把 102 当横屏，103 跟真人剧一样走竖屏。
      if (n != null) return n == 102;
      break;
    }
    final String lid = _tabs[_tab].listId;
    return lid == '102';
  }

  /// 段 8：这条内容是「漫剧」还是「真人剧」——只决定底部条上的文案。
  ///
  /// 与 `_lsOf` 同一套判定（卡片 `recFrom` 优先，没有就退回当前 tab 的 listId），
  /// 但入口是卡片本身，因为 `_buildInfo` 手里有 `it`、没有 id。
  bool _isManju(Map<String, dynamic>? it) {
    final dynamic f = it?['recFrom'];
    final int? n = f is int ? f : int.tryParse('${f ?? ''}');
    if (n != null) return n == 102;
    final lid = _tabs[_tab].listId;
    // 25 = 黄果的漫剧分类（它没有 102 这个频道 id）。
    return lid == '102' || lid == '25';
  }

  /// 「观看完整X」里的 X：漫剧 / AI剧 / 短剧。
  ///
  /// 2026-11-26：以前只有「漫剧/短剧」两档，AI剧（`recFrom=103`，片库里 129 部）
  /// 全被叫成短剧。判定仍然只看卡片自己的 `recFrom`，取不到才退回当前 tab。
  String _kindLabel(Map<String, dynamic>? it) {
    final dynamic f = it?['recFrom'];
    final int? n = f is int ? f : int.tryParse('${f ?? ''}');
    final int k = n ?? int.tryParse(_tabs[_tab].listId) ?? 100;
    if (k == 102 || k == 25) return '漫剧';
    if (k == 103) return 'AI剧';
    return '短剧';
  }

  /// 简介：卡片字段优先，空则用详情里的 `brief`（详情是预取来的）。
  String _briefOf(Map it, Map<String, dynamic>? det) {
    final fromCard = '${it['brief'] ?? ''}'.trim();
    if (fromCard.isNotEmpty) return fromCard;
    final fromDetail = '${det?['brief'] ?? ''}'.trim();
    return fromDetail;
  }

  Widget _buildItem(
    int i, {
    required double infoTop,
    required double reserve,
    required double scrimTop,
  }) {
    final it = _items[i];
    final id = '${it['id']}';
    final cover = '${it['cover'] ?? ''}';
    final name = '${it['name'] ?? ''}';
    final det = _detail[id];
    // 2026-11-20 用户：「简介还是没有带出来」。
    // 列表卡片（`/api/j/list` → `_cards_from`）里本来就没有 `brief` ——
    // 红果的简介只存在于详情接口，服务端目录缓存里 3700 多条也一个都没有。
    // 所以卡片给的空值必须用**已预取的详情**兜底，否则那一行永远是空的。
    final brief = _briefOf(it, det);
    final remark = '${it['remark'] ?? ''}';
    final active = i == _page && widget.visible;
    final groups = det == null
        ? const <EpisodeGroup>[]
        : ((det['groups'] as List?) ?? const [])
              .whereType<Map>()
              .map((m) => EpisodeGroup.fromJson(Map<String, dynamic>.from(m)))
              .toList();
    // 地址必须从**解析后的模型**取：详情里分组字段叫 `eps`，
    // 第一版按 `episodes` 去读，永远是空 → 首屏只有封面、播放器根本不挂。
    final int ep = _epOf[id] ?? 0;
    final url = _urlOf(groups, ep);
    // 播完自动往下走：本剧还有下一集就换集，最后一集就翻到下一个短剧。
    // 传 null 会退回会话的「播完态」（重播按钮），那正是用户说的「停下来」。
    // 2026-11-20 用户：「首页推荐播放完停留在重播界面」。
    // 原来这里是 `groups.isEmpty ? null : …` —— 详情还没到 / 预取失败时
    // `groups` 是空的，hook 被摘成 null，会话就退回「播完态」，
    // 界面停在重播按钮上再也不动。播完总要往下走：有下一集就换集，
    // 没有（或不知道集数）就翻到下一个短剧。
    final VoidCallback onNext = () => _autoNext(id, groups, ep);
    // 下滑：本剧还有上一集就回去，第一集就翻到上一部。
    // 2026-11-19 用户反馈①：iOS 上竖滑换集没反应 —— 根因是外层 PageView 的
    // Scrollable 在手势竞技场里先赢（slop 18 vs Pan 的 36），iOS 更明显。
    // 现在 PageView 关掉滚动（见 build），竖向手势全部由播放器自己判，两个平台一致。
    final VoidCallback? onPrev = groups.isEmpty
        ? null
        : () {
            if (ep > 0) {
              trace('feed.ep.prev', 'id=$id ep=${ep - 1}');
              setState(() => _epOf[id] = ep - 1);
              // T91：上一集同样换键重拉
              unawaited(_loadDanmu());
              final s0 = _live;
              final prev = _urlFor(id);
              if (s0 != null && !s0.disposed && _liveId == id && prev != null) {
                unawaited(s0.openUrl(prev, epIndex: ep - 1));
              }
            } else if (_page > 0) {
              _pc.previousPage(
                duration: const Duration(milliseconds: 320),
                curve: Curves.easeOutCubic,
              );
            }
          };

    // 2026-11-22 用户反馈①：「推荐里面没有区分竖屏视频和横屏视频，现在统一都是竖屏」。
    // 竖屏片（真人剧）铺满整窗；横屏片（漫剧）给一个 16:9 的框居中，
    // 只让它按自己的比例占满宽度 —— 塞进竖屏满窗里就会被裁成「竖版」。
    // 真实比例优先（首帧后 session.videoSize 才有值），再退回服务端/频道的提示。
    // 只看频道会把「真人剧里 1920x1080 的片」当成竖屏 —— 就是用户说的
    // 「推荐里统一都是竖屏」（2026-11-22 反馈①）。
    // 2026-12-03：`_liveId` 在滑到下一部时**立刻**换成新 id，而会话里的
    // `videoSize` 还是上一部那一路的（实测 `vs.set` 之后还要 89ms 才等到
    // `feed.orient` 重排，用户看到「先一个画面，0.1s 内又放大」）。
    // 修法：只认「已经为本 id 记录过」的尺寸（`_vSizeSeen` 由 `_onPos` 写入），
    // 否则退回 `_landOf` / 声明值 —— 版式从第一帧就是对的。
    final Size? vsRaw = (_liveId == id ? _live?.videoSize : null);
    final Size? vs = (vsRaw != null && _vSizeSeen[id] == vsRaw) ? vsRaw : null;
    // 尺寸一旦到手就以它为准（服务端/频道给的提示只是首帧前的占位）；
    // 两者取「或」会把 720x1280 的竖屏片也挂上「全屏观看」（2026-11-22 实测 card3）
    //
    // 首帧前的优先级（2026-11-22 改，用户要求「播放前就判准」）：
    //   ① `OrientStore`：服务端分集接口每集的 `vertical`，全剧一致才算数；
    //   ② 卡片自带的 `vertical`（元数据那一路，可信度低一档）；
    //   ③ `_lsOf`：按频道/榜单推断，最后兜底。
    final int sidNum = int.tryParse(id) ?? 0;
    final bool? ov = OrientStore.of(sidNum) ?? OrientStore.fromCard(it);
    // 只在这条片的判定值变化时打一次：证明「首帧之前」方向就已经定了
    if (_ovTrace[id] != ov) {
      _ovTrace[id] = ov;
      trace(
        'feed.ov',
        'id=$id v=$ov mixed=${OrientStore.isMixed(sidNum)}'
            ' src=${OrientStore.of(sidNum) != null ? 'store' : (ov != null ? 'card' : 'none')}',
      );
    }
    // 2026-11-26 修「横屏视频没有全屏胶囊」：
    // `vs` 只对**当前那一路会话**有效，滑到下一条的瞬间 `_liveId` 已经换、
    // 画面却还是上一条的最后一帧 ⇒ vs 为 null，退回 `ov`（旧服务器下发的
    // 卡片 vertical，本地模式下可能是脏数据，实测有 1920x1080 被判成竖的）
    // ⇒ land=false ⇒ 胶囊消失、版式按竖屏排。
    // 这里插入一层「这条片子自己测到过的方向」（`_landOf[id]` 由 `_onPos` 写入），
    // 顺序变成：当前实测 > 本条历史实测 > 声明值 > 频道推断。
    final bool land = (vs != null && vs.width > 0)
        ? vs.width > vs.height
        : (_landOf[id] ?? (ov != null ? !ov : _lsOf(id)));
    // 2026-12-01 对齐红果双 SurfaceView：下一页（下一部剧）如果 standby 已经
    // 预热出首帧，就把 standby 的画面渲染到这一页，滑动到一半就能看到下一剧
    // 的视频首帧，而不是封面/黑屏。standby 预热的目标正是「下一部剧」（见
    // `_preloadNext`），`standbyController` 非 null 即已 warmReady（解出首帧）。
    // 2026-12-03（16:31 截图实锤「两个播放器」）：
    // 切剧后如果 `_page` 落后于 `_liveId`，**当前正在播的这一条**也会满足
    // `i == _page+1` + `warmHits(url)`，于是同一页上既画待机纹理又画正式画面，
    // 两个不同尺寸的画面叠在一起（截图：大的是 2.36:1 正片，小的是待机竖屏）。
    // 正在播的那条永远不再叠待机纹理。
    final bool _adjReadyRaw =
        (i == _page + 1 || i == _page - 1) &&
        _liveId != id &&
        _live != null &&
        !_live!.disposed &&
        url.isNotEmpty &&
        _live!.warmHits(url) &&
        _live!.standbyBackend != null;
    final bool adjReady = _adjReadyRaw;
    // 2026-12-03：留痕——哪一条被当成「相邻页预览」画了待机纹理。
    // 出现两层画面时，这一行能直接指出是哪个 id、当时 _page 和 _liveId 各是什么。
    if (_adjReadyRaw && _adjTraceId != id) {
      _adjTraceId = id;
      trace('feed.adj.on', 'id=$id page=$_page liveId=$_liveId');
    }
    // 段 8（2026-11-25 真机实测）：横屏卡画面带原来写死 `297 / 236`，**只对 904 成立**。
    // 五档实测（像素量）：竖屏信息区是锚底的，屏越矮越往上走；带子却钉在 297 不动，
    // 于是 360×640 出现「带子 314..515 把信息区（剧名 403 / 标签 440 / 热评 464 /
    // 声明 488）整块压住」，胶囊 288 反而跑到带子上沿以上；360×800 把胶囊压在画面里。
    // 改成从信息区反推：带下沿 = 胶囊顶 − kLandBandGap（胶囊顶 = infoTop − 33.5，
    // 与 `:1301` 同一颗），带高 = 16:9 自然高，被「状态栏 + 顶栏/三 tab 之下」夹住。
    // 904 上反推 = 294.2..523（原 297..533）。
    final Size _vpSize = MediaQuery.sizeOf(context);
    final double _landBandBottom = (infoTop - 33.5) - 29.0;
    final double _landBandMinTop = MediaQuery.paddingOf(context).top + 56;
    // 2026-12-03（龙哥指出「红果窗口是固定大小」——他是对的）：
    // 我上一版拿 `hg-app-probe/11-swipe2.png` 里 2.28:1 的画面当成「窗口比例」，
    // 那是**视频内容**的比例，不是容器。红果的横屏窗口是固定 16:9，超宽片在
    // 里面上下留黑（黑底和页面底色一样，所以从截图上看不出来）。
    //
    // 真正的毛病在我们这边：`_landBandH` 原来是 `bandBottom - bandTop`，
    // 而 `bandTop` 会被 `_landBandMinTop` 夹住 —— 剧名两行时 infoTop 上移，
    // 带子就被挤矮，于是「有的横屏播放器大小不一样」。
    // 改成**高度恒定 16:9**，位置仍底对齐；被顶部夹住时保高度、下沿跟着走。
    final double _landBandH = _vpSize.width * 9 / 16;
    final double _landBandTop = _homeSeriesOpen
        ? HomeFeedMetrics.previewTop(
            screenHeight: _vpSize.height,
            videoHeight: _landBandH,
            statusBarHeight: MediaQuery.viewPaddingOf(context).top,
          )
        : math.max(_landBandMinTop, _landBandBottom - _landBandH);
    // `/band` 调试端点：把**当前这一屏**的画面带几何发布给调试桥。
    // 为什么只发布当前页：相邻 item 也会 build，全都发布的话读到的可能是隔壁那条。
    // 为什么需要这个：`/widgets` 只采集 Text，画面带读不到；像素反推又会把源片
    // 自带黑边算成「带」，2026-11-25 那次就卡在 38 与 65 两种解释上。
    if (i == _page && land) {
      DebugBridge.feedBand = <String, dynamic>{
        'index': i,
        'id': id,
        'w': _vpSize.width,
        'h': _vpSize.height,
        'infoTop': infoTop,
        'pillTop': infoTop - 33.5,
        'scrimTop': scrimTop,
        'bandTop': _landBandTop,
        'bandHeight': _landBandH,
        'bandBottom': _landBandTop + _landBandH,
        'gapPillToBand': (infoTop - 33.5) - (_landBandTop + _landBandH),
      };
    }
    final Widget player = VideoPlayerView(
      // 第 4 段带「引擎代数」：全屏页返回后换新会话时靠它强制重建 State，
      // 否则 `_s` 还指着上一路已经 dispose 的会话 —— 画面永远黑。
      key: ValueKey<String>('feed-$id-${_liveId == id ? _liveGen : 0}'),
      // 会话由本页持有：预载的那一路转正后挂的就是它（见 `_promote`）。
      // 传 `session` 时渲染器不会自己建，也不会在销毁时 dispose 它。
      session: (_liveId == id && _live != null && !_live!.disposed)
          ? _live
          : null,
      url: url,
      poster: cover.isEmpty ? null : Api.img(cover),
      title: name,
      // 首页这条是「占满整窗」的竖屏形态：右侧四键、顶栏、底栏第二行
      embedded: true,
      fillsWindow: true,
      // 2026-12-17：视频区左右滑翻顶部频道，播放器让出横向手势
      feedChannelSwipe: true,
      chromeHidden: _homeSeriesOpen,
      feedPreviewHeight: _homeSeriesOpen
          ? _vpSize.height - HomeFeedMetrics.sheetHeight(_vpSize.height)
          : null,
      // 首帧前就告诉播放器横竖（null = 不知道，由它自己按竖屏兜底）
      vodVertical: ov,
      // 横屏片不铺满：交给外层 16:9 框（见下面 land 分支）
      feedFill: !land,
      // 段 5：横屏片的**固定画面带**（红果实测 297–533，视口 904）。
      // 竖屏片传 null，播放器内部也只认「实测非竖屏」才启用这条带。
      // 段 8：不再写死，改为按信息区反推（见上方 `_landBand*` 注释）。
      feedVideoTop: land ? _landBandTop : null,
      feedVideoHeight: land ? _landBandH : null,
      // 右列上抬：首页信息区 + 进度条 + 集合条占掉下半屏，
      // 红果的 rail 在首页是整体更高一截（用户反馈②：分享被进度条挡住）
      // 280 抬得过高（分享离进度条空了半屏），红果那条是「分享刚好压在进度条上面」
      // 段 4：118 → 39。实测 /widgets：收藏 462.2 / 评论 532.6 / 点赞 600.3 / 分享 668.0，
      // 红果目标 539 / 612 / 683 / 761，整条下移 79dp 正好落位（RefMetrics 104、
      // 图标 30dp、间距 71 一个都没动，只动这颗整体抬升量）。
      railLift: RefMetrics.isAndroid ? 39 : 0,
      // 「⛶ 全屏观看」改由本页画在信息区里
      showFeedFullKey: false,
      // 首页外壳永远是竖屏（右列四键的位置按竖屏红果标定）
      lockPortraitChrome: true,
      // 下一部预排进同一个播放器的播放列表：滑过去时 `playlist-next`，
      // 不重建解码器/纹理 —— 抖音、红果都是这个机制（第 28 批）。
      nextUrl: !_singleFeed && i == _page ? _nextUrlOf(i) : null,
      // 顶部 Tab / 搜索由本页自己画，别让播放器再压一条标题栏上来
      showTopBar: false,
      // 底栏（进度条 + 选集胶囊 + 弹幕键 + 全屏键）在首页不画：
      // 红果首页那一屏只有信息区 + 右列四键，多出来那颗「弹」就是
      // 用户说的「右下角多了一个弹幕开关」。
      showBottomBar: false,
      // 首页竖滑 = 换剧（用户 22:33 反馈），切集交给播放页
      episodeSwipe: false,
      vodId: id,
      vodName: name,
      vodRemark: remark,
      vodIntro: brief,
      episodeGroups: groups,
      groupIndex: 0,
      epIndex: ep,
      onNextEpisode: onNext,
      onPrevEpisode: onPrev,
      onOpenDetail: () => _openSheet(id),
      // 注意：这里**不能**给 true。contentLandscape 会切到播放器的「横屏形态」
      // （右列只剩三件、整体上移，2026-11-22 实测 rail 跳到 y=198），
      // 而首页要的是「竖屏外壳 + 中间一个 16:9 的画面框」——
      // 几何由外层 AspectRatio 决定，这里保持外壳竖屏。
      contentLandscape: false,
      faved: FavStore.isFaved(int.tryParse(id) ?? 0),
      // 以前是 (_) => setState(() {}) —— 只刷 UI 不落库，
      // 用户点了收藏既没变橙、也没进「我的-收藏」。
      onFavToggle: (_) async {
        await FavStore.toggle(
          id: int.tryParse(id) ?? 0,
          name: name,
          cover: cover,
        );
        if (mounted) setState(() {});
      },
      danmakuOn: _danmuOn,
      onDanmakuToggle: (v) => setState(() => _danmuOn = v),
      // 全屏键：进整页播放器（红果那颗就是干这个的）。
      // 本页已经是满窗形态，但整页播放器有选集抽屉/倍速/投屏这些，
      // 用户按下去要的是那套完整能力。
      // 「⛶ 全屏观看」：横屏内容要以横屏全屏打开（2026-11-19 22:35 反馈②）
      // 右侧四键里的全屏：进视频页（可再点全屏），与点画面同一目的地
      onFullscreen: () => _openPlayer(
        id,
        name,
        cover,
        groups,
        brief,
        bandTop: land ? _landBandTop : null,
        bandHeight: land ? _landBandH : null,
      ),
      onFullscreenEx: (l) =>
          _openPlayer(id, name, cover, groups, brief, landscape: l),
      // 单击 = 进该剧第一集（红果行为，反馈①）
      // 单击画面 = 进视频页第一集（不再直接横屏）
      onSingleTap: () => _openPlayer(
        id,
        name,
        cover,
        groups,
        brief,
        windowed: true,
        fromFirst: true,
        bandTop: land ? _landBandTop : null,
        bandHeight: land ? _landBandH : null,
      ),
    );
    // 段 5：横屏内容的「⛶ 全屏观看」从信息区那一列里**搬出来**，钉在画面下沿
    // （红果实测：胶囊本体 88×28 @ y550–578、水平居中；画面带下沿 533，空 17dp）。
    // 2026-12-01 修「胶囊出现在竖屏视频」：漫剧分类里混着竖屏剧（ctype 推断不
    // 可靠），首帧前 land 按 ctype 判成横屏、胶囊悬在竖屏画面中间误导用户。
    // 改成**实测确认横屏才显示**（videoSize 到手且宽>高）：竖屏漫剧从此不误显，
    // 代价是横屏漫剧的胶囊在首帧后才出现（池命中时 ~100ms，几乎无感）。
    final VoidCallback? onFullWatch =
        (land && vs != null && vs.width > vs.height)
        ? () => _openPlayer(id, name, cover, groups, brief, landscape: true)
        : null;
    return Stack(
      fit: StackFit.expand,
      children: [
        // 封面：播放器还没起播时铺它，起播后盖住（渲染器自己会画）
        // 横屏片不铺封面：16:9 的框下面再垫一张竖图，会出现「海报-画面-海报」三段
        // 2026-12-01 相邻页预渲染：下一页已预热好就渲染 standby 的视频画面，
        // 不再铺封面（对齐红果：滑动时相邻页直接是下一剧首帧）。
        if (adjReady)
          // 2026-12-03（龙哥反馈「横屏目标切过去播放器会上移一下」）：
          // 原来这里用 `Positioned.fill`，待机画面铺满整屏再 contain 居中，
          // 于是它的位置比切过去之后的画面带**低**一大截（居中 vs 顶部带子）；
          // 切完 active 画进带子里，视觉上就是「先低后高、往上跳一下」。
          // 改成和 active 用同一个矩形：横屏就贴在 `_landBand*` 上，竖屏才铺满。
          land
              ? Positioned(
                  left: 0,
                  right: 0,
                  top: _landBandTop,
                  height: _landBandH,
                  // 阶段 3：待机纹理也走 backend 的统一入口（安卓仍是原来的 Video，
                  // 参数与改造前逐字一致；iOS 走 fvp 的 Texture）。
                  child: _live!.standbyBackend!.buildSurface(
                    fit: BoxFit.contain,
                    alignment: Alignment.center,
                  ),
                )
              : Positioned.fill(
                  child: _live!.standbyBackend!.buildSurface(
                    fit: BoxFit.cover,
                    alignment: Alignment.center,
                  ),
                )
        else if (land && cover.isNotEmpty && _singleFeed)
          Positioned(
            left: 0,
            right: 0,
            top: _landBandTop,
            height: _landBandH,
            child: RetryNetworkImage(url: cover, fit: BoxFit.cover),
          )
        else if (!land && cover.isNotEmpty)
          RetryNetworkImage(url: cover, fit: BoxFit.cover),
        if (active &&
            url.isNotEmpty &&
            _liveId == id &&
            _live != null &&
            !_live!.disposed)
          // 横屏片**不能**塞进一个缩小的框里：右列四键、进度条这些 chrome 都是
          // 相对播放器自身的盒子定位的，盒子一缩，rail 直接被顶出屏幕
          // （2026-11-22 实测 分享 y=-43）。所以两种片子都用满窗播放器，
          // 区别只在「画面按谁的比例居中」—— 横屏片 contain 出一条约 16:9 的宽带、
          // 上下是黑，竖屏片 cover 铺满整窗。
          player,
        // ── 首页飘字层（2026-12-11 T91 · 路 B：首页自挂，不动播放器组件）──
        //
        // 为什么走路 B 而不是改 `video_player_view.dart:2588` 那道门：
        // 那条门后面跟着的是一整套全屏几何（`_fullUi` / 底栏 96dp / 状态栏 26dp），
        // 首页要的是**两套**几何（竖屏铺到 infoTop、横屏裁到画面带），而
        // `feed_page` 手里才有 `infoTop` / `_landBandTop` / `_landBandH` 这三个实测值。
        // 挂在播放器里等于把首页的坐标塞进播放器，或者反过来在播放器里复算一遍。
        //
        // 顺序：player 之后、压暗层之前 —— 弹幕压在画面上，压暗层再叠在弹幕上
        // （竖屏底部那条渐变顺带把最后一两轨的底衬压深，白字更清楚）。
        if (!_homeSeriesOpen &&
            active &&
            kShowFeedDanmuUi &&
            _danmu.isNotEmpty &&
            _live != null &&
            !_live!.disposed)
          HomeDanmakuOverlay(
            position: _live!.positionOut,
            items: _danmu,
            enabled: _danmuOn,
            opacity: Settings.danmakuOpacity,
            speed: Settings.danmakuSpeed,
          ),
        // 段 6：竖屏片压暗层（红果是上下两条渐变）。
        //
        // 竖屏片是 cover 铺满整窗，白字直接压在亮画面上（用户反馈「字幕区看不清」）。
        // 三条约束：
        // ① 只压 `!land` —— 横屏片已经有 297–533 的画面带 + 上下纯黑，
        //    再压一层会把段 5 刚对齐的画面带弄脏；
        // ② 必须 `IgnorePointer` —— 压在视频之上是为了让字清楚，
        //    但不能挡住右列四键 / 胶囊 / 进度条的点击；
        // ③ 底部那条从 y=520 起，不整屏压暗、不碰画面中段（红果的实际形态）。
        if (!land && !_homeSeriesOpen) ...[
          const Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: 72,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0x8C000000), Color(0x00000000)],
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: scrimTop < MediaQuery.sizeOf(context).height
                ? MediaQuery.sizeOf(context).height - scrimTop
                : 0,
            child: const IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: [0.0, 0.45, 0.78],
                    colors: [
                      Color(0x00000000),
                      Color(0x66000000),
                      Color(0xC7000000),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
        // 段 5：胶囊改挂在这里（画面带之下、信息区之上），不占信息区列的位置
        if (!_homeSeriesOpen && onFullWatch != null)
          Positioned(
            // 段 2：550 → infoTop − 33.5（胶囊跟着信息区一起走，904 上 585.5−33.5=552）。
            top: infoTop - 33.5,
            left: 0,
            right: 0,
            height: 28,
            child: Center(
              child: SizedBox(
                width: 88,
                height: 28,
                child: _fullWatchPill(onFullWatch),
              ),
            ),
          ),
        if (!_homeSeriesOpen)
          _buildInfo(
            name: name,
            brief: brief,
            remark: remark,
            id: id,
            it: it,
            infoTop: infoTop,
            reserve: reserve,
            // 横屏内容才有「⛶ 全屏观看」；这一列只负责用它占位（见 _buildInfo 里那段）
            onFullWatch: onFullWatch,
          ),
      ],
    );
  }

  /// 底部那条细进度（B6）：橙已播 + 深灰未播 + 白点，**不写时间**。
  Widget _progressLine(double p) => SizedBox(
    height: 8,
    child: LayoutBuilder(
      builder: (ctx, c) {
        final double w = c.maxWidth;
        final double x = (w * p).clamp(0.0, w);
        return Stack(
          children: [
            Positioned(
              left: 0,
              right: 0,
              top: 3,
              child: Container(height: 2, color: const Color(0xFF2A2A2A)),
            ),
            Positioned(
              left: 0,
              top: 3,
              width: x,
              child: Container(height: 2, color: const Color(0xFFFF5F00)),
            ),
            Positioned(
              left: (x - 3).clamp(0.0, w - 6),
              top: 1,
              child: Container(
                width: 6,
                height: 6,
                decoration: const BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                ),
              ),
            ),
          ],
        );
      },
    ),
  );

  /// 剧名点击 → 详情页（左下信息区与全屏页共用）。
  void _openDetail(String id, String name) {
    final vid = int.tryParse(id) ?? 0;
    if (vid == 0) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => DetailPage(id: vid, name: name, cover: ''),
      ),
    );
  }

  /// 详情抽屉（D 页白 sheet）：首页点剧名、点热评、全屏页左下剧名，都走这里。
  /// 首帧用列表自带字段铺，groups/tags/novel 缺失时抽屉自己拉 detail 补。
  void _openSheet(String id) {
    final int vid = int.tryParse(id) ?? 0;
    if (vid == 0) return;
    Map<String, dynamic>? it;
    for (final e in _items) {
      if ('${e['id']}' == id) {
        it = e;
        break;
      }
    }
    final Map<String, dynamic>? de = _detail[id];
    final List<EpisodeGroup> gs = ((de?['groups'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => EpisodeGroup.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    final Set<String> seen = <String>{};
    final List<String> tags = [
      if ('${(it?['season'] ?? de?['season'] ?? '')}'.trim().isNotEmpty)
        '${(it?['season'] ?? de?['season'])}'.trim(),
      ...(((de?['tags'] as List?) ?? (it?['tags'] as List?) ?? const [])
          .map((e) => '$e'.trim())
          .where((e) => e.isNotEmpty)),
    ].where((e) => seen.add(e)).take(4).toList();
    final String nm = '${it?['name'] ?? de?['name'] ?? ''}';
    final String poster = '${it?['cover'] ?? de?['cover'] ?? ''}';
    final String brief =
        '${it?['brief'] ?? de?['brief'] ?? de?['intro'] ?? ''}';
    HonguoEpSheet.show(
      context,
      vodId: id,
      name: nm,
      poster: poster,
      remark: '${it?['remark'] ?? de?['remark'] ?? ''}',
      intro: brief,
      novel: '${de?['novel'] ?? ''}',
      groups: gs,
      tags: tags,
      epIndex: _epOf[id] ?? 0,
      initialTab: 0,
      onPick: (i) => _openPlayer(id, nm, poster, gs, brief, at: i),
      onPickVod: (v) => _openDetail('$v', ''),
      onPlayVod: _openSeason,
    );
  }

  /// 详情抽屉里点「系列剧 / 更多好剧推荐」的封面：直接拉那部剧的详情再进播放页。
  void _openSeason(int vid) {
    if (vid <= 0) return;
    unawaited(() async {
      try {
        final d = await Api.get('/api/j/detail', {'id': '$vid'});
        if (!mounted || d is! Map) return;
        final gs = ((d['groups'] as List?) ?? const [])
            .whereType<Map>()
            .map((m) => EpisodeGroup.fromJson(Map<String, dynamic>.from(m)))
            .toList();
        _openPlayer(
          '$vid',
          '${d['name'] ?? ''}',
          '${d['cover'] ?? ''}',
          gs,
          '${d['brief'] ?? d['intro'] ?? ''}',
          fromFirst: true,
        );
      } catch (e) {
        trace('feed.season.err', Api.friendly(e));
      }
    }());
  }

  void _openPlayer(
    String id,
    String name,
    String cover,
    List<EpisodeGroup> groups,
    String brief, {
    bool? landscape,

    /// 2026-11-26：默认进「视频页」（竖屏窗口 + 16:9 画面），
    /// 只有「⛶ 全屏观看」胶囊才直接横屏全屏。
    bool windowed = true,
    bool fromFirst = false,
    int? at,
    // 横屏片在首页的「画面带」（绝对坐标，dp）。视频页要沿用同一组数字，
    // 画面才不会一进页面就跳位置（2026-11-27 用户要求）。
    double? bandTop,
    double? bandHeight,
  }) {
    final vid = int.tryParse(id) ?? 0;
    if (vid == 0) return;
    // 2026-12-06：进视频页前把当前位置记下来（返回重建时的兜底）。
    try {
      final p = _live?.livePosition;
      if (p != null && p > const Duration(seconds: 2)) _lastKnownPos = p;
    } catch (_) {}
    // 点开埋点：CTR 的分子（首页曝光是分母）
    Api.ev('play', ids: [id]);
    // 2026-11-29 二轮：进视频页这一段（push 动画 + 视频页那一堆首屏请求）
    // mpv 会抖一下 `playing`，UI 就会冒出播放键/缓冲圈。静默窗是会话级的，
    // 这里先按上，视频页里那颗 `VideoPlayerView` 直接继承，不用各自算时间。
    _live?.quietFor(const Duration(milliseconds: 2200));
    trace('feed.enter.quiet', '2200ms');
    // 探针（第十轮）：进视频页是「首次切换冻结」最常见的落点，这里开原生
    // 采样窗并把路由标记改掉，冻结前后各留一个锚点。
    Probe.mark('feed.enter.tap', 'vod=$id ep=${at ?? -1}');
    Probe.route = 'player';
    _inPlayer = true;
    _preTimer?.cancel();
    unawaited(Probe.arm('enter', ms: 6000));
    Navigator.of(context)
        .push(
          PageRouteBuilder<void>(
            // 2026-11-29 七轮：**零动画换页**。
            //
            // 首页和视频页各挂一颗 `VideoPlayerView`，两者共用同一个
            // `VideoController` 和同一张纹理。有过渡动画时旧路由还在树上滑出，
            // **两颗 `Video` 同时存在**，纹理被两个 widget 抢着 attach/detach，
            // mpv 的 vo 在这段拿不到稳定的背书点，于是整段丢帧。真机 trace
            // （1.0.17，竖屏 1080x1920 25fps）三个来回每次都掉 11~12 帧：
            //   355864ms pp.orient.windowed portrait   ← 进入
            //   357411ms mpv.stats drops=13 decdrops=0 pos=9s   （3 秒只走 2 秒）
            //   366587ms pp.pop                        ← 退出
            //   369411ms mpv.stats drops=24 decdrops=0 pos=16s  （3 秒只走 1 秒）
            // `decdrops` 一直是 0 → 不是解码跟不上，是**渲染面**在换页这一下被搅乱。
            // 零时长让旧路由在同一帧被摘掉，全程只有一颗 `Video` 在渲染。
            transitionDuration: Duration.zero,
            reverseTransitionDuration: Duration.zero,
            pageBuilder: (_, __, ___) => PlayerPage(
              vodId: vid,
              title: name,
              cover: cover,
              // 单击首页视频 = 进入该剧**第一集**（红果行为，2026-11-19 22:35 反馈①）
              // `at` 只在详情抽屉里点了某一集时给，优先级最高。
              epIndex: at ?? (fromFirst ? 0 : (_epOf[id] ?? 0)),
              epTitle: '',
              episodeGroups: groups,
              // 简介要跟着走：全屏页左下角那一块（剧名 + 简介）就是靠它
              vodIntro: brief,
              onOpenDetail: () => _openSheet(id),
              // 推荐位点了另一部剧 → 详情页（2026-11-27：播放页不再自己 push，
              // 由调用方给闭包，否则 pages/ 之间互相 import 成环）
              // 推荐位点了另一部剧 → 直接起播（2026-11-27 与首页卡片同一套语义：
              // 点卡片就进视频页，不再先落详情页）。groups 留空，播放页自己拉。
              onPickVod: (v) => _openPlayer('$v', '', '', const [], ''),
              // 视频页形态（2026-11-26 用户拍板）：
              //   点画面 / 点选集 / 点"观看完整" → 竖屏窗口进（16:9 居中）
              //   只有「⛶ 全屏观看」胶囊 → landscape: true 一步横屏
              // 所以这里不再按片源猜方向，显式传才是横屏。
              windowed: windowed && landscape != true,
              startLandscape: landscape ?? false,
              bandTop: bandTop,
              bandHeight: bandHeight,
              // 把首页正在播的那路会话带进去（2026-11-26）。
              //
              // 不带的话 `widget.session` 是 null，而 `honguoBar` 为 true 时
              // 方向判定走的是「等片源尺寸 → `_lockWhenSized`」，那个方法第一行
              // `if (s == null) return;` 直接放弃 —— 结果就是
              // **横屏漫剧点全屏后停在竖屏兜底，永远不转横屏**
              //（用户反馈「能点进去但不会全屏」）。
              // 带上会话后，`session.videoSize` 到货（1280x720）会触发
              // `_lockWhenSized` 的 listener 把窗口转过去。
              session: (_liveId == id && _live != null && !_live!.disposed)
                  ? _live
                  : null,
              // 红果形态：全屏后底栏只有「进度条 + 选集 + 弹 + 全屏」
              honguoBar: true,
              // ── T118（2026-12-13）：接住视频页回吐的集号 ──────────────
              //
              // 改前 feed **没接**这个回调（`detail_page.dart:2170` 接了）：
              // 视频页里切完集（选集 / 连播 / 竖滑）返回首页，`_epOf[id]` 还停在
              // 进去时那一集 ⇒ 集号看起来串到别的剧；`_saveHist` 也按旧集号落盘，
              // 下次续播从错的一集开始。
              // 写法照详情页 `_onFullscreenEpisodeChanged`：只认「线路/集号都合法」
              // 的回吐，值没变就什么都不做（`_epOf` 一变会重建整张卡）。
              //
              // 为什么只写 `_epOf` 就够：视频页拿的是**同一个会话**（上面 `session:`），
              // 换集时是它自己在 `openUrl`，画面已经在播新的那一集；本页只需要把
              // 集号对齐，下次 `_urlFor` / 弹幕键 / 历史记录才不会指回旧集。
              onEpisodeChanged: (gi, ei) {
                if (!mounted) return;
                final Map<String, dynamic>? det2 = _detail[id];
                final List<EpisodeGroup> gs2 = det2 == null
                    ? groups
                    : ((det2['groups'] as List?) ?? const [])
                          .whereType<Map>()
                          .map(
                            (m) => EpisodeGroup.fromJson(
                              Map<String, dynamic>.from(m),
                            ),
                          )
                          .toList();
                if (gi < 0 || gi >= gs2.length) return;
                if (ei < 0 || ei >= gs2[gi].episodes.length) return;
                if ((_epOf[id] ?? 0) == ei) return;
                trace('feed.ep.sync', 'id=$id gi=$gi ep=$ei');
                setState(() => _epOf[id] = ei);
                // T91：集号变了 ⇒ 弹幕键（sid/ep0）跟着变，按新键重拉
                unawaited(_loadDanmu());
              },
            ),
          ),
        )
        // 从播放页回来必须**重新锁竖屏**：播放页退出会还原成「全方向」，
        // 这时候手机还是横的，首页就又被转成横屏了。
        .whenComplete(() {
          _inPlayer = false;
          if (!mounted) return;
          _preloadNext();
          _lockPortrait();
          // 探针（第十轮）：退出视频页是另一个落点，同样开窗 + 打锚点。
          Probe.route = 'feed';
          Probe.mark('feed.return.tap');
          unawaited(Probe.arm('exit', ms: 8000));
          // 2026-11-20 用户：「首页推荐进入全屏，再返回，首页界面会黑屏，
          // 也不进入下一条」。全屏页用的是它自己那路引擎，盖住期间首页这路的
          // surface 被拆掉，`_live` 对象还活着但纹理已经失效 —— 回到首页就是
          // 一块黑。这里直接换一路新引擎，首帧重新上屏；旧的在 400ms 后拆。
          //
          // 2026-11-29：改成「先续后重建」，见 `_resumeFromPlayer`。
          _resumeFromPlayer();
        });
  }

  /// 第 [ep] 集（0 基）的地址：走第一条线路
  String _urlOf(List<EpisodeGroup> gs, int ep) {
    for (final g in gs) {
      if (ep >= 0 && ep < g.episodes.length) {
        final u = g.episodes[ep].url;
        if (u.isNotEmpty) return u;
      }
    }
    return '';
  }

  /// 所有线路里**最长**的那条集数（T118）。
  ///
  /// 与 [_urlOf] 同口径的上界：`_urlOf` 逐条线路找「这一格有地址」的那条，
  /// 所以能取到地址的最大集号 = 各线路 `episodes.length` 的 **max**。
  /// 改前 `_autoNext` 取的是 `gs.first.episodes.length`（只有第一条线路），
  /// 详情未到 / 预取失败时 `gs` 还是空 ⇒ total=0 ⇒ 直接翻下一部剧。
  int _epCountOf(List<EpisodeGroup> gs) {
    int n = 0;
    for (final g in gs) {
      if (g.episodes.length > n) n = g.episodes.length;
    }
    return n;
  }

  /// [ep] 这一集**实际在播的是哪条线路**（原始 json 那一条）。
  ///
  /// 判据与 [_urlOf] 完全一致（第一条「该集有地址」的线路），所以它返回的就是
  /// 播放器正在用的那条线。补历史记录（`_saveHist`）时用它取 `source` / 集名，
  /// 两边口径才不会对不上 —— 2026-12-08 体检 A6-3。
  Map<String, dynamic>? _groupOfRaw(Map<String, dynamic> det, int ep) {
    for (final g in ((det['groups'] as List?) ?? const []).whereType<Map>()) {
      final eps = (g['eps'] as List?) ?? const [];
      if (ep >= 0 && ep < eps.length) {
        final e = eps[ep];
        final u = e is Map ? '${e['url'] ?? ''}'.trim() : '';
        if (u.isNotEmpty) return Map<String, dynamic>.from(g);
      }
    }
    return null;
  }

  /// 一集播完：先同剧下一集，没有就翻到下一个短剧
  ///
  /// T94（2026-12-11）换集集号：入参 `gs`/`epSnapshot` 是 **build 时的快照**
  ///（`feed_page.dart:1624` 的 `final int ep = _epOf[id] ?? 0;` → `:1633` 闭包），
  /// 而 `_epOf[id]` 是实时值 —— 两套口径打架就是「换集原地不动」：
  /// 现场 `epSnapshot=0`，`_epOf[id]` 已 =1（正在播第 2 集），
  /// `setState(_epOf[id] = epSnapshot + 1)` ⇒ `0+1=1`，等于没换；
  /// 紧接着 `_urlFor(id)` 读实时 `_epOf=1` ⇒ 打开的仍是第 2 集。
  /// 所以函数体第一行就取实时值，不再信任入参；groups 同理按 `_detail[id]` 现算。
  Future<void> _autoNext(
    String id,
    List<EpisodeGroup> gsSnapshot,
    int epSnapshot,
  ) async {
    if (!_ownsPage(id) || id != _liveId || (_epOf[id] ?? 0) != epSnapshot)
      return;
    final int ep = _epOf[id] ?? epSnapshot;
    final Map<String, dynamic>? det = _detail[id];
    final List<EpisodeGroup> liveGroups = det == null
        ? const <EpisodeGroup>[]
        : ((det['groups'] as List?) ?? const [])
              .whereType<Map>()
              .map((m) => EpisodeGroup.fromJson(Map<String, dynamic>.from(m)))
              .toList();
    final List<EpisodeGroup> gs = liveGroups.isEmpty ? gsSnapshot : liveGroups;
    // ── T118（2026-12-13）：「切集变切剧」的两条直接修法 ────────────────
    //
    // ① `total` 必须与 `_urlOf` **同口径**。
    //    改前是 `gs.isEmpty ? 0 : gs.first.episodes.length` —— 只数第一条线路，
    //    而地址取的是「第一条有这一格的线路」。两条口径不同 ⇒
    //      · 详情未到 / 预取失败 ⇒ `gs` 空 ⇒ total=0 ⇒ `ep+1 < 0` 恒 false
    //        ⇒ 任何一次上滑 / 连播都 `nextPage` ⇒ 用户看到的就是「切集变切剧」；
    //      · 第一条线路比别的线路短 ⇒ 明明还有下一集也被判成末集。
    //    现在取所有线路的 max（`_epCountOf`，= `_urlOf` 能给出地址的上界）。
    final int total = _epCountOf(gs);
    // ② 下一集地址**先取出来**，空就是「这一格没有任何线路给得出地址」。
    //    改前这个判断放在 `ep + 1 < total` 里面，total=0 时根本走不到。
    final String nextUrl = _urlOf(gs, ep + 1).trim();
    if (ep + 1 < total && nextUrl.isNotEmpty) {
      // T133：首页连播播完第 5 集 → 停住并弹激活页；激活成功才进第 6 集。
      if (shouldBlockAutoNext(
        activated: License.activated,
        currentEpIndex: ep,
      )) {
        trace('lic.block.feed.next', 'id=$id ep=${ep + 1}');
        final ok = await ensurePlayAllowed(context, ep + 1);
        if (!mounted || !ok) return;
      }
      trace('feed.ep.next', 'id=$id ep=${ep + 1}/$total snap=$epSnapshot');
      setState(() => _epOf[id] = ep + 1);
      // T91：集号变了 ⇒ 弹幕键（sid/ep0）跟着变，按新键重拉
      unawaited(_loadDanmu());
      // ── T99-R5（2026-12-12 黑屏）：**先换集，再预热 ep+2** ──
      //
      // 改前这里第一句就是 `_prefetch(id, ep + 2)`，它会立刻发一次 standby 预热；
      // 而池子只有**一个**待机槽 —— 那次预热会把正等着被扶正的 `ep+1` 顶掉。
      // b155 实测（02:18:32.204）三行同一毫秒：
      //   feed.ep.open ep=8
      //   pool.warm.start .../10        ← ep+2 的预热先动手，把 /9 的待机拆了
      //   pool.swap.miss .../9          ← 紧接着要扶正 /9，已经没了
      // 结果又退化成「同一实例冷开」→ `vo.lost` → 黑一下（6 秒后才被
      // `swap.done +167ms` 自动纠正）。
      // 顺序换成「先 openUrl（让 swap 先拿到 /9）→ 再暖 /10」，这一次就不会 miss。
      // 换到新的一集：马上把**再下一集**热起来，用户连刷两集都是秒开
      _prefetch(id, ep + 2);
      final s = _live;
      // T99-R2（2026-12-12）：**直接用本轮算出来的下一集地址**。
      //
      // 改前这里读 `_urlFor(id)` —— 它内部再取一次 `_epOf[id]`。虽然 setState
      // 已经把它改成 ep+1，但只要有一处（详情快照 / 别的回调）把 `_epOf`
      // 又写回旧值，这里就会打开**刚播完的那一集**：b133 现场正是
      // `nextpf.pick ep=2 url=/3` 与 `openUrl(/2)` 同时出现，
      // 之后播放器反复把同一集从 0 秒打开 → 卡住 + 黑屏。
      // 现在只用本函数里已经算好的 `ep + 1`，不再二次读状态。
      // T118：地址在上面已经取成 `nextUrl`（空就进不来这个分支），这里不再重算。
      final next = nextUrl;
      if (s != null && !s.disposed && _liveId == id && next.isNotEmpty) {
        final intent = PlaybackIntent(
          identity: _pageResumeKey(id, ep + 1),
          url: next,
          kind: PlaybackIntentKind.episodeAdvance,
          epIndex: ep + 1,
        );
        unawaited(_playbackScheduler.dispatch(s, intent));
        trace('feed.ep.open', 'ep=${ep + 1}');
        // S3（2026-11-30）：把**再下一集**（ep+2，0 基）预热进 standby 池。
        // 时序：此刻已切到 ep+1 并开始播，standby 要准备的是 ep+2 ——
        // 下一跳由它接力，才不会 miss。第一次切集（ep→ep+1）由
        // `_syncLive` 建会话时暖好的 ep+1 承接。
        _preloadNext();
      }
      return;
    }
    // ── T118：**只有确认「真的到末集」才翻下一部** ──────────────────────
    //
    // 改前这里是无条件 `nextPage` —— 只要 `ep + 1 >= total` 就翻，而 total 在
    // 「详情未到 / 预取失败」时是 0 ⇒ 每一次连播 / 上滑都变成「切下一部剧」。
    // 现在两个放行条件缺一不可：
    //   · `total > 0`：集数已知（真的算出了末集）；
    //   · `ep + 1 >= total`：已经越过末集。
    // 其余情况（total=0，或 total 说有下一集但没有任何线路给得出地址）
    // **原地不动**：宁可停在本集等地址补齐，也不许把用户扔到另一部剧里。
    if (total <= 0 || ep + 1 < total) {
      trace(
        'feed.ep.hold',
        'id=$id ep=$ep total=$total next=${nextUrl.isEmpty ? 'none' : 'ok'}',
      );
      return;
    }
    trace('feed.page.next', 'id=$id 末集 -> 下一个短剧');
    if (_homeSeriesOpen) return;
    if (_page + 1 < _items.length) {
      _pc.nextPage(
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeOutCubic,
      );
    }
  }

  /// 预加载第 [ep] 集（0 基）。
  ///
  /// 两级都在这里：
  /// 1. **服务端**：`/api/j/hg/play` 自带 90 分钟缓存，提前打一发，
  ///    用户划到下一集时命中的是热缓存（原始解析要 1~3s）；
  /// 2. **客户端**：不缓存地址（URL 带 `expires_at`，缓早了会拿到过期链），
  ///    只做一个「请求已发出去」的预热。
  /// 预热第 [ep] 集（0 基）。
  ///
  /// 2026-11-20：以前这里只调一次 `Api.hgPlay` —— 那只是把**服务端缓存**热了，
  /// 手机上一个字节都没落盘，换剧照样要跨境建连 + 拉首包。现在改走
  /// `PlaybackSession.warmHg`：解析 + **把整集下到手机**，换剧时本地起播。
  void _prefetch(String id, int ep) {
    if (ep < 0) return;
    // T133：被激活门拦住的集不预取（预取/预热旁路不得绕过）。
    if (shouldBlockPrefetch(activated: License.activated, epIndex: ep)) {
      trace('lic.block.prefetch', 'where=feed.prefetch id=$id ep=$ep');
      return;
    }
    final sid = int.tryParse(id);
    if (sid == null || sid == 0) return;
    trace('feed.prefetch', 'id=$id ep=${ep + 1}');
    // 2026-12-01 晚：**先把地址取回来**（几十字节、不抢带宽），
    // 池 warm 那一刻就不用再跨境取签名 —— 实测那段占 0.7~1.7s 的一大截
    // （`pool.warm.open` 从 1212~1657ms 降到 187~337ms）。
    // 整集下载和「预取文件头」都已实测有害，见 `prefetchData` 注释。
    unawaited(PlaybackSession.prefetchAddr(sid, ep + 1));
    unawaited(PlaybackSession.prefetchAddr(sid, ep + 2));
    unawaited(PlaybackSession.warmHg(sid, ep + 1));
    // B 路线（2026-12-01 晚）：把下一集的 **moov 预解析**（拉 1MB 找表）。
    // 解析完那 1MB 会被 `_seedHead` 解成 192KB 明文落盘，冷开时读盘即可，
    // 不再是「拉完就扔」。走 `_headChain` 串行，同一时刻只跑一条，
    // 不跟池 warm 抢跨境带宽（b33 并发的教训）。
    unawaited(PlaybackSession.prefetchData(sid, ep + 1));
  }

  /// 预加载「下一部」的详情（首集地址 + 集数），划过去就能立刻起播
  void _prefetchItem(int i) {
    if (i < 0 || i >= _items.length) return;
    final nx = _items[i];
    _ensureDetail(nx);
    final nid = '${nx['id']}';
    final det = _detail[nid];
    if (det != null) {
      final gs = ((det['groups'] as List?) ?? const [])
          .whereType<Map>()
          .map((m) => EpisodeGroup.fromJson(Map<String, dynamic>.from(m)))
          .toList();
      _prefetch(nid, _epOf[nid] ?? 0);
      trace(
        'feed.prefetch.item',
        'id=$nid eps=${gs.isEmpty ? 0 : gs.first.episodes.length}',
      );
    }
  }

  /// 把邻接候选塞回列表首位（2026-12-18）：保证切频道时先播的那条和列表首条一致。
  void _mergeLeadInPlace(List<Map<String, dynamic>> items, int tab) {
    final lead = _neighLead[tab];
    if (lead == null || items.isEmpty) return;
    final lid = '${lead['id']}';
    final int at = items.indexWhere((e) => '${e['id']}' == lid);
    if (at == 0) return;
    if (at > 0) {
      final e = items.removeAt(at);
      items.insert(0, e);
    } else {
      items.insert(0, Map<String, dynamic>.from(lead));
    }
  }

  /// 左右频道邻接预热（2026-12-18）：只记相邻频道的「第一条」——列表只拉第一页、
  /// 只取第一条，取详情+首集地址后缓存；**不缓存整页列表**。
  void _prefetchNeighbors() {
    for (final tab in <int>[_tab - 1, _tab + 1]) {
      if (tab < 0 || tab >= _tabs.length) continue;
      if (_neighLead.containsKey(tab) || _neighLeadBusy.contains(tab)) continue;
      _neighLeadBusy.add(tab);
      final int mySeq = _loadSeq;
      unawaited(() async {
        try {
          // 延 500ms 再发：不和切频道本身的列表请求抢带宽/连接
          await Future<void>.delayed(const Duration(milliseconds: 500));
          if (!mounted || mySeq != _loadSeq) return;
          final d = await Api.get('/api/j/list', {
            'id': _tabs[tab].listId,
            'page': '1',
          });
          final sections = (d is Map ? d['sections'] : null) as List? ?? const [];
          Map<String, dynamic>? first;
          for (final sec in sections) {
            if (sec is! Map) continue;
            final l = sec['items'];
            if (l is List) {
              for (final it in l) {
                if (it is Map) {
                  final m = Map<String, dynamic>.from(it);
                  if (_isAdItem(m)) continue;
                  first = m;
                  break;
                }
              }
            }
            if (first != null) break;
          }
          if (first == null || !mounted || mySeq != _loadSeq) return;
          final nid = '${first['id']}';
          if (nid.isEmpty || nid == 'null') return;
          Map<String, dynamic>? det = _detail[nid];
          if (det == null) {
            try {
              final dd = await Api.getDetail(nid);
              if (dd is Map) det = Map<String, dynamic>.from(dd);
            } catch (_) {}
          }
          if (!mounted || mySeq != _loadSeq) return;
          _neighLead[tab] = first;
          if (det != null) {
            _detail[nid] = det;
            _prefetch(nid, _epOf[nid] ?? 0);
          }
          trace('feed.neigh.lead', 'tab=${_tabs[tab].label} id=$nid det=${det != null}');
        } catch (e) {
          trace('feed.neigh.err', 'tab=${_tabs[tab].label} ${Api.friendly(e)}');
        } finally {
          _neighLeadBusy.remove(tab);
        }
      }());
    }
  }

  /// 卡片上的热度文案（服务端 series.heat → 「1652.5万热度」）。
  String _heatOf(Map<String, dynamic>? it) {
    final h = '${it?['heat'] ?? ''}'.trim();
    return h;
  }

  /// 「爆剧」徽标门槛：真实热度 ≥ 3000 万。
  /// 数值只从 _heatOf() 那串（服务端 heat_text 的「1234.5万」/「1.2亿」）换算，
  /// 不新造字段、不按剧名猜。
  static const double kHitHeatWan = 3000;

  double _heatWanOf(Map<String, dynamic>? it) {
    final String s = _heatOf(it);
    if (s.isEmpty) return 0;
    final double n = double.tryParse(s.replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
    if (s.contains('亿')) return n * 10000;
    if (s.contains('万')) return n;
    return n / 10000; // 纯数字按「个」算
  }

  bool _isHit(Map<String, dynamic>? it) => _heatWanOf(it) >= kHitHeatWan;

  /// 爆剧徽标：橙红底、白字、圆角 4、高 20dp（段 3 按红果版式给）
  Widget _hitBadge() => Container(
    height: 20,
    margin: const EdgeInsets.only(right: 6),
    padding: const EdgeInsets.symmetric(horizontal: 5),
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: const Color(0xFFE8452B),
      borderRadius: BorderRadius.circular(4),
    ),
    child: const Text(
      '爆剧',
      style: TextStyle(
        color: Colors.white,
        fontSize: 11,
        fontWeight: FontWeight.w700,
        height: 1.0,
      ),
    ),
  );

  /// 推荐理由（服务端按真实字段拼：全站热播 / 热度上升中 / 一口气看完）
  String _reasonOf(Map<String, dynamic>? it) {
    return '${it?['recReason'] ?? ''}'.trim();
  }

  // 段 3：原 _progOf(id) 那行「上次看到 mm:ss」并进元信息行一起删掉了 ——

  /// 「⛶ 全屏观看」胶囊（横屏内容专用，红果同款黑半透明）
  ///
  /// 段 5：几何按红果裁片像素法量出来的值 —— 胶囊本体 **88×28**、距画面下沿 17dp；
  /// 图标换成红果字形（`assets/icons/fullwatch.png`，16dp 盒 / 墨迹 12.7×11.3dp，
  /// 与原 `Icons.fullscreen` 的四角箭头不是一回事），文字 12.5 与胶囊内边距不变。
  Widget _fullWatchPill(VoidCallback onTap) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onTap: onTap,
    child: Container(
      height: 28,
      // 2026-11-26：8 → 6。原来「16+5+51=72」正好等于 88−16=72，
      // 实测文字宽度有 0.0001~0.5px 的浮点抖动，Row 直接判定溢出
      //（debug 包会在胶囊右侧竖着画一条 `OVERFLOWED BY 0.000183 PIXELS`，
      //  用户看到的就是「画面里一道竖着的字母」，同时「看」字被裁掉）。
      // 降到 6 后内宽 88−12=76 > 72，留 4px 余量。
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        // 2026-11-27：0x73 → 0xB3。45% 黑在纯黑区等于没有背景。
        // 0x73 → 0xB3 → 0xE61F1F1F（2026-11-27）。前两版都是「黑色 + 透明度」：
        // 胶囊挂在画面带**下面那条纯黑区**，透明黑压在纯黑上等于没有背景，
        // 用户看到的是一串白字浮着。要让它成"块"，底色必须比纯黑亮一档。
        color: const Color(0xE61F1F1F),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          Image.asset('assets/icons/fullwatch.png', width: 16, height: 16),
          const SizedBox(width: 5),
          const Text(
            '全屏观看',
            // `decoration: none` 不能省：没有 Material 祖先时 Flutter 会
            // 套 fallback 样式（黄色双下划线），那两道杠就是它。
            style: TextStyle(
              color: Colors.white,
              fontSize: 12.5,
              height: 1.0,
              fontWeight: FontWeight.w500,
              decoration: TextDecoration.none,
            ),
          ),
        ],
      ),
    ),
  );

  /// 推荐理由胶囊：红果安卓 7.4.5.32 的 **28dp 档**（见 `rec_reason_capsule.dart`）。
  /// 旧版是自造的橙色描边小签，颜色/尺寸都不对，已按实测参数替换。
  /// 2026-11-24：A 页真机那颗胶囊是 223×27.6dp（带 13.3dp ▶ 图标），不是 24dp 档，
  /// 故用 `compact28`。图标位留空 —— 服务端暂不下发 `recIconUrl`，不自己造图标。
  Widget _reasonPill(String text) =>
      RecReasonCapsule(text: text, style: RecReasonStyle.compact28);

  /// 广告卡过滤。红果推广位在列表里是一条普通 item，但带 `is_ad` 标记，
  /// 或者 `content_type` 落在广告/推广枚举里；部分推广位连 `id` 都是虚拟的。
  /// 只按显式字段判断 —— 字段缺失一律当正常剧，宁可漏杀不可误杀。
  static bool _isAdItem(Map<String, dynamic> it) {
    if (it['is_ad'] == true || it['isAd'] == true) return true;
    final String t = '${it['content_type'] ?? it['contentType'] ?? ''}'
        .toLowerCase();
    return const {
      'ad',
      'advert',
      'advertisement',
      'promotion',
      'game_ad',
      'wx_mini',
    }.contains(t);
  }

  /// 长按剧名 → 「不感兴趣」/「取消」。选了就本地记住，并从流里拿掉。
  void _nopeSheet(String id, String name) {
    trace('feed.nope.sheet', 'id=$id');
    final int sid = int.tryParse(id) ?? 0;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF1C1C1C),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white70, fontSize: 13),
              ),
              subtitle: const Text(
                '减少这类推荐',
                style: TextStyle(color: Colors.white38, fontSize: 12),
              ),
            ),
            const Divider(height: 1, color: Color(0xFF2A2A2A)),
            ListTile(
              leading: const Icon(Icons.block, color: Color(0xFFFF5F00)),
              title: const Text(
                '不感兴趣',
                style: TextStyle(color: Colors.white, fontSize: 15),
              ),
              onTap: () async {
                Navigator.of(ctx).pop();
                if (sid != 0) await NopeStore.add(sid);
                if (!mounted) return;
                setState(() {
                  _items = _items.where((e) => '${e['id']}' != id).toList();
                  if (_page >= _items.length) _page = _items.length - 1;
                  if (_page < 0) _page = 0;
                });
                trace('feed.nope', 'id=$id n=${_items.length}');
                _pageSettle?.cancel();
                _pendingPage = _page;
                if (_items.isEmpty) {
                  _live?.pause();
                } else {
                  _ensureDetail(_items[_page]);
                  _syncLive();
                  _preloadNext();
                }
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('已减少这类推荐'),
                    duration: Duration(seconds: 2),
                  ),
                );
              },
            ),
            ListTile(
              leading: const Icon(Icons.close, color: Colors.white54),
              title: const Text(
                '取消',
                style: TextStyle(color: Colors.white54, fontSize: 15),
              ),
              onTap: () => Navigator.of(ctx).pop(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInfo({
    required String name,
    required String brief,
    required String remark,
    required String id,
    required double infoTop,
    required double reserve,
    Map<String, dynamic>? it,
    VoidCallback? onFullWatch,
  }) {
    // 2026-11-22：信息区与底部三段合成**一列**，整列贴在 Stack 底边（红果也是这个叠法：
    // 剧名/简介/声明 → 橙进度条 → 观看完整短剧条 → 底栏）。分开用两个 Positioned 摆，
    // 会因为外壳底栏高度（本页 Stack 底边实测在 777dp）互相压字。
    final PlaybackSession? s = _liveId == id ? _live : null;
    final List<Map<String, dynamic>> groups =
        ((_detail[id]?['groups'] as List?) ?? const [])
            .whereType<Map>()
            .map((m) => Map<String, dynamic>.from(m))
            .toList();
    final int total = groups.isEmpty
        ? 0
        : ((groups.first['eps'] as List?) ?? const []).length;
    // 段 8：原 `collection = groups.length > 1` 只用来在底部条上打「集合 · 剧名」，
    // 文案统一后这个变量没有读者了，删掉（留着会报 unused）。
    // 段 9（问题⑤「剧名下面的标签缺了」）：题材标签的真源是**详情接口**。
    // 列表接口 `/api/j/list` 只有 id/name/brief/remark，没有题材；详情
    // `/api/j/detail` 现在透出上游 `ohg info` 的 rows（kind=3 题材 / kind=33 演员），
    // 见服务端 hg_bridge.series() 的 tags/actor。列表侧仍留一条兜底。
    final Map<String, dynamic>? de = _detail[id];
    // 季数胶囊（#656 B）：season 空时不留空槽，直接跟服务端 tags 拼接，共取前 4。
    // 1.1.32（⑥）：列表 card() 的 tags 会把季名再拼一遍（tags[0]=「第N季」），
    // 这里 `season` 又前置一次 → 有季剧出现「第1季·第1季」重复。去重保住顺序。
    final String season =
        ((it?['season'] as String?) ?? (de?['season'] as String?) ?? '').trim();
    final Iterable<String> _srcTags =
        (((de?['tags'] as List?) ?? (it?['tags'] as List?) ?? const []))
            .map((e) => e == null ? '' : '$e'.trim())
            .where((e) => e.isNotEmpty);
    final Set<String> _seen = <String>{};
    final List<String> tags = [
      if (season.isNotEmpty) season,
      ..._srcTags,
    ].where((e) => _seen.add(e)).take(4).toList();
    // 2026-11-23（#282）：第 4 颗标签之前拼「演员·xx」，基准第 4 个其实是
    // 「逆袭翻身/第4季」这类题材 tag，不是演员 —— 删掉 actor 拼接，
    // 第 4 位留给服务端 tags（服务端 card() 也会把 tags[:3] 改成 4 个）。
    final String reason = _reasonOf(it);
    final series = _homeSeries[id] ?? const <HomeSeriesItem>[];
    // 「第N集」：**优先取内存里的实时集号**（`_epOf`），观看史只作兜底。
    // 2026-12-01 修：原来只读 `_prog`（HistoryStore 快照，启动时加载后不再更新），
    // 自动连播换了集，标签还停在第 1 集，用户看到的和画面对不上。
    final int ep = (_epOf[id] ?? _prog[id]?.epIndex ?? 0) + 1;
    // 详情抽屉（D 页白 sheet）：红果点剧名/带 › 的箭头进的是「整页详情」，
    // 我们统一走底部 sheet，数据由 `_openSheet` 汇总（列表项 + 已拉到的 detail）。
    void openSheet() => _openSheet(id);
    return Positioned.fill(
      child: Stack(
        children: [
          // 段 9 · 二次修正：信息区改成**顶部锚定**。
          // 用 `bottom: 76` 底锚时，卡片下面只要多一行（推荐理由、第二行标签），
          // 整列就往上顶 —— 实测「弹」在 漫剧/真人剧 = 649，在 推荐 = 621（差 28）。
          // 改成从固定 y 往下排：三频道 × 任意卡片状态下 弹/剧名/标签/简介 全部同位，
          // 多出来的行只会朝底部条方向长（底部条自己锚底，不受影响）。
          Positioned(
            left: 0,
            right: 0,
            // W4（2026-11-23）：红果「弹｜发弹幕」胶囊盒顶 583.7dp，原来是 606。
            // 段 1：583.5 → infoTop。写死值只对 904 成立，矮屏会叠底；反推后 904 = 585.5。
            top:
                infoTop +
                (series.isEmpty &&
                        !(reason.isNotEmpty && RefMetrics.showReasonPill)
                    ? 41.5
                    : 0),
            child: Padding(
              // 段 3：右边距走 RefMetrics（安卓 96 / iOS 118，窄屏兜底 84），不再写死 96。
              padding: EdgeInsets.only(
                left: 16,
                right: RefMetrics.infoRightFor(
                  MediaQuery.sizeOf(context).width,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  // 段 9（2026-11-22 22:40）· 问题①「漫剧的弹比真人剧/推荐高」：
                  // 根因有两条，都在这一列上：
                  //   a. 「⛶ 全屏观看」那颗胶囊的 36dp 占位原来挂在**弹幕之上**，且只在
                  //      横屏卡（漫剧）才加 ⇒ 漫剧的「弹」比另两个频道高 36dp。
                  //      实测：漫剧 588.3 / 真人剧·推荐 624.3，差值正好 36。胶囊本身是
                  //      外层 `Positioned(top:550)` 绝对定位的，不占列高，占位整段删掉。
                  //   b. 「弹」改成**定高槽位**：有就画、没有留白，
                  //      三种频道 + 任意卡片状态下「弹」都落在同一 y。
                  // 2026-11-23（W4 · 首页 1:1）：行序按红果安卓 7.4.5.32 重排。
                  // 实测（`bench/and-hg/a4-after-tap.png`，1220×2712，dpr 3）：
                  //   弹｜发弹幕 583.7-619.3（36dp 高、94dp 宽、圆角 12）→
                  //   剧名 675.0-689.3 → 标签 701.3-721.0（20dp 高）→
                  //   热评 730.7-747.7 → 作者声明 758.7-769.3 → 观看完整条 788.7 起
                  // 2026-11-25 鸭主要求：首页那排「弹｜发弹幕」也一起去掉
                  // 2026-12-11（T91）：改认**首页专用**那颗开关 —— 原来这里读的是
                  // 「全屏播放页」那颗（`kShowPlayerDanmuUi`），首页想开就必须连全屏一起开，
                  // 那是第 5 个误伤点。拆开后本行只受 `kShowFeedDanmuUi` 控制。
                  if (series.isEmpty &&
                      reason.isNotEmpty &&
                      RefMetrics.showReasonPill) ...[
                    SizedBox(height: 28, child: _reasonPill(reason)),
                    const SizedBox(height: 13.5),
                  ],
                  if (kShowFeedDanmuUi) ...[
                    _danmuChip(),
                    const SizedBox(height: 12),
                  ],
                  if (series.isNotEmpty)
                    SizedBox(
                      height: 28,
                      child: Row(
                        children: [
                          // 推荐理由胶囊：红果没有这一颗，是服务端精排的回流位（唯一主动新增）。
                          // 段（2026-11-24）位置修正：外层 Positioned 的 Padding 已经是
                          // left:16，这里再套一层 left:8 就变成 24dp=72px，实测胶囊左边
                          // 落在 72px；去掉后回到 16dp=48px，与红果 A 页实测 x48 一致。
                          // 段 3：只安卓显示（红果 iOS 没有这颗，塞进去会让六件下移 40）。
                          if (series.isNotEmpty)
                            Flexible(
                              child: HomeSeriesCapsule(
                                seasonCount: series.length,
                                onTap: () => _openHomeSeries(id),
                              ),
                            )
                          else if (reason.isNotEmpty &&
                              RefMetrics.showReasonPill)
                            _reasonPill(reason),
                        ],
                      ),
                    ),
                  if (series.isNotEmpty) const SizedBox(height: 13.5),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    // 红果：长按能「不感兴趣」。这一颗挂在剧名上（视频层的手势不抢）
                    onLongPress: () => _nopeSheet(id, name),
                    onTap: openSheet,
                    child: Row(
                      children: [
                        // 段 3：爆剧徽标 —— 只有真实热度 ≥ 3000 万才挂（阈值见 kHitHeatWan）
                        if (_isHit(it)) _hitBadge(),
                        Flexible(
                          // 剧名（2026-11-24）：放不下就横向循环滚动，放得下就是普通静态
                          // 文本 —— 判定用 MarqueeText 内部的 TextPainter 预排
                          // （marquee_text.dart build 里 `textWidth <= viewWidth` 走静态
                          // 分支），不按字数猜。这里给 Flexible 的 maxWidth 就是
                          // 「徽标 + 箭头之后剩下的可用宽」，即启用阈值本身。
                          //
                          // 节拍与推荐理由胶囊共用 kMarqueeFirstDelay / kMarqueeRndDuration
                          // （3s 起始停顿、5s 走完一个文本宽），两处不会分叉。
                          //
                          // longPress 不在这里：GestureDetector 是这一整行的父节点
                          // （L1802），MarqueeText 内部只有 LayoutBuilder/Ticker/Stack，
                          // 不含任何手势识别器，不会吞掉长按。
                          child: MarqueeText(
                            name,
                            style: _kTitleStyle,
                            firstDelay: kMarqueeFirstDelay,
                            rndDuration: kMarqueeRndDuration,
                          ),
                        ),
                        const SizedBox(width: 6),
                        // 箭头固定在最右：它在 Flexible 之外，跑马灯只滚 Flexible
                        // 内部的文本，箭头不动、也不会被裁掉。
                        const Icon(
                          Icons.chevron_right,
                          color: Colors.white70,
                          size: 20,
                        ),
                      ],
                    ),
                  ),
                  // 段 3：红果的行序是「爆剧 + 剧名 → 题材标签 → 第N集/简介 → AI 声明」。
                  // 原来那行「红果 · N集 · 热度 · 上次看到」**整行删除**：热度只走爆剧徽标
                  // 和推荐理由，重复摆一遍只会把剧名顶到 630 那一行去。
                  //
                  // 标签只认服务端返回的真实题材（it['tags']）。服务端 j/list 现在没有这个
                  // 字段，所以这一行默认不画 —— 按剧名猜 #重生/#穿越 的老 _tagsOf 已删。
                  if (tags.isNotEmpty) ...[
                    // 段 9：行距 10 → 8（红果剧名 699 → 标签 730 的 pitch 31dp，
                    // 我们的字号比它略大，隙收 2dp 才能把整块压回 699/730/756 那三条线）
                    const SizedBox(height: 10),
                    // 段 10：标签行**只允许一行**。
                    // 原来用 Wrap：题材名一长（`古装传奇`+`奇幻脑洞`+`打脸反派`+`演员·王星辰 朱昱熹`）
                    // 就折成第二行，整块多出 28dp —— 信息区是顶锚的，多出来的高度全往下压，
                    // 简介和「作者声明」被推到「观看完整漫剧」下面去了（鸭主实拍）。
                    // 现在按可用宽逐个量宽、放不下就不画（红果也是单行），再套 ClipRect 兜底。
                    SizedBox(
                      height: 20,
                      child: ClipRect(
                        child: LayoutBuilder(
                          builder: (ctx, cons) {
                            final List<String> all = <String>[...tags];
                            final List<Widget> line = <Widget>[];
                            double w = 0;
                            for (final String t in all) {
                              final double cw = _tagWidth(t);
                              if (line.isNotEmpty && w + 6 + cw > cons.maxWidth)
                                break;
                              if (line.isNotEmpty) {
                                w += 6;
                                line.add(const SizedBox(width: 6));
                              }
                              line.add(_tag(t));
                              w += cw;
                            }
                            return Row(children: line);
                          },
                        ),
                      ),
                    ),
                  ],
                  // 第三行按红果：**热评**（💧 热评：xxx），不是第 1 集简介。
                  //
                  // 实测 `bench/and-hg/a4-after-tap.png`：热评字形 758.7-769.3dp（12.7dp
                  // 高），左侧一颗水滴图标，x 从 19dp 起。红果这一行没有「展开」，
                  // 点整行进详情。热评还没拉到时退回「第N集 ｜ 简介」，不画空行。
                  if ((_hot[id] ?? '').isNotEmpty || brief.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: openSheet,
                      child: Row(
                        children: [
                          if ((_hot[id] ?? '').isNotEmpty) ...[
                            const Icon(
                              Icons.water_drop,
                              size: 12,
                              color: Colors.white,
                            ),
                            const SizedBox(width: 5),
                          ],
                          Expanded(
                            child: Text(
                              (_hot[id] ?? '').isNotEmpty
                                  ? '热评：${_hot[id]}'
                                  : '第$ep集 ｜ $brief',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              // 段 9（问题③）：红果简介字形高 12.7dp（y 756.0..768.7），
                              // 我们 13sp 只有 11.4 ⇒ 偏小。13 → 14（量到 ≈12.3）。
                              // 2026-11-23：热评行改用 13sp（红果热评墨迹 12.7-13.0dp），
                              // 简介行沿用 14sp —— 两行不同字号是红果的实际值。
                              style: TextStyle(
                                color: const Color(0xF2FFFFFF),
                                fontSize: (_hot[id] ?? '').isNotEmpty ? 13 : 14,
                                height: 1.4,
                                shadows: const [
                                  Shadow(
                                    color: Color(0x66000000),
                                    blurRadius: 4,
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if ((_hot[id] ?? '').isEmpty) ...[
                            const SizedBox(width: 6),
                            const Text(
                              '展开',
                              style: TextStyle(
                                color: Color(0xCCFFFFFF),
                                fontSize: 12,
                              ),
                            ),
                            const Icon(
                              Icons.chevron_right,
                              size: 14,
                              color: Colors.white70,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 6),
                  // ⓘ 作者声明（B11）：红果首页与播放页都在信息区最下面写这一行灰字。
                  const Row(
                    children: [
                      Icon(
                        Icons.info_outline,
                        size: 12,
                        color: Color(0x8AFFFFFF),
                      ),
                      SizedBox(width: 4),
                      Text(
                        '作者声明：内容由AI生成',
                        style: TextStyle(
                          color: Color(0x8AFFFFFF),
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          // 段 9：底部条独立锚底。它和上面的信息区不再共用一列 ——
          // 信息区顶部锚定（top 601），这条锚 `bottom: 76`，两边互不牵连。
          Positioned(
            left: 0,
            right: 0,
            // 段 1：76 → reserve。旧 76 只在手势条 inset=18 时成立，三键导航会压 30；
            // reserve 把「底栏 46 + 系统底部安全区 + 12」都算进去，矮屏/三键自动上抬。
            bottom: reserve,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 6),
                // B7 / B8：观看完整短剧条 / 集合聚合条
                //
                // 2026-11-23 15:0x 龙哥改口（#191）：**先停掉 App 登录限制**，
                // 这条「看全集」直接进播放页，不再判登录、不弹登录窗、不跳登录页；
                // 账号登录限制等统一优化完再开。
                if (total > 0)
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      _openPlayer(
                        id,
                        name,
                        '',
                        const [],
                        brief,
                        fromFirst: true,
                      );
                    },
                    child: Container(
                      margin: EdgeInsets.zero,
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        // 段 8：底色对齐红果实色 #262626（原来是 40% 黑叠加，
                        // 竖屏亮画面透上来会发灰）。
                        color: const Color(0xFF262626),
                        borderRadius: BorderRadius.circular(9),
                      ),
                      child: Row(
                        children: [
                          // 段 8：图标换红果那套 —— 白圆角小方块里挖一个深色 ▶。
                          // 三角用 #262626 上色，视觉上就等于"从白方块里挖空"，
                          // 与底色同值，改底色时必须同时改这里。
                          Container(
                            width: 14,
                            height: 13,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Image.asset(
                              'assets/icons/bar_play_tri.png',
                              width: 12,
                              height: 12,
                              color: const Color(0xFF262626),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              // 段 8：多季剧不再显示「集合 · 剧名」，统一成
                              // 「观看完整短剧/漫剧/AI剧 · 全N集」。判定按卡片自身类型
                              // （`recFrom`）走，推荐流混排时逐条正确。
                              '观看完整${_kindLabel(it)} · 全$total集',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12.5,
                              ),
                            ),
                          ),
                          // 段 8：原来是 keyboard_arrow_up（朝上，方向就是反的）。
                          Image.asset(
                            'assets/icons/bar_chevron.png',
                            width: 16,
                            height: 16,
                            color: Colors.white70,
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
          // 段 9：橙进度条（红果 y 828.3 的轨道位置，在「观看完整短剧」条**下面**）。
          // 绝对值锚底 74 ⇒ 轨道落在 828..830，与红果重合；不塞回信息列是因为
          // 那一列要和 699/730/756 三条基线对齐，多一件就压不下去。
          if (s != null && !s.disposed)
            Positioned(
              left: 0,
              right: 0,
              // 2026-12-18：底栏上沿白线已去掉；进度条放在底栏上沿与信息列之间：
              // reserve = navTop + 8，bottom = reserve - 6 = navTop + 2，盒子高 8、
              // 轨道在盒内 top 3..5 ⇒ 轨道距底 navTop+5..+7，不压信息列也不被底栏遮。
              bottom: reserve - 6,
              child: AnimatedBuilder(
                animation: Listenable.merge([s.positionOut, s.durationOut]),
                builder: (_, __) {
                  final double d = s.durationOut.value.inMilliseconds
                      .toDouble();
                  final double p = d <= 0
                      ? 0
                      : (s.positionOut.value.inMilliseconds / d).clamp(
                          0.0,
                          1.0,
                        );
                  return _progressLine(p);
                },
              ),
            ),
        ],
      ),
    );
  }

  // 段 3：原 _tagsOf(name, remark) 按剧名猜 #重生/#穿越/#都市，属于造假标签，
  // 已删除。标签改由服务端 it['tags'] 提供（见 _buildInfo 里那段）。

  /// 段 9（问题⑤）：标签胶囊按红果实样重画。
  ///
  /// 红果（bench/cmp/_hg_grid_520_640.png 之后的标签行、hg_live_2.png y 730..741.7）：
  /// 半透明白灰底、**圆角 ≈ 4dp**、无描边、无 `#` 前缀、文字白色 ≈ 12.5sp，
  /// 胶囊高 ≈ 22dp。我们原来是圆角 11 的深色胶囊 + `#` 前缀 + white70 11sp，
  /// 形状/配色/字号三样都不对。
  /// 题材 / 演员胶囊（红果：裸文本灰胶囊，无 `#`，圆角 4，高 22）
  ///
  /// 段 10 修两处：
  ///   ① 原来写死 `height: 22` + 只给左右内边距 —— 固定高度会让 Text 拿到**紧高度约束**，
  ///      字形贴着盒子顶端画，实测字芯偏上 2.6dp，看着就是"字不在胶囊正中"。
  ///      改成上下对称内边距 4.75（12.5 字 + 9.5 = 22），字自然居中，高度还是 22。
  ///   ② `alignment` 不能加：一加 Container 就会在 Wrap 里撑满整行，三颗胶囊竖成三行。
  /// 题材标签胶囊（红果安卓 7.4.5.32 实测值）。
  ///
  /// 2026-11-23（W4 · 后修）：WorkBuddy 独立量基准图（iOS/安卓互验）推翻「实底」——
  /// 胶囊是**白色 20% 透明覆盖层**（alpha≈0.20），不是实色 #333：
  ///   · 压在深色底 RGB(27,26,22) 上 → #494844（iOS）
  ///   · 压在纯黑 RGB(0,0,0) 上 → #333333（Codex 在 hg_tags.png 量到的值）
  /// 反推 a=0.20 在纯黑上正好 51，两处实测互相印证。所以这里用
  /// `Colors.white.withValues(alpha: 0.20)`，底色随背后内容变，**不许写死 RGB**。
  /// 无描边、高 20dp、圆角 4dp（WorkBuddy #485 实测 3.3dp，取 4）。
  /// 左右内边距恒 6.6dp（20px），胶囊宽 = 文字宽 + 13.2dp，随文字自适应。
  Widget _tag(String t) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 6.6),
    height: 20,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: Colors.white.withValues(alpha: 0.20),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Text(
      t,
      maxLines: 1,
      style: const TextStyle(color: Colors.white, fontSize: 12, height: 1.0),
    ),
  );

  /// 预估一颗胶囊的宽（12sp 文本 + 左右各 6.6）。用 TextPainter 实测，不按字数猜。
  double _tagWidth(String t) {
    // 段 4：量宽必须和真渲染同一套字号/字体 —— merge 全局 DefaultTextStyle（HarmonyOS）
    // 并带 textScaler，否则 1.3× 下量出来还是 1.0× 宽，会多塞一颗被外层 ClipRect 切半。
    final TextStyle base = DefaultTextStyle.of(context).style
        .merge(const TextStyle(fontSize: 12, height: 1.0));
    final TextPainter tp = TextPainter(
      text: TextSpan(text: t, style: base),
      maxLines: 1,
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final double w = tp.width + 13.2;
    tp.dispose();
    return w;
  }

  Widget _danmuChip() => HomeDanmuChip(
    enabled: _danmuOn,
    // T91：切换要落盘（`Settings.danmakuOn` 是详情页 / 全屏页的同一个真源），
    // 原来只改本页字段 ⇒ 详情页关掉弹幕、回首页又是开的，两颗开关互相打脸。
    onTap: () {
      final bool v = !_danmuOn;
      setState(() => _danmuOn = v);
      unawaited(Settings.setDanmakuOn(v));
    },
  );
}
