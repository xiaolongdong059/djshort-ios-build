import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/session/app_session.dart';
import '../data/net/api.dart';
import '../data/local/local_source.dart';
import '../data/hg/hg_danmaku_client.dart';
import '../app/license.dart';
import '../app/play_gate.dart';
import '../widgets/activate_dialog.dart';
import '../data/store/fav_store.dart';
import '../data/net/source_store.dart';
import '../data/store/history_store.dart';
import '../app/session/playback_session.dart';
import '../app/session/playback_cover.dart';
import '../data/store/orient_store.dart';
import '../app/prefetch/prefetch_store.dart';
import '../data/store/settings.dart';
import '../infra/trace.dart';
import '../app/telemetry/probe.dart';
import '../domain/models/danmu.dart';
import '../domain/models/history.dart';
import '../domain/models/vod.dart';
import 'login_page.dart';
import 'search_page_v2.dart';
import '../widgets/danmu_layer.dart';
import '../widgets/error_view.dart';
import '../widgets/player_panels.dart';
import '../widgets/player_ep_sheet.dart';
import '../widgets/video_player_view.dart';

/// 播放页：负责取流、续播进度、错误重试、换源 / 选集 / 弹幕；
/// 真正的播放交给 VideoPlayerView。
///
/// ## 两种进入方式（`ROADMAP.md` #65）
///
/// - **带 [session]（详情页点全屏）**：复用详情页小窗那一路会话，
///   不取流、不建解码器、不搬运位置 —— 与河豚「全屏只是同一个播放器放大」一致。
/// - **不带 [session]（播放历史 / 继续观看直接进来）**：自己取流，
///   由 `VideoPlayerView` 自建会话，行为与改造前一致。
///
/// ## 为什么集号 / 弹幕 / 分组都在这一层（`ROADMAP.md` #52）
///
/// 全屏九件里「选集」「播放源」「弹幕开关 + 发送」三件都需要数据，而
/// `VideoPlayerView` 是**纯渲染器**（内嵌小窗也在用它，那一路数据由详情页给）。
/// 所以数据统一收在页面层：
///
/// - 集号必须可变（原来直接读 `widget.epIndex`，是 final，全屏里换集等于没换）；
/// - 换集要**同一个 native 实例**重开（换 key 就是 #32 串音）；
/// - 换完要把新集号回吐详情页（[onEpisodeChanged]），否则退出全屏后
///   详情页还指着旧集，进度落盘的 epIndex 也会错。
class PlayerPage extends StatefulWidget {
  final int vodId;
  final String title;

  /// 海报，存进播放历史给「继续观看」用
  final String cover;
  final int epIndex;

  /// 红果形态（首页「全屏观看」进来）：底栏只留红果那一行，横屏也不画河豚九件。
  final bool honguoBar;

  /// 「视频页」形态（2026-11-26）。
  ///
  /// 横屏剧以前是直接按片源锁横屏（= 用户看到的"全屏页"），于是推荐页点画面
  /// 和点「全屏观看」进的是同一个界面。现在分两级：
  ///   · `windowed: true` → 以**竖屏窗口**进入，16:9 画面居中（上下黑边），
  ///     进度条 / 选集 / 右侧四键全在；点全屏键才真正转横屏
  ///   · `windowed: false`（默认）→ 保持原来的「按片源锁方向」
  /// 竖屏剧不需要区分：它本来就是竖屏窗口。
  final bool windowed;

  /// 横屏片在首页的「画面带」上下沿（dp，绝对坐标）。
  ///
  /// 视频页沿用同一组数字 ⇒ 点画面进页面时画面**原地不动**，
  /// 只是多了一层 chrome（2026-11-27 用户要求）。
  /// 竖屏片为 null（整屏铺满，走老逻辑）。
  final double? bandTop;
  final double? bandHeight;

  /// 左下剧名点击 → 详情页（2026-11-19 用户反馈④）。
  final VoidCallback? onOpenDetail;

  /// 「推荐位点了另一部剧」→ 打开那部剧的详情页（2026-11-27）。
  ///
  /// 以前这里直接 `Navigator.push(DetailPage)`，代价是 `pages/player_page.dart`
  /// 得 import `pages/detail_page.dart`，而 detail_page 又 import 回来 —— 成环。
  /// 现在由宿主页给闭包：detail_page 传自己的 `_pushDetail`，feed_page 传
  /// `_openDetail`，离线页/继续观看没有详情数据就让它为 null（只记 trace）。
  final void Function(int vodId)? onPickVod;

  /// 进页就横屏（横屏剧点「全屏观看」，2026-11-19 用户反馈⑦）。
  final bool startLandscape;

  /// 服务端声明的画幅（`true` = 竖屏片源）。`null` = 这路数据没带。
  /// 竖屏片源时不锁横屏 —— 见 [initState] 里 `startLandscape` 那条注释。
  final bool? vodVertical;
  final String epTitle;

  /// 剧目简介（红果选集抽屉「简介」Tab 用），详情页透传，拿不到就是空串。
  final String vodIntro;

  /// 原著小说名，透传给选集抽屉。拿不到就是空串。
  final String vodNovel;

  /// 播放线路名（详情页 groups 里的 source）；为空则后端用默认线路
  final String? source;

  /// 离线播放：本地 playlist 的绝对路径（`<appSupport>/downloads/<id>_<ep>/index.m3u8`）。
  ///
  /// 给了就**完全不请求后端**：不走 `/api/j/play`、不拉线路、不拉弹幕 ——
  /// 断网/后端没起也能播，这才是"离线缓存"的意义。
  final String? localUrl;

  /// 起播位置。详情页内嵌播放器点「全屏」时把当前进度带过来，
  /// 否则只能落到 HistoryStore 里最多 5 秒前的旧进度，画面会往回跳。
  /// 只在首次取流时消费一次（换线/重试不能又跳回入口位置）。
  final Duration? startAt;

  /// 进度实时回吐。详情页推全屏时靠它记住「全屏里播到了哪」——
  /// 只读 HistoryStore 会拿到 5 秒前的旧值（且落盘是异步的，退出瞬间那一条
  /// 很可能还没写进 cached），回来就会回退几秒。
  final void Function(Duration pos)? onPos;

  /// 换集请求的宿主出口（2026-12-07；2026-12-08 改成可返回结果）。
  ///
  /// 网盘播放走的是**共享会话**：本页手里只有一路已经转好的流，
  /// 换集要由详情页重新转存那一集。宿主给了回调，[_playEpisode] 就不走
  /// 「url 为空 → toast 暂无可用地址」那条路。
  ///
  /// 返回值契约（2026-12-08，全屏内切集）：
  ///   · `null`      —— 宿主**整单接管**（它已经把全屏路由 pop 掉，回详情页了）。
  ///                    本页什么都不做，与改前行为逐字一致。
  ///   · `''`        —— 宿主试过但失败（转存/换源全失败）。本页留在全屏、
  ///                    集号不变、toast 提示，旧集继续播。
  ///   · 非空 `pan://` —— 成功。宿主已用**同一个会话**换好流，本页只同步
  ///                    集号/标题（不 `openUrl`、不换 key、不重建解码器）。
  final Future<String?> Function(int index)? onEpisodeRequest;

  /// 共享播放会话（详情页点全屏时传）。给了就**不再取流、不再建解码器**，
  /// 本页只负责转屏 + 全屏 UI + 线路切换。
  final PlaybackSession? session;

  /// 进全屏那一刻会话是否在播。iOS 上转屏 + 换承载页会丢播放状态，
  /// 全屏页首帧后按这个补一次 play()。
  final bool resumeOnMount;

  /// 是否允许竖屏（只对「自动触发的全屏」为 true）。
  ///
  /// 2026-11-01 用户要求：「误触横屏自动进全屏，竖屏应该返回竖屏；
  /// 只有用户主动点全屏，竖屏才不自动返回」。
  ///
  /// 但本页原来一进来就 `setPreferredOrientations([landscapeLeft, landscapeRight])`
  /// —— 窗口被钉死横屏，设备转回竖屏时 `didChangeMetrics` 根本不触发，
  /// 详情页永远收不到「已经竖屏」的信号，也就没法自动退出。
  /// 所以自动进入时允许全部方向（空列表），让物理方向能传到详情页。
  final bool allowPortrait;

  /// 全屏里换了线路 → 告诉详情页，让它把「当前线路」也对齐
  ///（否则返回后来源 chip 还指着旧线路，进度落盘的 source 也是旧的）
  final void Function(String? source)? onSourceChanged;

  // ---------- 选集 / 播放源 / 弹幕（`ROADMAP.md` #52）----------

  /// 详情页已经拉好的全集分组：给了就**不再**请求 `/api/j/detail`
  ///（那个接口冷请求中位 0.42s，详情页刚拉过，没必要再来一次）。
  /// 为空时本页自己补一次（播放历史直接进来的场景）。
  final List<EpisodeGroup> episodeGroups;

  /// 当前线路在 [episodeGroups] 里的下标
  final int groupIndex;

  /// 详情页当前的弹幕时间轴快照：先拿它铺满，
  /// 时长到齐（>30s）后本页会按真时长重拉一次。
  final List<Danmaku> danmaku;

  /// 进全屏那一刻的弹幕开关状态（`Settings.danmakuOn` 是全局唯一真源）
  final bool danmakuOn;

  /// 全屏里切了弹幕开关 → 回吐详情页，让内嵌那颗弹幕层同步
  final ValueChanged<bool>? onDanmakuToggle;

  /// 全屏里换了集 / 换了线路 Tab → 回吐详情页对齐 `_groupIndex` / `_epIndex` /
  /// `_epTitle`，并让它重铺内嵌那颗弹幕层。
  final void Function(int groupIndex, int epIndex)? onEpisodeChanged;

  /// 观看记录落哪个源桶（2026-12-11 T91 · 首页黑卡 2 行 a）。
  ///
  /// 默认 null = 用 `SourceStore.current`（原行为，一行不变）。只有「本页不是从
  /// 当前源的业务链进来的」才需要显式给：调试桥 `/panplay` 直接从网盘分享推一个
  /// 全屏页，此时当前源是 `hg`，可这条记录根本不是红果的剧 ——
  /// 盖上 `pan` 的章它就落进网盘桶，首页那条红果续播链（只读 hg 桶）永远看不到它。
  ///
  /// 反面教材：不给这个字段时，那条记录落进 **hg 桶**，`vodId` 又是
  /// `DateTime.now().millisecondsSinceEpoch`（13 位 ≈1.79e12）；首页
  /// `_applyResume` 的「19 位判定」写成 `> 1e12` 就会放它进来 —— 于是首页第一张卡
  /// 是一张查不到目录、没有播放地址的空卡：**纯黑、没声音**。
  final String? histSrc;

  // ---------- 底栏左组互动数据（`#52-h②`）----------
  //
  // 三个数字由详情页从 `/api/j/detail` 的 `stats` 带进来，**本页不再请求**。
  // 播放历史直接进本页（没有详情页）时，[`_loadGroups`] 会自己补拉详情，
  // 回来的那份 `VodDetail` 里就带着 stats，顺手填上（零额外往返）。

  /// 点赞数
  final int likeCount;

  /// 评论数
  final int commentCount;

  /// 收藏数
  final int favCount;

  /// 退出时是否把方向锁回竖屏（`#85`）。详情页推过来时为 false ——
  /// 详情页自己拥有方向策略（横屏自动全屏要用），这里不得抢。
  final bool restoreOrientationOnExit;

  /// 这条内容是短剧（2026-11-07）。决定播放器竖向手势是「换集」还是
  /// 「亮度/音量」—— 详见 `VideoPlayerView.episodeSwipe`。
  ///
  /// 详情页推全屏时由详情页判定后带进来；从播放历史/继续观看直接进来时
  /// 传 false，等 [`_loadGroups`] 拉回详情再按 `cate` / `clazz` 修正
  ///（`_short` 一翻开，播放器下一次 build 就换手势，不重建解码器）。
  final bool shortDrama;

  /// 竖滑策略覆盖（2026-12-08，**只有网盘全屏传 true**）。
  ///
  /// 与 [shortDrama] 的关系：网盘全屏需要 [shortDrama] / `episodeGroups`
  /// 都成立（全屏里要开选集抽屉），但竖滑不能是「切集」—— 网盘那条切集
  /// 实际是「pop 回详情页 + 重新转存」。所以单独开这个开关，
  /// 直通 `VideoPlayerView.sideSwipeOverride`，只影响「竖滑解释成什么」，
  /// 不影响布局/画幅/选集抽屉。
  ///
  /// 默认 false：短剧全屏、离线播放、播放历史等所有旧入口都不传。
  final bool sideSwipe;

  /// 横屏顶栏显示「剧名 + 第N集」（2026-12-08，**只有网盘两处传 true**）。
  ///
  /// 直通 `VideoPlayerView.topTitleWithEp`，纯展示：不改播放、不改手势。
  /// 默认 false ⇒ 旧的单槽标题形态，短剧 / 离线 / 播放历史一行不变。
  /// 开关：`ui_switches.kPanFsTopTitleWithEp`。
  final bool topTitleWithEp;

  const PlayerPage({
    super.key,
    required this.vodId,
    this.title = '',
    this.cover = '',
    this.epIndex = 0,
    this.honguoBar = false,
    this.windowed = false,
    this.bandTop,
    this.bandHeight,
    this.onOpenDetail,
    this.onPickVod,
    this.startLandscape = false,
    this.vodVertical,
    this.epTitle = '',
    this.vodIntro = '',
    this.vodNovel = '',
    this.source,
    this.localUrl,
    this.startAt,
    this.onPos,
    this.onEpisodeRequest,
    this.session,
    this.allowPortrait = false,
    this.resumeOnMount = false,
    this.onSourceChanged,
    this.episodeGroups = const [],
    this.groupIndex = 0,
    this.danmaku = const [],
    this.danmakuOn = true,
    this.onDanmakuToggle,
    this.onEpisodeChanged,
    this.histSrc,
    this.likeCount = 0,
    this.commentCount = 0,
    this.favCount = 0,
    this.restoreOrientationOnExit = true,
    this.shortDrama = false,
    this.sideSwipe = false,
    this.topTitleWithEp = false,
  });

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  String? _url;
  Duration? _startAt;
  // 2026-12-18 四版（龙哥要求「上下切集做成首页切剧那种效果」）：
  // 整页跟手拖动 + 松手吸附（对齐首页竖向 PageView 的手感）。
  // 整页位移只有一个出口 `_epOffset`：拖动时直接 = 手指位移；松手吸附/自动连播
  // 由 `_epAnim` 驱动（0→1 映射到 from→to）。
  late final AnimationController _epAnim;
  final ValueNotifier<double> _epOffset = ValueNotifier<double>(0.0);
  bool _epSliding = false; // 吸附/翻页动画进行中（此时忽略新拖动）
  /// 换集动画/切流期间被丢掉的滑动（2026-12-30）：记 1 个待切方向（+1 下一集 /
  /// -1 上一集），落定后立刻补切一次 —— 最多排 1 下，不无限排队。
  /// 原来 `_onEpDragEnd` 一进来 `if (_epSliding) return;` 直接丢，手快时
  /// （1 秒 2~3 下）有一半白滑（实测验：20 次快滑只生效 10 集）。
  int _epQueuedDelta = 0;
  bool _epDragging = false; // 手指正在拖动整页
  /// 2026-12-31（沃TV 式自动续播过渡）：程序滑动（自动连播）的两段动画期间
  /// 不画「相邻集预览层」，只画黑底 + 平移的整页（旧页滑出 → 换集 → 新页滑入）。
  /// 拖动跟手（_flipEpisodeFromDrag）仍走原来的相邻集实时预览。
  bool _epSlideBlank = false;
  int? _epPreviewIdx; // 预览层要画的「相邻集」下标（拖动/翻页期间才有值）
  double _epAnimFrom = 0;
  double _epAnimTo = 0;
  Curve _epAnimCurve = Curves.easeOutCubic;
  bool _loading = true;
  String? _error;

  /// W2 闸门：`login_required` 时非空（`login`=未登录 / `member`=非会员），
  /// 错误页据此画「去登录」而不是「重试/换源」——重试对确定性 403 无意义。
  String? _gateNeed;

  /// 当前线路（可从详情页带进来，也可能在播放页内换掉）
  String? _source;

  /// 可切换的线路列表；只有 >1 条时才在播放器上显示换线入口
  List<PlaySource> _sources = const [];

  /// 最近一次落盘的进度，换线时兜底用（播放器可能还没回调过）
  Duration _lastPos = Duration.zero;
  Duration _lastDur = Duration.zero;

  /// 入口进度（[PlayerPage.startAt]），只消费一次
  Duration? _entryPos;

  /// 复用当前播放器重试用（url 没变时不重建 native 实例）
  // ── 连播双实例（2026-11-20）──────────────────────────────────────────
  //
  // 真机实测：真 EOF 处 `loadfile` 换集要 465ms 才出首帧（播放中手动换集只要 245ms），
  // 因为 mpv 在 EOF 要重建解码器 + 重新填缓冲。红果是 ExoPlayer 队列/双实例，
  // 没有这一段。首页换剧那套（`feed_page._live/_pre`）实测 promote→挂载 6~10ms，
  // 这里照搬到连播：下一集提前 `preload` 好，片尾把 widget 换 key、直接挂它。
  //
  // 为什么用「换 key 新建 widget」而不是原地换会话：`VideoPlayerView` 的 initState
  // 里挂了太多一次性副作用（许可票、PiP 帧源、系统音量监听、控制条定时器），
  // 原地换会话要写一套 detach/attach，风险远高于换 key —— 而换 key 正是
  // `_switchSource` 一直在用的路径（旧 widget 先 dispose，新 widget 再建）。
  PlaybackSession? _adopted;
  String _adoptedUrl = '';
  PlaybackSession? _pre;
  String _preUrl = '';
  Timer? _preTimer;

  GlobalKey<VideoPlayerViewState> _playerKey =
      GlobalKey<VideoPlayerViewState>();

  // ---------- #52：可变集号 + 选集分组 + 弹幕 ----------

  /// 当前集号。**必须可变** —— 全屏选集面板要能改它。
  late int _epIndex = widget.epIndex;

  /// 宿主换集请求在飞（2026-12-08，只有网盘全屏会走到）。
  ///
  /// 为什么要有：宿主侧换集是「转存 1~5s + 同会话 openUrl」，用户在这段
  /// 里连点两下，两条链会抢同一条 CDN 连接、两路 `openUrl` 互相盖
  /// （`pan_detail_page._swapInline` 上轮真机踩过）。这里先在**发起端**串行。
  bool _epReqBusy = false;

  /// 在飞期间用户的**最后一次**换集意图（后到覆盖先到）。
  /// 只在失败时补一次，成功即丢弃 —— 成功后画面是用户最后看到的那集，
  /// 再补跳反而又切一集。原样对应详情页的 `_pendingTapIdx` 口径。
  int? _epReqNext;

  /// 视频页形态下是否已经进了全屏（点 ⛶ 进入）。
  /// 返回键在全屏态先退全屏、不 pop —— 这样「全屏 → 返回」是回到视频页，
  /// 而不是一路退回推荐页（2026-11-26 用户要求）。
  bool _fs = false;

  /// 这次全屏是不是「横屏态」。
  ///
  /// 2026-11-27 修：原来 `_enterLandscape()` 无条件把窗口转横屏，竖屏剧
  /// （9:16）点全屏就被塞进横屏窗口，`cover` 一裁只剩中间一条 ——
  /// 用户看到的就是「竖屏视频全屏也是乱的」。方向必须跟片源走，不能跟按钮走。
  bool _fsLandscape = false;

  /// 当前片源是不是竖屏。判据优先级与 `honguoBar` 那段一致：
  /// 会话实测尺寸 → 服务端声明 → 兜底竖屏。
  bool get _portraitSrc {
    // ① 实测尺寸（最硬）
    final sz = widget.session?.videoSize;
    if (sz != null && sz.width > 0 && sz.height > 0) {
      final bool r = sz.height > sz.width * 1.02;
      // 2026-12-02：加分支打点。用户报「横屏视频点全屏没反应」时，
      // 只有 `portrait=true` 一个结果，看不出是①实测说竖、②声明缺失、
      // 还是④兜底 —— 三条路都得能回读才排得动。
      trace('pp.src.measured',
          '${sz.width.toInt()}x${sz.height.toInt()} portrait=$r');
      return r;
    }
    // ② 服务端声明（红果 detail 带，黄果现在不声明）
    final v = widget.vodVertical;
    if (v != null) {
      trace('pp.src.vod', 'vertical=$v portrait=$v');
      return v;
    }
    // ③ 列表接口的画幅缓存（红果有；黄果没有就落到 ④）
    final o = OrientStore.of(widget.vodId);
    if (o != null) {
      trace('pp.src.orient', 'cached=$o portrait=$o');
      return o;
    }
    // ④ 兜底竖屏
    trace('pp.src.fallback', 'portrait (no size / no vodVertical / no cache)');
    return true;
  }

  /// 退出横屏后的一小段"返回防抖"窗口（2026-11-26）。
  ///
  /// 真机 trace：一次返回键会**连续派发两次 pop**（转屏重建期间系统补发），
  /// 第一次拦下退横屏，200ms 后第二次直接把页面 pop 回推荐页。
  /// 所以退出横屏后 600ms 内的 pop 一律吞掉。
  DateTime? _popIgnoreUntil;
  Timer? _popIgnoreTimer;

  @override
  void didUpdateWidget(covariant PlayerPage old) {
    super.didUpdateWidget(old);
    // 外部换了集（详情页选集 / 全屏里换集），这个 State 是复用的，
    // `late _epIndex` 只在 init 时赋过一次值 —— 不同步的话就会出现
    // 「点第 5 集，播的还是第 2 集」（2026-11-26 真机复现）。
    if (widget.epIndex != old.epIndex) {
      _epIndex = widget.epIndex;
      // 页码/集号变了要重新取流；同一集只换线路时由外层 `session.openUrl`
      // 处理，不走这里。
      if (widget.vodId == old.vodId) {
        unawaited(_load());
      }
    }
  }

  /// 短剧手势开关。初值取入参，[_loadGroups] 拿回详情后再校正一次。
  // 2026-11-19 23:42 用户反馈「全屏后不能上下滑动切集」：
  // 从首页点进播放页时 `shortDrama` 没传（默认 false），而 `shortDramaOf(raw)`
  // 对红果这批数据也常判 false ⇒ `episodeSwipe` 假 ⇒ 竖滑被当成音量/亮度。
  // 只要**手里有集列表**，这一页就是短剧，竖滑必须解释成换集。
  late bool _short = widget.shortDrama || widget.episodeGroups.isNotEmpty;

  /// 当前线路 Tab 下标（对应 `_groups`）
  late int _groupIndex = widget.groupIndex;

  /// 全集分组（选集面板的数据源）。详情页给了就用详情页那份，
  /// 没给（播放历史直接进来）就自己拉一次。
  late List<EpisodeGroup> _groups = widget.episodeGroups;

  late String _epTitle = widget.epTitle;

  /// 弹幕时间轴 + 开关态
  List<Danmaku> _danmu = const [];
  late bool _danmakuOn = widget.danmakuOn;

  /// 视频页信息区用：简介 + 题材标签（详情接口回来后补齐）。2026-12-18。
  late String _infoBrief = widget.vodIntro;
  List<String> _infoTags = const <String>[];

  /// 弹幕请求签名（`集号:时长`），同签名不重复拉
  String _danmuReq = '';

  // ---------- 底栏左组互动数据（`#52-h②`）----------

  late int _likeCount = widget.likeCount;
  late int _commentCount = widget.commentCount;
  late int _favCount = widget.favCount;

  /// 本片是否已收藏。真源是 `FavStore`（后端 `data/fav.json`），
  /// 进页时读一次缓存；详情页那边收藏过就直接是 true。
  late bool _faved = FavStore.isFaved(widget.vodId);

  /// 自己发的弹幕要立刻上屏（往 `_danmu` 里插会重置飞行队列，见
  /// `DanmakuLayerState` 注释），所以这里持一个层的 key。
  final GlobalKey<DanmakuLayerState> _danmuKey =
      GlobalKey<DanmakuLayerState>();

  /// 自建会话时用的进度 / 时长出口（借用模式下这两个用不到，
  /// 会直接读详情页会话里的同名 notifier）。
  final ValueNotifier<Duration> _ownPos = ValueNotifier<Duration>(Duration.zero);
  final ValueNotifier<Duration> _ownDur = ValueNotifier<Duration>(Duration.zero);

  /// 当前线路。同一个源名可能命中多条（不同采集站），与后端取流规则保持一致：
  /// 同源名时后端取「集数最多」那条，这里也取最多，否则标签会和实际在播的线路错位。
  PlaySource? get _current {
    if (_source == null) return null;
    final hits = _sources.where((e) => e.matches(_source)).toList();
    if (hits.isEmpty) return null;
    hits.sort((a, b) => b.epCount.compareTo(a.epCount));
    return hits.first;
  }

  /// 是否复用详情页那一路会话（`ROADMAP.md` #65）
  bool get _shared => widget.session != null;

  /// 进度源：借用模式用会话那一个（详情页的弹幕层也挂在上面），否则用自建的
  ValueNotifier<Duration> get _posSrc => widget.session?.positionOut ?? _ownPos;
  ValueNotifier<Duration> get _durSrc => widget.session?.durationOut ?? _ownDur;

  /// 下一集预取的等待时间。头几秒 mpv 在抢带宽填缓冲，这时并行下载会把
  /// 正在播的这一集拖卡（和 `HLS_HEAD_RELAY` 改 2 那次同一个坑）。
  static const Duration nextWarmDelay = Duration(seconds: 8);

  /// 下一集预取几片。一片 4 秒，3 片覆盖 12 秒 —— mpv 打开 HLS 要先读第 1 片
  /// 拿流参数，2 片在慢源上撑不到第 3 片就绪（`PrefetchStore` 头注释的实测）。
  static const int nextWarmSegs = 3;

  /// 当前线路下的剧集列表（没有分组时为空）
  List<Episode> get _eps {
    if (_groups.isEmpty || _groupIndex >= _groups.length) return const [];
    return _groups[_groupIndex].episodes;
  }

  /// 是否还有下一集（决定九件里「下一集」是否置灰）
  bool get _hasNext {
    final e = _eps;
    return e.isNotEmpty && _epIndex + 1 < e.length;
  }

  /// 起播后预取**下一集**的开头几片（2026-11-07，剧集/动漫）。
  ///
  /// ## 为什么在这里做
  ///
  /// `PrefetchStore` 本来就只能「把一个 playlist 的开头 N 片下到本地」，
  /// 键是 playlist 地址。此前它只被详情页用来预取**当前集**，
  /// 于是「切下一集」这一步永远是从零开始 —— 跨境建连 + 首包 + 填缓冲，
  /// 用户体感就是卡一下。
  ///
  /// 播放页手里正好有 `_eps`（当前线路的完整剧集列表），下一集地址是现成的，
  /// 直接把同一套 `warm` 用上去：切集时 `playUrlFor` 自动命中本地 playlist，
  /// mpv 从 localhost 读 —— 播放器一行都不用改。
  ///
  /// ## 三个不做
  ///
  /// - **红果跳过**（`hg://`）：那边是整段 mp4 + AES，由 `HgPrefetch` 负责，
  ///   两套同时跑会互相抢带宽。
  /// - **不阻塞起播**：延迟 [nextWarmDelay] 才动手，头几秒让 mpv 先填满缓冲。
  /// - **切走就作废**：延迟期间用户换了集（`_epIndex` 变了）直接放弃，
  ///   否则会把「上一集的下一集」白下一遍。
  void _warmNext() {
    // 探测打点（2026-11-07）：把 `_hasNext` 这个 getter 展开成显式判断，
    // 顺便把状态打出来 —— 之前「预取完全不触发」查了很久，就是因为
    // 四层 getter 套下来看不出到底卡在哪一层（分组空壳 / 索引越界 / 集数为 0）。
    final eps = _eps;
    trace('nextpf.probe', 'groups=${_groups.length} gi=$_groupIndex '
        'eps=${eps.length} ep=$_epIndex');
    if (eps.isEmpty || _epIndex + 1 >= eps.length) return;
    // T133：下一集被激活门拦住 → 不预取、不暖。
    if (shouldBlockPrefetch(
        activated: License.activated, epIndex: _epIndex + 1)) {
      trace('lic.block.prefetch', 'where=page.warmNext ep=${_epIndex + 1}');
      return;
    }
    final next = eps[_epIndex + 1].url.trim();
    trace('nextpf.pick', 'ep=${_epIndex + 1} url=${next.length > 50 ? next.substring(0, 50) : next}');
    if (next.isEmpty || next.startsWith('hg://')) return;
    final at = _epIndex;
    unawaited(Future<void>.delayed(nextWarmDelay, () async {
      if (!mounted || _epIndex != at) return;
      try {
        final ok = await PrefetchStore.instance
            .warm(next, segs: nextWarmSegs, lowPrio: true);
        trace('prefetch.next', 'ep=${at + 1} ok=$ok');
      } catch (e) {
        trace('prefetch.next.err', 'ep=${at + 1} $e');
      }
    }));
  }

  /// 这条片子是否带「首页画面带」（横屏片才有）
  /// 播放器内部面板（选集/倍速/弹幕设置…）是否开着。
  ///
  /// 为什么父页要知道：那些面板留在 `VideoPlayerView` 自己的 Stack 里，
  /// 而「⛶ 全屏观看」胶囊挂在**本页**的 Stack 且排在 player 之后 ——
  /// 画在同层更靠上，于是面板一打开，胶囊就浮在面板顶上（2026-11-27 用户反馈）。
  bool _vPanelOpen = false;

  bool get hasBand =>
      widget.bandTop != null &&
      widget.bandHeight != null &&
      widget.bandHeight! > 0;

  /// 视频页 → 横屏全屏（页内转，不 pop）。
  bool get _popBlocked =>
      widget.windowed &&
      (_fs ||
          (_popIgnoreUntil != null && DateTime.now().isBefore(_popIgnoreUntil!)));

  /// [landscape] 由 `VideoPlayerView` 的 `onFullscreenEx` 传进来 ——
  /// 就是「屏幕上那颗『⛶ 全屏观看』画出来时用的同一个判据」。
  /// 传了就以它为准；没传才回头问 [_portraitSrc]。
  ///
  /// 2026-12-02 用户报「系列剧进来的横屏视频，全屏观看点了没反应」：
  /// 原来只有 `_portraitSrc` 一条路，而它在系列剧这条路径上拿不到 `vodVertical`
  /// （`_fillVertical` 在 `windowed` 下直接 return），兜底「竖屏」
  /// ⇒ 点下去进的是竖屏全屏，方向一动不动。
  void _enterFullscreen({bool? landscape}) {
    final bool pv = landscape != null ? !landscape : _portraitSrc;
    _fsLandscape = !pv;
    SystemChrome.setPreferredOrientations(pv
        ? const [DeviceOrientation.portraitUp]
        : const [
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    if (mounted) setState(() => _fs = true);
    trace('pp.windowed.fs',
        'enter portrait=$pv land=$_fsLandscape src=${landscape != null ? "caller" : "portraitSrc"}');
    // 2026-12-29（iOS 红果源 P0 问题④）：真机遇到 `land=true` 但系统一直没转横屏
    // （logical 仍 402x874），而此时胶囊和底栏已按全屏模式撤掉 —— 页面看起来就是
    // 「竖屏播放页少了全屏观看胶囊」的死态（重启才恢复）。这里加护栏：横屏请求后
    // 1s 看窗口宽高，没转就再请求一次；再过 1s 还没转就退回竖屏窗口态（胶囊回来）。
    if (!pv) {
      Future<void>.delayed(const Duration(milliseconds: 1000), () {
        if (!mounted || !_fs || !_fsLandscape) return;
        final Size? sz = MediaQuery.maybeSizeOf(context);
        if (sz != null && sz.width > sz.height) {
          trace('pp.windowed.fs.rotate.ok', '${sz.width.toInt()}x${sz.height.toInt()}');
          return;
        }
        trace('pp.windowed.fs.rotate.fail',
            'still=${sz?.width.toInt()}x${sz?.height.toInt()} retry');
        SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
        Future<void>.delayed(const Duration(milliseconds: 1200), () {
          if (!mounted || !_fs || !_fsLandscape) return;
          final Size? sz2 = MediaQuery.maybeSizeOf(context);
          if (sz2 != null && sz2.width > sz2.height) {
            trace('pp.windowed.fs.rotate.ok', '${sz2.width.toInt()}x${sz2.height.toInt()}');
            return;
          }
          trace('pp.windowed.fs.rotate.giveup',
              'still=${sz2?.width.toInt()}x${sz2?.height.toInt()} → exit fs');
          _exitFullscreen();
        });
      });
    }
  }

  /// 横屏 → 回视频页（竖屏窗口）。
  void _exitFullscreen() {
    SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.portraitUp,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _popIgnoreUntil = DateTime.now().add(const Duration(milliseconds: 600));
    _popIgnoreTimer?.cancel();
    _popIgnoreTimer = Timer(const Duration(milliseconds: 620), () {
      if (mounted) setState(() {});
    });
    _fsLandscape = false;
    if (mounted) setState(() => _fs = false);
    trace('pp.windowed.fs', 'exit');
  }

  /// 是否还有上一集（只给短剧竖滑用）
  bool get _hasPrev {
    final e = _eps;
    return e.isNotEmpty && _epIndex > 0;
  }

  @override
  /// 尺寸未知时先不锁方向；等 `videoparams` 到了按片源补锁一次。
  void _lockWhenSized() {
    final s = widget.session;
    if (s == null) return;
    void tryLock() {
      if (!mounted) return;
      final Size? sz = s.videoSize as Size?;
      if (sz == null || sz.width <= 0 || sz.height <= 0) return;
      s.removeListener(tryLock);
      SystemChrome.setPreferredOrientations(s.isPortraitVideo
          ? const [DeviceOrientation.portraitUp]
          : const [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]);
    }

    s.addListener(tryLock);
    tryLock();
  }

  /// 本页打开那一刻的播放源（内部字段，2026-12-08 修「切源瞬间串源」）。
  /// 只用来给落盘的观看记录盖章，不参与任何判断、不进任何展示。
  late final String _histSrc;

  /// T99-R1：把「会话当前 url」立为集号的唯一真相源。
  ///
  /// 为什么必须有：首页内联播放会把**同一个会话**换到下一集（`s.openUrl`），
  /// 但本页的 `_epIndex` 是 `late` 字段、只在 init 时赋过一次（见 338 行注释），
  /// 两边于是各记一套集号。本页收到 tail 时按自己的旧集号 +1 ⇒ 打开的是
  /// **刚播完的那一集** ⇒ 循环。
  void _bindEpSync() {
    final s = widget.session;
    if (s == null) return;
    s.removeListener(_syncEpFromSession);
    s.addListener(_syncEpFromSession);
    _syncEpFromSession();
  }

  void _syncEpFromSession() {
    final s = widget.session;
    if (s == null || s.disposed || !mounted) return;
    final String u = s.url.trim();
    if (u.isEmpty) return;
    final eps = _eps;
    if (eps.isEmpty) return;
    final int idx = eps.indexWhere((e) => e.url.trim() == u);
    if (idx < 0 || idx == _epIndex) return;
    trace('page.ep.sync', 'from=$_epIndex to=$idx reason=session.url');
    setState(() {
      _epIndex = idx;
      _epTitle = eps[idx].title;
      _url = u;
    });
  }

  void initState() {
    super.initState();
    // 2026-12-30：告诉首页「视频页/全屏盖在上面了」—— 首页那路会话停手
    // （不再后台自动续播、不再抢待机槽暖「下一部剧」）。见 PlaybackCover。
    PlaybackCover.enter();
    // 盖章用（不改任何行为）：切源后旧会话落盘时靠它回到自己的桶。
    // T91：宿主显式给了 [PlayerPage.histSrc] 就用它（`/panplay` 走这条），
    // 否则仍认当前源 —— 业务链上的调用方一个都没变。
    _histSrc = widget.histSrc ?? SourceStore.current;
    // 探针（第十轮）：视频页 mount 锚点。冻结若落在这里，`/timing` 里能看到
    // `pp.mount` 与心跳缺口/原生采样在同一时刻。
    Probe.route = 'player';
    Probe.mark('pp.mount', 'vod=${widget.vodId} ep=${widget.epIndex}');
    unawaited(Probe.arm('pp.mount', ms: 6000));
    WidgetsBinding.instance.addObserver(this);
    _epAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 200),
      // 本机 animator_duration_scale=0 会把时长压成 5% —— 转场自己按真实时长播。
      animationBehavior: AnimationBehavior.preserve,
    )..addListener(_onEpAnimTick);
    _source = widget.source;
    _entryPos = widget.startAt;
    _danmu = widget.danmaku;
    // 线路列表**本地优先**（`ROADMAP.md` #52-e）：详情页给了 groups 就先映射出
    // 可切换线路，让「播放源」立刻可点；网络补拉只做补齐，不再是从零开始。
    _sources = _sourcesFromGroups(_groups, _epIndex);
    _durSrc.addListener(_onDurChanged);
    // 进播放页就转横屏 + 沉浸式（河豚同款）；离开时由 VideoPlayerView.dispose 还原。
    // 自动触发的全屏例外：允许竖屏，否则窗口锁死横屏，详情页收不到「已转竖」，
    // 用户把手机转回来时页面卡在全屏出不去。
    if (widget.windowed) {
      // 视频页形态：竖屏窗口，不跟片源转。全屏键由 `_enterLandscape()` 处理。
      SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]);
      trace('pp.orient.windowed', 'portrait, no lock');
    } else if (widget.allowPortrait) {
      SystemChrome.setPreferredOrientations(const <DeviceOrientation>[]);
    } else if (widget.startLandscape && !widget.honguoBar) {
      // ⚠️ 加了 `&& !widget.honguoBar`（2026-11-21）：
      // `startLandscape` 是上一页按「封面截图像不像横的」推出来的
      // （`_contentLandscape` 截首帧数黑边），而红果服务端直接标了画幅
      // （`video_list[].vertical` → detail 的 `vertical`）。两者冲突时
      // 以服务端为准 —— 否则竖屏片源被锁成横屏窗口，左右各留一条大黑边
      // （360×640 的源在 2712×1220 窗口里就是这个效果）。
      // 带 `honguoBar` 的一律交给下面那条「全屏方向跟片源走」。
      // 2026-11-21 用户：「首页横屏短剧点全屏，手机竖着拿会横一下立刻变竖屏，
      // 还从头开始播」+「只要点全屏就该横屏，不管手机怎么拿」。
      //
      // 病根就是下面这行 `_unlockOrientationSoon()`：锁横屏 600ms 后又解锁，
      // 手机竖着拿 ⇒ 系统立刻转回竖屏 ⇒ 用户看到「横屏闪一下变竖屏」；
      // 而转屏会重建 surface，播放位置被打回 0 ⇒「从头开始播」。
      //
      // 改成**锁死不释放**：点全屏就横屏，手机怎么拿都不动。
      // 代价是「手机横过再竖起来自动恢复竖屏」做不到 —— 锁定时系统不上报
      // 物理方向，要读重力得加传感器通道，那是另一件事。
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
      ]);
      trace('pp.orient.lockhard', 'landscape, no unlock');
    } else if (widget.honguoBar) {
      // 2026-11-26 真机复现后修：这一段原来用 `return;` 收尾，而它是 **initState**
      // 里的分支 —— `return` 直接把整个 initState 掐断，后面那一大段全都不跑：
      //   会话接线（`_url = session.url`）、`_loading = false`、`_loadSources`、
      //   `_load`、`_loadGroups`、`_warmNext`、`_fillVertical`。
      // 命中条件很常见：首页那一路已经在播（`session.videoSize` 已到货）时点
      // 「全屏观看」/单击画面，① 立刻命中 ⇒ 屏幕永远停在「正在准备播放…」，
      // 底下会话却照常出帧（`player.firstframe 1920x1080`）—— 这就是
      // 「横屏转了、画面不出帧」的真因，与纹理/surface 无关。
      // 改成带标签的 block + `break`：只跳出「选方向」这一段。
      orient: {
      // 2026-11-20 用户：「不管竖版还是横版，都显示的是竖版全屏」——
      // 原来这里给空列表（跟随设备），手机横着时竖版片源会被塞进横屏窗口，
      // 左右各留一大条黑边；横版片源反过来又只能占中间一条。
      // 规则改成**全屏方向跟片源走**：
      //   竖版片源 → 竖屏全屏（铺满整屏）；横版片源 → 横屏全屏。
      // 尺寸未知时不锁（跟随设备），等 `videoparams` 到了由
      // `_lockToVideoAspect()` 补一次 —— 否则横版剧会被 hg:// 的默认判据
      // 当成竖版锁死，用户看到的就是「横版也竖着全屏」。
      // ① 已经有实测尺寸就以实测为准（声明的画幅可能不可靠，见
      //    `VideoPlayerView._portraitVideo` 的注释：实测到过 `vertical=true`
      //    却被报成 640x360 的反例）。
      final Size? sz0 = widget.session?.videoSize as Size?;
      if (sz0 != null && sz0.width > 0 && sz0.height > 0) {
        final bool pv = sz0.height >= sz0.width;
        SystemChrome.setPreferredOrientations(pv
            ? const [DeviceOrientation.portraitUp]
            : const [
                DeviceOrientation.landscapeLeft,
                DeviceOrientation.landscapeRight,
              ]);
        trace('pp.orient.measured', 'size=${sz0.width.toInt()}x${sz0.height.toInt()} portrait=$pv');
        break orient;
      }
      // ② 服务端已声明画幅 —— 用，不等首帧（红果就是这么干的）。
      final bool? vv = widget.vodVertical;
      if (vv != null) {
        SystemChrome.setPreferredOrientations(vv
            ? const [DeviceOrientation.portraitUp]
            : const [
                DeviceOrientation.landscapeLeft,
                DeviceOrientation.landscapeRight,
              ]);
        trace('pp.orient.vod', 'vertical=$vv');
        break orient;
      }
      // ② 没声明就等片源尺寸（`_lockWhenSized`）
      final Size? sz = widget.session?.videoSize as Size?;
      final bool known = sz != null && sz.width > 0 && sz.height > 0;
      if (!known) {
        // 2026-11-22 用户：「竖屏视频全屏被改成了横屏」。原来这里是空列表
        // （跟随设备）—— 手机横着拿进来，竖屏片源就先被塞进横屏窗口，等
        // `videoparams`/`_fillVertical` 回来才纠正；两者任一失败（弱网、接口 4xx）
        // 就**永久停在横屏**。红果竖屏短剧是绝对主流，未知时按竖屏兜底，
        // 真横版片源仍由 `_lockWhenSized` / `_fillVertical` 转过去。
        SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.portraitUp,
        ]);
        trace('pp.orient.unknown', 'portrait fallback');
        _lockWhenSized();
      } else {
        SystemChrome.setPreferredOrientations(widget.session!.isPortraitVideo
            ? const [DeviceOrientation.portraitUp]
            : const [
                DeviceOrientation.landscapeLeft,
                DeviceOrientation.landscapeRight,
              ]);
      }
      }  // end orient
    } else if (widget.session?.isPortraitVideo ??
        (widget.source ?? '').startsWith('hg://')) {
      // 首页「全屏观看」进来的（`honguoBar`）一律保持竖屏：
      // 红果那一路片源解码尺寸是 1080×1924（竖），锁横屏只会把画面缩到中间，
      // 用户 20:10 截图就是这个形态。
      // 竖屏短剧（红果 9:16）：本页**不能**锁横屏。原来一律 landscape，
      // 从「继续观看 / 播放历史」点进竖屏短剧时会先转成横屏再播，
      // 画面居中缩在中间（2026-11-13 用户报「全屏后是横屏」的另一半）。
      // 判据与全屏按钮同一份：`PlaybackSession.isPortraitVideo`（RULES C4）。
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
    } else if (_histSrc == SourceStore.hy) {
      // 2026-12-27：黄果（hy）**服务端不给画幅** —— OrientStore 只认红果 id
      //（实测 `orient.ensure asked=1 got=0`），hy 的 detail 也没有 `vertical`。
      // 从「我的-历史」直接进播放页时 `session` 是页内自建的（widget.session
      // 为 null）、`source` 也没传 → 原来落到最后那个 else，**一律锁横屏**，
      // 竖屏剧被塞进横屏窗口（截图 2712×1220，画面 720×1280）。
      // 先按竖屏兜底（黄果短剧/漫剧竖屏是主流），首帧实测尺寸到了由
      // [_lockByMeasuredSize] 自动纠正横/竖。
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
      trace('pp.orient.hy.fallback', 'portrait, wait measured');
    } else {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }
    if (!widget.windowed) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      // 上面两个调用是异步的，Android 11 上第一次设完常被系统把状态栏又拉回来
      //（实测全屏页顶部还挂着状态栏、画面被挤下去一点）→ 转屏稳定后再补一次
      Future<void>.delayed(const Duration(milliseconds: 420), () {
        if (!mounted) return;
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      });
    } else {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    if (_shared) {
      // 会话模式：流已经在放（详情页小窗那一路），**不要**再取一次流，
      // 也不要再建解码器 —— 只补线路列表给换线入口用。
      _url = widget.session!.url;
      // T99-R1（2026-12-12 黑屏）：**集号跟着会话走**。
      //
      // 现场（b133，01:44:21）：首页把这路会话切到第 2 集（url `/2`）后，
      // 本页 `_epIndex` 还停在 0 —— 于是本页收到「播完」时算出的「下一集」
      // 就是第 2 集，`openUrl` 又把刚播完那集从 0 秒打开一遍，
      // 接着 resume 到 156 秒 → 再播完 → 再打开同一集，死循环 + 黑屏。
      // 集号有三个副本（首页 `_epOf` / 本页 `_epIndex` / 会话 `url`），
      // 这里把「会话 url」立为唯一真相源：对不上就按它纠正。
      _bindEpSync();
      _loading = false;
      // 2026-11-29 二轮：这一段（首屏五个请求 + 布局）里 mpv 可能抖一下
      // `playing`，UI 就会闪播放键/缓冲圈。静默窗盖住整段首屏。
      widget.session!.quietFor(const Duration(milliseconds: 2500));
      trace('pp.quiet', 'mount 2500ms');
      _loadSources();
    } else {
      _load();
    }
    // 选集分组 / 弹幕：详情页没给就自己补（给了就别重复请求）
    //
    // 判据不能只看 `isEmpty`：详情页传过来的可能是「有壳没集」的分组
    // （见 `_loadGroups` 里那段注释），那种也得重新拉一次。
    if (_groups.isEmpty || _groups.every((g) => g.episodes.isEmpty)) {
      _loadGroups();
    }
    if (_danmu.isEmpty) _loadDanmu();
    // 标签：首页/历史直接进本页时不走 _loadGroups，_infoTags 一直空（2026-12-18 修）
    _fillTags();
    // 共享会话（详情页小窗那一路）**不走 `_load`**，上面 else 分支进不来 ——
    // 但剧集/动漫全是从详情页点卡片直接起播的，所以这条才是主路径。
    // 不在这里补一刀，下一集预取在实际使用里等于没接。
    _warmNext();
    // 首页/剧场列表接口不带画幅（只有详情带 `vertical`），这里补一次。
    _fillVertical();
  }

  /// 补一次「这片源是竖的还是横的」（红果 `video_list[].vertical`）。
  ///
  /// 从详情页进来时 `vodVertical` 已经有值，不发这次请求。
  /// 列表页进来时是 null —— 补到之后就按它重锁一次方向，否则窗口会停在
  /// 系统当前方向上，竖屏片源被塞进横屏窗口，左右各一条大黑边。
  Future<void> _fillVertical() async {
    // 视频页形态固定竖屏窗口，方向只由「点全屏键」决定 ——
    // 这里再按片源重锁一次，就会出现「刚进视频页立刻被转成横屏」（2026-11-26 实测）。
    if (widget.windowed) return;
    if (widget.vodVertical != null) return;
    // ⓿ 2026-11-26 实测尺寸优先（和 initState 里 honguoBar 分支 ① 同一优先级）。
    // 会话已经出过帧 ⇒ `videoSize` 是硬事实，而 `OrientStore` / 接口的 `vertical`
    // 只是**声明**，两者冲突时按实测走。
    // 真机复现（修完 initState 的早退之后冒出来的第二个坑）：黄果漫剧
    // id=13781 实测 1920x1080，OrientStore 却说 `vertical=true`；
    // initState 按实测锁了横屏，`_fillVertical` 紧接着把它翻回竖屏 ——
    // 用户看到的就是「横屏剧全屏后竖着播，上下两条大黑边」。
    final Size? measured = widget.session?.videoSize as Size?;
    if (measured != null && measured.width > 0 && measured.height > 0) {
      final bool pv = measured.height >= measured.width;
      SystemChrome.setPreferredOrientations(pv
          ? const [DeviceOrientation.portraitUp]
          : const [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]);
      trace('pp.orient.fill.measured',
          'size=${measured.width.toInt()}x${measured.height.toInt()} portrait=$pv');
      return;
    }
    // 2026-12-27：黄果（hy）不走下面这套 —— OrientStore 只收录红果 id
    //（实测 `orient.ensure asked=1 got=0`）、hy 的 detail 也不带 vertical。
    // 直接等首帧实测尺寸来锁方向（[_lockByMeasuredSize]）。
    if (_histSrc == SourceStore.hy) {
      if (!mounted) return;
      trace('pp.orient.hy.wait', 'skip store/detail, wait measured');
      _lockByMeasuredSize();
      return;
    }
    // ① OrientStore：首页/剧场点进来时已经在列表页问过服务端，这里是内存命中（0ms）。
    // ② 没命中才去问一次（批量接口，比 detail 轻），拿到就锁方向。
    // ③ 还是不知道（混排 / 服务端还没补出来）就退回 detail —— 那是老路径。
    bool? known = OrientStore.of(widget.vodId);
    if (known == null) {
      await OrientStore.ensure(<int>[widget.vodId]);
      known = OrientStore.of(widget.vodId);
    }
    if (known != null) {
      if (!mounted) return;
      SystemChrome.setPreferredOrientations(known
          ? const [DeviceOrientation.portraitUp]
          : const [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]);
      trace('pp.orient.store', 'vertical=$known');
      return;
    }
    try {
      final d = await Api.get('/api/j/detail', {'id': '${widget.vodId}'});
      final v = (d is Map) ? d['vertical'] : null;
      if (!mounted) return;
      if (v is bool) {
        SystemChrome.setPreferredOrientations(v
            ? const [DeviceOrientation.portraitUp]
            : const [
                DeviceOrientation.landscapeLeft,
                DeviceOrientation.landscapeRight,
              ]);
        trace('pp.orient.late', 'vertical=$v');
        return;
      }
    } catch (e) {
      trace('pp.orient.late.err', '$e');
    }
    // 2026-12-27：服务端没有画幅（黄果 hy 不声明 vertical）→ 等首帧实测尺寸
    // 到了再锁方向。原来这里直接 return，方向停在 initState 的兜底（横屏锁死）。
    if (mounted) {
      trace('pp.orient.unknown', 'no vertical, wait measured');
      _lockByMeasuredSize();
    }
  }

  /// 2026-12-27：等页内自建会话的首帧尺寸，按实测宽高锁方向（黄果无服务端画幅）。
  ///
  /// 200ms 轮询 `_playerKey.currentState?.session?.videoSize`（与
  /// `_buildEpNeighborPreview` 取会话同一条路）；最多等 20 秒，等不到就保持兜底。
  Timer? _measuredWatch;

  void _lockByMeasuredSize() {
    _measuredWatch?.cancel();
    var tries = 0;
    _measuredWatch = Timer.periodic(const Duration(milliseconds: 200), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      final Size? sz = _playerKey.currentState?.session?.videoSize as Size?;
      if (sz != null && sz.width > 0 && sz.height > 0) {
        t.cancel();
        final bool pv = sz.height >= sz.width;
        SystemChrome.setPreferredOrientations(pv
            ? const [DeviceOrientation.portraitUp]
            : const [
                DeviceOrientation.landscapeLeft,
                DeviceOrientation.landscapeRight,
              ]);
        trace('pp.orient.measured.late',
            'size=${sz.width.toInt()}x${sz.height.toInt()} portrait=$pv');
        return;
      }
      if (++tries > 100) t.cancel();
    });
  }

  @override
  void dispose() {
    // 2026-12-30：视频页退出，把首页的「盖住」计数还回去（与 initState 的 enter 配对）。
    PlaybackCover.exit();
    // 探针（第十轮）：视频页卸载锚点 + 退出后的采样窗（冻结常常落在这一下）。
    Probe.mark('pp.dispose.begin');
    unawaited(Probe.arm('pp.dispose', ms: 8000));
    Probe.route = 'feed';
    WidgetsBinding.instance.removeObserver(this);
    _portraitGate?.complete();
    // 双实例：预载那路和接手的那路都由本页持有并回收
    _dropPreloaded();
    try {
      _adopted?.dispose();
    } catch (_) {}
    _orientWatch?.cancel();
    _measuredWatch?.cancel();
    _orientUnlock?.cancel();
    // 2026-11-22：竖屏模式（首页/竖屏全屏）退出时把方向锁回竖屏。
    // 原来只靠 VideoPlayerView.dispose 里的 `restoreOrientationOnExit`，
    // 详情页兜底那条路是 false —— 退出来没人管方向，手机横着拿就
    // 一路横屏回首页，用户看到的是「竖屏视频被改成了横屏」。
    //
    // 2026-12-03：判断条件从「honguoBar 或竖屏片源」放宽成
    // **`restoreOrientationOnExit` 本身**。原因：网盘通道从 `pan_page` push
    // 进来的播放页既不是 honguoBar、也没有 vodVertical（片源是 16:9 横屏），
    // 于是退出后方向没人管 —— 真机实测退出网盘播放页后 `/state` 仍是 904x406，
    // 整页残留横屏。这条路径和「离线页 / 继续观看」是同一类：**页面自己拥有方向**。
    // 详情页那条路传的是 `restoreOrientationOnExit: false`（它自己管方向），
    // 不会被这个条件误伤。
    if (widget.restoreOrientationOnExit) {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
      trace('pp.orient.exit.portrait',
          'honguoBar=${widget.honguoBar} vertical=${widget.vodVertical}');
    }
    // 2026-11-29 二轮：退出这一段（方向回锁 + 页面销毁 + 首页重新挂画面）
    // mpv 同样会抖，静默窗直接交给会话，首页那边接着用。
    widget.session?.quietFor(const Duration(milliseconds: 1600));
    trace('pp.quiet', 'exit 1600ms');
    _popIgnoreTimer?.cancel();
    _durSrc.removeListener(_onDurChanged);
    // T99-R1：会话监听必须摘干净，否则本页销毁后仍被会话回调（setState after dispose）。
    widget.session?.removeListener(_syncEpFromSession);
    // 提示通道（2026-12-08）：浮层归本页所有，销毁时必须摘干净，
    // 否则会挂在 Navigator 的 Overlay 上变成幽灵。
    _hintTimer?.cancel();
    _hintTimer = null;
    _hintEntry?.remove();
    _hintEntry = null;
    _ownPos.dispose();
    _ownDur.dispose();
    _epAnim.dispose();
    _epOffset.dispose();
    super.dispose();
  }

  /// 等转回竖屏用的闸：`didChangeMetrics` 事件驱动（见 `_waitPortrait`）。
  Completer<void>? _portraitGate;

  /// 2026-12-29（龙哥）：全屏横屏下弹激活窗口会挡住输入框 → 先把全屏退掉、
  /// 转回竖屏窗口态，再让 `ensurePlayAllowed` 去弹激活弹层（弹完停在竖屏窗口）。
  Future<bool> _gatePlay(int epIndex) async {
    // 2026-12-29 龙哥：横屏全屏切集退回竖屏的根因在这里 —— 原来只看
    // `_fs && _fsLandscape` 就无条件退全屏，已激活 / 前 5 集免费的集也照退。
    // 改成只有**真要弹激活弹层**（shouldBlockPlay 为 true）才先退全屏、等竖屏
    // 再弹；不拦的集直接放行，横屏全屏原样保持（自动下一集/选集/竖滑都走这里）。
    final bool blocked =
        shouldBlockPlay(activated: License.activated, epIndex: epIndex);
    if (_fs && _fsLandscape && blocked) {
      trace('lic.gate.exitfs', 'ep=$epIndex');
      _exitFullscreen();
      // 已是竖屏会立刻返回；手势路径已提前退过全屏的，这里只剩等旋转的尾巴。
      await _waitPortrait();
    }
    if (!mounted) return false;
    return ensurePlayAllowed(context, epIndex);
  }

  /// 等系统把屏幕转回竖屏：`didChangeMetrics` 一响、`_checkPortraitGate` 就放行
  /// （旋转完成的那一帧立刻弹层，不再 50ms 轮询一遍）；600ms 只是兜底上限 ——
  /// 转不过来（被系统钉住）也照样弹，弹层会按当时宽度布局、转完自动重排。
  Future<void> _waitPortrait() async {
    if (!mounted) return;
    final Size? now = MediaQuery.maybeSizeOf(context);
    if (now != null && now.height >= now.width) return;
    final Completer<void> c = Completer<void>();
    _portraitGate?.complete();
    _portraitGate = c;
    await c.future.timeout(const Duration(milliseconds: 600), onTimeout: () {});
    if (identical(_portraitGate, c)) _portraitGate = null;
  }

  void _checkPortraitGate() {
    final Completer<void>? c = _portraitGate;
    if (c == null || c.isCompleted || !mounted) return;
    final Size? sz = MediaQuery.maybeSizeOf(context);
    if (sz != null && sz.height >= sz.width) c.complete();
  }

  Future<void> _load() async {
    trace('play.load.start', 'id=${widget.vodId} ep=$_epIndex');
    // ── 本地授权门禁（2026-11-26）─────────────────────────────────
    // 前 5 集免费；第 6 集起要激活码。T133：判定收口到纯函数
    // `shouldBlockPlay`，页面只调 `ensurePlayAllowed` 弹激活页。
    if (!await _gatePlay(_epIndex)) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '第 ${_epIndex + 1} 集需要激活后观看';
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    final bool offline = (widget.localUrl ?? '').isNotEmpty;
    try {
      String? url = offline ? widget.localUrl : null;
      if (!offline) {
        final data = await Api.get('/api/j/play', {
          'id': '${widget.vodId}',
          'ep': '$_epIndex',
          if (_source != null && _source!.isNotEmpty) 'source': _source!,
        });
        trace('play.api.done');
        url = (data as Map<String, dynamic>)['url'] as String?;
      } else {
        trace('play.offline', 'local=$url');
      }
      if (url == null || url.isEmpty) {
        throw ApiException('该集暂无可用播放地址');
      }
      // 起播点优先级：详情页带过来的实时进度 > 历史记录（同片同集，跨线路也对得上）
      final pending = _entryPos;
      _entryPos = null;
      Duration? pos = pending;
      if (pos == null) {
        // 带片名进去：不同线路给同一部剧发的是不同 gid，只按 id 找会断链。
        final h = await HistoryStore.find(widget.vodId, _epIndex, _source,
            name: widget.title);
        pos = (h != null && h.positionMs >= 3000 && !h.finished)
            ? Duration(milliseconds: h.positionMs)
            : null;
      }
      // 试看（游客 / 普通用户）**只能从头播**（2026-11-01 用户要求）：
      // 详情页带过来的进度、历史续播点一律忽略。否则用户上次看到 40 分钟，
      // 这次点进来直接 seek 到 40 分钟 —— 试看就变成"跳过前 40 分钟"。
      //
      // 2026-11-16：只在服务端还开着付费墙（`AppSession.paywall`）时才限制。
      // 龙哥已拍板先免费开放，此时非会员也能正常续播。
      if (!AppSession.member && AppSession.paywall) {
        pos = null;
        trace('play.trial', 'force from 0 (paywall on, member=false)');
      }
      if (!mounted) return;
      setState(() {
        _url = url;
        _startAt = pos;
        _loading = false;
      });
      // 线路列表是锦上添花，取失败/慢不该拖住播放；离线播放则完全不拉
      if (!offline) _loadSources();
      _warmNext();
      // 首集起来后就把下一集预载上（双实例），这样片尾切换是 6~10ms
      _schedulePreload();
    } catch (e) {
      if (!mounted) return;
      // W2 闸门：login_required 时从 ApiException.detail 里取 need（login/member）。
      // 服务端文案已在 message 里（「登录后免费看前 5 集…」/「开通会员看全集」）。
      final gate = e is ApiException && e.code == 'login_required';
      final need = gate
          ? (RegExp(r'need=(\w+)').firstMatch(e.detail ?? '')?.group(1) ?? 'login')
          : null;
      setState(() {
        _error = Api.friendly(e);
        _gateNeed = need;
        _loading = false;
      });
      // 2026-12-03 阶段 2 步骤 8（龙哥修正 ③：兜底点在这里，不在 detail_page）：
      // 红果下架（`gone`）→ 自动跳「网盘搜索同名」。一次进播只兜底一次
      //（_fellBackPan 防切集循环跳）。离线/网盘路径（offline）不适用。
      if (!offline &&
          !_fellBackPan &&
          e is ApiException &&
          (e.code == 'gone' || e.message.contains('下架'))) {
        _fellBackPan = true;
        trace('play.fallback.pan', 'id=${widget.vodId} title=${widget.title}');
        await Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => SearchPageV2(
            initialQuery: widget.title,
            autoSearch: true,
          ),
        ));
      }
    }
  }

  /// 下架兜底只触发一次的闸（步骤 8）。
  bool _fellBackPan = false;

  /// 从详情页带过来的分组直接映射出线路列表（`ROADMAP.md` #52-e）。
  ///
  /// 详情页已经把 `groups`（含每条线路的集数）经 [PlayerPage.episodeGroups]
  /// 传进来了，九件里「播放源」能不能点**不该**取决于一次额外网络请求 ——
  /// `/api/j/play/sources` 在服务端回源失败时返回的是 `200 + sources: []`
  /// （`build_play_sources` 内部吞掉异常），前端拿不到任何错误信号，
  /// `hasSource = sources.length > 1` 就算成 false，按钮禁灰且**没有重试入口**。
  ///
  /// `sid` 必须与后端同构（`源名|线路名`），否则 `PlaySource.matches()`
  /// 认不出「当前线路」，面板里会一条选中项都没有。
  List<PlaySource> _sourcesFromGroups(List<EpisodeGroup> groups, int epIndex) {
    return groups
        .map((g) => PlaySource(
              source: g.source,
              sourceCn: g.sourceCn,
              hasAd: g.hasAd,
              sid: '${g.source}|${g.sourceCn}',
              epCount: g.episodes.length,
              hasEp: epIndex < g.episodes.length,
            ))
        .toList();
  }

  /// 拉可切换线路（后端 sources 端点，已带缓存）
  Future<void> _loadSources() async {
    try {
      final data = await Api.get('/api/j/play/sources', {
        'id': '${widget.vodId}',
        'ep': '$_epIndex',
      });
      final m = data as Map<String, dynamic>;
      final list = (m['sources'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => PlaySource.fromJson(e.cast<String, dynamic>()))
          .toList();
      if (!mounted) return;
      // 网络结果**只增不清**（`ROADMAP.md` #52-e）：服务端回源失败时这里拿到的是
      // `200 + sources: []`，直接覆盖会把 `initState` 本地映射好的线路清光，
      // 「播放源」又退回禁灰，而且用户没有任何重试入口。
      if (list.isEmpty && _sources.isNotEmpty) return;
      // 2026-11-20 修「清晰度只有 720P」真正的原因：服务端 `/api/j/play/sources`
      // 对红果只报一条 `hongguo`（它按采集站线路算，红果是单线路），
      // 而详情里的清晰度是**三条线路**（红果 1080P/720P/480P）。
      // 这里原来只挡「空」，于是本地那三条被一条 `hongguo` 覆盖 —— 面板只剩一档。
      // 规则扩到条数：网络结果比本地少就整体忽略（和「只增不清」同义）。
      if (list.length < _sources.length) return;
      setState(() {
        _sources = list;
        // 后端认的当前线路优先（详情页没传 source 时也能对上）
        final cur = m['current'] as String?;
        if (_source == null || _source!.isEmpty) {
          if (cur != null) _source = cur;
        } else {
          // 详情页带进来的是光秃秃的源名，这里换成唯一 id：
          // 否则「高清·天堂 / 高清·本站」同为 ffm3u8 时两条都会显示「当前」。
          // hit 为 null 说明这条线路已经从源站消失了（历史记录里存的老线路很常见），
          // 这时要退回到后端实际在播的那条，否则「当前」标记会凭空消失，
          // 用户看到一列没有任何选中项的线路，不知道自己正在播哪条。
          final hit = _sources.where((e) => e.matches(_source)).firstOrNull;
          _source = hit?.key ?? cur;
        }
      });
    } catch (e) {
      debugPrint('[player] load sources failed: $e');
    }
  }

  /// 补拉全集分组（只有详情页没传时才走这里）。
  ///
  /// `/api/j/detail` 冷请求中位 0.42s，慢但**不该拖住播放** ——
  /// 所以是 fire-and-forget；回来之前选集按钮是灰的（`episodeGroups.isEmpty`）。
  Future<void> _loadGroups() async {
    try {
      final data = await Api.get('/api/j/detail', {'id': '${widget.vodId}'});
      final d = VodDetail.fromJson(data as Map<String, dynamic>);
      if (!mounted) return;
      // 只有「平铺 episodes」没有 groups 时合成一个匿名分组，否则选集面板永远空着
      // （与详情页 `_urlOf` 的兜底保持一致）。
      //
      // 2026-11-07 实测：`/api/j/detail?id=1629132` 返回 **6 个分组但每个 groups[i]
      // 的 episodes 都是 0 集**，真正的集在平铺 `episodes`（29 集）里。
      // 原来按 `d.groups.isNotEmpty` 判断，会选中 6 个空壳分组 ——
      // 结果是「选集面板空白 + 下一集预取拿不到地址」两个症状一起出现。
      // 判据改成「任意分组有集才算有分组」。
      final hasAnyEp = d.groups.any((g) => g.episodes.isNotEmpty);
      final gs = hasAnyEp
          ? d.groups
          : (d.episodes.isEmpty
              ? const <EpisodeGroup>[]
              : [EpisodeGroup(source: '', sourceCn: '', episodes: d.episodes)]);
      final String dBrief = d.brief.trim();
      final List<String> rawTags = <String>[];
      final String dSeason = '${d.raw['season'] ?? ''}'.trim();
      if (dSeason.isNotEmpty) rawTags.add(dSeason);
      final Object? dRawTags = d.raw['tags'];
      if (dRawTags is List) {
        for (final Object? e in dRawTags) {
          final String t = e == null ? '' : '$e'.trim();
          if (t.isNotEmpty) rawTags.add(t);
        }
      }
      final List<String> uniqTags = <String>[];
      final Set<String> seenTags = <String>{};
      for (final t in rawTags) {
        if (seenTags.add(t)) uniqTags.add(t);
      }
      setState(() {
        _groups = gs;
        if (dBrief.isNotEmpty) _infoBrief = dBrief;
        if (uniqTags.isNotEmpty) _infoTags = uniqTags.take(4).toList();
        // 2026-11-20 修「清晰度只有 720P 一项」：
        // 首页 / 播放历史进来时 `episodeGroups` 是空或少线路的，`initState`
        // 那次 `_sources` 就只有一条（默认档）；红果的 1080P/720P/480P 是**服务端
        // 拆成的三条线路**（compat `groups`），详情一到就得重建线路表，
        // 否则「清晰度」面板永远只有进来时那一档。
        if (gs.length > _sources.length) {
          _sources = _sourcesFromGroups(gs, _epIndex);
          if (_source == null || _source!.isEmpty) {
            _source = _groupIndex < gs.length ? gs[_groupIndex].source : gs[0].source;
          }
        }
        // 短剧判定以详情为准：从播放历史直接进来时外面不知道分类。
        // 2026-12-30 龙哥报「历史进去有的竖滑换集、有的变音量」：
        // 这里原来比的是构造入参 `widget.episodeGroups`（历史入口为空），
        // 只剩 `shortDramaOf(raw)` 一条路 —— 红果不少数据 cate/clazz 判不出短剧，
        // `_short` 就停在 false，竖滑被分到亮度/音量。改成看本页刚拿到的 `_groups`：
        // 只要有集列表，这一页就是短剧，竖滑必须解释成换集。
        if (!_short) {
          _short = shortDramaOf(d.raw) || _groups.isNotEmpty;
        }
        // 详情页没带进来（播放历史直接进本页）时，顺手把 stats 也填上：
        // 这趟请求本来就要打，`stats` 是同一份返回里的字段，零额外代价。
        if (_likeCount == 0) _likeCount = d.likeCount;
        if (_commentCount == 0) _commentCount = d.commentCount;
        if (_favCount == 0) _favCount = d.favCount;
        if (_groups.isNotEmpty) {
          if (_groupIndex < 0 || _groupIndex >= _groups.length) {
            _groupIndex = 0;
          }
          if (_epIndex >= _eps.length) _epIndex = 0;
          final t = _eps.isEmpty ? '' : _eps[_epIndex].title;
          if (t.isNotEmpty) _epTitle = t;
        }
      });
      trace('nextpf.groups', 'n=${_groups.length} eps=${_eps.length} gi=$_groupIndex');
      // 从播放历史直接进本页时 `_groups` 本来是空的，`initState` 里那次
      // `_warmNext()` 会因 `_hasNext` 为假直接返回。列表补完必须再叫一次，
      // 否则这条入口永远不预取下一集。
      _warmNext();
    } catch (e) {
      debugPrint('[player] load groups failed: $e');
    }
  }

  /// 视频页信息区标签（2026-12-18 修「剧名前的标签没出来」）。
  ///
  /// 首页「全屏观看 / 点画面」进来时 groups 已有集，`_loadGroups` 被跳过；
  /// 这里单独补拉一次详情，只取 season + tags（拿不到就静默）。
  Future<void> _fillTags() async {
    if (_infoTags.isNotEmpty) return;
    try {
      final data = await Api.get('/api/j/detail', {'id': '${widget.vodId}'});
      final raw = data is Map ? data : null;
      if (raw == null || !mounted) return;
      final List<String> rawTags = <String>[];
      final String season = '${raw['season'] ?? ''}'.trim();
      if (season.isNotEmpty) rawTags.add(season);
      final Object? t = raw['tags'];
      if (t is List) {
        for (final Object? e in t) {
          final String s = e == null ? '' : '$e'.trim();
          if (s.isNotEmpty) rawTags.add(s);
        }
      }
      final List<String> uniq = <String>[];
      final Set<String> seen = <String>{};
      for (final String t in rawTags) {
        if (seen.add(t)) uniq.add(t);
      }
      if (!mounted || uniq.isEmpty) return;
      setState(() => _infoTags = uniq.take(4).toList());
      trace('pp.tags', 'id=${widget.vodId} n=${_infoTags.length}');
    } catch (e) {
      debugPrint('[player] fill tags failed: $e');
    }
  }

  // ---------- 弹幕 ----------

  /// 拉当前这条时间轴。
  ///
  /// 只在「集变了 / 时长第一次拿到」时真正发请求：一集 300~600 条，
  /// 播到一半反复重拉没意义，还会让游标跳来跳去。
  Future<void> _loadDanmu() async {
    // 2026-12-18：视频页也要飘弹幕。红果源走和首页同一条真实数据源
    // （HgDanmakuClient.fetch(sid, ep0, totalMs)）；其它源保留原接口。
    final totalMs = _durSrc.value.inMilliseconds;
    final dur = totalMs > 30000 ? totalMs : 0; // <=30 秒一定是脏值，先按 0 兜底
    final req = '$_epIndex:$dur';
    if (req == _danmuReq) return;
    _danmuReq = req;
    try {
      final List<Danmaku> list;
      if (SourceStore.current == SourceStore.hg) {
        list = await HgDanmakuClient.fetch(
          sid: '${widget.vodId}',
          ep0: _epIndex,
          totalMs: dur,
        );
      } else {
        final data = await Api.get('/api/j/danmu', {
          'id': '${widget.vodId}',
          'ep': '$_epIndex',
          'dur': '${dur > 0 ? dur ~/ 1000 : 0}',
        });
        list = (data as List)
            .whereType<Map>()
            .map((e) => Danmaku.fromJson(e.cast<String, dynamic>()))
            .toList();
      }
      if (!mounted) return;
      // 请求飞在路上时又换了集：这条响应已经过期，丢掉
      if (req != _danmuReq) return;
      setState(() => _danmu = list);
      trace('player.danmu.load',
          'id=${widget.vodId} ep=$_epIndex dur=$dur n=${list.length}');
    } catch (e) {
      debugPrint('[player] danmu failed: $e');
      // 放掉签名，下次（换集/拿时长）还能重试
      if (req == _danmuReq) _danmuReq = '';
    }
  }

  /// 播放器报上真实时长 → 按真时长重铺一遍时间轴
  void _onDurChanged() {
    if (_durSrc.value.inSeconds <= 30) return;
    _loadDanmu();
  }

  /// 换集 / 换线：时间轴全部归零重来
  void _resetDanmu() {
    _danmuReq = '';
    // 先把旧集的弹幕清掉：新时间轴要等网络回来，这期间飘上一集的弹幕会很怪
    if (mounted) setState(() => _danmu = const []);
    _loadDanmu();
  }

  /// 「发个弹幕吧」→ 落盘 + 立刻上屏
  Future<void> _sendDanmu(String text) async {
    final t = text.trim();
    if (t.isEmpty) return;
    // 落盘的时间点 = 当前播放位置，这样别人在同一个位置能看到
    final at = _posSrc.value.inSeconds.toDouble();
    const colorHex = 'FFFFFF';
    try {
      await Api.post('/api/j/danmu/add', {
        'id': widget.vodId,
        'ep': _epIndex,
        'time': at,
        'text': t,
        'color': colorHex,
      });
      if (!mounted) return;
      // 立刻上屏，不等时间轴游标走过来。注意**不要**顺手往 `_danmu` 里插：
      // items 一换，弹幕层会重置飞行队列，刚 inject 的这条会被一起清掉。
      _danmuKey.currentState?.inject(
        Danmaku(time: at, text: t, color: Danmaku.parseColor(colorHex)),
      );
    } catch (e) {
      _toast('弹幕发送失败：${Api.friendly(e)}');
    }
  }

  void _toggleDanmaku(bool v) {
    setState(() => _danmakuOn = v);
    // 存全局，下次进全屏/详情页还是这个状态
    unawaited(Settings.setDanmakuOn(v));
    widget.onDanmakuToggle?.call(v);
  }

  /// ★ 收藏（`#52-h②`）：真写后端（`data/fav.json`），不是装饰。
  ///
  /// 成功后 `FavStore.revision++`，「我的-收藏」页会自己刷新；
  /// 底栏那个数字随之 ±1（本地增量，不回头再拉一次 stats —— 三个数字
  /// 本来就是模拟量，为了一个 ±1 多打一趟接口不划算）。
  Future<void> _toggleFav() async {
    try {
      final now = await FavStore.toggle(
        id: widget.vodId,
        name: widget.title,
        cover: widget.cover,
      );
      if (!mounted) return;
      setState(() => _faved = now);
      _toast(now ? '已收藏' : '已取消收藏');
    } catch (e) {
      if (!mounted) return;
      _toast('收藏失败：${Api.friendly(e)}');
    }
  }

  // ---------- 换源 / 换集 / 换线 ----------

  /// 换线路：先保住进度 → 再重取流 → 新线路从同一位置续播
  Future<void> _switchSource(PlaySource s) async {
    if (s.matches(_source)) return;
    final sess = widget.session;
    final live = _shared ? sess!.livePosition : _playerKey.currentState?.position;
    final dur = _shared ? sess!.duration : _lastDur;
    final pos = (live != null && live > const Duration(seconds: 3))
        ? live
        : _lastPos;
    // 已经播到结尾（或播完后 mpv 把 position 报成 0）就别硬续了：
    // 这时「保住进度」等于把用户丢在片尾，新线路一开就结束，不如老老实实从头播。
    final ended =
        dur > Duration.zero && pos >= dur - const Duration(seconds: 3);
    if (pos > const Duration(seconds: 3) && !ended) {
      // 先落盘：万一下一条线路取流失败，退出再进来还能续上
      await _saveHistory(pos, dur);
    }
    if (!mounted) return;

    // 会话模式：只在这**同一个** native 实例上换地址（不换 key、不重建解码器），
    // 同时把新线路名回吐给详情页，避免返回后来源 chip 与落盘 source 错位。
    if (_shared) {
      setState(() {
        _source = s.key;
        _error = null;
      });
      widget.onSourceChanged?.call(s.key);
      try {
        final data = await Api.get('/api/j/play', {
          'id': '${widget.vodId}',
          'ep': '$_epIndex',
          'source': s.key,
        });
        final url = (data as Map<String, dynamic>)['url'] as String?;
        if (url == null || url.isEmpty) throw ApiException('该集暂无可用播放地址');
        if (!mounted) return;
        setState(() => _url = url);
        sess!.openUrl(
          url,
          startAt: (pos > const Duration(seconds: 3) && !ended) ? pos : null,
          epIndex: _epIndex,
        );
      } catch (e) {
        if (!mounted) return;
        _toast('切换线路失败：${Api.friendly(e)}');
      }
      return;
    }

    setState(() {
      _source = s.key;
      _url = null;
      _error = null;
      _loading = true;
      // 换 key：旧 native 实例由框架先 dispose，再建新的，避免句柄竞争
      _playerKey = GlobalKey<VideoPlayerViewState>();
    });
    await _load();
  }

  /// 预载下一集（双实例）。延 5 秒再做：`Player()` 构造是同步 ~200ms，
  /// 刚换完集就建会跟首帧渲染抢主线程。
  void _schedulePreload() {
    _preTimer?.cancel();
    if (true) return;              // 双实例已停用（见 `_playEpisode` 里的说明）
    if (_shared) return;           // 借用模式（详情页全屏）由详情页管会话，这里不掺和
    final eps = _eps;
    final ni = _epIndex + 1;
    if (ni >= eps.length) return;
    final url = eps[ni].url.trim();
    if (url.isEmpty) return;
    _preTimer = Timer(const Duration(milliseconds: 5000), () {
      if (!mounted || _preUrl == url) return;
      if (_pre != null && !_pre!.disposed) {
        try {
          _pre!.dispose();
        } catch (_) {}
      }
      final mq = MediaQuery.of(context);
      final s = PlaybackSession(url: url, preload: true, epIndex: ni);
      s.surfaceHint = mq.size;
      s.devicePixelRatio = mq.devicePixelRatio;
      s.start();
      _pre = s;
      _preUrl = url;
      trace('page.preload', 'ep=${ni + 1}');
    });
  }

  void _dropPreloaded() {
    _preTimer?.cancel();
    try {
      _pre?.dispose();
    } catch (_) {}
    _pre = null;
    _preUrl = '';
  }

  /// 选集：切到当前线路的第 [i] 集。
  ///
  /// 与详情页 `_playEpisode` 同一套约束：**只换 url，不换 key**
  ///（换 key 会让新旧两路音频叠着响 = #32 串音）。
  /// 拖动/翻页时露出的「相邻集」预览（对齐首页翻页时露出的相邻页）。
  /// 偏移为负（页面上移）= 下一集；为正 = 上一集。
  ///
  /// 2026-12-18：**下一集方向优先显示实时画面** —— 会话已经把 `nextUrl` 预热进
  /// standby 池（`enqueueNext` → `_warmStandby`，静音播放着、已解出首帧），
  /// `standbyBackend` 非空且 `warmHits(nextUrl)` 命中时，直接把它的 surface
  /// 铺在预览层（和首页相邻页预渲染用的是同一个出口）。
  /// 上一集没有待机（池里只有一个待机槽、只暖下一集）/ 还没暖好 → 退回剧海报预览。
  Widget _buildEpNeighborPreview(double off) {
    final eps = _eps;
    final int nb = _epPreviewIdx ?? (off < 0 ? _epIndex + 1 : _epIndex - 1);
    final bool valid = nb >= 0 && nb < eps.length;
    final String title = valid && eps[nb].title.trim().isNotEmpty
        ? eps[nb].title
        : (valid ? '第 ${nb + 1} 集' : '');
    final String cover = widget.cover;
    // 下一集「待机实时画面」是否就绪
    final sess = _playerKey.currentState?.session;
    final String nextUrl =
        (_epIndex + 1 < eps.length) ? eps[_epIndex + 1].url.trim() : '';
    if (nb == _epIndex + 1 &&
        nextUrl.isNotEmpty &&
        sess != null &&
        sess.warmHits(nextUrl)) {
      final sb = sess.standbyBackend;
      if (sb != null) {
        return ColoredBox(
          color: Colors.black,
          child: sb.buildSurface(
            fit: BoxFit.contain,
            alignment: Alignment.center,
          ),
        );
      }
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        if (cover.isNotEmpty)
          Image.network(
            Api.img(cover),
            fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => const SizedBox.shrink(),
          ),
        const ColoredBox(color: Color(0x88000000)),
        Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                valid ? '${nb + 1} / ${eps.length}' : '',
                style: const TextStyle(color: Colors.white38, fontSize: 12),
              ),
            ],
          ),
        ),
      ],
    );
  }

  void _onEpAnimTick() {
    final double t = _epAnimCurve.transform(_epAnim.value.clamp(0.0, 1.0));
    _epOffset.value = _epAnimFrom + (_epAnimTo - _epAnimFrom) * t;
  }

  /// 用 `_epAnim` 把整页偏移从 from 动画到 to。
  Future<void> _runEpOffset(
      double from, double to, int ms, Curve curve) async {
    if (from == to) {
      _epOffset.value = to;
      return;
    }
    _epAnim.stop();
    _epAnimFrom = from;
    _epAnimTo = to;
    _epAnimCurve = curve;
    _epAnim.duration = Duration(milliseconds: ms);
    _epOffset.value = from;
    await _epAnim.forward(from: 0);
    _epOffset.value = to;
  }

  /// 上下滑换集：程序触发（自动连播 / 遥控）。
  ///
  /// 2026-12-31（龙哥拍板「按沃TV方案做」）：自动续播恢复成**整页滑动过渡**。
  /// 12-28 曾按要求改成原地硬切（noanim），但硬切会把 MDK 内核「预热→起播」
  /// 约 0.46s 没有新帧的停顿直接露出来（docs/FIX-切集停顿-预热回环-20261231.md）。
  /// 沃TV 同款思路（实测它切集同样停 539ms，靠 0.5~0.7s 整页滑动盖住）：
  ///   滑出 240ms → 换集（池 swap ~15ms、首帧 instant）→ 新页滑入 380ms，
  /// 合计约 0.62s，把内核停顿盖在「整页还在滑」的过程中。
  /// 期间 `_epSlideBlank=true`（不画拖动用的相邻集预览层）。
  Future<void> _slideEpisode(int delta) async {
    if (_epSliding || !mounted) return;
    if (delta > 0 ? !_hasNext : !_hasPrev) return;
    final int from = _epIndex;
    final int target = from + delta;
    final double dir = delta > 0 ? 1.0 : -1.0;
    final double h = MediaQuery.sizeOf(context).height;
    _epSliding = true;
    _epDragging = false;
    _epPreviewIdx = target;
    trace('pp.ep.slide',
        'from=$from to=$target dir=${delta > 0 ? 'up' : 'down'} src=auto slide');
    try {
      // A. 旧页整页滑出（下一集→向上滑出；上一集→向下滑出）
      _epSlideBlank = true;
      await _runEpOffset(0, -dir * h, 240, Curves.easeInCubic);
      if (!mounted) return;
      // B. 屏上滑空的这一拍换集（MDK 池 swap；首帧 instant）
      if (_epIndex == from) {
        await _playEpisode(target);
      }
      if (!mounted) return;
      // C. 新页从另一侧滑入：先瞬移到 dir*h（屏外另一侧），再滑回 0
      if (_epIndex == target) {
        _epOffset.value = dir * h;
        await _runEpOffset(dir * h, 0, 380, Curves.easeOutCubic);
        trace('pp.ep.settle', 'done ep=$_epIndex');
      } else {
        await _runEpOffset(_epOffset.value, 0, 180, Curves.easeOutCubic);
      }
    } finally {
      _epPreviewIdx = null;
      if (mounted) {
        _epOffset.value = 0;
        _epSlideBlank = false;
        _epAnim.stop();
      }
      _epSliding = false;
      _flushQueuedEp();
    }
  }

  /// 手指拖动中（来自 VideoPlayerView 的竖滑手势，episode 模式）。
  /// 整页 1:1 跟着手指上/下走；到边界（第一集下滑 / 最后一集上滑）只跟 0.22 倍。
  void _onEpDragUpdate(double dy) {
    if (_epSliding || !mounted) return;
    if (!_epDragging) {
      _epDragging = true;
      _epAnim.stop();
    }
    double v = dy;
    if ((v < 0 && !_hasNext) || (v > 0 && !_hasPrev)) v *= 0.22;
    _epPreviewIdx = v < 0 ? _epIndex + 1 : _epIndex - 1;
    final double h = MediaQuery.sizeOf(context).height;
    _epOffset.value = v.clamp(-h, h);
  }

  /// 松手：按「拖过的距离」或「甩手速度」决定翻页 / 弹回（对齐 PageView 吸附）。
  void _onEpDragEnd(double dy, double velocity, bool cancel) {
    if (!mounted) return;
    final double cur = _epOffset.value;
    final double h = MediaQuery.sizeOf(context).height;
    if (_epSliding) {
      // 2026-12-30：换集动画/切流期间的滑动不再直接丢 —— 记 1 个待切方向，
      // 当前这次落定后由 [_flushQueuedEp] 补切（最多排 1 下）。
      if (!cancel) {
        final bool qNext = dy < 0 && (-dy >= h * 0.16 || velocity <= -420);
        final bool qPrev = dy > 0 && (dy >= h * 0.16 || velocity >= 420);
        if (qNext) _epQueuedDelta = 1;
        else if (qPrev) _epQueuedDelta = -1;
        if (qNext || qPrev) {
          trace('pp.ep.queue',
              'delta=$_epQueuedDelta dy=${dy.round()} vy=${velocity.round()}');
        }
      }
      return;
    }
    _epDragging = false;
    final bool next = !cancel &&
        _hasNext && cur < 0 && (-cur >= h * 0.16 || velocity <= -420);
    final bool prev = !cancel &&
        _hasPrev && cur > 0 && (cur >= h * 0.16 || velocity >= 420);
    trace('pp.ep.drag.end',
        'cur=${cur.round()} vy=${velocity.round()} cancel=$cancel next=$next prev=$prev');
    if (next || prev) {
      HapticFeedback.lightImpact();
      unawaited(_flipEpisodeFromDrag(cur, next ? 1 : -1));
    } else {
      unawaited(_bounceEpOffset(cur));
    }
  }

  /// 落定后把排队的那一下滑动补掉（无动画直切，与自动连播同一条路）。
  void _flushQueuedEp() {
    if (_epSliding || !mounted) return;
    final int d = _epQueuedDelta;
    if (d == 0) return;
    _epQueuedDelta = 0;
    if (d > 0 ? !_hasNext : !_hasPrev) return;
    trace('pp.ep.queue.flush', 'delta=$d');
    unawaited(_slideEpisode(d));
  }

  /// 拖动松手后的落定（2026-12-18 五版，对齐 PageView 吸附）：
  /// 把「当前页 + 相邻页」这条竖条从当前跟手位置继续滚到底（cur → ±H），
  /// 此时相邻页正好占满屏（就是拖的时候已经看到的那一帧）；
  /// 然后 `_playEpisode` 换集，**同一帧把 offset 回 0** 让新页原地接上 ——
  /// 不再滑出/滑入第二遍。没换成（激活门弹窗等）就滚回原位。
  Future<void> _flipEpisodeFromDrag(double cur, int delta) async {
    if (_epSliding || !mounted) return;
    if (delta > 0 ? !_hasNext : !_hasPrev) return;
    final int from = _epIndex;
    final int target = from + delta;
    final double dir = delta > 0 ? 1.0 : -1.0;
    final double h = MediaQuery.sizeOf(context).height;
    _epSliding = true;
    _epPreviewIdx = target;
    trace('pp.ep.slide', 'from=$from to=$target dir=${delta > 0 ? 'up' : 'down'} src=drag cur=${cur.round()}');
    // 2026-12-29（龙哥）：滑到的这一集要激活码 → 翻页动画一开始就同步退全屏、转竖屏
    // （旋转和翻页并行，不等动画播完）；`_gatePlay` 里的 `_waitPortrait` 只剩等尾巴。
    if (_fs &&
        _fsLandscape &&
        shouldBlockPlay(activated: License.activated, epIndex: target)) {
      trace('lic.gate.exitfs.early', 'ep=$target');
      _exitFullscreen();
    }
    try {
      final double end = -dir * h;
      final double remain = ((end - cur).abs() / h).clamp(0.0, 1.0);
      final int ms = (70 + 130 * remain).round().clamp(70, 200);
      await _runEpOffset(cur, end, ms, Curves.easeOutCubic);
      if (mounted && _epIndex == from) {
        await _playEpisode(target);
      }
      if (!mounted) return;
      if (_epIndex == target) {
        _epOffset.value = 0;
        trace('pp.ep.settle', 'done ep=$_epIndex');
      } else {
        await _runEpOffset(_epOffset.value, 0, 180, Curves.easeOutCubic);
      }
    } finally {
      _epPreviewIdx = null;
      if (mounted) {
        _epAnim.stop();
        _epOffset.value = 0;
      }
      _epSliding = false;
      _flushQueuedEp();
    }
  }

  /// 拖动没够阈值：弹回原位。
  Future<void> _bounceEpOffset(double cur) async {
    if (_epSliding || !mounted) return;
    _epSliding = true;
    try {
      await _runEpOffset(cur, 0, 170, Curves.easeOutCubic);
    } finally {
      _epPreviewIdx = null;
      if (mounted) _epOffset.value = 0;
      _epSliding = false;
      _flushQueuedEp();
    }
  }

  Future<void> _playEpisode(int i) async {
    // 宿主接管换集（网盘）：选集抽屉点哪一集就交给详情页去转存。
    // 2026-12-08：宿主现在可以「原地换」——转存完用同一个会话 openUrl，
    // 把 pan:// 回给我们，本页只同步集号。返回值契约见 [onEpisodeRequest]。
    final req = widget.onEpisodeRequest;
    if (req != null) {
      await _requestEpisodeFromHost(req, i);
      return;
    }
    final eps = _eps;
    // `#84` 连播取证埋点：谁调了换集、换到第几集、当时列表多长。
    trace('page.playEpisode', 'i=$i cur=$_epIndex eps=${eps.length}');
    if (i < 0 || i >= eps.length) return;
    final url = eps[i].url.trim();
    if (url.isEmpty) {
      _toast('这一集暂无可用地址');
      return;
    }
    if (i == _epIndex && url == _url) return;

    // ── 本地授权门禁（2026-11-26）──────────────────────────────
    // 竖滑/下一集/选集面板都走这里，是**不经过 `_load()` 的第二条路**
    // （直接 setState + openUrl）。T133：统一走 `ensurePlayAllowed`。
    if (!await _gatePlay(i)) {
      if (!mounted) return;
      return;
    }

    // 先把「换集前」的位置落盘（用的是旧集号，所以必须在 setState 之前）
    final pos = _livePos();
    final dur = _liveDur();
    unawaited(_saveHistory(pos, dur));

    // 2026-11-20 用户反馈「1.1.21 切换更卡 / 全屏下集切换没声音」→ **停用双实例**。
    // 实测结论：预载会话在横屏页里按 `MediaQuery` 拿到的是横屏尺寸，挂载后画面尺寸
    // 对不上（卡半屏）；且 promote 与预载 `open` 的时序会让音量/焦点落在错的一路
    // （无声）。这两条都不是调参能稳的，先回到单实例 openUrl（垫片兜底）。
    const bool promote = false;
    final PlaybackSession? oldAdopted = _adopted;
    setState(() {
      _epIndex = i;
      _epTitle = eps[i].title;
      _url = url;
      _error = null;
      // 换集不再复用入口进度：那是「上一次进来」的位置
      _startAt = null;
      if (promote) {
        _adopted = _pre;
        _adoptedUrl = url;
        _pre = null;
        _preUrl = '';
        // 新 widget 挂新会话；旧 widget 由框架先 dispose（它的会话若属于
        // 我们自己（`oldAdopted`）也由我们延后 350ms 释放，避免两路同时出声）
        _playerKey = GlobalKey<VideoPlayerViewState>();
      }
    });
    if (promote) {
      trace('page.promote', 'ep=${i + 1}');
      unawaited(_adopted!.activate());
      if (oldAdopted != null) {
        unawaited(Future<void>.delayed(const Duration(milliseconds: 350), () {
          try {
            oldAdopted.dispose();
          } catch (_) {}
        }));
      }
    } else if (_shared) {
      widget.session!.openUrl(url, epIndex: i);
    } else if (_adopted != null && !_adopted!.disposed) {
      // 当前这一路是我们持有的（上一次 promote 来的），换集只能走 openUrl
      _adopted!.openUrl(url, epIndex: i);
      _adoptedUrl = url;
    }
    _schedulePreload();
    _resetDanmu();
    // 回吐详情页：否则退出全屏后它还指着旧集，进度落盘的 epIndex 会错
    widget.onEpisodeChanged?.call(_groupIndex, i);
    // 「本集是否存在」随集号变，线路列表要刷一遍
    unawaited(_loadSources());
    _warmNext();
  }

  /// 网盘全屏换集的发起端（2026-12-08）：**一次只跑一路**，只同步 UI。
  ///
  /// 三件事：① 连点串行（宿主侧 `openUrl` 互相盖是老坑）；② 把结果翻译成
  /// 「静默 / toast / 同步集号」三种表现；③ **不碰流** —— 画面由宿主用同一个
  /// `PlaybackSession` 换掉，本页改 `_url` / 换 key 只会让新旧两路音频叠着响。
  Future<void> _requestEpisodeFromHost(
      Future<String?> Function(int) req, int i) async {
    // 已经在飞：只记最后意图，等这一路收尾再看要不要补。
    if (_epReqBusy) {
      _epReqNext = i;
      trace('pp.ep.queue', 'i=$i');
      return;
    }
    _epReqBusy = true;
    var want = i;
    try {
      while (true) {
        _epReqNext = null;
        String? res;
        try {
          trace('pp.ep.request', 'i=$want');
          res = await req(want);
        } catch (e) {
          trace('pp.ep.err', '$want ${e.toString().split('\n').first}');
          res = '';
        }
        if (!mounted) return;
        // 宿主整单接管：它已经 pop 掉全屏路由，本页只管收摊。
        if (res == null) {
          trace('pp.ep.yield', 'i=$want');
          return;
        }
        if (res.isEmpty) {
          trace('pp.ep.fail', 'i=$want');
          _toast('换集失败，请重试');
          final q = _epReqNext;
          if (q == null || q == want) return;
          want = q;      // 失败才补一次排队意图
          continue;
        }
        // 成功：流已经由宿主在同一会话上换好，这里只对齐 UI 状态。
        final eps = _eps;
        setState(() {
          _epIndex = want;
          if (want >= 0 && want < eps.length) _epTitle = eps[want].title;
        });
        trace('pp.ep.done',
            'i=$want url=${res.length > 50 ? res.substring(0, 50) : res}');
        return;
      }
    } finally {
      _epReqBusy = false;
      _epReqNext = null;
    }
  }

  /// 宿主页没给「打开详情」的能力时走这里：不跳，只记一笔。
  void _noDetailCb(int id) {
    trace('ppage.pickvod.nocb', 'vod=$id 宿主未提供跳转，忽略');
  }

  /// 全屏页左下剧名点击 → 详情抽屉（白 sheet，简介 tab 起）。
  /// 宿主页（首页）没给 `onOpenDetail` 时兜底走这里；给了就用宿主那套。
  void _openDetailSheet() {
    HonguoEpSheet.show(
      context,
      vodId: '${widget.vodId}',
      name: widget.title,
      poster: widget.cover.isEmpty ? '' : Api.img(widget.cover),
      remark: _epTitle,
      intro: _infoBrief,
      novel: widget.vodNovel,
      groups: _groups,
      groupIndex: _groupIndex,
      epIndex: _epIndex,
      initialTab: 0,
      onPick: (i) => _playEpisode(i),
      onGroup: (i) => _pickGroup(i),
      onPickVod: _openOtherVod,
      onPlayVod: _openOtherVod,
      // T142：红果源选集抽屉顶部剧名行 → 详情页（show 内部先关抽屉再回调）。
      // 其它源不传 → 原行为（点了没反应）。
      onTitleTap: SourceStore.current == SourceStore.hg
          ? () => widget.onOpenDetail?.call()
          : null,
    );
  }

  /// 打开「另一部剧」（系列剧 tab 里的海报 / 推荐位）。
  ///
  /// 2026-12-02 修：原来这里是 `widget.onPickVod ?? _noDetailCb`，
  /// 而宿主（详情页 push 进来的播放页）**根本没传 `onPickVod`** ——
  /// 于是点海报直接落到 `_noDetailCb`（只打一行 trace），用户看到的就是
  /// 「点海报毫无反应」。首页那条路径是好的，因为它传了 `_openPlayer`。
  ///
  /// 现在的口径：
  ///   · 宿给了 `onPickVod` → 交回宿主（保持它原有的跳转语义）；
  ///   · 没给 → 自己 push 一个播放页（`PlayerPage` 只有 `vodId` 是必需的，
  ///     其余由它自己拉详情补齐）。
  /// 先关抽屉再跳：抽屉是模态路由，留着会盖在新页面上面。
  void _openOtherVod(int id) {
    trace('ppage.openVod', 'id=$id');
    if (id <= 0) return;
    final card = LocalSource.cardOf('$id');
    final name = '${card?['name'] ?? ''}'.trim();
    final cover = '${card?['cover'] ?? ''}'.trim();
    final brief = '${card?['brief'] ?? ''}'.trim();
    trace('ppage.openVod.card',
        'hit=${card != null} name=$name brief=${brief.length}');
    // 先关抽屉（它是模态路由，留着会盖在新页上面），再立刻 push。
    // 不用 `addPostFrameCallback`：那样 push 会晚一帧，且中间任何 early-return
    // 都会静默吞掉跳转（2026-12-02 排查时就被这个坑绕了半天）。
    Navigator.of(context).pop();
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PlayerPage(
          vodId: id,
          title: name,
          cover: cover,
          vodIntro: brief,
          shortDrama: true,
          windowed: true,
          // 画幅声明（`catalog_meta` 的 `v`：false = 横屏）。
          // 不传的话 `_portraitSrc` 走兜底「竖屏」，横屏剧点全屏只进竖屏全屏、
          // 不转方向 —— 用户看到的就是「全屏了但画面还是中间一条」。
          vodVertical: card?['vertical'] as bool?,
          // **红果形态必须开**：左下角「剧名 + 简介 + 弹幕胶囊」那一块，
          // `VideoPlayerView` 的渲染条件是
          //   `_portraitFs && widget.honguoBar && _panel == none`
          //（见 video_player_view.dart:2709）。不传 honguoBar 就只有进度条，
          // 剧名简介整块不画 —— 用户看到的就是「左下角剧名、简介没了」。
          honguoBar: true,
        ),
      ),
    );
  }

  /// 切换线路 Tab（选集面板顶部那排语言/线路）
  Future<void> _pickGroup(int i) async {
    trace('group.pick', 'i=$i cur=$_groupIndex n=${_groups.length}');
    if (i < 0 || i >= _groups.length || i == _groupIndex) return;
    final g = _groups[i];
    final ei = _epIndex < g.episodes.length ? _epIndex : 0;
    final url = ei < g.episodes.length ? g.episodes[ei].url.trim() : '';
    if (url.isEmpty) {
      _toast('「${g.label}」暂无可用地址');
      return;
    }
    // T133：换线路保住的这一集也要过激活门（未激活且 >= 第 6 集时弹窗）。
    if (!await _gatePlay(ei)) return;

    final pos = _livePos();
    final dur = _liveDur();
    unawaited(_saveHistory(pos, dur));

    setState(() {
      _groupIndex = i;
      _epIndex = ei;
      _epTitle = g.episodes[ei].title;
      _url = url;
      _error = null;
      _startAt = null;
    });
    if (_shared) {
      widget.session!.openUrl(url, epIndex: ei);
    }
    _resetDanmu();
    widget.onEpisodeChanged?.call(i, ei);
    unawaited(_loadSources());
    _warmNext();
  }

  /// 播放器当前真实位置（借用模式读 native，自建模式读渲染器）
  Duration _livePos() {
    final s = widget.session;
    if (s != null) return s.disposed ? _lastPos : s.livePosition;
    return _playerKey.currentState?.position ?? _lastPos;
  }

  Duration _liveDur() {
    final s = widget.session;
    if (s != null) return s.disposed ? _lastDur : s.duration;
    return _lastDur;
  }

  /// 线路选择面板 —— **整页**取流失败兜底（`_url == null`）用。
  ///
  /// `#87` 前这里是 `showModalBottomSheet` 自制底部弹层，横屏 851×393dp 下
  /// 被 M3 压成 `640dp 居中 × 屏高 9/16`（实测 1761×608px）—— 与河豚右侧
  /// 竖排面板完全是两套形态，用户报的「卡片错位」就是它。
  ///
  /// 现在直接复用河豚同款 [SourcePanel]（`player_panels.dart`）：右侧贴边、
  /// 每行 `共N集` 徽章 + 源名、选中行整行转红。与播放器内 `_openPanel`
  /// 打开的是**同一个组件**，两处入口不会再出现形态分叉。
  ///
  /// 走 `showGeneralDialog` 而不是 `showModalBottomSheet`：后者无论怎么调
  /// `constraints` 都会带上 M3 的 `640dp` 宽度上限，横屏永远差半屏。
  /// `pageBuilder` 里必须自带 `Material`（路由不会补）与 `Stack`
  ///（[SourcePanel] 的遮罩是 `Positioned.fill`，需要 Stack 父级）。
  void _showSourcePicker() {
    showGeneralDialog<void>(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.transparent,
      barrierLabel: '切换线路',
      transitionDuration: const Duration(milliseconds: 140),
      pageBuilder: (ctx, _, _) => Material(
        type: MaterialType.transparency,
        child: Stack(
          fit: StackFit.expand,
          children: [
            SourcePanel(
              sources: _sources,
              current: _current,
              onPick: (s) {
                Navigator.pop(ctx);
                _switchSource(s);
              },
              onClose: () => Navigator.pop(ctx),
            ),
          ],
        ),
      ),
    );
  }

  /// 落一条播放历史。换集 / 换线前必须先调一次 —— 用的是**旧**集号，
  /// 所以不能在 setState 之后才写。
  Future<void> _saveHistory(Duration pos, Duration dur) async {
    if (pos <= Duration.zero) return;
    await HistoryStore.save(HistoryItem(
      id: widget.vodId,
      name: widget.title,
      cover: widget.cover,
      epIndex: _epIndex,
      epTitle: _epTitle,
      source: _source,
      positionMs: pos.inMilliseconds,
      durationMs: dur.inMilliseconds,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
      src: _histSrc,
    ));
  }

  /// 播放器每 5 秒 + 退出时回调，落盘成一条历史
  void _onProgress(Duration pos, Duration dur) {
    _lastPos = pos;
    _lastDur = dur;
    widget.onPos?.call(pos);
    HistoryStore.save(HistoryItem(
      id: widget.vodId,
      name: widget.title,
      cover: widget.cover,
      epIndex: _epIndex,
      epTitle: _epTitle,
      source: _source,
      positionMs: pos.inMilliseconds,
      durationMs: dur.inMilliseconds,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
      src: _histSrc,
    ));
  }

  /// 重试：先只重取 url；url 变了才换 key 重建播放器。
  /// 之前直接 setState(_retry++) 会在旧实例 dispose 未完成时新建 Player()，
  /// media_kit 的 native 句柄竞争曾导致进程静默退出（无 Dart 异常）。
  Future<void> _onRetry() async {
    if (_shared) {
      // 会话模式：地址没变，直接在同一个 native 实例上重开
      //（换 key 重建会把详情页共享的引擎放掉，绝对不行）
      widget.session!.retry();
      return;
    }
    final oldUrl = _url;
    await _load();
    if (!mounted) return;
    if (_url != oldUrl) {
      // 换一个全新的 GlobalKey → Flutter 会 dispose 旧实例再建新实例，
      // 顺序由框架保证，不会像手工 setState 那样新旧并发
      setState(() {
        _playerKey = GlobalKey<VideoPlayerViewState>();
      });
    } else {
      _playerKey.currentState?.retryPlayback();
    }
  }

  // ---------- 全屏提示通道（2026-12-08）----------
  //
  // 全屏播放态本页**没有 Scaffold**（`build()` 正常态直接返回 `PopScope` →
  // `VideoPlayerView`）。`ScaffoldMessenger` 会把 SnackBar 派给所有已注册的
  // Scaffold，落到**下层详情页**那一块上，被整块不透明的全屏页完全盖住 ——
  // 用户看到的「点了一集，什么都没发生」就是这么来的。
  //
  // 这里补一条本页自己的通道：挂在本路由的 Overlay 上（坐标 = 整屏，天然
  // 画在视频层之上），`IgnorePointer` 不吞点击，2.6 秒自动摘掉，全程不碰
  // 播放会话。形制与 `VideoPlayerView._showSourceFailToast` 同一套。
  OverlayEntry? _hintEntry;
  Timer? _hintTimer;

  /// 黑底胶囊 + 白字，底部居中。
  ///
  /// 只在**播放态**用（见 [_toast]）：loading / 错误态本页有自己的 Scaffold，
  /// 那里 SnackBar 是看得见的，没必要叠一层。
  void _showHint(String msg) {
    final overlay = Overlay.maybeOf(context);
    // 拿不到 Overlay（理论上不会：本页一定是 Navigator 路由）就退回旧通道，
    // 行为与改前逐字一致，不留静默。
    if (overlay == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
      );
      return;
    }
    _hintTimer?.cancel();
    _hintEntry?.remove();
    _hintEntry = OverlayEntry(
      builder: (_) => Positioned(
        left: 16,
        right: 16,
        // 88：让开全屏底栏（进度条 + 那排按钮）所在的底部区域
        bottom: 88,
        child: IgnorePointer(
          // 用 Row 而不是 Center：`Positioned` 只给了 left/right/bottom，
          // 高度是松约束，Center 会把整块撑满并把胶囊送到竖直中间。
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Flexible(
                child: Material(
                  // 必须有 Material 祖先，否则 Text 会吃到调试用的 fallback 样式
                  color: Colors.transparent,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 9),
                    decoration: BoxDecoration(
                      color: const Color(0xE6000000),
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: Text(
                      msg,
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13.5,
                        height: 1.25,
                        color: Colors.white,
                        decoration: TextDecoration.none,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    overlay.insert(_hintEntry!);
    _hintTimer = Timer(const Duration(milliseconds: 2600), () {
      _hintEntry?.remove();
      _hintEntry = null;
    });
  }

  void _toast(String msg) {
    if (!mounted) return;
    // 只有 loading / 错误这两个分支本页有 Scaffold（`build()` 里那两处
    // `return Scaffold(...)`），SnackBar 在那里看得见，保持改前行为。
    // 其余 = 播放态：改走本页浮层，否则一律被全屏页盖住。
    if (_loading || _error != null || _url == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
      );
      return;
    }
    _showHint(msg);
  }

  /// 解码尺寸一出来就按真实方向落位（只在 `honguoBar` 这条路上用）。
  ///
  /// 红果的「横屏短剧」其实是**竖版画布 + 上下黑边**，也有一批是真横版；
  /// 列表接口没有方向字段、封面一律 400×572，只有解码后才分得清。
  /// 转屏解锁：先按需要转过去，600ms 后放开锁定让设备接管。
  /// iOS 上 `setPreferredOrientations` 只影响「允许哪些方向」，锁死就收不到
  /// `didChangeMetrics`，用户把手机横过来不会有任何反应（反馈①的成因）。
  /// 2026-11-21 用户：「全屏后手机竖屏不会自动退出全屏」。
  ///
  /// 横版片源全屏时我们只「先转横、再放开锁定」，放开的副作用是设备转回竖屏
  /// 也没人管 —— 画面就横着卡在全屏里。这里补一条：只要见过横屏，之后设备
  /// 转回竖屏就主动退出（回到首页/详情页）。
  /// 竖版片源不受影响：它锁的是 `portraitUp`，永远进不了这个分支。
  bool _sawLandscape = false;
  /// 进页时刻。2026-11-21 用户：「手机平放竖屏状态点全屏，会先全屏后自动返回竖屏，
  /// 只有手机横屏状态才能全屏」。
  ///
  /// 平放时重力判不出方向，系统给的 orientation 是竖的；本页刚转横的那一帧，
  /// `MediaQuery` 也还没跟上，于是 `_sawLandscape` 刚置 true 就立刻读到 portrait，
  /// 当场 `maybePop()` —— 表现就是「闪一下全屏又弹回来」。
  /// 加一段冷却：进页 1.5 秒内不判退出，转屏总得给人时间。
  late final DateTime _enteredAt = DateTime.now();

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _checkPortraitGate();
      if (DateTime.now().difference(_enteredAt).inMilliseconds < 1500) return;
      final mq = MediaQuery.of(context);
      final bool landscape = mq.size.width > mq.size.height;
      if (landscape) {
        _sawLandscape = true;
        return;
      }
      if (!_sawLandscape) return;
      _sawLandscape = false;
      trace('pp.orient.exit', 'portrait after landscape');
      final nav = Navigator.of(context);
      if (nav.canPop()) nav.maybePop();
    });
  }

  void _unlockOrientationSoon() {
    _orientUnlock?.cancel();
    _orientUnlock = Timer(const Duration(milliseconds: 600), () {
      if (!mounted) return;
      SystemChrome.setPreferredOrientations(const <DeviceOrientation>[]);
      trace('pp.orient.unlock', 'all');
    });
  }

  Timer? _orientUnlock;

  void _watchOrientation() {
    _orientWatch = Timer.periodic(const Duration(milliseconds: 400), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      final vs = widget.session?.videoSize;
      if (vs == null) return;
      t.cancel();
      final bool portrait = vs.height >= vs.width;
      trace('pp.orient', 'size=${vs.width}x${vs.height} portrait=$portrait');
      if (portrait) return;
      // 横屏内容：先转横，再放开锁定跟随设备（反馈①）。
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      _unlockOrientationSoon();
    });
  }

  Timer? _orientWatch;

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircularProgressIndicator(color: Colors.white70),
              SizedBox(height: 16),
              Text('正在准备播放…',
                  style: TextStyle(color: Colors.white54, fontSize: 13)),
            ],
          ),
        ),
      );
    }

    if (_error != null || _url == null) {
      final gated = _gateNeed != null;
      return Scaffold(
        backgroundColor: Colors.black,
        body: ErrorView(
          title: gated ? '登录后继续观看' : '播放失败',
          // 用户话术：不说"拿不到播放地址/线路"这类内部词。
          // 原始异常与播放源列表收进 diagnostics，长按图标可见。
          message: _error ?? '这个视频暂时放不出来',
          hint: gated ? '登录即可免费看全集' : '换个播放源，或稍后再试',
          diagnostics: _sources.length > 1
              ? '播放源: ${_sources.map((s) => s.label).join(' / ')}\n'
                  '异常: ${_error ?? '-'} gate=$_gateNeed'
              : '异常: ${_error ?? '-'} gate=$_gateNeed',
          icon: gated ? Icons.lock_outline : Icons.error_outline,
          onDark: true,
          // 闸门拒绝是确定性的，重试按钮没意义；其余错误照常给重试。
          onRetry: gated ? null : _load,
          extraActions: [
            // W2 闸门：未登录 → 去登录（回来自动重载，token 就位就能过闸）。
            // 非会员（need=member）也走这里——先登录/注册，会员状态由
            // 站点侧决定，客户端不引导购买。
            if (gated)
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFFFF5F00),
                ),
                onPressed: () async {
                  await Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => const LoginPage()));
                  if (!mounted) return;
                  // 登录成功回来：token 已在 Api.appToken，重走 _load 过闸。
                  if (AppSession.loggedIn) _load();
                },
                icon: const Icon(Icons.login, size: 18),
                label: const Text('去登录'),
              ),
            // 取流失败最常见的成因就是「这条线路废了」，这里也要能直接换线，
            // 否则用户只能退出重进、还白丢一次进度
            if (_sources.length > 1 && !gated)
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.white70,
                  side: BorderSide(color: Colors.white.withValues(alpha: 0.28)),
                ),
                onPressed: _showSourcePicker,
                icon: const Icon(Icons.swap_horiz, size: 18),
                label: const Text('换个播放源'),
              ),
            OutlinedButton(
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.white70,
                side: BorderSide(color: Colors.white.withValues(alpha: 0.28)),
              ),
              onPressed: () => Navigator.pop(context),
              child: const Text('返回'),
            ),
          ],
        ),
      );
    }

    // 只有超过一条线路时才给换线入口，单线路不打扰
    //（`#87` 后这条判据搬进了 `VideoPlayerView._canSwitchSource`：
    //  面板模式看 `sources.length > 1`，直切模式看 `onSwitchSource` 是否非空）
    final player = VideoPlayerView(
      key: _playerKey,
      honguoBar: widget.honguoBar,
      // 横屏片有「全屏观看」胶囊，底栏那颗 ⛶ 就不再显示（避免两个入口）
      showFullscreenBtn: !(hasBand && !_fsLandscape),
      // 横屏片：沿用首页那条画面带。
      // **只在这个页面还是"视频页"时给**：一旦进了全屏（`_fs`）或者本来就
      // 是 `landscape: true` 直接全屏进来的，那条带的坐标是竖屏绝对坐标，
      // 拿到横屏窗口里会把画面挤到右下角（真机实测过）。
      // 用户原则（2026-11-27）：**只要不在横屏全屏里**，画面就必须保持
      // 首页那套大小/比例/位置。所以判据是 `_fsLandscape`，不是 `_fs`。
      bandTop: (widget.windowed && !_fsLandscape) ? widget.bandTop : null,
      bandHeight: (widget.windowed && !_fsLandscape) ? widget.bandHeight : null,
      // 视频页的返回由本页 PopScope 统一处理（横屏态先退横屏），
      // 组件自己再包一层会和外层打架，见 VideoPlayerView.handleBack 注释。
      handleBack: !widget.windowed,
      onOpenDetail: widget.onOpenDetail ?? _openDetailSheet,
      // 2026-12-02：系列剧海报 / 推荐位的出口。组件自己不导航（widgets 不依赖
      // pages），这里必须把「打开另一部剧」的能力交给它，否则点海报是空操作。
      onPickVod: _openOtherVod,
      // 面板开合：同步到本页，用来把胶囊让开（见 `_vPanelOpen` 注释）
      onPanelOpenChanged: (bool v) {
        if (_vPanelOpen != v && mounted) setState(() => _vPanelOpen = v);
      },
      // 会话模式：把详情页小窗那一路引擎接过来画（不重建、不取流）；
      // 连播双实例接手的那一路（`_adopted`）同理 —— 都是「借用」语义，
      // 渲染器不会 dispose 它，谁持有谁负责回收。
      session: _shared ? widget.session : (_adopted != null && !_adopted!.disposed ? _adopted : null),
      resumeOnMount: widget.resumeOnMount,
      url: (_shared || _adopted != null) ? '' : (_url ?? ''),
      // 下一集预排进 mpv 播放列表：切换走 `playlist-next`（对齐抖音/红果）
      // 2026-12-07：网盘播放传进来的选集只有标题、url 是空串（换集要回详情页
      // 转存）。空串不能当 nextUrl 塞进 mpv 播放列表，否则下一集会跳到一条
      // 打不开的条目上。空即不预排。
      nextUrl: (_eps.length > _epIndex + 1 &&
              _eps[_epIndex + 1].url.trim().isNotEmpty)
          ? _eps[_epIndex + 1].url
          : null,
      startAt: _shared ? null : _startAt,
      title: widget.title,
      subtitle: _epTitle,
      // 2026-11-21：这里原来**没有传 poster**，于是整条从 PlayerPage 进来的路径
      // （首页点视频、继续观看、离线页、详情页全屏）全都拿不到海报 ——
      // 选集抽屉封面、起播前兜底海报全是空的。
      // `widget.cover` 是**原始值**（detail_page 传 `d?.cover`、feed_page 传 `cover`），
      // 而 `VideoPlayerView.poster` 的契约是完整 URL，所以这里包**一次** Api.img。
      poster: widget.cover.isEmpty ? null : Api.img(widget.cover),
      // 会话模式下进度落盘由详情页挂的 onProgress 继续跑，这里不要再挂一份
      onProgress: _shared ? null : _onProgress,
      // 自建会话时这两个 notifier 供弹幕层对齐时间轴；借用模式忽略（用会话自带的）
      positionOut: _posSrc,
      durationOut: _durSrc,
      onRetry: _onRetry,
      // `#87`：错误态「换源」= 打开右侧竖排 `SourcePanel`（河豚 `_87_hF` 形态）。
      // 面板由 VideoPlayerView 内部 `_openPanel(PlayerPanel.source)` 打开，
      // 画在主 Stack 里、层级在 `_buildError()` 之后，所以天然盖在错误遮罩上；
      // 也不再受 M3 `640dp / 屏高 9:16` 约束。
      switchSourceInPanel: true,
      sourceLabel: _current?.label,
      onBack: () => Navigator.pop(context),
      // 2026-11-21：全屏页自己**不再做「转屏式全屏」**。
      // 原来这里没传 onFullscreen，底栏那个 ⛶ 走的是 `_toggleFullscreen` 的
      // 非 embedded 分支 —— 它会 `setState(_isFullscreen = !_isFullscreen)` 自己
      // 调 SystemChrome 转屏。而这个页面本来就是全屏页（`_isFullscreen` 初始 true），
      // 一按就把自己转成竖屏小窗，横屏剧尤其明显：转完方向后布局按竖屏重算，
      // 横屏的 `_portraitFs=false` 分支和底栏尺寸对不上，直接报错。
      // 全屏页上的「全屏」语义应该是**退出**，交回上一页。
      // 2026-12-02：`onFullscreen` → `onFullscreenEx`，把 VideoPlayerView 算出来的
      // `land`（内容是否横屏，判据里带实测 `videoSize` 兜底）接住往下传。
      // 原来用的是不带参的 `onFullscreen`，那个 land 算完就被丢掉了，
      // 到这里又回头问 `_portraitSrc` —— 系列剧路径上它兜底「竖屏」，
      // 于是横屏剧点全屏只进竖屏全屏，用户看到的是一片没变化。
      onFullscreenEx: (land) {
        if (widget.windowed) {
          // 视频页：全屏键 = 页内进全屏（会话不重建，播放位置自然接上）。
          // 横屏剧转横屏、竖屏剧保持竖屏——见 `_enterFullscreen`。
          _enterFullscreen(landscape: land);
        } else {
          Navigator.maybePop(context);
        }
      },
      // 详情页推过来就是「全屏播放」，与河豚一致：一进来就横屏满屏
      startFullscreen: true,
      // 2026-12-02：本页有「画面带」（`hasBand`）时自己画一颗 [_fullWatchPill]，
      // 内层就不能再画 —— 否则屏幕上出现**两颗**「全屏观看」叠在一起
      // （真机截图 s16 可见：上面一颗深底、下面一颗透明底），
      // 点击落到哪颗都容易落空。用户报的「点了没反应」这是其中一层原因。
      // 没有 band 的路径（系列剧直接 push）仍交给内层画，走它带实测兜底的判据。
      showFeedFullKey: !hasBand,
      vodVertical: widget.vodVertical,
      // `#85` 退出方向归属：详情页兜底时不自锁竖屏
      restoreOrientationOnExit: widget.restoreOrientationOnExit,
      // ---------- 河豚全屏九件（#52）----------
      sources: _sources,
      currentSource: _current,
      onPickSource: _switchSource,
      episodeGroups: _groups,
      groupIndex: _groupIndex,
      epIndex: _epIndex,
      onPickGroup: _pickGroup,
      onPickEpisode: _playEpisode,
      onNextEpisode: _hasNext ? () => _slideEpisode(1) : null,
      onPrevEpisode: _hasPrev ? () => _slideEpisode(-1) : null,
      onEpisodeDragUpdate: _onEpDragUpdate,
      onEpisodeDragEnd: _onEpDragEnd,
      // 短剧：竖滑换集（关掉左右半屏的亮度/音量），其他分类保持原样
      episodeSwipe: _short,
      // 2026-12-08：网盘全屏把竖滑改回「左亮度 / 右音量」。
      // 只转发页面层的 `sideSwipe`（默认 false），组件侧默认也是 false ——
      // 短剧三处调用点不传，表达式与改前逐字等价。
      sideSwipeOverride: widget.sideSwipe,
      // 2026-12-08：网盘全屏左上角「剧名 + 第N集」。只转发页面层的开关
      //（默认 false），竖屏分支不进入（组件自己在 `_landFs` 上判）。
      topTitleWithEp: widget.topTitleWithEp,
      danmakuOn: _danmakuOn,
      onDanmakuToggle: _toggleDanmaku,
      onSendDanmaku: _sendDanmu,
      danmaku: _danmu,
      danmuKey: _danmuKey,
      // ---------- 底栏左组互动数据（#52-h②）----------
      likeCount: _likeCount,
      commentCount: _commentCount,
      favCount: _favCount,
      faved: _faved,
      onFavToggle: (_) => _toggleFav(),
      // 红果右列社交簇（收藏/评论/点赞/分享）要的数据源：
      // 评论面板与点赞接口都按片 id 走，分享要完整的片名与标签。
      vodId: '${widget.vodId}',
      vodName: widget.title,
      vodRemark: _epTitle,
      vodIntro: _infoBrief,
      vodTags: _infoTags,
      vodNovel: widget.vodNovel,
    );

    // 横屏片：在画面带下沿挂一颗「⛶ 全屏观看」（与首页同一颗、同一位置关系）。
    // 点它才进横屏全屏 —— 这就是用户要的「视频页和首页一样，胶囊也在」。
    Widget body = player;
    if (hasBand && !_fsLandscape && !_vPanelOpen) {
      final double pillTop = widget.bandTop! + widget.bandHeight! + 6;
      body = Stack(
        fit: StackFit.expand,
        children: [
          player,
          Positioned(
            top: pillTop,
            left: 0,
            right: 0,
            height: 28,
            child: Center(child: _fullWatchPill()),
          ),
        ],
      );
    }

    // 2026-12-18 五版：跟手拖动 + 单程滚到相邻页落定（对齐 PageView）。
    // 相邻集预览不再「固定铺底」，而是贴在当前页的上/下一边、跟着手指一起走：
    //   off<0（当前页上移，露出下一集）→ 相邻页在下面，位移 off + H；
    //   off>0（当前页下移，露出上一集）→ 相邻页在上面，位移 off − H。
    // 松手滚到底时相邻页正好到 0（占满屏），换集后当前页原地接上，
    // 全程只有一次滑动、不重播翻页。内容套 RepaintBoundary：平移只走图层。
    body = AnimatedBuilder(
      animation: _epOffset,
      child: RepaintBoundary(child: body),
      builder: (_, child) {
        final double off = _epOffset.value;
        if (off == 0) return child!;
        final double h = MediaQuery.sizeOf(context).height;
        final Widget mainT =
            Transform.translate(offset: Offset(0, off), child: child);
        // 2026-12-31：程序滑动（沃TV 式自动续播过渡）期间不画相邻集预览层，
        // 只画黑底 + 平移的整页（旧页滑出 → 换集 → 新页滑入）。
        if (_epSlideBlank) {
          return ColoredBox(color: Colors.black, child: mainT);
        }
        final double previewOff = off + (off < 0 ? h : -h);
        return ColoredBox(
          color: Colors.black,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Transform.translate(
                offset: Offset(0, previewOff),
                child: _buildEpNeighborPreview(off),
              ),
              Transform.translate(offset: Offset(0, off), child: child),
            ],
          ),
        );
      },
    );

    // 视频页在横屏态时，返回键先退回竖屏壳，不 pop。其它情况照旧。
    return PopScope(
      canPop: !_popBlocked,
      onPopInvokedWithResult: (didPop, _) {
        trace('pp.pop',
            'didPop=$didPop windowed=${widget.windowed} fs=$_fs land=$_fsLandscape');
        if (!didPop && widget.windowed && _fs) {
          _exitFullscreen();
        }
      },
      child: body,
    );
  }

  /// 「⛶ 全屏观看」胶囊（与首页 `feed_page._fullWatchPill` 同一套尺寸）。
  Widget _fullWatchPill() => GestureDetector(
        behavior: HitTestBehavior.opaque,
        // 2026-12-02：`_enterFullscreen` 加了可选 `landscape` 参数，这里直接传函数引用
        // 会丢签名，改成闭包显式走无参路径（这条是 `hasBand` 场景，由 `_portraitSrc` 判）。
        onTap: () => _enterFullscreen(),
        child: Container(
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          decoration: BoxDecoration(
            // 2026-11-27：0x73 → 0xB3。原来 45% 黑压在纯黑区等于不存在，
            // 用户看到的是「一串白字浮在黑里」。加深到 70% 才有块感。
            // 0x73 → 0xB3 → 0xE61F1F1F（2026-11-27）。前两版都是「黑色 + 透明度」：
            // 胶囊挂在画面带**下面那条纯黑区**，透明黑压在纯黑上等于没有背景，
            // 用户看到的是一串白字浮着。要让它成"块"，底色必须比纯黑亮一档。
            color: const Color(0xE61F1F1F),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Image.asset('assets/icons/fullwatch.png', width: 16, height: 16),
              const SizedBox(width: 5),
              const Text('全屏观看',
                  // `decoration: none` 不能省（2026-11-27）：这行字所在的
                  // 子树没有 Material 祖先时，Flutter 会用调试用的 fallback
                  // 样式（monospace + **黄色双下划线**），用户看到的就是
                  // 「全屏观看底下有两道杠」。显式关掉才是最终形态。
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 12.5,
                    height: 1.0,
                    fontWeight: FontWeight.w500,
                    decoration: TextDecoration.none,
                  )),
            ],
          ),
        ),
      );
}
