import '../../data/net/source_store.dart';
import '../../data/local/hg_proxy_server.dart';
import '../../data/local/local_source.dart';
import '../ui_switches.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding, AppLifecycleState;
import 'package:http/http.dart' as http;
// T154：media_kit（libmpv）旧内核已下线，两端都跑 MDK —— 这四个 import 随
// `mpv_backend.dart` 一起删（省 23.6 MB native 库，见 docs/RESULTS/T154-*）。
import 'package:playcore/playcore.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/net/api.dart';
import '../../data/pan/pan_proxy.dart';
import '../../infra/audio_route.dart';
import '../../infra/pip_channel.dart';
import '../../infra/screen_wake.dart';
import '../../infra/screen_lock.dart';
import '../../data/hg/hg_prefetch.dart';
import '../../infra/media_controls.dart';
// 自诊断打点（首帧耗时/降级/缓冲），仿河豚 playbackdiagnostics
import '../../domain/models/playback.dart';
import '../../infra/playback_diagnostics.dart';
import '../prefetch/prefetch_store.dart';
import '../seek_guard.dart';
import 'stall_policy.dart';
import 'media_ready.dart';
import 'playback_transition_queue.dart';
import 'prepared_playback.dart';
import 'retained_playback_cache.dart';
import '../../infra/net_watch.dart';
import '../../infra/link_capacity.dart';
import '../../infra/trace.dart';
import '../license.dart';
import '../play_gate.dart';
import '../telemetry/probe.dart';

/// `#82` ND-2：`position` 判据的三种裁决。
///
/// 单独成枚举而不是拿 `bool` 两个标志拼，是因为「哪条出口清的错」必须能在
/// `trace('player.error.recover', why)` 里读出来 —— ND-2 的整轮回归就是靠
/// 这条打点区分「真恢复」与「新出口接管」，拼布尔会把证据抹掉。
enum PositionRecovery {
  /// 位置动了但不足以下结论（烧缓存 / 风暴期未越界）—— 遮罩留着。
  none,

  /// `quiet && !buffering && pos > lastErrPos + 1s`（`#83` / `#91`）。
  forward,

  /// `pos - firstErrPos > cache-secs`（`#82` ND-2，免于两项否决）。
  beyondCache,
}

/// 一路播放会话：**持有** `media_kit` 的 `Player` / `VideoController`，
/// 以及这路流的一切状态（位置、时长、缓冲、错误、续播哨兵）。
///
/// ## 为什么需要它（`ROADMAP.md` #65）
///
/// 河豚（PiliPala 内核）的小窗 → 全屏**不是路由跳转，也不是新建播放器**：
/// `plugin/pl_player/controller.dart` 里 `Player`/`VideoController` 是
/// `PlPlayerController` 的**单实例字段**（`_videoPlayerController ??= Player(...)`），
/// 全屏只是 `final Rx<bool> _isFullScreen = false.obs` 翻了个值 +
/// `AutoOrientation.landscapeAutoMode` + `immersiveSticky`；
/// `plugin/pl_player/utils/fullscreen.dart` 全文**没有一行 `Navigator.push`**，
/// `Video` 的 `ValueKey` 里也没有 `isFullScreen` —— 连 remount 都没有。
///
/// 我们原来的做法是「内嵌播放器 release() → push 一个全新 PlayerPage →
/// 那边重新 `Player()` + 重新取流 + 重新等 surface + `_resumeTo()`」，
/// 代价是 1~4s 解码器重建 + 0.1~1.5s 重请求 + ~0.9s 等 surface +
/// 0~15s 续播校验，而且两个实例抢同一条 m3u8 时会
/// `Failed to open .../index.m3u8`（与 #32 串音同源）。
///
/// 所以把引擎提到会话层：
///   - **创建与销毁只允许详情页**（`_DetailPageState`）做，与河豚一致；
///   - 内嵌小窗与全屏页是**同一个会话的两个渲染器**，谁挂载谁画；
///   - 换集/换线只 `open(url)`，不重建 `Player`（与 #32 不换 GlobalKey 同原则）。
///
/// ## 谁被搬进了这里
///
/// 原先散在 `VideoPlayerViewState` 里的「媒体层」逻辑全部下沉：
/// 建实例、绑流、等 surface、`open()`、续播校验、HLS master 剥离、
/// 硬解失败降级重建、5 秒进度回调、mpv 选项落盘。
/// 留在 widget 里的只有**纯 UI**：控制条显隐、手势、转屏、全屏按钮。
///
/// 高频的位置/时长不经过 `notifyListeners()`（那会让整棵树每几十毫秒重建一次），
/// 走 [positionOut] / [durationOut] 两个 `ValueNotifier`，由需要的人自己监听。
/// 竖屏片源判据（纯函数，可单测）。
///
/// 2026-11-13 用户报「竖屏短剧全屏后是横屏」。原来所有全屏入口都硬锁
/// landscape，竖屏片源被塞进横屏窗口，`BoxFit.contain` 居中后左右两条大黑边。
///
/// 判据：
///   1. 有**真实解码尺寸**就以它为准 —— 只有它能区分 9:16 短剧和 16:9 影视；
///   2. 尺寸还没出来（用户在第一帧前就点了全屏）则退回 `hg://`：
///      红果短剧必然是竖屏。
///
/// `1.02` 的余量：方片、或编码尺寸轻微抖动（1080×1090 这类）不算竖屏，
/// 否则 1:1 的片子会被莫名按竖屏全屏处理。
bool isPortraitVideoSize(Size? size, String url) {
  if (size != null && size.width > 0 && size.height > 0) {
    return size.height > size.width * 1.02;
  }
  return url.startsWith('hg://');
}

// T154：`_mdkModeApplies()`（`kMdkMode` 的四态判据）随旧内核删除 —— 现在两端
// 一律 MDK，没有「平台→内核」这条判据了。`ui_switches.dart` 里的
// `kMdkBackendEnabled` / `kMdkMode` 两个常量仍在（历史/文档），只是没人读。

/// C1（2026-12-08 方案 A）释放前「等这台实例自己的 `open()` 返回」的上限。
///
/// ## 300ms 的依据
///
/// - mediacodec 释放 surface 到 vo 线程退出，实测 300~700ms 量级
///   （见 [PlaybackLifecycle.hotWindow] 的取值依据）⇒ 「等 open 返回」不能给到秒级，
///   否则退页 / 换台会被拖死；
/// - 稳态下这条分支根本不进（`openInFlight=false`），进也通常是 0~30ms；
/// - 300ms 是热池命中 159~179ms 的 1.7 倍，且只在**已要销毁**的那台实例上吃，
///   `_swapToStandby` 正身（切集热路径）不等它；
/// - 超时不抛、不重试：照旧释放（旧行为），只在 `lifecycle.state` 里留痕。
const Duration kC1OpenWaitBeforeDispose = Duration(milliseconds: 300);

/// C1-A1：warm 的 `open()` 之前等进程级 dispose 串行链的上限。
///
/// 正常 0~3ms（切流那边已经先 settle 过）；超时照旧往下走 ——
/// 宁可漏一次等待，也不许把 `pool.warm` 焊死（warm 焊死的代价是「下一条没有秒切」）。
const Duration kC1WarmSettleWait = Duration(milliseconds: 300);

/// T109：换剧「旧面晚拆」—— 旧实例的 surface 留到新实例 attach 且有出帧迹象
/// 之后再撤（上限 1s 兜底），而不是换主第一步就拆。
///
/// ## 依据
/// - T108 定性：黑窗 = 旧实例 surface 已 detach、新实例 surface 尚未 attach，
///   而 `play()` 已经发出去（`_swapToStandby` 的 `await player.play()`），
///   帧全落在没窗口的地方 ⇒ `/mpv not rendered` 涨到 130~198。
/// - 红果实测（管理员 16:20~16:30，18 次换剧）：**同时保持 1~3 块 SurfaceView**
///   （`dumpsys SurfaceFlinger --list` 行数 3/6/9），18/18 全程有画面 ——
///   它是「新的先挂好、旧的延后再收」，我们正好相反。
///
/// 打开后换剧窗口内新旧两块面同时在树（渲染层最下面是退位的旧面），
/// 屏幕任何一帧都有窗口可出。
///
/// false = 逐字回到 T109 之前：换主第一步就 dispose 旧实例（`who=pool.swap`）。
const bool kMdkSwapHoldOldSurface = true;

/// T109：旧面晚拆的兜底上限（等新实例出帧迹象，超时就照收）。
const Duration kMdkRetireHoldMax = Duration(seconds: 1);

/// 进程级播放器生命周期闸门（2026-11-22 段 1：修「点漫剧 → App 消失 → 回红果」）。
///
/// ## 死因（证据：`bench/ours-20261122/crash-1448.txt`）
///
/// ```
/// 14:48:34.038 F/libc: Fatal signal 11 (SIGSEGV) ... tid 25587 (Thread-20)
///   #07 ff_mediacodec_surface_ref+128
///   #08 ff_mediacodec_dec_init+128
///   #10 avcodec_open2+1252          (libmpv.so)
/// 14:48:35.154 input_focus: focusApplication has changed to com.phoenix.read
/// ```
///
/// 触发前 4 秒内做了「推荐 → 漫剧」切流，**新流还没出首帧**。`_switchTab`
/// 原来是「同步 `dispose()` 旧的 → 立刻 `_load()` 建新的」，而
/// `Player.dispose()` 走 native 是**异步收敛**的（mpv 要停 demux / decode /
/// vo 三条线程）。于是出现「旧 surface 还在拆、新 mediacodec 已经在 init」
/// 的窗口 —— 原生层没有任何东西把这两件事排成先后，`ff_mediacodec_surface_ref`
/// 拿到的就是一张正在被释放的 surface，踩成野指针。
///
/// ## 这个类只做两件事
///
/// 1. **串行链**：每次 `Player.dispose()` 的完成 Future 都挂到一条进程级链上，
///    新的 `open()` 先 `await settle()` —— 上一路真的拆完才允许开工；
/// 2. **热窗口**：记住「上次 dispose 收尾的时刻」，给 `_createPlayer()` 判
///    800ms。窗口里的第一路 open 强制软解（`hwdec=no`），出首帧后下一部
///    自动恢复 `auto-copy-safe`；降级必落 `hwdec.fallback` trace，不静默。
///
/// ## 为什么是进程级
///
/// 崩溃发生在**两个会话之间**，任何单实例字段都只看得到自己那一半。
/// 也不能只塞进 `_switchTab`：详情页 ↔ 全屏页、`_restartLive`、
/// `_rebuildAsSoftware` 各有一条「dispose 旧的 + 建新的」路径，
/// 闸门必须在**所有** `open()` 之前（见 `_open()` 里的 `settle()`）。
class PlaybackLifecycle {
  PlaybackLifecycle._();

  /// 串行链尾。每个新登记的 dispose 都接在它后面。
  static Future<void> _tail = Future<void>.value();

  /// 还没收尾的 dispose 数量（诊断用）。
  static int _pending = 0;
  static int get pendingDisposes => _pending;

  /// 进程内**活着的**播放引擎数量（T95 2026-12-11）。
  ///
  /// 为什么要单独数：[_pending] 只统计「已经发起销毁、等它收尾」的那一半，
  /// 数不到「压根没发起销毁」的泄漏 —— 而 2026-12-11 23:19 的黑屏现场正是后者：
  /// `mpv.stats` 两条流交替（`bitrate=843423 wh=1920x1080 hwdec=-` 与
  /// `bitrate=721024 wh=1080x1920 hwdec=AMediaCodec`），旧实例一直在 30fps 空转，
  /// 新实例一条帧都解不出来。没有这个数，只能靠肉眼看 stats 猜。
  /// 计数点是 [PlaybackSession._createPoolEntry]（建一台 +1）与
  /// [_gatedDispose]（收尾 -1）—— 一处建一处销，中间没有别的生命周期。
  static int _live = 0;
  static int get liveEngines => _live;
  static void engineBorn(String who) {
    _live++;
    trace('engine.born', 'who=$who live=$_live');
  }

  static void engineGone(String who) {
    if (_live > 0) _live--;
    trace('engine.gone', 'who=$who live=$_live');
  }

  /// 上一次原生销毁**真正收尾**的时刻。
  static DateTime? _lastDisposeDoneAt;
  static DateTime? get lastDisposeDoneAt => _lastDisposeDoneAt;

  /// 热窗口：距上一路拆完不到这个时长，第一路 open 强制软解。
  ///
  /// 800ms 的来源（段 1 施工单）：mediacodec 释放 surface 到 vo 线程
  /// 退出实测在 300~700ms 量级，取 800ms 留一档余量。
  static const Duration hotWindow = Duration(milliseconds: 800);

  /// 距上一次 dispose 收尾多久（没有过 dispose 就是 null）。
  static Duration? get sinceLastDispose {
    final DateTime? t = _lastDisposeDoneAt;
    if (t == null) return null;
    return DateTime.now().difference(t);
  }

  /// 是否落在热窗口里（`_createPlayer()` 的软解判据）。
  static bool get inHotWindow {
    final Duration? d = sinceLastDispose;
    return d != null && d < hotWindow;
  }

  /// 登记一次正在进行的原生销毁。
  ///
  /// 单条 dispose 自身带 2 秒超时：mpv 在 mediacodec 正占着 surface 时
  /// join 可能不返回（`_rebuildAsSoftware` 那条注释踩过），裸挂会把整条
  /// 串行链焊死，之后每一次 open 都要白等一个 settle 超时。
  static void trackDispose(Future<void> work, {String who = ''}) {
    _pending++;
    final Stopwatch sw = Stopwatch()..start();
    final Future<void> done = work
        .timeout(const Duration(seconds: 2))
        .catchError((Object e) {
          debugPrint('[lifecycle] dispose error/timeout who=$who: $e');
          trace('lifecycle.dispose.err', 'who=$who err=$e');
        })
        .whenComplete(() {
          _pending--;
          _lastDisposeDoneAt = DateTime.now();
          debugPrint('[lifecycle] dispose done who=$who ${sw.elapsedMilliseconds}ms');
          trace('lifecycle.dispose.done',
              'who=$who ${sw.elapsedMilliseconds}ms pending=$_pending');
        });
    _tail = _tail.then((_) => done);
  }

  /// 等到此前登记的所有销毁都收尾。
  ///
  /// 超时不抛（返回即可）：宁可带着一个可能漏掉的 mpv context 往下走，
  /// 也不能因为一次拆不掉就把「切频道」永久卡住。超时会落 trace。
  static Future<void> settle(
      {Duration timeout = const Duration(seconds: 2)}) async {
    final Stopwatch sw = Stopwatch()..start();
    try {
      await _tail.timeout(timeout);
    } on TimeoutException {
      trace('lifecycle.settle.timeout',
          'wait=${sw.elapsedMilliseconds}ms pending=$_pending');
      debugPrint('[lifecycle] settle timeout ($_pending pending)');
    } catch (e) {
      debugPrint('[lifecycle] settle error: $e');
    }
  }

  /// 出首帧 = 这条流水线是健康的，热窗口标记作废 ——
  /// 「出首帧后下一部恢复 auto-copy-safe」就落在这里。
  static void clearHotWindow(String why) {
    if (_lastDisposeDoneAt == null) return;
    _lastDisposeDoneAt = null;
    trace('hwdec.fallback.exit', 'why=$why');
  }

  /// 诊断快照（`/state` 之外的一条 trace，排障时直接读）。
  static void dump(String why) {
    trace('lifecycle.state',
        'why=$why pending=$_pending last=${sinceLastDispose?.inMilliseconds ?? -1}ms hot=$inHotWindow');
  }
}

class PlaybackSession extends ChangeNotifier implements AudioRouteSink {
  PlaybackSession({
    required this.url,
    this.startAt,
    this.preload = false,
    this.epIndex,
    bool feedHandoff = false,
    bool hardwareDecode = true,
    ValueNotifier<Duration>? positionOut,
    ValueNotifier<Duration>? durationOut,
    ValueNotifier<bool>? errorOut,
  })  : _retainFeedPlayers = feedHandoff,
        _hwdec = hardwareDecode && !hwdecBlockedOnThisPlatform,
        positionOut = positionOut ?? ValueNotifier<Duration>(Duration.zero),
        durationOut = durationOut ?? ValueNotifier<Duration>(Duration.zero),
        errorOut = errorOut ?? ValueNotifier<bool>(false) {
    _ownsPositionOut = positionOut == null;
    _ownsDurationOut = durationOut == null;
    _ownsErrorOut = errorOut == null;
    // T154：`_pickOriginalVideoTrack`（mpv 多视频轨自动切 original）随旧内核删除。
    // 那是 libmpv 的 `track-list` / `vid` 概念，MDK 侧没有对应接口；MP4/HLS
    // 短剧单视频轨（绝大多数字幕卡那类场景只在网盘 mkv 里出现）不受影响。
    // 2026-11-18：新建会话前必须把上一个停掉。
    // 原实现只做 `current = this`，旧实例的 mpv 仍在后台出声 ——
    // 表现就是「从猜你喜欢点另一部剧，后台还在播上一部」。
    // 2026-11-20：**预载会话不杀旧的**。
    //
    // 首页换剧要做到「红果那种无缝」，必须在下一部还没上屏时就把它的 mpv
    // 建好、开好流、解出首帧（见 `feed_page._preloadNext`）。那就必然出现
    // 两个会话同时活着的一小段时间 —— 而这里原来是「新建即杀旧」，
    // 一预载就会把正在播的那一路干掉（画面黑 + 声音停）。
    // 所以：预载实例不动 `current`、不动旧实例；真正的交接由调用方做
    //（[activate] 里再把自己提成 `current`，并负责 dispose 旧的）。
    if (!preload) {
      final prev = current;
      if (prev != null && !identical(prev, this)) {
        try {
          prev.dispose();      // 释放旧实例的引擎 → 后台不会再出声
        } catch (_) {}
      }
      current = this;
    }
    _createPlayer();
    // 起播提速：在与建 surface 并行的空档里先把 HLS master 解析掉
    // （见 `_directUrlOf`），`_open()` 里 await 时通常已经返回。
    //
    // 红果（`hg://`）不预热：它每取一次就消耗一台匿名设备的播放配额，
    // 预调用 + `_open()` 各一次等于白烧一台设备（服务端 90 分钟缓存能兜住，
    // 但没必要主动多打一次）。
    if (url.startsWith('http://') || url.startsWith('https://')) {
      unawaited(_directUrlOf(url));
    }
    // 锁屏停声（2026-12-29）：iOS 锁屏时 Flutter lifecycle 只给 inactive，
    // 退后台暂停那条路不触发 → 改听原生锁屏信号（见 ScreenLock 注释）。
    ScreenLock.init();
    ScreenLock.locked.addListener(_onScreenLockChanged);
  }

  // ---------- 身份 ----------

  /// 当前活跃的会话（**只给调试桥用**）。
  ///
  /// 同一时刻只有一个播放器：详情页和全屏页共用同一个 `PlaybackSession`
  /// 实例（全屏是 push 新页但传的是同一个 session），所以静态引用够用，
  /// 不需要维护列表。真机上要读「播到哪了、缓冲了吗、视频多大」这类
  /// 状态时，桌面端没有别的入口。
  static PlaybackSession? current;

  /// 最近的 libmpv 日志（环形 200 条）。
  ///
  /// 真机上「播到 4 秒卡住」这类问题，界面什么都看不出来，只有 mpv 自己
  /// 知道是缓冲不足、解码器挂掉还是分片 404。原来这些日志只在 debug 包里
  /// 打，release 装上去就是黑盒。现在无论如何都存，桌面端用 `/mpv` 取。
  static final List<String> recentMpvLog = <String>[];

  /// 「预载」实例：只建引擎 + 开流 + 解首帧，**不出声、不抢音频焦点、不占用 `current`**。
  ///
  /// 首页换剧用它：滑到下一部之前就把下一条备好，滑过去只是换纹理 + `play()`。
  /// 红果（ExoPlayer）在 feed 里是同一个思路（两个 Player 交替），
  /// 差别只在它换 surface 是内核级操作，我们换 texture 要经过 Flutter。
  bool preload;

  /// 预载实例转正：变成「当前会话」、恢复音量、抢音频焦点、开始播。
  ///
  /// 调用方负责 dispose 被顶替的那一路（我们**不在这里**杀旧的：
  /// 首页那一路要等新画面真的上屏之后再收，否则中间会黑一帧）。
  Future<void> activate() async {
    if (_disposed) return;
    // 必须在 `await` 之前翻掉：`_open()` 里是 `if (preload) setVolume(0)`，
    // 用户秒滑（预载的 open 还没跑完就转正）时，这两步会交叉 ——
    // 翻得晚就会「转正后又被 open 静音」，表现是画面在播但没声音。
    preload = false;
    current = this;
    try {
      await player.setVolume(1.0);
    } catch (_) {}
    AudioRouteController.instance.bind(this);
    unawaited(AudioRouteController.instance.requestFocus());
    try {
      await player.play();
    } catch (_) {}
    trace('player.activate', 'url=${url.length > 40 ? url.substring(0, 40) : url}');
  }

  /// 当前在播的地址。换集/换线改它 + 调 [openUrl]。
  String url;

  /// 当前会话对应的分集号（0-based）。T133 门禁用。
  ///
  /// null = 无集号（电影 / 网盘单文件 / 调试桥 /panplay），门禁放行。
  /// 构造时由调用方给；换集时随 [openUrl] 的 epIndex 更新。`hg://` / `hy://`
  /// URL 自带 1-based 集号，解析优先于它（见 [episodeIndexOfPlayUrl]）。
  int? epIndex;

  /// T133：解析这一路地址对应的 0-based 集号。
  int? _gateEpIndexFor(String u, [int? explicit]) {
    if (explicit != null) return explicit;
    final parsed = episodeIndexOfPlayUrl(u);
    if (parsed != null) return parsed;
    return epIndex;
  }

  /// T133：这一路是否该被激活门禁拦（唯一判定在 `play_gate.dart`）。
  bool _gateBlocks(String u, [int? explicit]) => shouldBlockPlay(
        activated: License.activated,
        epIndex: _gateEpIndexFor(u, explicit),
      );

  /// T133：被拦时把会话置成错误态（不 open、不建 standby）。
  ///
  /// UI 层的弹窗由各入口调 `ensurePlayAllowed` 负责（页面才有 BuildContext）；
  /// 这里是最后一道闸：任何入口漏了 UI 检查也播不出去。
  void _blockByGate(String where, {String? u}) {
    final ep = epIndex;
    trace('lic.block.session',
        'where=$where ep=$ep url=${u == null ? '' : (u.length > 50 ? u.substring(0, 50) : u)}');
    error = 'need-activation';
    errorText = '第 ${(ep ?? 0) + 1} 集需要激活后观看';
    errorCode = null;
    errorNeed = 'activation';
    errorOut.value = true;
    notifyListeners();
  }

  /// 下一次 `open()` 要跳到的位置（**只消费一次**）。
  ///
  /// 换线/重试不能又跳回入口位置，所以 `_open()` 读完立刻置空。
  Duration? startAt;

  // ---------- 引擎 ----------

  /// S3 双播放器池（2026-11-30，对照沃TV `TvboxNextPlayer` 预热接力）。
  ///
  /// `_active` 是正在播的实例，`_standby` 是后台预热的下一集
  /// （`play:false` 打开 → 首帧已解码停在原地 + 静音）。
  /// 切集 = 交换二者 + 重绑流 + 通知 UI 换画面，**不再走 playlist-next**。
  ///
  /// 对外口子不变：`player`/`controller` 变成指向活跃实例的 getter，
  /// 全文几百处 `player.xxx` 调用零改动；UI 的 `Video(controller:)`
  /// 在 `_notify()` 后重建到新 controller（Android 侧是原生 View 交接，
  /// 不经过 FlutterTexture 首建 570ms 那条路，见 Q14）。
  _PoolEntry? _active;

  /// 当前这一路是否正在 open（2026-12-03）。
  ///
  /// 为什么需要：下滑到上一部时，`open` 和 `warm` 几乎并行启动，
  /// 两个 MDK 播放器抢同一个音频输出 → 主路被判 stopped → 弹「播放失败」
  /// （16:10 复现，`decoder.video:3 thread.audio:2`）。预热必须让 open 先跑完。
  bool _openInFlight = false;

  /// T99-P0：正在飞的那一路 open 的地址（去重用，见 [openUrl] 开头）。
  String? _flyingUrl;

  /// T99-P0：上一次**成功发起** open 的地址与时刻（1.5 秒内同址去重）。
  String? _lastOpenUrl;
  DateTime? _lastOpenAt;

  /// 因为 open 在跑而压下的预热地址（open 完成后再发一次）。
  String? _warmAfterOpen;

  /// 「pos≈0 就报 completed」是否已经自动重试过（防死循环，一次为限）。
  bool _retriedAtZero = false;

  /// T172（2026-12-17）：「end 落在本次 open 的起点上」是否已经兜底重开过（一次为限）。
  bool _retriedOnStart = false;

  /// T172：本次 open 打算定位到的位置（毫秒 = `prepare` 的起点 X，0 = 从头播）。
  ///
  /// 为什么另开一个字段：`_startAtWanted` 会被 `_checkStall` 的越界守卫
  /// 提前清掉（`position > want-2s` 就清），`completed` 到达时已经读不到。
  int _openWantMs = 0;

  /// 表面代数（2026-12-03）：换内核/换台时 +1，渲染层把它拼进 Widget key。
  ///
  /// 为什么需要：A3「切剧后画面冻 1~3 秒、声音正常」——音频已经在新实例上跑，
  /// 但纹理还挂在旧实例上（Flutter 复用了同一个 State，`buildSurface` 没有重建）。
  /// 代数一变，key 变，Texture 组件必然重建并绑到新 `textureId`。
  int _surfaceEpoch = 0;
  int get surfaceEpoch => _surfaceEpoch;

  void _bumpSurfaceEpoch(String why) {
    _surfaceEpoch++;
    trace('surface.epoch', '$_surfaceEpoch why=$why');
    // 渲染层（VideoPlayerView）监听本会话：这一下会让它重建 surface，
    // 重新读 `textureId` —— 换台后纹理换了实例，不重建就还画旧帧。
    _notify();
  }
  _PoolEntry? _standby;


  /// 池操作串行闸：swap 与 warm 不许并发（2026-11-30 真机事故：
  /// warm 把正在扶正的 standby 当旧实例 dispose，`[Player] has been disposed`）。
  bool _poolBusy = false;

  /// 闸期间收到的 warm 请求，swap 结束后补做（feed 自动切集时
  /// openUrl 和 enqueueNext 是前后脚发出的，直接丢弃会漏暖一集）。
  String? _pendingWarm;

  /// 2026-12-27：`openUrl(url)` 已调用、但 `_transitions.run` 里那笔 `_openUrlSerial`
  /// 还没跑起来（`await previous` 让出微任务）的窗口内，记下即将打开的地址。
  ///
  /// 黄果切集卡 3.7s 的最后一层：`VideoPlayerView.didUpdateWidget` 同一个同步栈里
  /// 先 `_s.openUrl('/2')`（进队列，等微任务）紧接着 `_syncNextUrl()` →
  /// `enqueueNext('/3')` 同步跑到 `_warmStandby` —— 此刻 `_openInFlight/_poolBusy`
  /// 还都是 false，于是 `/3` 直接开暖，把已经 ready 的 `/2` 待机顶掉；
  /// 下一微任务 `/2` 的 openUrl 才跑 → 必然 `pool.swap.miss`。
  /// 药：这段窗口里 `_warmStandby` 一律让路排队（见 [_warmStandby] 开头）。
  String? _pendingOpenUrl;
  final _retained = RetainedPlaybackCache<_PoolEntry>(capacity: 2);
  bool _retainFeedPlayers;

  Iterable<PlayBackend> get retainedBackends =>
      _retained.values.map((entry) => entry.backend);

  /// C1（2026-12-08 方案 A3）：**warm 单例闸** —— 同一时刻只允许一路 warm 在飞。
  ///
  /// 为什么必须有：`_standby = entry` 发生在 `open()` **之前**，所以第二个 warm
  /// 一来就能看到「已经在暖、但 open 还没返回」的旧 entry，把它当旧待机 dispose 掉 ——
  /// 那一下正好是「自己这张 surface 还在拆、自己那路 mediacodec 还在 init」。
  /// 后来的 warm 一律排队到 `_pendingWarm`，由在飞那一路的 finally 补发。
  bool _warmInFlight = false;
  Completer<void>? _warmInFlightDone;

  /// 当前集还没出首帧时收到的预热请求，等首帧落地后再做（2026-12-01 改 B）。
  /// 直接 warm 会和首播抢带宽，两边都慢（实测 `pool.warm.timeout +13066ms`）；
  /// 首帧后 mpv 已缓冲 ~60s 进入涓流，冲突小。
  String? _warmAfterFrame;

  /// 待机实例的「保活循环」：每 2 秒看一眼，位置过 10s 就 seek(0)。
  /// 为什么不是暂停：play:false 停放久了再唤醒会把管线卡死（见 _warmStandby 注释）。
  Timer? _warmLoop;

  /// 换台后「等真实出帧」的待办（见 _swapToStandby 里的第二次修正注释）。
  bool _awaitSwapFrame = false;
  int _swapFrameAt = 0;
  Duration _swapPosBase = Duration.zero;

  /// 当前活跃实例的内核（阶段 1：只有 [MpvBackend]）。
  PlayBackend get player => _active!.backend;

  /// T114：本会话的内核确实是 MDK（`_createPoolEntry` 里落的 `useMdk`）。
  ///
  /// 只用来判「单实例」是否成立，不参与内核选择 —— 真正的判据仍然只有
  /// [_mdkModeApplies] 一处。
  bool _useMdk = false;

  /// T114（2026-12-12）：**全程单实例**是否生效。
  ///
  /// 三条都满足才成立：开关打开 + 内核是 MDK + 渲染面是 platformView。
  ///
  /// 为什么 textureView 不接管：纹理路没有「面」可拆，换实例不会留下空窗
  ///（T101 那套双实例池在纹理路是验证过的），所以逐字回到旧行为。
  /// 为什么还要看 platformView：`kMdkViewKeyNoSize` 只改平台视图那一条分支，
  /// 纹理分支的 key / 尺寸语义没动，让它走单实例只会丢池又没有收益。
  bool get _singleInstanceMode =>
      kMdkSingleInstance &&
      _useMdk &&
      _active != null &&
      _active!.backend is MdkBackend &&
      (_active!.backend as MdkBackend).viewType == MdkViewType.platformView;

  /// T115（2026-12-12）：**双面常驻**是否生效。
  ///
  /// 只判「开关 + 这一路是 MDK」—— 纹理路是双面的载体（两块 `Texture` 并存，
  /// 换主只改 `Stack` 顺序），platformView 那一路按 b169 的崩溃栈不再做默认。
  ///
  /// 渲染层的层序判据不读这个 getter 自己猜：它只读 [player] / [standbyBackend] /
  /// [retiringBackend] 三个口子（都指向会话的**当前活跃实例**）。
  bool get dualSurfaceMode => kMdkDualSurface && _useMdk;

  /// T115：`_open()` 里要不要走 `swapSource` 那条换源顺序
  ///（静音 → pause → 按媒体状态重置 → `open(play:false)` → 恢复音量 → 起播）。
  ///
  /// 预载实例（`preload`）本来就不出声、也不起播，逐字走老路。
  bool get _dualSwapOrder => dualSurfaceMode && !preload;

  /// 预热实例的**内核**（阶段 3：渲染层判「要不要叠待机纹理」用这个）。
  ///
  /// 判据与 `standbyController` 一比一：`warmReady` = 已解出首帧。
  /// 注意别拿 fvp 的 `textureId` 当判据 —— 那只是「纹理对象存在」，
  /// `updateTexture()` 一调就有，此时可能还没出帧。
  PlayBackend? get standbyBackend =>
      (_standby != null && _standby!.warmReady) ? _standby!.backend : null;

  /// T109：换剧窗口内**已退位**的旧活跃实例（仍挂在渲染层最下面，面还没拆）。
  ///
  /// 只在这一个窗口里有值（≤[kMdkRetireHoldMax]），窗口一关立刻 `null` +
  /// `_notify()`：渲染层撤掉那一层，Flutter unmount 旧 `PlatformView` ⇒
  /// T105 的释放门等它真正的 detach 回包，然后才 `dispose()` 旧实例。
  ///
  /// 退位期间它**不再参与任何会话状态**：`_subs` 已全部改绑到新实例
  /// （进度/时长/首帧都读不到它）、音量已置 0、音频焦点绑的是 `this`（会话级）。
  _PoolEntry? _retiring;

  /// 渲染层用：退位旧实例的内核（`null` = 不在换剧窗口内）。
  PlayBackend? get retiringBackend => _retiring?.backend;

  /// T109：退位实例的收尾是否已经排上（`finally` 兜底据此避免重复 dispose）。
  final Set<_PoolEntry> _retireScheduled = {};

  /// 诊断：当前内核的事件分类计数（只有 MDK 有，mpv 返回 null）。
  /// 掉帧排查用 —— 见 `play_backend.dart` 的 `eventStats` 注释。
  Map<String, int>? get backendEventStats => _active?.backend.eventStats;

  /// 预热实例的渲染器（2026-12-01：换台零黑屏用）。
  ///
  /// 为什么要暴露：Flutter 侧 `Video` 组件按 controller 建纹理，**换 controller
  /// = 新建纹理 = 从空白开始**，这就是「换剧/换集黑 0.4~0.9 秒」的真正原因。
  /// 红果是两个 SurfaceView 常驻、只切可见性。我们把待机纹理也挂上（藏在
  /// 活跃纹理下面），换台时只是层级互换，纹理里的帧一直在 → 零黑窗、不盖封面。
  /// T154：`standbyController` 这个 mpv 垫片已随旧内核删除 —— 渲染层早就改走
  /// `standbyBackend` / `buildSurface()`，`Video(controller:)` 那条路没人走了。

  /// 当前实例是否启用硬解。默认硬解（`ROADMAP.md` #66），
  /// 失败一次后由 [_rebuildAsSoftware] 降级（原因见该方法上的长注释）。
  bool _hwdec;

  /// 已经降级过一次就不再降，避免「硬解失败 → 软解失败 → 硬解」死循环。
  bool _degraded = false;

  /// 段 1 兜底：本次 `_createPlayer()` 落在「上一路刚拆完 <800ms」的热窗口里。
  ///
  /// 这种时刻 mediacodec 的 surface 可能还没被 vo 线程放干净，起硬解就是
  /// 往 `ff_mediacodec_surface_ref` 手里塞一张正在释放的 surface —— 正是
  /// `crash-1448.txt` 那条 SIGSEGV。所以这一路走软解，出首帧后
  /// [PlaybackLifecycle.clearHotWindow] 把标记作废，下一部自动回 `auto-copy-safe`。
  ///
  /// **只影响解码器选择**：不改画质档位、不改地址、不改任何上游参数。
  bool _hwSoftOnce = false;

  /// 本次真正生效的硬解开关（构造 Player 时写进 VideoController 的那个值）。
  ///
  /// 打点/诊断必须读它，不能读 [_hwdec]：`_hwdec` 是「用户允许硬解」，
  /// 这个才是「这一路到底硬解没有」。
  bool get hwdecActive => _hwdec && !_hwSoftOnce;

  /// **进程级 + 落盘**的硬解黑名单（`ROADMAP.md` #66 / #81 改动①）。
  ///
  /// 为什么需要它：[_degraded] 是**实例**字段，而换集只走 `openUrl()` 复用实例
  /// （不重建），所以同一个会话里不会重复踩坑；但用户退出详情页再进来
  /// 就是**新实例**，`hardwareDecode: true` 会从头再来一遍
  /// `mediacodec 拿不到 surface → 报错 → 重建 → 1~2s 黑屏`。
  ///
  /// **落盘**（#81 改动①）：原实现是纯内存静态字段，进程一重启就清零 ⇒
  /// 每次冷启的第一路流都要重踩一遍。河豚有 `_persistMpvKernelPreference`
  /// （Observed），说明它也把解码器偏好写盘记住 —— 复刻同形状（规则 13）。
  ///
  /// 读写走 **注入的函数**，不 import 设置模块：
  ///   - 会话层刻意不依赖 `Settings`（同 [rate] 的注释），单测 / 多实例无副作用；
  ///   - 用函数而不是「本地副本 + 单向写盘」，是为了让设置页清空黑名单时
  ///     会话层立刻读到 `false`，两边不会各存一份互相打架。
  /// 装配在 `main()` 里接 `Settings.hwdecBlocked` / `Settings.setHwdecBlocked`。
  static bool Function()? readHwdecBlocked;

  /// 落盘口（同上）。`_rebuildAsSoftware` 崩一次后 fire-and-forget 写 `true`。
  static Future<void> Function(bool blocked)? writeHwdecBlocked;

  /// 当前硬解是否被拉黑。没装配读写口 ⇒ 视为没崩过（退回旧行为，不会误降级）。
  static bool get hwdecBlockedEffective => readHwdecBlocked?.call() ?? false;

  /// 「硬解黑名单」只在 **Android** 上生效。
  ///
  /// 2026-11-21 iOS 真机 trace：
  ///
  ///   113059ms player.new hwdec=false degraded=false blk=true
  ///   ...
  ///   172514ms player.open.done seq=15
  ///   175378ms player.stall.recorded pos=0     ← 之后 100 秒没有任何 player 事件
  ///
  /// 用户看到的是「播放失败：设备可能无法播放」。链条：某次硬解崩过 →
  /// `hwdecBlocked` 写盘 → 之后所有播放都走**软解** → 720P/1080P 的 HEVC
  /// 软解在手机上跑不动 → 首帧永远出不来。
  ///
  /// iOS 走的是 VideoToolbox，稳定性跟 Android 的 MediaCodec 不是一个量级，
  /// 而且一旦落到软解几乎必挂（上面的 trace 就是）。所以这条黑名单不传染 iOS。
  static bool get hwdecBlockedOnThisPlatform =>
      !Platform.isIOS && hwdecBlockedEffective;

  /// 兼容旧名：日志/排障里 `blk=` 打的还是这个语义。
  static bool get hwdecUnavailable => hwdecBlockedEffective;

  /// 落进 mpv 的 `hwdec` 值，**按平台分开**。
  ///
  /// ## iOS 为什么是 `no`（纯软解）
  ///
  /// 2026-11-29 一天里两条硬解路都实测废掉，两个坑都留了现场：
  ///
  /// **① `auto-copy-safe`（原值）→ `videotoolbox-copy`**：
  /// ```
  /// error/ffmpeg/video hevc: Failed to decode frame (invalid session, -12903)
  /// warn/ffmpeg/video hevc: vt decoder cb: output image buffer is null: -17694
  /// warn/vd Attempting next decoding method after failure of hevc-videotoolbox-copy.
  /// error/ffmpeg/video hevc: Could not find ref with POC 24   ← 之后按秒刷屏
  /// ```
  /// VT 解码会话根本建不起来 → mpv 退软解 → 参考帧链断裂 → 卡、花。
  ///
  /// **② `videotoolbox`（零拷贝直出，本轮试过，1.0.9+10 真机）**：
  /// ```
  /// 344ms  player.hwdec.mode videotoolbox ios=true     ← 参数确实生效
  /// 1075ms player.vo.lost.pos pos=15s                  ← vo 被销毁
  /// 2458ms player.firstframe 1920x1080 +1913ms
  /// ```
  /// 解码本身通了（POC 错误归零、mpv 日志干净），但**画面全黑**：
  /// `pos` 一直在前进、`playing=true`、`/perf` 也正常，屏幕上什么都看不到。
  /// 零拷贝的 CVPixelBuffer 进不了 media_kit 的 `vo=libmpv` 纹理链
  /// （这条链在 iOS 上走的是 OpenGL ES，不认 VideoToolbox 的 IOSurface），
  /// 所以是「mpv 认为在播，Flutter 拿不到画面」。
  ///
  /// ## 结论
  ///
  /// iOS 上明确**软解**：
  ///  · 不会再撞 VT 会话错误（两条路都试过了，都废）；
  ///  · 不会 vo 丢失黑屏；
  ///  · A19 软解 1080p30 HEVC 有余量 —— 旧包「软解跑不动」的观感，
  ///    其实是硬解失败后的残局（invalid session + POC 错乱），不是软解本身。
  ///
  /// Android 保持 `auto-copy-safe`：那边是 mediacodec，copy 模式是刻意选的
  ///（见 `_applyPlayerOptions` 里那段 6.8 秒盲等的注释）。
  ///
  /// 将来要再试 iOS 硬解，**别只看 mpv 日志和 pos**：必须截图确认画面真的出来了，
  /// `pos` 在动 ≠ 有画面（这次就是栽在这上面）。
  ///
  /// ## 2026-12-01 第三次尝试：改成编译期可覆盖
  ///
  /// 龙哥要求 iOS 也走硬解，出一版试。历史结论没变（上面两条路都废），
  /// 但这次把它做成 **`--dart-define=IOS_HWDEC=...`**，不用改代码就能换值：
  ///
  /// ```
  ///   IOS_HWDEC=no                默认，纯软解（已知可用）
  ///   IOS_HWDEC=auto-copy         VT 硬解 copy-back；失败会自动退软解 → 最坏等于没改
  ///   IOS_HWDEC=videotoolbox      零拷贝直出；11-29 实测「解码通、画面全黑」
  /// ```
  ///
  /// 选 `auto-copy` 的理由：它是 mpv 的「安全自动」语义 —— 硬解建不起来会自己
  /// 落回软解，不会出现 `videotoolbox` 那种「mpv 认为在播、Flutter 拿不到画面」
  /// 的隐性失败。所以它的下限就是当前表现。
  ///
  /// **验收必须看截图**：`player.firstframe` 出来之后截一张，确认是真画面、
  /// 不是黑屏或花屏；同时 `mpv.stats` 的 `drops` / `vo` 要读一眼。
  static const String _kIosHwdec =
      String.fromEnvironment('IOS_HWDEC', defaultValue: 'no');

  static String get hwdecMode =>
      debugHwdecOverride ?? (Platform.isIOS ? _kIosHwdec : 'auto-copy-safe');

  // ---------- #52 全屏播放器新增的三项引擎能力 ----------

  /// 播放倍速（`ROADMAP.md` #52 倍速面板，河豚八档
  /// `0.25/0.5/0.75/1.0/1.25/1.5/1.75/2.0`）。
  ///
  /// 会话只负责「设进引擎 + 记住当前值」，**落盘交给页面**
  ///（`Settings.setPlaybackRate`）—— 会话层不 import 设置模块，
  /// 才能在测试/多实例下保持无副作用。
  double rate = 1.0;

  /// 缓冲时长（秒）。河豚三档 `60 / 120 / 300`，默认 60。
  ///
  /// 落到 mpv 是 `cache-secs`，在 [_applyPlayerOptions] 里落；
  /// 硬解失败重建（[_rebuildAsSoftware] → `_createPlayer`）会再落一次，
  /// 所以必须存在**字段**里，不能只当方法参数。
  int bufferSecs = 60;

  /// 片头跳过时长（`Duration.zero` = 不跳，对齐河豚滑块最左 `00:00:00`）。
  ///
  /// 只在「本次 open 没有续播位置」时生效 —— 续播优先，
  /// 否则用户上次看到 12:30，一进来被片头跳过拽回 00:00:90 就崩了。
  Duration skipHead = Duration.zero;

  /// 片尾跳过时长：**距离结尾还剩多少**开始触发（不是绝对位置）。
  Duration skipTail = Duration.zero;

  /// 片尾已触发的一次性哨兵（换集/重开要复位，否则第二集不跳）
  bool _tailFired = false;

  /// 片尾到点时回调 —— 页面挂「自动下一集」；没挂就跳到结尾停下。
  VoidCallback? onTailReached;

  /// 换集**静帧垫片**（2026-11-20）。
  ///
  /// 真机实测：自动连播从「播到最后一帧」到「下一集出画面」要 506ms（首帧 +465ms），
  /// 这 465ms 里 `Video` 是黑的、屏幕上是定格的上一帧 —— 用户体感就是「卡住」。
  /// 红果在同一位置是**画面直接接上**，所以这里把上一集最后一帧截下来当垫片，
  /// 盖在视频层上，等新一集首帧落地再 180ms 淡出。空窗仍在，但用户看不到黑/糊。
  Uint8List? transitionFrame;
  bool _padGrabbing = false;

  /// 抓一帧当垫片。只在「片尾自动续播」这条路上调 —— 那时画面还是最后一张有效帧。
  Future<void> grabTransitionFrame() async {
    if (_disposed || _padGrabbing || transitionFrame != null) {
      if (!_padGrabbing) {
        trace('player.pad.skip', 'disposed=$_disposed has=${transitionFrame != null}');
      }
      return;
    }
    _padGrabbing = true;
    final media = url;
    try {
      Probe.mark('mpv.screenshot.begin');
      final b = await Probe.seg(
          'mpv.screenshot', () => player.screenshot(format: 'image/jpeg'),
          slowMs: 12);
      if (_disposed || media != url || b == null || b.isEmpty) return;
      transitionFrame = b;
      trace('player.pad.frame', 'bytes=${b.length}');
      _notify();
    } catch (e) {
      trace('player.pad.fail', '$e');
    } finally {
      _padGrabbing = false;
    }
  }

  /// [start] 是否已经跑过（surface 等待/开流只跑一次）。
  bool _started = false;

  bool _disposed = false;

  /// D12（2026-12-06）：连续「speed < bitrate」的次数，用于丢帧归因（见 `_traceMpvStats`）。
  int _starveStreak = 0;

  /// O5（2026-12-07）：供详情页读取的「供给不足」信号。
  ///
  /// 会话自己**不能**降档：`_nextLowerQuality()` 只认 `hg://`（红果那套
  /// `1080P/720P/480P` 档位），而网盘的「档位」是**另一个文件** ——
  /// 换档必须由详情页挑一个更小的同名剧集文件重新转存播放。
  /// 所以这里只把判定暴露出去，动作交回详情页（见 `pan_detail_page._onStarveDown`）。
  int get starveStreak => _starveStreak;

  /// O3（2026-12-07）：本次 open 以来 `firstframe.lost` 的次数。
  ///
  /// 只做归因，不参与任何判定 —— 目的是把「首帧 32.85s」拆成
  /// 「首片慢 / 解码慢 / 看门狗重开 / 出画后又丢」四段（见 PLAN-播放链路优化 O3）。
  int _lostFrames = 0;

  /// 音频被打断后是否需要自动续播（`#78` · `AudioRouteSink`）。
  ///
  /// 两种打断在系统层面长得一样，语义完全不同：
  ///   - 来电 / 闹钟 / 语音助手 = **瞬时**丢失 → 对方结束后该继续放（`true`）
  ///   - 别的音乐 App 起播 / 拔耳机 = **用户主动离开** → 停了就是停了（`false`）
  ///
  /// 河豚的 `_beginAudioInterruption` / `_endAudioInterruption` 也是这个二分，
  /// 所以这里不引入新语义，只复刻它的判定。
  bool _resumeOnGain = false;

  /// 进入 duck 前的原始音量（`0..100`，与 `player.volume` 同量纲）。
  ///
  /// 为什么不交给系统 duck：原生侧 `setWillPauseWhenDucked(false)`，系统
  /// 自动压音量再升回来会有一段不可控的斜坡（MIUI 上尤其明显，能听到「渐弱
  /// 又渐强」）；改成收到 duck 事件后自己压到 30%、gain 时自己还原，
  /// 音量在 gain 那一刻**精确**回到原值。
  double? _preDuckVolume;

  /// `_open()` 的调用序号：连点选集时只让最后一次的结果生效，
  /// 免得先回来的旧响应把新流的状态/续播位置盖回去。
  int _openSeq = 0;

  /// 本次 `openUrl` 是否已经因「预取缓存脏」自动降级过一次。
  ///
  /// 只允许降级一次：缓存 404 → 删缓存 → 走原路；原路再失败就是真的播不了，
  /// 该按正常错误流程报给用户，不能在里面打转。
  bool _prefetchRetried = false;

  /// `player.open()` 发出时刻，用来算首帧空窗（`#39`）
  final Stopwatch _frameSw = Stopwatch();

  /// 首帧三段打点（C26）① **取流段**：`_open()` 进来 → 真正拿到可播地址。
  ///
  /// 这段里只有三件事：查预热表（`HgPrefetch.lookup`）、跨境取签名地址
  /// （`Api.hgPlay`）、解析 HLS master。**和 mpv 一点关系都没有** ——
  /// 以前只有一个总时长，网络慢和解码慢在日志里长得一模一样。
  final Stopwatch _fetchSw = Stopwatch();

  /// 三段结果（毫秒）。未走完的那段为 null。
  int? _fetchDoneMs;
  int? _decodeDoneMs;
  int? lastRenderMs;

  /// 三段打点来源标注（S0-A 补）：'open' = 冷开（`_open()` 走完全程），
  /// 'queue' = 队列命中（`playlist-next`，取流在预排时已做，记 fetch=0）。
  /// 2026-11-30 滑动实测 4 次 fetch/decode 全 null，因为 queue 路径从来没
  /// 启动过 `_frameSw`/`_fetchSw` —— 用来源字段区分，避免两种语义混进
  /// 同一个统计桶。
  String _spansSrc = 'open';

  /// 首帧落地的绝对时刻（[bootWatch] 口径），等渲染器回报 paint 用。
  int? _firstFrameWallMs;
  bool _paintReported = false;

  /// `_applyPlayerOptions()` 的完成句柄。
  ///
  /// `mpv_set_property` 是异步落到解码线程的，`cache-dir` /
  /// `demuxer-lavf-analyzeduration` 这类属性如果在 `open()` 之后才落，
  /// 对本次 load 完全无效（mpv 只在 loadfile 时读一次）→ open 前必须 await。
  Future<void>? _optsReady;

  /// 直连源站分片时 mpv 要带的请求头（2026-11-02 分片直连改造）。
  ///
  /// 服务端只下发 m3u8（做会员截断 + 广告过滤），ts 分片由客户端直连源站，
  /// 所以「伪装」这一环从服务端搬到了这里。实测 6 个源站里 4 家裸请求即可，
  /// 另外 2 家（dytt / maowushi）只校验 UA，一个浏览器 UA 就够。
  /// 若日后遇到校验 Referer 的源站，在这里补对应值即可（mpv 只认这一组）。
  static const Map<String, String> _mpvHeaders = {
    'User-Agent': 'Mozilla/5.0 (Linux; Android 13; Pixel 7) '
        'AppleWebKit/537.36 (KHTML, like Gecko) '
        'Chrome/120.0.0.0 Mobile Safari/537.36',
  };

  /// 黄果 HLS 的 CDN 认证值（每集不同，由取流接口下发）。
  ///
  /// 黄果是标准 AES-128 HLS，但 m3u8 和分片都要求带 `x-cdn-auth: <value>`
  /// （响应里 `cdn.authKey` / `cdn.authValue`）。mpv 的 httpHeaders 会应用到
  /// 该媒体的**所有**请求（m3u8 + 每个分片），所以只要起播时带上就够了。
  static String _hyAuth = '';

  /// 按 URL 决定 HTTP 头。目前只有黄果需要额外带一个 `x-cdn-auth`。
  static Map<String, String> _headersFor(String url) {
    if (_hyAuth.isEmpty || !url.contains('tjyyjk.cn')) {
      return _mpvHeaders;
    }
    return <String, String>{
      ..._mpvHeaders,
      'x-cdn-auth': _hyAuth,
    };
  }

  /// S1（2026-11-30）：把红果 http(s) 直链换成 127.0.0.1 代理地址。
  ///
  /// 开关 `kHgLocalProxyEnabled`；只对 http(s) **非 m3u8** 直链生效
  /// （黄果 HLS、采集源 playlist 走原路不动）。
  /// key 跟着地址走：代理地址在 `_hgKeyOf` 里复制一份映射，
  /// `_applyHgKey(代理地址)` 照样精确命中，不靠 values.last 兜底。
  /// 代理起不来 / 出错一律回退原地址 —— **绝不挡播放**。
  ///
  /// [canonical]：S4 缓存键（传 `hg://` 原地址）。红果每次 open 都重新
  /// mint 签名直链，按直链做键永远 miss；按 sid/集号做键才跨签名稳定。
  Future<String> _proxied(String real,
      {String? canonical, String? keyHex}) async {
    if (!kHgLocalProxyEnabled) return real;
    if (!real.startsWith('http') || real.contains('.m3u8')) return real;
    try {
      await HgProxyServer.instance.ensure();
      // id 用「稳定键」的指纹：同一集重播/回拖命中同一条路由 + 同一份缓存。
      final id = 'hg${(canonical ?? real).hashCode.toRadixString(16)}';
      // S2：有 key 就走解密路由（代理出明文，mpv 不再吃 decryption_key）。
      if (kCencDecryptEnabled && keyHex != null && keyHex.isNotEmpty) {
        final url = HgProxyServer.instance.publishDecrypt(id, real, keyHex);
        trace('proxy.on.dec', 'id=$id routes=${HgProxyServer.instance.routeCount}');
        // 遗留⑤：moov 预解析挪到预热/发布时刻，首播不再付那 300+ms。
        unawaited(HgProxyServer.instance.prepareDecrypt(id));
        return url;
      }
      final url =
          HgProxyServer.instance.publish(id, real, cacheKey: canonical != null ? id : null);
      final key = _hgKeyOf[real];
      if (key != null && key.isNotEmpty) {
        _hgKeyOf[url] = key;
      }
      trace('proxy.on', 'id=$id routes=${HgProxyServer.instance.routeCount}');
      return url;
    } catch (e) {
      trace('proxy.off', '$e');
      return real;
    }
  }

  /// 某个真实地址当前该用的 key（精确命中，miss 时回退最近的）。
  String _keyFor(String real) {
    final k = _hgKeyOf[real];
    if (k != null && k.isNotEmpty) return k;
    return _hgKeyOf.isNotEmpty ? _hgKeyOf.values.last : '';
  }

  /// 红果（番茄）短剧的 AES 密钥，**按真实播放地址存**。
  ///
  /// 为什么不用单个字段（2026-11-07 真机踩到的坑）：
  /// 构造函数里有一句 `unawaited(_directUrlOf(url))` 做起播预热，
  /// `_open()` 里还会再 await 一次 —— **同一个 hg:// 会发两次取流请求**。
  /// 换集时两次响应顺序不定，后到的旧响应会把 `_hgKey` 盖成上一集的 key，
  /// 于是新集拿旧 key 去解，画面直接花屏/失败（实测第 3 集「播放失败」）。
  /// 按 url 存就没有这个问题：谁写的都不影响别人，取的时候按 target 精确匹配。
  final Map<String, String> _hgKeyOf = {};

  /// 首播失败（缓存里的旧签名地址）只允许自动重解析一次，防循环。
  int _staleUrlTries = 0;

  /// T89：`-8`（恢复点落在实际数据之外）后「清 startAt 整段重开」的次数。
  ///
  /// 上限 2，成功一次就清零（见 `_open()` 里 `MdkEosRestart` 那一支）。
  /// 不清零的话，一次撞洞会把这条会话后面所有换集都算进配额里。
  int _eosRestartTries = 0;

  /// codec 错误后依次尝试的档位（空串 = 服务端默认档）。
  static const List<String> _defLadder = <String>['', '720P', '540P', '480P'];

  /// 非空时覆盖本次取流请求的 q。
  static String? _qOverride;

  /// 本进程内「确认解不了的档位」黑名单（key = 伪协议档位标识，
  /// 形如 `hg://<sid>/<ep>?q=720P`）。
  ///
  /// 为什么必须有它（2026-12-01 根治 bytevc/AVS3 反复犯错）：
  /// 红果的清晰度档里混着 AVS3 编码（字节 bytevc1/bytevc2/bvc2），libmpv
  /// **确定不支持 AVS3**。服务端下发的 `codec_type` 标签又双向不可靠
  /// （既有「AVS3 标成能播的 hevc」、也有「hevc 标成 bytevc1」），所以
  /// 11-26/11-29 按标签硬过滤反复翻车。唯一确定可靠的信号是 libmpv 实测报错
  /// （`Failed to initialize a decoder for codec ''`）——它说这条档位解不了，
  /// 就是真的解不了。这里把「报过错的那一条档位」记下来，选档时跳过，
  /// 第一次踩坑、第二次就自动绕到能解的档，不再卡死在错误态。
  static final Set<String> _badCodecUrls = <String>{};

  /// 下一次取流是否走 `force=1`（绕过服务端缓存重新 mint 直链）。
  static bool _forceNextFetch = false;

  /// 2026-12-27：按「sid/ep」点名强制重取（换 CDN 线）的集合。
  ///
  /// 与全局 [_forceNextFetch] 的区别：`_hardReopen` 重开时并发可能有别的集
  /// （下一集预热）先调 `_hgPlayOnce` 把全局开关吞掉，导致真正要换线的那一集
  /// 又拿回旧地址。这里按集键记，`_hgPlayOnce` 取到自己的键才消费。
  static final Set<String> _forceFreshKeys = <String>{};
  static const int _hgKeyMax = 24;

  final List<StreamSubscription> _subs = [];

  Timer? _progressTimer;

  /// 续播后的复核定时器（防 HLS 把位置丢回片头）
  Timer? _resumeWatch;

  /// 故障注入定时器（仅 DEBUG + `--dart-define=FORCE_HWDEC_FAIL_MS=<ms>`）
  Timer? _faultTimer;

  /// 伪解码失败的延时；`0` = 关闭（默认，release 恒为 0）。
  ///
  /// 为什么需要这个开关：硬解降级（[_rebuildAsSoftware]）只在
  /// `player.errorStream` 带 `codec` / `mediacodec` / `surface` 字样时才进入，
  /// 而真机极难稳定制造 MediaCodec 失败 —— `ROADMAP.md` §5.18 §五 试过
  /// 冷启连点片 / 切后台回前台 / 返回箭头快速连切三种，全都不触发
  /// （`h264_mediacodec: Both surface and native_window are NULL` 只到
  /// `stream.log` 的 warn 级，升不到 `stream.error`）。
  /// 没有注入，改动④「重建保位置」就只有代码走读 + 单测，没有真机日志。
  ///
  /// 注入走的是**与真实报错完全相同的入口** [_onStreamError]，
  /// 连 [_isCodecFailure] 判定都真实执行 —— 唯一差别是谁把这条错误交上来。
  static const int _faultHwdecFailMs =
      int.fromEnvironment('FORCE_HWDEC_FAIL_MS', defaultValue: 0);

  /// 注入用的**伪造错误串**（`#81` 改动②的验证管道）。
  ///
  /// 为什么需要可覆盖：默认串带 `codec` ⇒ 一定被 [_isCodecFailure] 吃掉、
  /// 走降级重建，**永远落不到** UI 的文案分支；要验证「引擎串 → 河豚口径
  /// 中文」这条映射，就必须能喂一个**非 codec** 的串进同一个入口。
  ///   `--dart-define=FAULT_HWDEC_MSG="Failed to open https://x/y"`
  ///     ⇒ 不走降级 ⇒ `errorText` = 「当前播放源加载失败」并被 UI 画出。
  /// 生产路径不受影响（默认值不变，且整条注入只在 [kDebugMode] 生效）。
  static const String _faultMsg = String.fromEnvironment(
    'FAULT_HWDEC_MSG',
    defaultValue: 'Could not open codec.',
  );

  /// 已经为「掉回片头」补了几次 seek
  int _resumeFix = 0;

  /// 用户**主动**跳转的累计序号（2026-11-16，iOS「从头播又被拽回记忆点」）。
  ///
  /// 机制：`_resumeTo` 会等流跑起来，最长轮询 15 秒；`_watchAfterResume`
  /// 之后每 2 秒复核一次，只要「位置比目标落后 20 秒以上」就认为 demuxer
  /// 掉回片头，**再 seek 回记忆点**，最多补 3 次。
  ///
  /// 这套兜底对「源站 seek 不稳」是对的，但它分不清两种掉回：
  ///   · demuxer reload 导致的非自愿掉回 → 该补；
  ///   · **用户自己拖到 0:00 / 点了从头播** → 绝对不能补。
  /// iOS 起播慢（首次 open 常 2~3 秒），用户刚好在这段窗口里拖到片头，
  /// 于是人刚看到 00:00，两秒后被 `_watchAfterResume` 拽回 25:31 ——
  /// 龙哥报的「选择从开头播放，总会自动跳到上次记忆点」就是这个。
  ///
  /// 现在的约定：**任何一次 `seek()` 都让所有续播校正立即作废**。
  /// 用户的手，优先级高于我们的兜底。
  int _userSeekSeq = 0;

  /// VO 重建前的播放位置（`VideoOutput.Resize` → mpv reload demuxer）。
  ///
  /// 重建是 media_kit 内部的：surface 尺寸与真实解码尺寸不相等时，
  /// 原生 `onSurfaceAvailable` 会建新 surface，`widListener()` 里
  /// `vo=null` + `seek(0)` —— 位置就这么没了。**尺寸变化不该改变播放位置**，
  /// 所以拆之前记一份，新首帧回来后对不上就补一次。
  Duration? _posBeforeVoLoss;

  /// 本次重建的补位是否已经做过（一次就够，不做循环重试）
  bool _voRestoreDone = false;

  /// [firstFrame] 的落位标记（`#39`）。`videoParams` 会持续回报（换分辨率、
  /// 拖动后重建解码器），只有第一次算「首帧」；换集时由
  /// [_resetPlaybackState] 复位。
  bool _frameLogged = false;

  // ---------- 状态（渲染器读它） ----------

  bool playing = false;
  bool buffering = true;
  bool completed = false;
  String? error;

  /// 这条内核（libmpv）**确认解不了当前码流**（2026-12-02）。
  ///
  /// 置位条件：`player.errorStream` 连续三次都含 `codec`（换档阶梯走完），
  /// 说明不是签名过期、不是档位选错，是 libmpv 对这个容器/加密方式没办法。
  /// 实测样本：《万妖图录传第一季》5 档全 bytevc，每次都
  /// `vd: Failed to initialize a decoder for codec ''`。
  ///
  /// 渲染器据此在错误态多给一行「用兼容内核播放」（进 `MdkPlayerPage`）。
  /// 换集 / 重开时由 [_resetPlaybackState] 清零。
  bool codecUnsupported = false;

  /// **给用户看的**失败文案（`ROADMAP.md` #81 改动②）。
  ///
  /// 与 [error] 分工，两者同生同灭（[error] 非空 ⇔ 本字段非空）：
  ///   - [error] 存**引擎原始串**（`Could not open codec.` / `Failed to open
  ///     ...` 等），只进 `debugPrint` / `trace` / 关于页，供排障定位；
  ///   - 本字段存**河豚口径的中文整句**（「设备可能无法播放」等），
  ///     UI 只画这一条。
  ///
  /// 为什么必须分开（Observed 证据）：改前 `video_player_view` 的
  /// `_buildError()` 直接把 [_error] 甩到屏幕上，用户在「播放失败」下面
  /// 看到的是英文 `Could not open codec.`。而河豚全量中文文案里
  /// `硬解` / `软解` / `内核` **0 命中**（`.tmp/hetun_libapp_strings.txt`
  /// 全量扫描）—— 河豚用户侧永不提解码器，只说「解码失败 / 播放失败 /
  /// 设备可能无法播放」。引擎术语外泄即是偏离复刻（规则 13）。
  String? errorText;

  /// 服务端 `errCode`（`gone` / `codec` / `upstream` / `login_required`），
  /// 与 [error] 同生同灭。
  ///
  /// 为什么要在会话层留一份：错误真正落地的地方是 `_open()` 的 catch，
  /// 而 UI（`video_player_view._buildError`）只能看到 [errorText] 这句人话。
  /// 改前 UI 靠「文案里有没有『试看』」猜是不是会员闸门 —— 未登录那句
  /// 「登录后免费看前 5 集，开通会员看全集」不含「试看」，于是被当成通用
  /// 播放失败（2026-11-23 真机 13:47 包实测，Codex #169）。机器原因归机器
  /// 判：这里原样存 errCode，UI 按 code 分支，不再解析中文。
  String? errorCode;

  /// 闸门的 `need`（`login`=未登录 / `member`=非会员），仅 `login_required` 有值。
  String? errorNeed;

  /// **报错时刻的播放位置**（`#83`「恢复即清错」的判据基准）。
  ///
  /// null = 当前无错误；非 null = 有错误，且这是它落地那一刻的 `position`。
  ///
  /// 为什么用「位置」当恢复判据，不用 `playing == true`：
  /// 报错瞬间 mpv 的 `playing` **往往还挂着 true**。实测 2026-10-30
  /// 15:09:41 pid 20896：`Failed to open ...` 报错时 `player.playing`
  /// 一直为真，报错后也没掉。拿 playing 判恢复 ⇒ 错误刚弹出来那一帧
  /// 就会被清掉，错误态永远看不见。而真卡死时位置是钉住不动的 ⇒ 不误清。
  Duration? _errAtPos;

  /// **最后一次报错的墙上时钟**（`#91` ND-3 的静默判据基准）。
  ///
  /// 为什么光有 `_errAtPos` 不够：断网后 mpv 仍在烧本地缓存，`position`
  /// 以 1x 继续前进（实测能推 60s+，`cache-secs=60`），于是
  /// `v > e0 + 1s` 在报错后**恰好 1 秒**就成立 ⇒ 错误态被自己清掉，
  /// 用户对着冻住的画面却看不到任何提示，也没有「重试」可点。
  /// 仅凭 position 前进无法区分「网络恢复」和「正在烧缓存」—— 两者速率相同。
  ///
  /// 真正的区分器是**报错流的静默**：网络真断时 mpv 以 ~10Hz 重报
  ///（`#91` 实测 11:22:18.952 起 `tcp: Failed to resolve hostname` 持续
  /// 2 分钟以上），静默永远不成立；等网络回来 mpv 停止报错、位置又真的
  /// 在走，两个条件才同时成立。ND-1 的 10Hz 无限重报也因此不再触发误清
  /// —— 它从「耗电噪音」降级为「恰好是正确的否决信号」。
  DateTime? _errAtWall;

  /// **本段错误「第一枪」的位置**（`#82` ND-2 判据的专用基准，与 [_errAtPos] 分家）。
  ///
  /// 为什么必须和 [_errAtPos] 分开：两者要的是**相反的**时间语义 ——
  ///
  /// - `position-forward` 问的是「**最近一次**报错之后又走了一秒？」
  ///   ⇒ 基准必须跟着每条 error 刷新（[_errAtPos]，语义见上）；
  /// - `isBeyondCache` 问的是「**累计**走了多远，是否已超过物理缓存上限？」
  ///   ⇒ 基准必须**冻在本段错误的第一枪**，一动就废。
  ///
  /// 实测缺陷（`Observed`，`:828` 原始实现）：两条判据共用一个 `_errAtPos`，
  /// 而它在 `_onStreamError` 里每条 error 都刷新（ND-1 风暴下 ~10Hz）。
  /// 于是风暴态下 `pos - errAt` 恒 ≈ 0.1s，`isBeyondCache` **恒为 false** ——
  /// 与 `cache-secs` 档位无关、与网络构造无关、与代理无关。
  /// 换句话说：`position-beyond-cache` 这条出口此前是**死代码**，
  /// 永远被 `position-forward` 遮蔽（后者阈值 `e0+1s`，比 60s 门槛早 59 秒
  /// 开火；且它唯一的两项否决 `quiet`/`buffering` 恰好就是前者的生存空间）。
  ///
  /// 赋值纪律：只在 `_errAtPos == null`（本段错误的第一枪）时写入，
  /// 与 [_errAtPos] 同生同灭（五个清空点同步复位）。
  Duration? _errFirstPos;

  /// 报错流需静默多久，才承认 position 前进代表「播放真的恢复了」。
  ///
  /// 取 5s：HLS 重连的单次重试间隔约 1~3s，短于此会把「重试中又报一次」
  /// 误当静默；再长则正常恢复后遮罩白挂太久。
  static const Duration _errQuietWin = Duration(seconds: 5);

  /// 缓冲物理上限（秒）。`cache-secs` 三档 60/120/300，`<=0` 回落默认 60。
  ///
  /// 抽成静态方法是为了让 `#82` ND-2 的判据能被单测直接钉死 ——
  /// 它是一条**物理边界**，不是 UI 偏好，必须可回归。
  static int cacheSecsOf(int bufferSecs) => bufferSecs <= 0 ? 60 : bufferSecs;

  /// `#82` ND-2 判据：`position` 相对报错点的前进量是否已越过缓冲物理上限。
  ///
  /// 语义：断流瞬间本地缓存最多只够再推 `cache-secs` 秒，越过这条线的那段
  /// 内容只可能来自网络 ⇒ 播放真的恢复了，此时 `quiet` / `buffering`
  /// 两项否决（它们只用于区分「烧缓存」与「真恢复」）已无区分力。
  static bool isBeyondCache(
          Duration pos, Duration errAt, int bufferSecs) =>
      pos - errAt > Duration(seconds: cacheSecsOf(bufferSecs));

  /// [judgeByPosition] 的裁决结果。`none` = 还没恢复，别动遮罩。
  ///
  /// 命名带 `position-` 前缀，是为了让它与 `trace` 里的两条 why 串一一对上：
  /// `'position-beyond-cache'` / `'position-forward'`。
  static const String _whyBeyond = 'position-beyond-cache';

  /// `#82` ND-2 判据合成：`position` 这一跳是否构成「播放真的恢复了」。
  ///
  /// 抽成**纯函数**（全部输入是标量与 `DateTime`，不碰任何实例状态）——
  /// 因为这块出过一次「判据本身没错、被另一条判据结构性遮蔽」的缺陷，
  /// 而遮蔽只在真机的风暴态下现形，靠人肉回归抓不住。纯函数可以被单测
  /// 逐条钉死：见 `test/nd2_beyond_cache_test.dart` 的 `judgeByPosition` 组。
  ///
  /// 两条出口，优先级 beyondCache > forward：
  ///
  /// **forward**（`#83` 改动 A）：`quiet && !buffering && pos > lastErrPos + 1s`。
  /// `#91` ND-3 的教训 —— 断网后 mpv 烧本地缓存时 position 仍以 1x 前进
  ///（实测 errAt=0:03:12.606 → pos=0:03:13.646，报错后**恰好 1 秒**即误判
  /// 「已恢复」），遮罩撤了、画面冻着，用户连「重试」都点不到。故加两项否决：
  /// ① 报错流未静默（`errAtWall`）⇒ 网络没回来，这是烧缓存；
  /// ② 仍在 buffering ⇒ demuxer 在等数据，同样不构成恢复证据。
  ///
  /// **beyondCache**（`#82` ND-2）：报错流静默是「网络回来了」的**充分**而非
  /// **必要**条件 —— mpv 可以一面以 ~10Hz 重报（ND-1 风暴）、一面把流继续往前推。
  /// 此时 `errAtWall` 被每条重报刷新 ⇒ `quiet` 永不成立 ⇒ 遮罩永久盖在
  /// 正在播的画面上（实测 `_n1_t6`：遮罩已上屏，背后 position 仍推进 113s）。
  /// 物理破法（与 `#91` ND-3 同一常量）：`cache-secs` 是缓冲的物理上限 ——
  /// 断流后本地缓存最多只够再推 `bufferSecs` 秒（三档 60/120/300，见
  /// [applyBuffer]）。累计前进量一旦越过这条线，那段内容只可能来自网络，
  /// 不可能是烧缓存 ⇒ 恢复成立，且**免于 `quiet` / `buffering` 两项否决**
  ///（这两项本就为「区分烧缓存与真恢复」而设，越过物理上限后已无区分力）。
  ///
  /// **基准必须分家**（这条是 ND-2 三轮真机回归后定案的）：
  /// `lastErrPos` 每条 error 都刷新（forward 要的就是「最近一次之后」）；
  /// `firstErrPos` 冻在本段错误第一枪（beyondCache 要的是「累计」）。
  /// 两者共用同一个变量时，风暴态下 `pos - anchor ≡ 0.1s` ⇒ beyondCache
  /// 恒 false，且 forward 的阈值（1s）比 60s 门槛早 59 秒开火 ⇒ 后者被完全遮蔽，
  /// `position-beyond-cache` 沦为死代码。详见 [_errFirstPos]。
  /// ND-7 纯判据：`completed` 到达时，这次是不是**广告分片**放完了。
  ///
  /// 中插广告是一条独立的短分片，放完 mpv 就抛 `completed`。此时：
  ///   - `errPending == false`（健康流，不是断流）；
  ///   - `nearEnd` 拿**分片自己**的 `duration`（几十秒）当基准，天然成立。
  /// 两个既有判据都拦不住 ⇒ 屏上画「已播完 / 重播」，正片还剩大半个小时。
  ///
  /// 目标值来自真机：河豚在《小城良方》第07集中插 AD 播完那一刻
  ///（2026-10-31 17:46，连拍 12 帧 `artifacts/rrr_hetun/n9/f01..f12.png`）
  /// **不弹「已播完」，正常续播** ⇒ 我方缺陷。
  ///
  /// 判据用「会话内最长 duration」当正片锚：广告分片一定比正片短。
  /// [margin] 取 30 秒 —— 正片与广告的时长差远大于它；而整集只有 40 秒级的
  /// 超短剧不会被误判（40s-30s < 广告 20s 不成立），宁可漏拦也不误伤。
  /// 片尾容差：`min(60 秒, 时长的 15%)`（T76）。
  ///
  /// 为什么不再写死 60 秒：`position >= duration - 60s` 在**整集 < 60 秒**
  /// 时恒成立（`duration - 60s` 是负数），于是任何 `completed` 都被当成
  /// 「播到片尾」。实测一张 58.05 s 的卡片在 `pos=36.039` 就被判播完、
  /// 直接跳下一集（T73/T71 现场记录）。
  ///
  /// 15% 的依据：短剧常见 45~90 秒一集，片尾字幕 + 源站虚标合计在
  /// 5~13 秒量级；15% 对 58 s 是 8.7 s、对 90 s 是 13.5 s，正好盖住，
  /// 又不会把中段算成片尾（40 s 的 15% 只有 6 s）。
  /// 长片不受影响：1042 s 的 15% 是 156 s > 60 s，取 60 s 与改前一致。
  static Duration eofTolerance(Duration dur) {
    if (dur <= Duration.zero) return Duration.zero;
    final int pct = dur.inMilliseconds * 15 ~/ 100;
    return Duration(milliseconds: pct > 60000 ? 60000 : pct);
  }

  /// `completed` 到底算不算「播到片尾」（T76 换掉原来写死的 60 秒）。
  ///
  /// `duration <= 0` 一律 false：没有时长就没有基准，此时任何判定都是瞎猜
  /// —— 换集瞬间内核会把 `duration` 清成 0，旧逻辑正是在这一刻判出
  /// `premature end of stream`。
  static bool isNearEnd({required Duration pos, required Duration dur}) {
    if (dur <= Duration.zero) return false;
    return pos >= dur - eofTolerance(dur);
  }

  /// 换集瞬间的 `completed` 是**旧媒体**的尾巴，不是新流的 EOF（T76）。
  ///
  /// 现场（artifacts/t76 采集，13:2x 真机 trace）：
  /// ```
  /// 192972ms player.episode.completed / player.episode.end pos=0:03:26.511 dur=0:03:31.000
  /// 193283ms player.open.call seq=2
  /// 193388ms player.completed.spurious pos=0:03:26.771 dur=0:00:00.000 errAt=- err=false
  /// ```
  /// 第二次 `completed` 落在 `player.open()` 在飞的那 478 ms 里，`pos` 是旧值、
  /// `dur` 已经是 0 ⇒ 旧判据 `!nearEnd` 成立 ⇒ 落 `premature end of stream`。
  /// 唯一的真相是：**open 还没结束，这段流连首帧都还没有**。
  static bool isStaleCompleted({required bool openInFlight}) => openInFlight;

  /// 片尾已经交给页面处理后，旧媒体迟到的 `completed` 不得再判错误。
  static bool isCompletedAfterTail({required bool tailFired}) => tailFired;

  /// 能不能拿这次 `completed` 判「断流」：首帧没落地就不许判（T76）。
  ///
  /// 没有画面 ⇒ 这段流根本没开始播 ⇒ 它不可能「播到一半断了」。
  /// 真断流的那一枪由 `errorStream` 或首帧看门狗（`_ffWatchdog`）负责，
  /// 不靠这条 `completed`。
  static bool mayJudgePremature({required bool firstFrame}) => firstFrame;

  static bool isAdSegmentCompleted({
    required Duration duration,
    required Duration? anchor,
    Duration margin = const Duration(seconds: 30),
  }) {
    if (anchor == null) return false;
    if (duration <= Duration.zero) return false;
    return duration < anchor - margin;
  }

  static PositionRecovery judgeByPosition({
    required Duration pos,
    required Duration lastErrPos,
    required Duration firstErrPos,
    required DateTime? errAtWall,
    required DateTime now,
    required bool buffering,
    required int bufferSecs,
    required Duration quietWin,
  }) {    final quiet = errAtWall == null || now.difference(errAtWall) >= quietWin;
    if (isBeyondCache(pos, firstErrPos, bufferSecs)) {
      return PositionRecovery.beyondCache;
    }
    if (quiet && !buffering && pos > lastErrPos + const Duration(seconds: 1)) {
      return PositionRecovery.forward;
    }
    return PositionRecovery.none;
  }

  /// why 串的唯一来源，避免调用点再手写一遍字面量。
  static String whyOf(PositionRecovery r) => switch (r) {
        PositionRecovery.beyondCache => _whyBeyond,
        PositionRecovery.forward => 'position-forward',
        PositionRecovery.none => 'none',
      };

  /// **首帧是否已解出**（`#39`）。
  ///
  /// 为什么不能用 `duration > 0` 当「有画面」的判据：`duration` 是
  /// **demuxer 属性**，HLS 的 playlist 一解析完就有值，但此刻解码器可能
  /// 一帧都还没吐；反过来软解慢的机器上 duration 也可能晚于首帧。
  /// 两者不是同一件事，用 duration 当海报撤场判据 ⇒ 海报先走、画面后到，
  /// 中间露一段纯黑 —— 就是 `#39` 报的那个黑屏。
  /// 真正的「用户看到画面」信号只有 `player.videoSizeStream`（宽高只有
  /// 解出一帧才知道，见 [_bindStreams]），所以在此单独记一个布尔。
  bool firstFrame = false;

  /// 起播等待期的**用户可见提示**（空串 = 不显示）。
  ///
  /// 背景：#67 把起播点前移到 `Media.start` 之后，续播不再闪片头，
  /// 但首帧从 4.8s 变成 8.5~10.5s —— 这段时间**全程黑屏（只有海报）**。
  /// 用户的原话：「8.5s 才能看到画面，用户会觉得卡，可以动态提示用户
  /// 当前正在做什么，有进度显示，用户才愿意等。」
  ///
  /// 所以不是去硬压时长（HLS 定位+拉首分片的物理开销压不掉），而是
  /// **把等待过程讲清楚**：告诉用户它在定位到哪一分一秒、还是已经在解码。
  /// 文案全部是中文短句，与河豚的「加载中 / 请稍候」同一语域。
  String loadingHint = '';

  /// 从 `player.open()` 发出到首帧落地的时间（`#39` 空窗量测）。
  /// 只在 debug 打点里用，未解出首帧时为 null。
  int? firstFrameMs;

  /// **解码器实际解出的帧尺寸**（最近一次 `videoParams` 回报，像素）。
  ///
  /// 与 [videoSizeHint] 不是一回事：那个是起播前从 HLS master 的
  /// `RESOLUTION=` 预置的**猜测值**（只为躲开 `SetSurfaceSize` 重建黑窗，
  /// 见 `#39` 第二层）；这个是**真实解码尺寸**，换清晰度 / 换集自动更新。
  ///
  /// 为什么要单独落地（`#90`）：
  /// 全屏用 `BoxFit.cover` 时，**片源比窗口窄**就必然裁上下 —— 烧录在画面
  /// 底部的字幕跟着被切掉半截（实测 `shots/_90_a2~a4.png`：底部白字末行
  /// `y=1079`，正好是屏幕最后一行，距底 0px）。要按宽高比选 fit 策略，
  /// widget 层必须读得到真实尺寸；原来 `videoParams` 回调只拿宽高判首帧，
  /// 尺寸本身没存。null = 还没解出过帧。
  Size? _videoSize;

  Size? get videoSize => _videoSize;

  /// 写尺寸时打点：谁把 360x640 换成 640x360 的，就靠这一行抓。
  /// 只在**横竖互换**或首次赋值时打（普通换清晰度太吵）。
  /// 尺寸变化通知（2026-12-03）：首页靠它**同帧**重排版式。
  ///
  /// 为什么不用 `positionOut` 顺带：那个是 100ms 一跳，跨方向切剧时版式
  /// 会滞后 340~470ms（实测 n=4），用户看到「先出一个横屏画面、随后铺满」。
  final ValueNotifier<Size?> videoSizeOut = ValueNotifier<Size?>(null);

  set videoSize(Size? v) {
    final Size? old = _videoSize;
    _videoSize = v;
    videoSizeOut.value = (v != null && v.width > 0 && v.height > 0) ? v : null;
    if (v == null || v.width <= 0 || v.height <= 0) return;
    final bool flip = old != null &&
        old.width > 0 &&
        old.height > 0 &&
        ((old.width > old.height) != (v.width > v.height));
    if (old == null || flip) {
      final List<String> st = StackTrace.current.toString().split('\n');
      // 只留**本工程**的帧：异步栈里前几层都是 <asynchronous suspension>，
      // 过滤掉它们才看得到真正的调用者。
      final List<String> mine = <String>[];
      for (final String line in st) {
        final String t = line.trim();
        if (!t.contains('heihei/')) continue;
        if (t.contains('playback_session.dart:')) {
          // 去掉包名前缀，只留 文件名:行:列 + 方法名
          mine.add(t.replaceAll('package:heihei/', ''));
        }
        if (mine.length >= 4) break;
      }
      trace('vs.set', '${v.width.toInt()}x${v.height.toInt()}'
          '${old == null ? ' first' : ' FLIP from ${old.width.toInt()}x${old.height.toInt()}'}'
          ' :: ${mine.join(' | ')}');
    }
  }

  /// 本工程调用栈（最多 [n] 帧），用来定位「谁把它弄停了」这类问题。
  String _myStack([int n = 3]) {
    try {
      final List<String> st = StackTrace.current.toString().split('\n');
      final List<String> mine = <String>[];
      for (final String line in st) {
        final String t = line.trim();
        if (!t.contains('package:heihei/')) continue;
        mine.add(t.replaceAll('package:heihei/', ''));
        if (mine.length >= n) break;
      }
      return mine.join(' | ');
    } catch (_) {
      return '-';
    }
  }

  /// 待稳定尺寸 + 去抖定时器（见 [_applyStableVideoSize]）。
  Size? _pendingVSize;
  Timer? _vSizeTimer;

  /// 尺寸去抖：**只接受稳定的那个值**（2026-11-29 真机）。
  ///
  /// 现场（1.0.10 / iOS 26.6.1，每次翻片都重演）：
  /// ```
  /// vs.set 1920x1080 FLIP from 1080x1920 :: _bindStreams
  /// player.firstframe.hold preset=1920x1080 actual=1080x1920
  /// player.firstframe 1920x1080 +804ms        ← 画面出来了
  /// feed.orient ... 1920x1080 land=true       ← 版式再翻一次（整屏 ↔ 16:9 带）
  /// ```
  /// mpv 对带旋转信息的 HLS 会先报「编码尺寸」、几百毫秒后再报「显示尺寸」。
  /// 那一瞬间的横竖翻转会被首页当成「这条片是横屏」⇒ 版式从满窗切成 16:9 带、
  /// 播放器盒子尺寸跟着变 ⇒ media_kit 再 `SetSize` ⇒ VO 重建 ⇒ 又一次
  /// `firstframe.lost` + 重新解码。用户看到的就是「翻页卡一下，画面还跳一下」。
  ///
  /// 所以：首帧立刻生效（海报要按时撤），之后每次变化都等 320ms 确认；
  /// 期间又变了就重新计时 —— 抖出来的中间值永远不会落到 UI 上。
  void _applyStableVideoSize(Size sz) {
    if (_videoSize == null) {
      videoSize = sz;
      _notify();
      return;
    }
    if (_videoSize == sz) {
      _vSizeTimer?.cancel();
      _vSizeTimer = null;
      _pendingVSize = null;
      return;
    }
    _pendingVSize = sz;
    _vSizeTimer?.cancel();
    _vSizeTimer = Timer(const Duration(milliseconds: 320), () {
      final Size? p = _pendingVSize;
      _pendingVSize = null;
      _vSizeTimer = null;
      if (_disposed || p == null || _videoSize == p) return;
      videoSize = p;
      trace('vs.stable', '${p.width.round()}x${p.height.round()}');
      _notify();
    });
  }

  /// 当前片源是不是**竖屏视频**（9:16 短剧这类，高度 > 宽度）。
  ///
  /// 2026-11-13 用户报「竖屏短剧全屏后是横屏」：全屏一律锁 landscape，
  /// 竖屏片源被塞进横屏窗口，`BoxFit.contain` 居中后左右两条大黑边。
  ///
  /// 判据放这里而不是各页面各写一份（RULES C4）：详情页内嵌点的全屏、
  /// 播放页自己的全屏按钮、播放页进场方向锁，三处必须同一口径，
  /// 否则会出现「内嵌点进去是竖的、从历史进来是横的」。
  ///
  /// 实际判据在顶层纯函数 [isPortraitVideoSize]（可单测，见
  /// `test/portrait_video_test.dart`）。
  bool get isPortraitVideo => isPortraitVideoSize(videoSize, url);

  Duration position = Duration.zero;
  Duration duration = Duration.zero;

  /// 会话内见过的最长 `duration` = 正片时长锚（ND-7）。
  ///
  /// 中插广告分片会让 mpv 把 `duration` 报成几十秒，`completed` 随即到达。
  /// 只看当前 `duration` 的话，`nearEnd`（`position >= duration - 容差`）
  /// 对短分片天然成立 ⇒ 判据全过 ⇒ 屏上画「已播完 / 重播」，而正片还有
  /// 大半个小时。取历史最大值当锚，广告分片一定短于它。
  /// 换集时由 [_resetPlaybackState] 清空。
  Duration? _maxSeenDuration;

  /// 高频出口。弹幕层靠 [positionOut] 对齐时间轴（每几十毫秒一次），
  /// 靠 [durationOut] 决定时间轴总长。
  final ValueNotifier<Duration> positionOut;
  final ValueNotifier<Duration> durationOut;

  /// 错误态出口：详情页据此撤掉弹幕层（否则会飘在错误提示上面）。
  final ValueNotifier<bool> errorOut;

  bool _ownsPositionOut = false;
  bool _ownsDurationOut = false;
  bool _ownsErrorOut = false;

  /// 每 5 秒 + 会话销毁时回调（进度落盘）。**由创建者设置一次**：
  /// 详情页持有会话，所以详情页把自己的 `_onProgress` 挂上来。
  void Function(Duration pos, Duration dur)? onProgress;

  /// 预建 native surface 用的尺寸提示（逻辑像素）。
  ///
  /// 这里**只是建 surface 的初始尺寸**，真正的画面尺寸由
  /// `player.videoSizeStream` 驱动 `SetSurfaceSize` 纠正 ——
  /// 与 widget 的布局尺寸无关（读 `media_kit_video-1.3.1` 源码确认），
  /// 所以渲染器换尺寸/重新挂载都不会引发尺寸协商失败。
  Size surfaceHint = const Size(1280, 720);

  /// 建 surface 时把逻辑像素换成物理像素用
  double devicePixelRatio = 3.0;

  /// **视频真实像素尺寸**（`#39` 第二层修复的核心）。
  ///
  /// 来源：HLS master playlist 的 `#EXT-X-STREAM-INF:...RESOLUTION=1920x1080`
  /// （见 [_resolveMaster]）。HLS 的 media playlist（variant 表）里**没有**
  /// 任何分辨率信息，所以除了 master 这一行，起播前拿不到真实尺寸。
  ///
  /// 为什么要它：`_ensureSurface()` 若用「渲染器逻辑尺寸 × dpr」建 surface
  /// （实测 393x851 × 2.75 = 1080x2340，整屏物理高），等真首帧到达
  /// `videoParams` 报 1920x1080 时，`real.dart` 的 `isSame` 不成立 ⇒
  /// `SetSurfaceSize(1920,1080)` ⇒ 原生 `onSurfaceAvailable` 建新 surface ⇒
  /// `VideoOutput.Resize` 回一个新 `wid` ⇒ `widListener()` 把 `vo` 设成 null
  /// 再设回去 + `await player.seek(Duration.zero)` ⇒ 解复用器 `hr-seek 到 0`、
  /// 重开 mediacodec、重拉 5.68s 分片 —— **实测 1900ms 纯黑**（7345→9245ms）。
  /// 预置成真实尺寸后，`videoParams` 首报命中 `isSame` 走早退，整条重建不发生。
  ///
  /// 拿不到（非 m3u8 / master 无 RESOLUTION / 请求失败）时为 null，
  /// 退回旧路径 —— 那时靠 [firstFrame] 的重建感知兜底（见 [_bindStreams]）。
  Size? videoSizeHint;

  /// `CDN host → 上次实测解码尺寸`。
  ///
  /// 为什么要有它：master 的 `#EXT-X-STREAM-INF:RESOLUTION=` **不可信** ——
  /// 实测同一个源两次都标 `1080x608`，而真实解码尺寸一次是 `1080x450`、
  /// 一次是 `1920x1080`。media_kit 只在**预建尺寸与视频尺寸精确相等**时才
  /// 跳过重建（`android_video_controller/real.dart:98` 的 `isSame`），差一个
  /// 像素就走 `VideoOutput.Resize`：旧 surface 断开 → 首帧丢失 → 再等 2.8s。
  ///
  /// 实测对照（同一部片、同一台机）：
  ///   预建 1080x608  → resize ×2，首帧 5469ms 后又丢，总黑屏 8.34s
  ///   预建 1920x1080 → resize ×1，无丢失，总黑屏 5.95s
  ///
  /// 所以按 host 记住真实尺寸：第一次猜（默认 1920x1080，横屏片源的主流值），
  /// 拿到 `videoParams` 后记下来，同 CDN 之后每一次都精确命中。
  static final Map<String, Size> _sizeMemo = {};

  /// 全局最近一次实测尺寸。同一 App 内片源规格大多一致（横屏片多是
  /// 1920x1080 / 1280x548 这一档），比 master 的 `RESOLUTION=` 可靠得多：
  /// 实测四次里有三次标错（1080x608 → 实际 1080x450 / 1920x1080），
  /// 错一次的代价就是 `VideoOutput.Resize` + 首帧丢失 + 再等 2.8s。

  /// 尺寸记忆的 key：**主机 + 目录**（如 `v.fengbao14.com/video/huadengqi`）。
  ///
  /// 原来直接用 host（2026-11-02 修）：同一个 CDN 下不同剧的分辨率并不一样
  /// （实测 `v.fengbao14.com` 既有 1920×1080 也有 1920×900），按 host 记忆会
  /// **跨片串味** —— 上一部记下 900，下一部预建 900，真实是 1080，
  /// 于是 `VideoOutput.Resize` → `firstframe.lost` → 重开，白赔 5~6 秒。
  static String _cacheKeyOf(String u) {
    try {
      final p = Uri.parse(u);
      final path = p.path;
      final i = path.lastIndexOf('/');
      final dir = i > 0 ? path.substring(0, i) : path;
      return '${p.host}$dir';
    } catch (_) {
      return '';
    }
  }

  // T154：`_sizeFor()`（预建 surface 用的尺寸）随旧内核删除 —— 它唯一的调用方
  // 是 `_ensureSurface()`。`_sizeMemo` / `_lastGood` 仍留（首帧后回填实测尺寸）。

  /// 进程内最近一次**实测**的解码尺寸（`videoParams` 报上来的真值）。
  ///
  /// 为什么要有：`_sizeMemo` 按「主机 + 目录」记忆，换一部片 / 换一条线路
  /// 就是没命中，只能退回硬编码的 1920x1080 —— 而这些源的真实尺寸
  /// 集中在 `1080x607` 一档（真机四集连测：1080x607 / 1080x607 /
  /// 1080x460 / 2534x1080），1920x1080 **一个都不对**，于是每次都
  /// `VideoOutput.Resize → firstframe.lost → 重建`。
  /// 用最近一次真值兜底，第二集起就能一次建对。
  ///
  /// 落盘（2026-11-02）：Android 后台杀进程很常见，只放内存等于「每次冷启
  /// 动都赔一次 2 秒黑屏」。`restoreLastGood()` 在 `main()` 里预热读出，
  /// 之后只有全新安装的第一次播放会猜错。
  static Size? _lastGood;

  static const String _kLastGood = 'player.last_good_size';
  static bool _lastGoodLoaded = false;

  /// 从 SharedPreferences 恢复 [_lastGood]。`main()` 里 await 一次即可。
  static Future<void> restoreLastGood() async {
    if (_lastGoodLoaded) return;
    _lastGoodLoaded = true;
    try {
      final p = await SharedPreferences.getInstance();
      final v = p.getString(_kLastGood);
      if (v == null) return;
      final parts = v.split('x');
      if (parts.length != 2) return;
      final w = double.tryParse(parts[0]);
      final h = double.tryParse(parts[1]);
      if (w != null && h != null && w >= 64 && h >= 64) {
        _lastGood = Size(w, h);
      }
    } catch (_) {}
  }

  static void _saveLastGood(Size sz) {
    try {
      SharedPreferences.getInstance().then((p) => p.setString(
          _kLastGood, '${sz.width.round()}x${sz.height.round()}'));
    } catch (_) {}
  }

  // ---------- 派生 ----------

  bool get disposed => _disposed;

  bool get hasUrl => url.isNotEmpty;

  /// 播放器当前真实位置（换渲染器/换线时要读它，别读缓存字段）
  Duration get livePosition {
    if (_disposed) return position;
    try {
      return player.position;
    } catch (_) {
      return position;
    }
  }

  // ── 「画面到底在不在动」（2026-11-30 用户反馈②）────────────────────
  //
  // 现场：首页翻片后，视频明明在播，正中那颗白色播放三角却一直挂着。
  //
  // 成因：三角的判据是 `playing`（经 [uiPlaying]），而这个标志会**说谎**：
  // 翻片那几百毫秒里新会话刚建、`playing` 还是 false；反过来 iOS 从挂起
  // 回来时它又可能仍是 true 而实际不播。拿它单judge 「要不要画暂停键」
  // 必然两头误判。
  //
  // 位置前进是唯一硬证据：`player.positionStream` 只要有变化就更新时间戳，
  // 1.2 秒内动过 ⇒ 画面在动 ⇒ 绝不画那颗三角。
  DateTime _movedAt = DateTime.fromMillisecondsSinceEpoch(0);
  Duration _lastSeenPos = const Duration(seconds: -1);

  /// 位置在最近 [liveMovingWindow] 内真的前进过（画面确实在动）。
  bool get liveMoving =>
      !_disposed &&
      DateTime.now().difference(_movedAt) < liveMovingWindow;

  /// 位置前进的判定窗。mpv 播放时位置事件至少 250ms 一次，
  /// 700ms 足够区分「还在动」和「真停了」，也不会让暂停后的图标反应太慢。
  static const Duration liveMovingWindow = Duration(milliseconds: 700);

  double get volume {
    try {
      return player.volume;
    } catch (_) {
      return 100;
    }
  }

  bool get isStalled => buffering && !playing;

  /// 待机池里是否已经把这集解到「可换台」（feed 的 `_promote` 用它判命中）。
  ///
  /// 2026-12-01：池模式下 `enqueueNext` 不再写 `_queuedUrl`（改成暖 standby），
  /// `_promote` 只认 `queuedUrl` 就会一直 miss —— 每次换剧都新建会话冷开，
  /// 真机实测 2124ms（fetch 535 / decode 1572），用户感受就是「换剧变慢了」。
  bool warmHits(String url) => warmUrlFor(url) != null;

  /// 预热命中的**实际**地址（可能和请求的档位不同）。
  ///
  /// 2026-12-01 真机实测抓到的坑：feed 预排写 `?q=1080P`，而池子按硬解地板
  /// 实际暖的是 `?q=720P` —— 整串比对永远不相等，于是每次换剧 `feed.queue.miss`，
  /// 退回新建会话冷开（实测 6/6 miss）。档位不是身份，`sid/集` 才是。
  String? warmUrlFor(String url) {
    String base(String u) {
      final i = u.indexOf('?');
      return i < 0 ? u : u.substring(0, i);
    }
    for (final entry in [..._retained.values, if (_standby != null) _standby!]) {
      final warmed = entry.warmUrl;
      if (entry.warmReady && warmed != null && base(warmed) == base(url)) {
        return warmed;
      }
    }
    return null;
  }

  /// 位置连续不动的累计时长（只在 `playing == true` 时累计）。
  ///
  /// iOS 真机上 mpv 会进入「假播」：`playing=true`、`buffering=false`，
  /// 画面冻住、也不画缓冲圈 —— 用户看到的就是「卡住了，还不缓冲」。
  /// UI 用 [showBuffering] 把它也算成需要转圈的状态。
  Duration get frozenFor => _frozenFor;
  Duration _frozenFor = Duration.zero;

  /// UI 该不该画缓冲圈：真的在缓冲，或者「假播」已经超过 3 秒。
  /// 过渡静默窗内一律不画（见 [quietFor]）。
  bool get showBuffering =>
      !inQuiet && (buffering || _frozenFor >= const Duration(seconds: 3));
  bool _lastShowBuffering = false;

  // ── 过渡静默窗（2026-11-29 用户反馈③）────────────────────────────────
  //
  // 现场：从首页点进视频页、或从视频页返回首页，都会「短暂暂停 + 转圈 +
  // 播放键冒出来」，而且真恢复播出后播放键还多停一会儿。
  //
  // 成因：视图重挂/纹理重新协商那几百毫秒里 mpv 会把 `playing` 翻成 false，
  // UI 立刻按暂停态渲染（`!playing` 会强制显示控件 + 缓冲圈）；等真正恢复，
  // `playing` 还得等 mpv 的属性事件回来才翻回 true —— 于是「暂停键」多停一拍。
  //
  // 这段窗口里 [uiPlaying] 保持 true、[showBuffering] 强制 false。
  // 用户自己按暂停会立刻作废窗口（[clearQuiet]），不会被压住。
  DateTime _quietUntil = DateTime.fromMillisecondsSinceEpoch(0);

  /// 是否处于过渡静默窗。
  bool get inQuiet => DateTime.now().isBefore(_quietUntil);

  /// 开一段静默窗（只延长、不缩短）。
  void quietFor(Duration d) {
    final until = DateTime.now().add(d);
    if (until.isAfter(_quietUntil)) _quietUntil = until;
    _notify();
  }

  /// 立刻作废静默窗（用户主动操作时调）。
  void clearQuiet() {
    if (_quietUntil.millisecondsSinceEpoch == 0) return;
    _quietUntil = DateTime.fromMillisecondsSinceEpoch(0);
    _notify();
  }

  /// UI 用的「看起来在播」：真在播，或者正处于过渡静默窗。
  ///
  /// 只给**图标/控件显隐**用；`playing` 仍然是原生的真实状态，
  /// 看门狗、锁屏卡片这些逻辑不许用它。
  ///
  /// 2026-11-30 用户反馈②：加 [liveMoving] —— 位置还在前进就按「在播」画，
  /// 不管 `playing` 报什么。用户自己按过暂停（`userPaused`）时不吃这条，
  /// 按下去就当停，图标立刻换回播放键。
  bool get uiPlaying => playing || inQuiet || (liveMoving && !userPaused);

  /// 无人值守自动恢复的许可票。
  ///
  /// 只有「这一路画面确实在用户眼前」的 `VideoPlayerView` 才置 true，
  /// 页面主动盖住 / 退出时置 false —— 否则看门狗会把「用户按了暂停」
  /// 或「详情页被压到后台」也当成故障，自己把片子续播起来。
  bool allowAutoResume = false;

  /// 「这一路是被系统退回后台时停的」标记（2026-11-30 用户反馈③）。
  ///
  /// 用法：回前台时只有打了这个标记的会话才自动续播。
  ///
  /// 为什么标记要放在**会话**上而不是渲染器上：影视源（`cms`）的详情页会
  /// 自动开播，而「自动开播」有可能**在 App 已经退到后台之后**才完成 open ——
  /// 生命周期回调只能拦住「已经开播」的会话，拦不住这种迟到的起播。
  /// 所以会话自己在 `playing=true` 那一刻再看一眼前后台，见 [_stopIfBackground]。
  bool pausedByBackground = false;

  // ── 渲染器挂载计数（2026-11-30 用户反馈③）─────────────────────────
  //
  // `VideoPlayerView` 在 initState / dispose 里记账。计数归零还超过 4 秒
  // 仍在播 ⇒ 判定为「孤儿会话」，由 [_pauseIfOrphaned] 关掉。
  int _viewCount = 0;
  DateTime _lastViewAt = DateTime.now();

  /// 当前有多少个渲染器挂着这一路会话。
  int get viewCount => _viewCount;

  void attachView() {
    _viewCount++;
    _lastViewAt = DateTime.now();
  }

  void detachView() {
    if (_viewCount > 0) _viewCount--;
    _lastViewAt = DateTime.now();
  }

  /// 许可票的「持有者」令牌（2026-11-17 iOS 现场）。
  ///
  /// 详情页小窗 → 全屏页是**两个** VideoPlayerView 共用同一个会话。
  /// 旧视图被顶掉时会在 dispose/暂停里把 [allowAutoResume] 置 false，
  /// 而新视图的 initState 早就把票领走了 —— 先后顺序一乱，票就被旧视图
  /// 撤掉，看门狗（[_recoverTick]）从此全程失效。
  /// 表现正是用户报的：**iOS 横屏后卡住，双击才会继续**（双击走
  /// `playOrPause` 直接改 mpv 属性，绕过了看门狗）。
  int _autoTokenSeq = 0;
  int _autoTokenOwner = 0;

  /// 认领许可票，返回持有者令牌。
  int claimAutoResume() {
    _autoTokenOwner = ++_autoTokenSeq;
    allowAutoResume = true;
    // C20：画面挂到用户眼前 = 这一路配拥有锁屏卡片（见 _attachMedia）
    _attachMedia();
    return _autoTokenOwner;
  }

  /// 撤票：**只有当前持有者**能撤，旧视图的迟到撤票一律忽略。
  void releaseAutoResume(int token) {
    if (token == _autoTokenOwner) allowAutoResume = false;
  }


  // ---------- C20 锁屏 / 通知栏控制 ----------

  /// 锁屏卡片上的片名 / 集数（渲染器每次 build 同步，拿不到就是空串）。
  String mediaTitle = '';
  String mediaSubtitle = '';

  /// 锁屏「下一集 / 上一集」出口，由渲染器挂（只有页面知道怎么换集）。
  ///
  /// 为空时「下一集」按钮不显示，「上一集」退化成「回到开头」——
  /// 比给用户一个点了没反应的键强。
  VoidCallback? onRemoteNext;
  VoidCallback? onRemotePrev;

  /// 上一次推给原生的签名。位置按 5 秒粒度折进签名，既能让锁屏进度条动，
  /// 又不会每秒过一次通道。
  String _mediaSig = '';
  bool _mediaAttached = false;

  /// 把锁屏按键接到本会话。**只有拿到许可票（画面在用户眼前）的会话才配**：
  /// 首页那路 `_pre`（下一集预加载）同样在出声，但它绝不能抢锁屏卡片。
  void _attachMedia() {
    _mediaAttached = true;
    final m = MediaControls.instance;
    m.onPlay = () {
      markUserPaused(false);
      play();
    };
    m.onPause = () {
      markUserPaused(true);
      pause();
    };
    m.onToggle = () {
      if (playing) {
        markUserPaused(true);
        pause();
      } else {
        markUserPaused(false);
        play();
      }
    };
    m.onNext = () {
      if (onRemoteNext != null) {
        onRemoteNext!();
      } else {
        seek(Duration.zero);
      }
    };
    m.onPrev = () {
      if (onRemotePrev != null) {
        onRemotePrev!();
      } else {
        seek(Duration.zero);
      }
    };
    m.onSeek = (d) => seek(d);
    m.onStop = () {
      markUserPaused(true);
      pause();
      unawaited(m.stop());
    };
    _syncMedia();
  }

  /// 推一次状态给原生（去重）。调用点：播放态 / 时长 / 每 5 秒 / 换集 / 倍速。
  void _syncMedia() {
    if (!_mediaAttached || _disposed) return;
    if (mediaTitle.isEmpty && mediaSubtitle.isEmpty) return;
    final sig = '$mediaTitle|$mediaSubtitle|$playing|${duration.inSeconds}'
        '|$rate|${onRemoteNext != null}|${position.inSeconds ~/ 5}';
    if (sig == _mediaSig) return;
    _mediaSig = sig;
    unawaited(MediaControls.instance.push(
      title: mediaTitle,
      subtitle: mediaSubtitle,
      playing: playing,
      position: position,
      duration: duration,
      speed: rate,
      canNext: onRemoteNext != null,
    ));
  }

  /// 渲染器换集后主动叫一声（元数据变了但播放态没变时不会触发监听）。
  void refreshMediaMeta(String title, String subtitle) {
    mediaTitle = title;
    mediaSubtitle = subtitle;
    _syncMedia();
  }
  int _notifyN = 0;
  int _notifyWin = 0;

  // ---------- 播放期防熄屏（2026-12-29 · P0 问题⑤）----------

  /// 播放中 + 前台 + 非用户暂停 ⇒ 屏幕常亮；其余情况放开。
  /// 之前没设 idle timer，看剧会被系统自动熄屏（黑屏但声音还在放）。
  void _syncScreenWake() {
    final AppLifecycleState? ls = WidgetsBinding.instance.lifecycleState;
    final bool fg = (ls == null || ls == AppLifecycleState.resumed) &&
        !ScreenLock.locked.value;
    ScreenWake.set(playing && !_disposed && !_userPaused && fg);
  }

  void _notify() {
    if (_disposed) return;
    _syncScreenWake();
    // 探针：500ms 窗口内的通知次数。重建风暴（例如 tailhook 在 6ms 内被设
    // 5 次）会在这里现形，比逐个函数猜快得多。
    _notifyN++;
    final int nw = Probe.nowMs();
    if (_notifyWin == 0) _notifyWin = nw;
    if (nw - _notifyWin >= 500) {
      Probe.mark('notify.rate', '$_notifyN 次/${nw - _notifyWin}ms');
      _notifyN = 0;
      _notifyWin = nw;
    }
    notifyListeners();
  }

  // ---------- 启动 ----------

  /// 挂上第一个渲染器时踢一脚：绑流 → 等 surface → `open()`。
  ///
  /// 幂等：内嵌小窗和全屏页都会调一次，只有第一次真的干活。
  void start() {
    if (_started || _disposed) return;
    // T133：激活门禁的最后一道闸（UI 层弹窗见 `ensurePlayAllowed`）。
    if (_gateBlocks(url)) {
      _blockByGate('start', u: url);
      return;
    }
    _started = true;
    // 首播也压档到 720P（首播走 start→_open，不经过 openUrl，得在这里单独压）。
    url = _applyQualityFloor(url);
    trace('player.start', 'url=${url.isEmpty ? '-' : 'ok'}');
    _bindStreams();
    _openWhenSurfaceReady();
    _progressTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) {
        onProgress?.call(position, duration);
        // 锁屏进度条：5 秒一拍，跟 [onProgress] 同频，不额外加定时器
        _syncMedia();
      },
    );
    _stallTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => _checkStall(),
    );
    // T154：`_statsTimer`（mpv 计数器采样）随旧内核删除 —— MDK 自己的
    // `_statsTick()`（mdk_backend.dart）每 10 秒发同格式的 `mpv.stats … be=mdk`，
    // 会话侧这条在 MDK 下本来就 `if (p is! NativePlayer) return;` 空转。
  }


  /// 首帧第三段（渲染）回报：**画面真的画到屏幕上去了**（C26）。
  ///
  /// 为什么会话自己算不出来：[firstFrame] 的语义只是「`videoParams` 首次
  /// 回报宽高」—— 那一刻 mpv 已经把帧贴到 texture 上，但 Flutter 还没合成
  /// 这一帧，海报（`AnimatedOpacity` 180ms）也还压在上面。用户眼睛看到的
  /// 「画面出现」发生在**下一次 paint**，只有渲染器知道那是哪一帧。
  ///
  /// 幂等：内嵌小窗与全屏页可能共用同一会话，只认最早的一次回报。
  void markFirstFramePainted() {
    if (_paintReported) return;
    final at = _firstFrameWallMs;
    if (at == null) return;
    _paintReported = true;
    final fetch = _fetchDoneMs;
    final decode = _decodeDoneMs;
    lastRenderMs = bootWatch.elapsedMilliseconds - at;
    final total = (fetch != null && decode != null)
        ? fetch + decode + lastRenderMs!
        : null;
    // O3（2026-12-07）：补三个归因字段 —— 首帧慢到底是「首片慢」还是
    // 「看门狗重开把起播从头再来一遍」，差的就是这几个数。
    //   reopen = 本次 open 期间 `_hardReopen()` 的执行次数
    //   wd     = 看门狗是否已经重开过（1 = 那 12s 已经白等过）
    //   lost   = 出画之后又丢了几次
    trace('firstframe.spans',
        'src=$_spansSrc fetch=${fetch ?? '-'}ms decode=${decode ?? '-'}ms '
        'render=${lastRenderMs ?? '-'}ms total=${total ?? '-'}ms '
        'reopen=$_hardReopenTries wd=${_ffWdReopened ? 1 : 0} '
        'lost=$_lostFrames starve=$_starveStreak');
    PlaybackDiag.I.firstFrameSpans(
      fetchMs: fetch,
      decodeMs: decode,
      renderMs: lastRenderMs,
      totalMs: total,
      src: _spansSrc,
    );
  }

  // ---------- 直连卡死兜底 ----------
  //
  // 真机实测（《尚公主》2026-11-03）：部分采集源站 mpv 根本连不上 ——
  // libmpv 内置的 mbedtls 发 ClientHello 会被对方回一个 fatal alert
  //    error/ffmpeg tls: mbedtls_ssl_handshake returned -0x7280
  // 而同一地址用 curl（OpenSSL/系统 TLS）是 200 正常。
  // 表现就是「点进去卡在 0 秒，一直转圈，永不出画面」。
  //
  // 兜底做法：起播 8 秒位置还是 0，就从同一集重新取一次地址再开
  //（`_hardReopen` 会重新走 `_directUrlOf` 取流并重新落 AES key）。
  //
  // 2026-11-19：这里原来还有一条「改走后端 `/api/hls` 代理重试」的分支，
  // 随老 xpg 的 HLS 代理一起删掉了 —— 短剧只有两种地址：本站
  // `/api/v1/file?episode=…` 的整段 mp4，或红果 CDN 直链；都没有 m3u8，
  // 套代理只会得到一个必然 404 的 URL，还会把会员闸门的 403 文案冲成
  // 笼统的「播放失败」。
  Timer? _stallTimer;

  /// T79：起播零进展判定（每拍 2 秒，跟 [_stallTimer] 同节拍）。
  /// 见 [StallPolicy] 的类注释 —— 专治「open 成功、首帧有了、pos 恒为 0」。
  final StallPolicy _stallPolicy = StallPolicy();

  /// 没有任何渲染器挂着却还在出声 ⇒ 停掉（2026-11-30 用户反馈③）。
  ///
  /// 现场：影视源（海报网格首页）什么都没在播，声音却一直在 —— `/player` 里
  /// `url=cms://…/1/0 playing=true`，pos 一路走到 400 秒。这类「会话主人已经
  /// 走了、引擎还活着」的泄漏，靠每个页面自己 dispose 防不住（全屏页借用会话，
  /// 进出顺序一乱就没人负责）。所以在这里兜一层：
  /// 连续 4 秒（两拍）没有任何 [VideoPlayerView] 挂着，就暂停。
  ///
  /// 例外：画中画（画面还在桌面上，声音该跟着走）。
  /// 不碰 [userPaused]；恢复靠视图重新挂上时读 [pausedByBackground]。
  void _pauseIfOrphaned() {
    if (_disposed || _viewCount > 0) return;
    if (!playing) return;
    if (PipController.instance.isInPip) return;
    if (DateTime.now().difference(_lastViewAt) <
        const Duration(seconds: 4)) {
      return;
    }
    trace('player.orphan.pause', 'pos=${position.inSeconds}s');
    pausedByBackground = true;
    pause();
  }

  void _checkStall() {
    if (_disposed) return;
    // 2026-12-28（《爸爸不在家》第8集快进到片尾复现）：**播完就不再走恢复阶梯**。
    //
    // `markCompleted()` 的注释早写着「它第一行就排除 completed」，但代码里一直
    // 没有这一行。黄果 HLS 播到最后一集结尾：`completed=true` 后 MDK 卸载把
    // position 清回 0、state 又报 playing ⇒ 分支 A2（假播）连走 3 拍
    // `player.fake.start → player.fake.reopen → _hardReopen` 从头重开，
    // 重开又 prepare 超时 → `player.recover.fail` ⇒「播放失败」红字 + 从头播。
    // 非最后一集被自动续播接走、状态复位，所以只在「最后一集」或没挂尾钩时露馅。
    if (completed) {
      _zeroTicks = 0;
      _fakeStartTicks = 0;
      _midStuckTicks = 0;
      _pausedTicks = 0;
      _fakePlayTicks = 0;
      _stallPolicy.reset();
      return;
    }
    // 2026-12-31（iOS 真机 · 假播死循环）：换集/换线在途（`_pendingOpenUrl` 非空：
    // 排队等池 warm / recycle）期间，**不能拿上一集的水位判假播** —— 新集从 0 起播，
    // pos 追不上旧集 43.6s 的 `_maxPlayMs` ⇒ `advanced` 恒 false，3 拍就
    // `player.fake.start` → `firstframe.revoke` → 重连死循环
    // （实测 ep2→3 卡 49s、ep6→7 卡 31s，max 分别残留 43602/44087ms）。
    // 在途期间计拍清零直接跳过；open 落地后 `_openUrlSerial` 会 `_resetPlaybackState` 重建基线。
    if (_pendingOpenUrl != null) {
      _zeroTicks = 0;
      _fakeStartTicks = 0;
      _midStuckTicks = 0;
      _pausedTicks = 0;
      _fakePlayTicks = 0;
      return;
    }
    // 兜底①：没有任何渲染器挂着却还在出声 ⇒ 停（见 [_pauseIfOrphaned]）。
    _pauseIfOrphaned();

    // ── 分支 A：起播卡死（位置一直是 0）──
    // 真机实测（《尚公主》）mpv 报 playing=true/buffering=true/stalled=false，
    // 但 pos=0 dur=0 video=-，它以为自己在播其实 stream 都没打开。
    // 所以这里**不能加 `!playing`**。
    if (position == Duration.zero && buffering) {
      // 2026-11-07 的规矩留着：**已经明确报错**（试看 403 / 取流失败）时
      // 不许瞎重开 —— 错误页必须停在原地，那是会员闸门唯一的解释入口。
      //
      // 「8 秒还在 0 秒」说明这条流根本没开起来（红果走本地密文 mp4 +
      // `demuxer-lavf-o` 的 AES key，key 没生效 / 文件半截时就是一直转圈）。
      // 这里从同一集重新取签名地址再开一次。
      if (error == null && allowAutoResume) {
        _zeroTicks++;
        // 2026-12-04：网盘源放宽到 44 秒（22 tick）。
        // 4.2G 的 mp4 的 `moov` 有 4.5MB，跨境代理单连接只有 ~100KB/s 时
        // 要读 45 秒才能建好索引 —— 8 秒就重开会把 mpv 正在读的流掐断，
        // 每次重开又新起一条 `bytes=0-`，真机实测同时堆了 **4 条**同样的流，
        // 互相抢带宽，于是永远读不完（观测：每条 100KB/s，合计 400KB/s）。
        final int zeroLimit = url.startsWith('pan://') ? 22 : 4;
        if (_zeroTicks >= zeroLimit) {
          // 2s × 2 = 4 秒（2026-11-28 从 8 秒收紧）
          // 起播空白的根因是 texture id 晚到（`vo=gpu` 没 texture 就
          // INVALID_OPERATION，mediacodec 跟着拿不到 surface），
          // 而 id 只在 `VideoOutput.Resize` 回调里赋值，比 wid 晚。
          // 8 秒太长，用户已经能感觉到「点了没反应」；4 秒重开一次，
          // 第二次 open 时 id 基本都已就位。
          _zeroTicks = 0;
          trace('player.stall.zero', 'reopen ${url.substring(0, url.length < 40 ? url.length : 40)}');
          unawaited(_hardReopen());
        }
      }
      return;
    }

    // ── 分支 A2（T95 黑屏·假首帧，2026-12-11 真机）──
    //
    // 现场（23:19，《大小姐在上》第 1→2 集，b143）：
    //   playing=true buffering=false stalled=false firstFrame=true
    //   pos=0 dur=109784 video=1920x1080      ← 屏幕全黑，弹幕还在飘
    //   mpv.stats … hwdec=-            bitrate=843423 wh=1920x1080 pos=0s
    //   mpv.stats … hwdec=AMediaCodec  bitrate=721024 wh=1080x1920 pos=1~11s
    // 即「这一集一条帧都没解出来」（hwdec 恒 `-`），而另一条漏掉的旧实例
    // 还在 30fps 空转；`/player` 的 pos 在 0 与旧值（46956）之间来回跳。
    //
    // 既有阶梯救不回来的原因就是那个「跳」：`moved = position != _lastStallPos`
    // 每拍都被判成「动了」，`_fakePlayTicks` / `_midStuckTicks` 每 2 秒清零，
    // 永远到不了第 9 拍那只硬重开（现场 trace 正是 `player.recover.fakeplay`
    // 反复出现、`player.stall.recorded pos=0` 之后再无动作）。
    //
    // 所以这里改看**单调水位**：只有 `position` 越过历史最高水位 +1s 才算真的
    // 走了一步，回落不算（回落 = 另一条流/旧值写进来，正是判不出来的那一半）。
    // 判据 = 首帧已上报过 + 在「播」+ 不缓冲 + 有容器时长 + 位置没越过水位。
    // 动作 = 3 拍（6 秒）：第一拍撤首帧（屏幕不许再假装在播）+ 6 秒一次
    // [_hardReopen]（它自带 2 次上限 → 换源 → 错误页，不会无限重开）。
    final int posMs = position.inMilliseconds;
    // ── T98（2026-12-12）：**续播点越界守卫（起播后）** ──
    //
    // 起播前那次夹紧用的是旧值的 `duration`；这里用**本条流自己的**真实时长再
    // 复核一次：只要位置已经贴到片尾 2 秒以内，就说明「续播点落在片尾」，
    // 立刻回到片头 —— 否则下一拍 `completed` 就会把用户甩去下一集（这正是
    // 「续播后提前好几秒切集」的直接成因）。
    final Duration? want = _startAtWanted;
    if (want != null && duration > Duration.zero && !preload) {
      if (position >= duration - const Duration(seconds: 2)) {
        _startAtWanted = null;
        trace('resume.clamp.after',
            'pos=${position.inSeconds}s dur=${duration.inSeconds}s '
            'want=${want.inSeconds}s -> seek 0');
        unawaited(_resumeTo(Duration.zero));
        return;
      }
      if (position > want - const Duration(seconds: 2)) {
        _startAtWanted = null;
      }
    }
    final bool advanced = posMs > _maxPlayMs + 1000;
    if (advanced) _maxPlayMs = posMs;

    // ── 分支 A0（T99，2026-12-12 黑屏）：**片尾追差短路** ──
    //
    // 现场（b149，《我家猫咪会破案第三季》第 1 集）：
    //   dur=101033ms，末帧 pts=100586ms，缺口 **447ms**。
    //   位置停在末帧之后不动 ⇒ 下面的「假播」分支（A2）把它当卡死，
    //   6 秒后 `player.fake.start` + `player.fake.reopen` → `_hardReopen(try=2)`
    //   带 `startAt=101s` 重开 —— 那一枪注定出不了帧（流已到末尾），
    //   于是 `_hardReopenTries` 两发全打在片尾上，紧接着 `recover.fail`
    //   → 「播放失败/播放卡住」错误页 → 用户看到的就是黑屏。
    //
    // 为什么现成的分支 B-1 接不住：它要 `_midStuckTicks>=2`（4 秒），
    // 而 A2 三拍（6 秒）先动手…… 更关键的是 **A2 在 B-1 之前 return**，
    // 顺序上 B-1 永远轮不到尾差这一种。所以必须在 A2 之前截住。
    //
    // 判据：位置不再前进 + 已进入最后 1 秒 + 不是预热 + 还没判过完成。
    // 动作：交给 `_fireEpisodeEnd()`（页面在就换下一集），没人接就按播完处理。
    // 与分支 B-1 同语义，只是把窗口从 `<500ms` 放宽到 `<1s` 并抢在 A2 前面。
    if (!advanced &&
        playing &&
        !_userPaused &&
        !preload &&
        !completed &&
        duration > Duration.zero &&
        posMs >= duration.inMilliseconds - 1000 &&
        // 2026-12-30：还必须「这 2 秒真没动」—— 本分支原来只判 !advanced
        // （pos ≤ 历史最高水位 +1s），而片尾最后 1 秒里正常播放也天然满足，
        // 于是 2 秒节拍一旦撞进最后 1 秒就把这集提前切掉（旧日志 1 例 0.77s）。
        // 现在主完播信号改为 PlaybackState.stopped，这里退成真卡死兜底。
        posMs == _lastStallPos.inMilliseconds) {
      trace('player.eos.tail',
          'pos=${position.inMilliseconds}ms dur=${duration.inMilliseconds}ms '
          'max=${_maxPlayMs}ms gap=${duration.inMilliseconds - posMs}ms');
      if (_fireEpisodeEnd()) {
        _syncSpinnerFlag();
        return;
      }
      completed = true;
      trace('player.completed.tail',
          'pos=$position dur=$duration gap=${duration.inMilliseconds - posMs}ms');
      _notify();
      _syncSpinnerFlag();
      return;
    }

    final progressChanged = Platform.isAndroid && player is MdkBackend
        ? position != _lastStallPos
        : advanced;
    if (!progressChanged &&
        allowAutoResume &&
        _firstFrameWallMs != null &&
        playing &&
        !buffering &&
        duration > Duration.zero) {
      if (!inQuiet) {
        _fakeStartTicks++;
        if (_fakeStartTicks == 3) {
          trace('player.fake.start',
              'pos=$position dur=$duration max=${_maxPlayMs}ms');
          // P1（同一条现场）：首帧是假的 —— 解码器根本没起（`hwdec` 恒 `-`），
          // 位置一动没动，屏幕却按「已出画」处理（不画圈、不报错）。
          // 这里把假首帧撤掉，让海报/加载提示回来，用户至少知道在重连。
          if (firstFrame) {
            trace('player.firstframe.revoke',
                'pos=${position.inSeconds}s max=${_maxPlayMs}ms');
            _frameLogged = false;
            firstFrame = false;
            loadingHint = '正在重连播放器…';
            _notify();
          }
        }
        if (_fakeStartTicks >= 3 && _fakeStartTicks % 3 == 0) {
          _fakeStartTicks = 0;
          trace('player.fake.reopen', 'pos=$position dur=$duration');
          unawaited(_hardReopen());
          return;
        }
      }
    } else if (progressChanged) {
      _fakeStartTicks = 0;
    }

    // ── 分支 A3（T95）：VO 被拆之后，新首帧一直不回来 ──
    //
    // 现场（2026-12-11 23:44:10，b145，`.tmp_t95_b1.png`）：
    //   5179ms player.vo.lost.pos pos=95s
    //   5179ms player.firstframe.lost 3ms lost=1 pos=95s reason=vo-lost
    //   [mdk] setMedia offMain=true
    // 之后 55 秒没有再出首帧，画面全黑；而同一进程里 MediaCodec 仍
    // `Render:125 / 5s`、音频 44.1k 正常 —— 解码器活着，画面没回到可见层。
    // 既有三段阶梯（分支 A 要 buffering、② 要 firstFrame、A2 要首帧上报过）
    // 在这一刻**一条都不命中**，所以要单独补这一段。
    //
    // 判据：本会话丢过首帧 + 现在没有首帧 + 没报错 + 没播完 + 页面在眼前；
    // 动作：4 拍（8 秒）判「画面没上屏」，重开一次（_hardReopen 自带上限）。
    if (!firstFrame &&
        _lostFrames > 0 &&
        allowAutoResume &&
        error == null &&
        !completed) {
      _lostFrameTicks++;
      if (_lostFrameTicks == 4) {
        trace('player.fake.renderless',
            'lost=$_lostFrames pos=${position.inSeconds}s '
            'dur=${duration.inSeconds}s');
      }
      if (_lostFrameTicks >= 4 && _lostFrameTicks % 4 == 0) {
        _lostFrameTicks = 0;
        trace('player.fake.renderless.reopen',
            'lost=$_lostFrames pos=${position.inSeconds}s');
        unawaited(_hardReopen());
        return;
      }
    } else if (firstFrame) {
      _lostFrameTicks = 0;
    }

    // ── 分支 B：播到一半卡住（位置不再前进）──
    // 用户反馈「4s/7s 会卡」，但不可预测、也说不清是哪部 —— 所以不让
    // 他去复现，这里自己记现场：连续 6 秒位置没动就落一份快照。
    final moved = position != _lastStallPos;
    if (moved) {
      _lastStallPos = position;
      _midStuckTicks = 0;
      _frozenFor = Duration.zero;
      _fakePlayTicks = 0;
    } else if (playing) {
      _midStuckTicks++;
      _frozenFor += const Duration(seconds: 2);
      if (_midStuckTicks == 3) {
        // 2s × 3 = 6 秒
        unawaited(_recordMidStall());
      }
      if (_midStuckTicks > 3) _midStuckTicks = 3; // 别再重复记
    } else {
      _midStuckTicks = 0;
      _frozenFor = Duration.zero;
    }

    // ── 分支 B-1（T94）：片尾差几十毫秒，MDK 永远等不到 EOS ──
    //
    // 现场（`ANALYSIS-安卓卡死四现象根因-20261211` §4）：容器元数据写
    // `duration=111125ms`，真实流末尾 `pos=111066ms`，差 **59ms**。MDK 判
    // 「还没播完」继续向 CDN 要超出末尾的 Range，CDN 给空/EOF ⇒
    // `Failed to create io` + `reader open error` + `state not changed!`，
    // 每 6.3 秒重试一次（单核 88.8%），`player.completed` **永不触发**。
    // 对照：同一部剧差 4.3 秒那次 completed 正常到达 —— 缺口越大越容易触发，
    // 是结尾帧边界问题，不是码流问题。
    //
    // 判据：`duration>0` 且剩余 `<500ms` 且已连续冻结 ≥2 tick（2s×2＝4 秒）。
    // 动作：先给 `_fireEpisodeEnd()`（页面接走就换下一集）；没人接（最后一集）
    // 才置 `completed` + notify，落「已播完 / 重播」这个明确出口 ——
    // 和 `markCompleted()` 同一条语义，只是要在这里提前把控制流截住，
    // 不让下面的 `_recoverTick()` 再走一遍 reopen 阶梯（那会从 0 秒重播本集）。
    if (_midStuckTicks >= 2 && duration > Duration.zero) {
      final Duration left = duration - position;
      if (left < const Duration(milliseconds: 500)) {
        trace('player.eos.gap', 'pos=$position dur=$duration'
            ' left=${left.inMilliseconds}ms ticks=$_midStuckTicks');
        if (_fireEpisodeEnd()) {
          _syncSpinnerFlag();
          return;
        }
        // 最后一集 / 页面没挂 `onTailReached`：按播完处理，别再要数据。
        completed = true;
        trace('player.completed.tailgap', 'pos=$position dur=$duration');
        _notify();
        _syncSpinnerFlag();
        return;
      }
    }

    _recoverTick(moved: moved);
    _syncSpinnerFlag();
  }

  // ---------- 无人值守恢复（2026-11-11） ----------
  //
  // ## 现场（iOS 真机反馈：「红果短剧经常卡住，也不缓冲加载，有时候
  // 双击屏幕才继续播放，就是暂停状态」）
  //
  // ① **被悄悄暂停**：`playing=false`、没有用户暂停、也没报错。
  //    iOS 上 media_kit 的 `playing` 会「状态说谎」（转屏 / 音频会话重建后
  //    native 已经 pause，Dart 侧还写着 true，见 [forceResume] 的注释），
  //    而 `play()` 在这种说谎态下是**空操作** —— 只有直接改 mpv `pause`
  //    属性的 `playOrPause()` 才生效。这正好解释了「双击一下就继续」。
  // ② **假播卡死**：`playing=true`、`buffering=false`、位置不动。
  //    mpv 的 cache-pause 在等数据，UI 因为 `buffering=false` 连圈都不画，
  //    用户看到的就是「卡住且没有任何加载反馈」。
  //
  // ## 动作（跟随 [_stallTimer] 的 2 秒节拍）
  //
  // | 观察 | 连续拍数 | 动作 |
  // |---|---|---|
  // | `!playing && !buffering && pos>0` | 2（4s） | [forceResume]：pause→play |
  // | `playing && !buffering && 位置不动` | 3（6s） | [forceResume] |
  // | 同上仍未恢复 | 8（16s） | 同地址从当前位置硬重开 |
  //
  // 否决项：`allowAutoResume` 为假（画面不在用户眼前）、用户主动暂停
  // （`userPaused`）、已报错 / 已播完 —— 这些情况下「不动」才是正确行为。
  void _recoverTick({required bool moved}) {
    if (!allowAutoResume ||
        !firstFrame ||
        error != null ||
        completed ||
        url.isEmpty) {
      _pausedTicks = 0;
      _fakePlayTicks = 0;
      return;
    }

    // ① 被系统悄悄暂停（不是用户按的）
    if (!playing &&
        !buffering &&
        !_userPaused &&
        position > Duration.zero) {
      // 静默窗内同理不计拍（进出视频页那一两拍里 mpv 报 false 是常态）
      if (inQuiet) {
        _pausedTicks = 0;
        return;
      }
      _pausedTicks++;
      if (_pausedTicks == 2 && !_autoResumeGaveUp) {
        trace('player.recover.unpause',
            'pos=${position.inSeconds}s buffering=$buffering');
        unawaited(forceResume());
      }
      if (_pausedTicks >= 6 && !_autoResumeGaveUp) {
        // 12 秒都没起来：别再打转，留一份现场给 `/stalls` 捞
        _autoResumeGaveUp = true;
        trace('player.recover.giveup', 'pos=${position.inSeconds}s');
        unawaited(_recordMidStall());
      }
      return;
    }
    _pausedTicks = 0;
    if (moved) _autoResumeGaveUp = false;

    // ⓪ 起播后一步都没走（T79）
    //
    // 现场（2026-12-11 三次复现，T76 §6.3 / T78 §7.3 / T79 §1）：
    //   playing=false buffering=false pos=0 dur=164954 errOut=false firstFrame=true
    // open 是「成功」的（`player.open.done seq=2` + `player.firstframe +225ms`），
    // 但 `mpv.stats ... pos=0s buf=0 play=0` —— 断网后 MDK 把「拿不到数据」
    // 报成「既不播也不缓冲」，于是下面三条既有分支一条都不命中：
    //   · 分支 A 要 `buffering=true`
    //   · 分支 B 要 `playing=true`
    //   · ① 要 `position > 0`
    // 结果就一直冻着，用户只能自己滑走（T76/T78 各实测 36 秒无提示）。
    //
    // 判定交给 [StallPolicy]（纯状态机，单测 `t79_network_fault_test.dart`）：
    // 4 秒先 [forceResume] 推一把（有些机型只是「以为自己在播」），
    // 6 秒还起不来就落错误态 —— 真机验收要求 8 秒内必须可见。
    final StallAction act = _stallPolicy.tick(
      firstFrame: firstFrame,
      playing: playing,
      buffering: buffering,
      userPaused: _userPaused,
      inQuiet: inQuiet,
      position: position,
    );
    if (act == StallAction.poke) {
      trace('player.stall.idle.poke',
          'pos=0 playing=$playing buffering=$buffering');
      unawaited(forceResume());
    } else if (act == StallAction.fail) {
      _failNoDataAfterOpen();
      return;
    }

    // ② 假播卡死
    if (playing && !buffering && !moved) {
      // 2026-11-29 二轮：**静默窗内不计拍**。
      //
      // 进出视频页/回前台/转屏刚落定的那一两拍里，位置不动是正常的：
      // 那块纹理短暂没人合成，mpv 的 vo 会背压停一下。原来这里直接判「假播」
      // 并上 [forceResume]（重挂音频会话 + pause→play），把「一拍冻结」
      // 放大成「两秒冻帧 + 一次 AudioUnit 重建」。trace 实录：
      // ```
      // 154468ms pp.quiet mount 2500ms          ← 进视频页
      // 157175ms player.recover.fakeplay pos=118s
      // 157178ms audio.focus granted=true
      // 157237ms player.playing
      // ```
      // 现在：静默窗里清零重来；出了窗也先轻推（只 play，不 pause），
      // 两拍没救回来才上重锤，九拍才硬重开。
      if (inQuiet) {
        _fakePlayTicks = 0;
        return;
      }
      _fakePlayTicks++;
      if (_fakePlayTicks == 2) {
        trace('player.recover.fakeplay', 'pos=${position.inSeconds}s');
        // 45 秒内第 3 次假播 ⇒ 判定这条 CDN 线饿死了（缓存一直见底、nudge 只能
        // 把位置往前蹭一秒）。直接硬重开：它会清掉这一集的取流缓存、强制重新
        // mint 一条新 CDN。只靠 [_fakePlayTicks] 到 9 拍触发不了 —— nudge 蹭动
        // 一秒就 `moved` 清零了（b251 实录：每 5 秒 fakeplay+nudge 循环 6 分钟）。
        final int nowWall = DateTime.now().millisecondsSinceEpoch;
        if (nowWall - _fakePlayStallWallMs > 45000) _fakePlayStalls = 0;
        _fakePlayStallWallMs = nowWall;
        _fakePlayStalls++;
        if (_fakePlayStalls >= 3) {
          trace('player.fakeplay.reline',
              'pos=${position.inSeconds}s stalls=$_fakePlayStalls');
          _fakePlayStalls = 0;
          _fakePlayTicks = 0;
          unawaited(_hardReopen());
          return;
        }
        unawaited(nudgeResume(grace: const Duration(milliseconds: 700)));
      } else if (_fakePlayTicks == 5) {
        trace('player.recover.fakeplay.hard', 'pos=${position.inSeconds}s');
        unawaited(forceResume());
      } else if (_fakePlayTicks >= 9) {
        _fakePlayTicks = 0;
        unawaited(_hardReopen());
      }
      return;
    }
    if (moved) _fakePlayTicks = 0;
  }

  /// 起播零进展 ⇒ 落错误态（T79）。
  ///
  /// 为什么不复用 `_onFirstFrameWatchdog` 的错误文案：那条是「一直没出首帧」，
  /// 我们这里是「首帧出来了但一个字节都没进来」，用户看到的应该是网络/片源，
  /// 不是「加载失败」。
  ///
  /// 不动 `startAt` / 不跳集 / 不改历史 —— 点重试还是滑走由用户决定。
  void _failNoDataAfterOpen() {
    if (error != null) return;
    final bool online = NetWatch.isOnline;
    trace('player.stall.idle.fail',
        'pos=0 online=$online url=${url.length > 40 ? url.substring(0, 40) : url}');
    loadingHint = '';
    error = 'no-data-after-open';
    errorText = stallErrorText(online: online);
    errorCode = stallErrorCode(online: online);
    errorNeed = null;
    if (_errAtPos == null) _errFirstPos = position;
    _errAtPos = position;
    _errAtWall = DateTime.now();
    errorOut.value = true;
    buffering = false;
    playing = false;
    _notify();
  }

  /// 缓冲圈显隐只在**翻转那一刻**通知一次，别每 2 秒都重建整棵树。
  void _syncSpinnerFlag() {
    final now = showBuffering;
    if (now == _lastShowBuffering) return;
    _lastShowBuffering = now;
    _notify();
  }

  /// 同地址、从当前位置重开一次（假播卡死的最后手段）。
  ///
  /// 为什么不用 `retry()`：那个走错误态重试，会先清错误再 open；
  /// 而这里是「没有任何错误、画面就是不动」，需要的是保留位置重开。
  /// 两次都救不回来才抬错误态，把「重试 / 切换线路」两个按钮交给用户。
  /// T97（2026-12-12 黑屏·真机第二次）：**换一台引擎**，而不是在原来那台上再 open 一次。
  ///
  /// 现场（00:19，《我在深宫浑水摸鱼》第1集）：
  ///   `/player` pos=50921 dur=75413 video=1080x1920 firstFrame=true playing=true
  ///   `mpv.stats` 活跃流恒 `hwdec=-`（从 20s 到 70s 一次没变），同一进程里待机池那条
  ///   是 `hwdec=AMediaCodec`；
  ///   `/mpv` 满屏 `v/mdk VideoFrame… to be destroyed is not rendered by 0x…`
  /// ⇒ 解码在跑、音频在跑（所以 `pos` 在走）、**渲染器不认这些帧**。
  ///
  /// 为什么 `_hardReopen()` 治不了它：那只是对**同一个 Player / 同一条视频输出**再
  /// open 一次（b146 实测：重开后 `pos` 从 0 走到 29s，画面依旧全黑）。渲染器是跟着
  /// `VideoController` 建的，只有**换实例**才会换渲染器 —— 这也解释了为什么池命中
  /// （`pool.swap` → `firstframe swap-texture-ready`）从来都是绿的。
  ///
  /// 所以这里复用已经验证过的换台链：按同一地址现暖一台 → `_swapToStandby` 换主
  /// （它自己会 seek 回原位置、恢复音量、重绑音频焦点、推表面代数、play）。
  /// [atOverride]：要落到新实例的起点。不传时沿用老语义
  ///（`_posBeforeVoLoss` / 当前位置 —— 只在「同一个 url 重开」时是对的）。
  /// T101（2026-12-12）换源也会走这条通道，那时 `position` 是**上一集**播到的
  /// 秒数，必须由调用方给 `startAt`，否则新一集一装上就 seek 到旧秒数。
  Future<void> _recycleViaPool(String why, {Duration? atOverride}) async {
    if (_disposed || _recycling) return;
    // ── T114：单实例下**不换引擎** ───────────────────────────────
    //
    // 这条通道的语义就是「暖一台新的 + 扶正」= 换实例。单实例下它会把进程
    // 里的引擎数推到 2，并且换实例时平台视图必然重建 —— 正是本轮要消掉的
    // 空窗。所以旁路成 no-op，`_recycleOk` 留 false 让调用方落回它自己的
    // 兜底（`resume-giveup` 那条就是「什么都没做，回错误态/下一级」，
    // `hwdec-dead` 那条本来也是两拍后再试）。
    // `-8` / EOS 的重开路径不走这里（走 `_open()` 在同一台上重跑），保持原样。
    if (_singleInstanceMode) {
      _recycleOk = false;
      trace('engine.recycle.skip', 'why=single-instance from=$why');
      return;
    }
    final String u = this.url;
    if (u.isEmpty) return;
    final ticket = _feedTicket;
    _recycling = true;
    _recycleOk = false;
    bool ownsWarmGate = false;
    try {
      final Duration at = atOverride ?? _posBeforeVoLoss ?? position;
      trace('engine.recycle.enter',
          'why=$why at=${at.inSeconds}s tries=$_recycleTries '
          'hwdec-dead');
      // 现成的 standby 若是别的片子，先摘掉再重暖（`_warmStandbyRun` 只按地址暖）。
      final oldSt = _standby;
      if (oldSt != null && oldSt.warmUrl != u) {
        _standby = null;
        PlaybackLifecycle.trackDispose(
            _gatedDispose(oldSt, who: 'recycle.old'), who: 'recycle.old');
      }
      if (_standby?.warmUrl != u || !(_standby?.warmReady ?? false)) {
        while (_warmInFlight && !_disposed) {
          await (_warmInFlightDone?.future ?? Future<void>.delayed(
            const Duration(milliseconds: 1),
          ));
        }
        if (_disposed) return;
        if (_standby?.warmUrl != u || !(_standby?.warmReady ?? false)) {
          _warmInFlight = true;
          _warmInFlightDone = Completer<void>();
          ownsWarmGate = true;
          await _warmStandbyRun(u);
        }
        // ── T101（2026-12-12 b160 真机）：**必须等就绪信号，不能等价于已就绪** ──
        //
        // `_warmStandbyRun` 把 `open()` 发出去就返回；`warmReady` 是它内部那条
        // `unawaited` 的 `warmSizeFut` 回调里才翻的（见 `pool.warm.ready`）。
        // 不等就立刻 `_swapToStandby` ⇒ 必然撞 `!st.warmReady` 判 false：
        // b160 实测 3 次 `engine.recycle.swap ok=false`（白等 740 / 2436 / 1032ms），
        // 再被 `_hardReopen` 接走、烧掉 try=2、首帧拖到 3938ms。
        // 有界等：上限 2500ms，超时照旧往下走（`_swapToStandby` 自己会判 false）。
        final _PoolEntry? st = _standby;
        if (st != null && st.warmUrl == u && !st.warmReady) {
          try {
            await st.warmDone?.timeout(const Duration(milliseconds: 2500));
          } catch (_) {}
        }
      }
      if (_disposed || ticket != _feedTicket) return;
      final bool ok = await _swapToStandby(u, at);
      // T101：把结果外带（`openUrl` 的 miss 分支据此决定「已接管」还是「落回冷开」）。
      _recycleOk = ok;
      trace('engine.recycle.swap', 'ok=$ok pos=${at.inSeconds}s');
      if (!ok && why != 'swap-miss') {
        // 池没暖起来 / 被并发闸挡了：退到整条重开（至少不留在原地空转）。
        await _hardReopen();
      }
    } catch (e) {
      trace('engine.recycle.err', '$e');
      if (e is MdkEosRestart) rethrow;
    } finally {
      if (ownsWarmGate) {
        _warmInFlight = false;
        final done = _warmInFlightDone;
        _warmInFlightDone = null;
        if (done != null && !done.isCompleted) done.complete();
      }
      _recycling = false;
      final pending = _pendingWarm;
      _pendingWarm = null;
      if (pending != null && !_disposed) unawaited(_warmStandby(pending));
    }
  }

  Future<void> _hardReopen() async {
    if (_disposed) return;

    // ── T99（2026-12-12）：**片尾不许重开** ──
    //
    // 重开的语义是「这条流在这个位置解不出东西」，但片尾最后 2 秒里
    // **根本没有可解的帧**（b149 实测：dur=101033ms / 末帧 pts=100586ms）。
    // 在那儿重开 = 必然出不了首帧 = 白烧一次预算，两次烧完就落到
    // `recover.fail` → 错误页（正是本次黑屏的收尾）。
    // 所以先判片尾，按「播完」处理，再谈重开。
    final Duration dur0 = duration;
    final Duration at0 = position;
    // 2026-12-27：`_eosAtMs` 有值时那是 MDK 判定的真实片尾（名义时长虚标）。
    final int tailCapMs = (_eosAtMs > 0 && dur0.inMilliseconds > _eosAtMs)
        ? _eosAtMs
        : dur0.inMilliseconds;
    if (dur0 > Duration.zero &&
        at0.inMilliseconds >= tailCapMs - 2000 &&
        !completed) {
      trace('player.reopen.tailskip',
          'at=${at0.inMilliseconds}ms dur=${dur0.inMilliseconds}ms '
          'tries=$_hardReopenTries play=$playing paused=$_userPaused');
      // 用户在片尾主动暂停：不是故障，什么都别做（重开会把画面拽回片头）。
      if (!playing || _userPaused) return;
      if (_fireEpisodeEnd()) {
        _syncSpinnerFlag();
        return;
      }
      completed = true;
      _notify();
      _syncSpinnerFlag();
      return;
    }

    if (_hardReopenTries >= 2) {
      // 最后一级：同地址重开两次都救不回来 ⇒ 换源，而不是让用户手点。
      // 判据只在「有多个线路」时成立，单线路片源照旧抬错误态。
      if (!_stallSwitched && onStallSwitch != null) {
        _stallSwitched = true;
        trace('player.stall.switch',
            'pos=${position.inSeconds}s tries=$_hardReopenTries');
        _hardReopenTries = 0;
        _fakePlayTicks = 0;
        _autoResumeGaveUp = false;
        errorOut.value = false;
        onStallSwitch!();
        return;
      }
      trace('player.recover.fail', 'pos=${position.inSeconds}s');
      error = '播放卡住，请点击重试';
      errorText = error;
      errorCode = null;
      errorNeed = null;
      if (_errAtPos == null) _errFirstPos = position;
      _errAtPos = position;
      _errAtWall = DateTime.now();
      errorOut.value = true;
      _notify();
      return;
    }
    _hardReopenTries++;
    // 注入语义：重开一次就好了 ⇒ 重开时清标记
    _ffFakeActive = false;
    final at = livePosition;
    _fakePlayTicks = 0;
    _fakePlayStalls = 0;
    _frozenFor = Duration.zero;
    trace('player.recover.reopen',
        'try=$_hardReopenTries pos=${at.inSeconds}s');
    // 2026-12-27：重开前先把这一集的取流缓存丢掉、强制重新 mint ——
    // 否则重开只是拿同一条坏 CDN 再开一遍（上游本来就按次换线，是我们自己
    // 缓存把线钉死了）。
    _forceRelineForUrl(url);
    await openUrl(url,
        startAt: at > const Duration(seconds: 3) ? at : null);
  }

  int _pausedTicks = 0;
  int _fakePlayTicks = 0;

  /// 2026-12-27：45 秒内连续几次「假播」（位置在动但每 5 秒又卡）——
  /// 没有这个计数，nudge 把位置推前一秒就会让 `moved` 把 [_fakePlayTicks] 清零，
  /// 永远到不了第 9 拍的硬重开（b251 实测 6 分钟只播 30 秒、每 5 秒一轮
  /// fakeplay+nudge）。连续 3 次 ⇒ 走 [_hardReopen]（它会丢缓存换 CDN 线）。
  int _fakePlayStalls = 0;
  int _fakePlayStallWallMs = 0;
  int _zeroTicks = 0;
  int _hardReopenTries = 0;

  /// 2026-12-27：MDK 报过 EOS 的位置（`MdkEosRestart.fromMs`），0 = 未知。
  /// 片源常「名义时长 > 实际数据」：seek 到 N 秒被 MDK 判 -8(EOS) 就记下 N，
  /// 之后 `completed` / `_hardReopen` 把 N 当真实片尾，不再反复往洞里 seek。
  int _eosAtMs = 0;
  bool _autoResumeGaveUp = false;

  /// T99：`_resumeTo` 放弃后续播 → 整段重跑 open 的防重入闸。
  ///
  /// 为什么需要：`openUrl` 自己会走池子快路径 / 全量 `_open()`，两条路里
  /// 任一都可能再次落到 `_resumeTo` 的放弃分支 —— 没有这道闸就是无限递归
  /// （每轮都新建一条解码器，最后 OOM）。有闸 == 一次放弃只许重开一次。
  bool _fullReopenGuard = false;

  /// T95（2026-12-11 黑屏）：**起播假播**计拍（见 [_checkStall] 分支 A2）。
  int _fakeStartTicks = 0;

  /// T95：VO 重建后「首帧不回来」的计拍（见 [_checkStall] 分支 A3）。
  int _lostFrameTicks = 0;

  /// T97：为「解码器没起来」换过几次引擎（上限 2，防无限换）。
  int _recycleTries = 0;

  /// T97：换引擎进行中（防重入）。
  bool _recycling = false;

  /// T101（2026-12-12）：上一次 `_recycleViaPool` 里 `_swapToStandby` 的结果。
  ///
  /// 为什么外带一个 bool：`openUrl` 的 miss 分支要判「换引擎是否真的发生了」。
  /// 不能拿 `this.url` / `_active.warmUrl` 反推 —— 同一个 url 重开时（`recover.reopen`
  /// 那条路）旧实例的 `warmUrl` 本来就等于它，反推会把「没换成」误判成「换成了」，
  /// 结果直接 `return` 把画面留在黑屏上。两个既有调用方（`hwdec-dead` /
  /// `resume-giveup`）不读它，行为不变。
  bool _recycleOk = false;

  /// T98：本次 open 请求的续播目标（起播后用它复核对不对得上）。
  Duration? _startAtWanted;

  /// T95：本集位置的**单调水位**（最大毫秒）。
  ///
  /// 为什么不用 `position != _lastStallPos`：黑屏现场 `position` 在 0 与
  /// 另一条漏掉的实例写进来的旧值（46956）之间来回跳，「变了」每拍都成立，
  /// 于是计拍被清零、阶梯永远走不完。水位只升不降，抖动骗不过它。
  int _maxPlayMs = 0;

  /// 卡顿自动换源（2026-11-17）。
  ///
  /// 恢复阶梯（`forceResume` → `_hardReopen` ×2）走完画面还是不动时，
  /// 过去只能抬 `error` 让用户自己点「切换线路」。而实测里真正的病因
  /// 常常是**这条线路本身起不来**（三轮对照：蓝光·本站 15fps、
  /// 蓝光·天堂最长卡顿 2899ms，同一部片的 4K·量子 却有 24fps）。
  /// 所以这里把「换源」接进阶梯的最后一级：上层 `detail_page` 挂进来
  /// 就是 `_switchToNextGroup`，不挂（例如独立播放页）则维持原行为。
  ///
  /// 只允许触发一次：换源后地址变了会走 [openUrl] 重置，避免连环跳线。
  VoidCallback? onStallSwitch;
  bool _stallSwitched = false;

  /// 把「播到一半卡住」的现场落盘，供事后用调试桥 `/stalls` 取。
  ///
  /// 为什么落盘而不是只存内存：用户遇到卡顿时不会立刻连着电脑，
  /// 等他想起来的时候进程可能已经重开了。存到 Application Support
  /// 里，下次连上照样能捞出来。最多保留最近 6 次。
  Future<void> _recordMidStall() async {
    try {
      final dir = await getApplicationSupportDirectory();
      final f = File('${dir.path}/stall.log');
      final mpvStart = recentMpvLog.length > 30 ? recentMpvLog.length - 30 : 0;
      final trStart = recentTrace.length > 20 ? recentTrace.length - 20 : 0;

      final b = StringBuffer()
        ..writeln('===== ${DateTime.now().toIso8601String()} =====')
        ..writeln('url=$url')
        ..writeln('pos=${position.inMilliseconds} '
            'dur=${duration.inMilliseconds} '
            'playing=$playing buffering=$buffering stalled=$isStalled')
        ..writeln('video=${videoSize?.width.toInt()}x${videoSize?.height.toInt()}')
        ..writeln('-- mpv --');
      for (var i = mpvStart; i < recentMpvLog.length; i++) {
        b.writeln(recentMpvLog[i]);
      }
      b.writeln('-- trace --');
      for (var i = trStart; i < recentTrace.length; i++) {
        b.writeln(recentTrace[i]);
      }
      b.writeln();

      var old = '';
      if (await f.exists()) {
        old = await f.readAsString();
        final parts = old.split('===== ');
        if (parts.length > 7) {
          old = '===== ${parts.sublist(parts.length - 6).join('===== ')}';
        }
      }
      await f.writeAsString(b.toString() + old);
      trace('player.stall.recorded', 'pos=${position.inMilliseconds}');
    } catch (_) {}
  }

  // 播放中卡顿检测用
  Duration _lastStallPos = Duration.zero;
  int _midStuckTicks = 0;

  void _createPlayer() {
    _active = _createPoolEntry();
    trace('pool.new',
        'slot=active routes=${HgProxyServer.instance.routeCount}');
    _optsReady = _applyPlayerOptions();
  }

  /// 建一台池实例（活跃 / 预热共用同一条创建逻辑，S3 2026-11-30）。
  ///
  /// 热窗口软解兜底、hwdec 落参时机等约束全部保留原样 ——
  /// 唯一的差别是结果装进 `_PoolEntry` 返回，由调用方决定它当活跃还是待机。
  ///
  /// [isStandby]：预热实例**不吃热窗口软解**（2026-12-01 release 实测）：
  /// 换台后立刻 warm 下一集，必然落在「旧实例刚销毁 <800ms」窗口里，
  /// 结果每换一次台就掉一档硬解（`hwdec=no` 软解 1080p）。
  /// 待机实例有自己的 Player/surface，和旧实例的 teardown 不共享资源，
  /// 热窗口规则的初衷（新 surface 撞旧 surface 的拆）在这里不成立。
  _PoolEntry _createPoolEntry({bool isStandby = false}) {
    // 段 1 兜底①：距上一路原生销毁 <800ms 的第一次 open 强制软解。
    //
    // 判据放在这里而不是 `_open()`：`hwdec` 只在 **VideoController 创建时**
    // 能落下去（media_kit 在 controller 构造里 `setProperty('hwdec', ...)`，
    // 之后在 Player 上再 set 会被覆盖），所以必须在建 controller 之前定死。
    // 2026-12-01（用户「全是海报」的真因）：预热实例**和预建会话**都不吃热窗。
    //
    // 预建会话（`preload: true`，feed 换剧用）是在「旧会话 dispose 之后 20ms」
    // 建的 —— 正好落进 800ms 窗口，于是被判成「解码器崩溃重建」→ 强制软解。
    // 真机 trace：
    //   hwdec.fallback soft=1 reason=hotwindow since_dispose=20ms window=800ms
    //   mpv.stats … hwdec=no … pos=0s        ← 软解 1080p，卡在 0 秒定格
    // 用户看到的就是「整屏一张海报」。热窗规则的初衷是「新 surface 撞旧
    // surface 的拆」，预建会话有自己的 surface，不成立。
    _hwSoftOnce = (isStandby || preload) ? false : PlaybackLifecycle.inHotWindow;
    // 2026-12-01：黑名单必须可观测。今天排「换剧卡成海报」时，真因之一就是
    // 历史崩溃把硬解拉黑并落盘（24h 自动放行），而日志里只有 `blk=true`
    // 一个缩写，差点又去猜。这里在**创建实例时**明确打一行。
    if (hwdecBlockedOnThisPlatform) {
      trace('hwdec.blocked',
          'persisted=true → 软解；换剧/换集都会卡成定格，需在设置里重置');
    }
    if (_hwSoftOnce) {
      // 不许静默：降级必须在 trace 里留一行，否则排障时分不清
      // 「用户关的硬解」「黑名单拦的」「热窗口兜底的」。
      final int since =
          PlaybackLifecycle.sinceLastDispose?.inMilliseconds ?? -1;
      trace('hwdec.fallback',
          'soft=1 reason=hotwindow since_dispose=${since}ms window=${PlaybackLifecycle.hotWindow.inMilliseconds}ms');
      PlaybackDiag.I.degrade('hwdec_hotwindow');
    }
    // 诊断开关：`--dart-define=MPV_LOG=true` 打开 libmpv 全量日志（logcat 前缀
    // `[mpv/...]`）。用来拆 `open.done → firstframe` 那段约 1.5s 的盲区。
    // 注意 media_kit 的门槛走的是 `mpv_request_log_messages()`（C API），
    // **不是** `msg-level` 属性 —— 设属性没用，必须从 PlayerConfiguration 进。
    // 阶段 1（2026-12-02）：Player + VideoController 的构造整体搬进 [MpvBackend]，
    // 参数一个不改。`hwdec` 只能在 VideoController 创建时落下去，所以它必须
    // 走构造路径，不能事后 setProperty（见 MpvBackend 的类注释）。
    // 阶段 3：双闸选内核。`kMdkBackendEnabled` 是总闸，`kMdkMode` 选平台。
    // 当前 `kMdkMode = 'both'` ⇒ 两端都走 MDK（正式包默认值）。
    // 2026-12-04：网盘（`pan://`）在**安卓上也走 MDK**。
    //
    // 原因（真机实测）：夸克直链能拿到全量 4.2G，代理也把 Range/206 头透传好了，
    // 但 mpv 从头顺序读、不去读 moov 尾部索引 ⇒ 永远出不了首帧「播放卡住」。
    // 沃TV 同一类文件能播，而它的 `libapp.so` 里 mpv 参数一个都没有
    // （`demuxer-lavf*` / `cache-secs` / `force-seekable` 全 0 命中），
    // `lib/` 里却有 `libmdk.so` —— 它安卓用的就是 MDK。
    // MDK 是 ffmpeg 系，mov 的 moov 定位由 ffmpeg 处理，不靠 mpv 那套 seek 判定。
    // 2026-12-04 13:0x：**试过让 pan 源在安卓也走 MDK，已回滚**。
    // 实测 MDK 与 mpv 现象一致（都只发 `bytes=0-`、都读不到 moov 尾部），
    // 说明卡点不在播放内核，而在代理响应让 ffmpeg 判定「不可 seek」。
    // 结论与后续排查方向见 `docs/EXEC-剧场改造-20261203.md` 阶段 6。
    // 2026-12-10：灰度开关从「写死 Platform.isIOS」改成
    // `kMdkBackendEnabled && _mdkModeApplies(Platform.isIOS)`。
    // 四态：'ios' / 'android' / 'both' / 'off'（见 `ui_switches.dart` 的 kMdkMode）。
    // 判据收敛成 [_mdkModeApplies] 一处，别再往这里加 `Platform.isXxx`。
    // T154：旧内核（media_kit / libmpv）已下线，两端一律 MDK。
    // `kMdkBackendEnabled` / `kMdkMode` 那套灰度开关随之失效（常量还留在
    // `ui_switches.dart`，只是这里不再读）；原来那条 `: MpvBackend(...)` 分支
    // 与 `MPV_LOG`（libmpv 全量日志）一起删除。
    const bool useMdk = true;
    // T114：记下来给 `_singleInstanceMode` 判（活跃/待机共用本方法，最后一次
    // 创建的即当前会话的内核；两端同值时幂等）。
    _useMdk = useMdk;
    // DJ-T13（2026-12-10）：把 `trace` 注入 playcore —— MDK 侧的打点
    // （`mdk.dv` 等）要落进 `/log` 的 1000 条环。playcore 不能反向 import
    // `infra/trace.dart`（依赖方向是 app → playcore），所以只在这里接一次。
    if (useMdk) MdkBackend.traceSink ??= (String t, String m) => trace(t, m);
    final PlayBackend backend = MdkBackend(
            // ★ T107（2026-12-12 16:0x）：回退 textureView —— 止血，只改这一行。
            // 回退原因（管理员 16:00 实机取证，b165 = platformView 默认）：
            //   首页下滑换剧 8 次，截图字节 <200KB（=黑屏）**5/8**，且 `/mpv` 里
            //   `not rendered` 恒在 130~198；`/player` 8/8 报 `playing=false`
            //   而 pos 在走、firstFrame=true、error 空 —— 「状态全绿、画面全黑」。
            //   片尾现场 pos=85160 dur=85240（差 80ms）卡死、不自动续集、黑屏。
            // 为什么回退：T101 纹理路（b160/b161）当时换集也是黑 3/3
            //   ⇒ **两条渲染路都黑，换渲染面不是解法**。回退只是止血，
            //   黑屏本身未解，治因是下一单的事。
            // 什么时候翻到 platformView 的：T106（b165）为验证 T105 的释放门；
            //   再往前 b164 形态下 platformView 冷启 2/2 SIGSEGV（上游 PR #418 未合）。
            // 保留项（一律未动）：platformView 分支（mdk_backend.dart 的 buildSurface /
            //   `_openInner` 分流）与 T105 释放门 `kMdkSurfaceOrderGate`
            //   （`app/packages/playcore/lib/src/mdk_backend.dart:49 / :653`）。
            // 回滚方式：本行改回 `MdkViewType.platformView` 即为 b165 形态。
            // 活跃池与待机池共用 [_newBackend]，这一行同时覆盖两者。
            // T110：T109 换剧时序修复后重新试 platformView（旧面晚拆 + 等新面就位）。
            // ★ T115（2026-12-12）：**回到 textureView**（T110 翻的那一行翻回来）。
            //   依据：b169（platformView 默认）实测两次 SIGSEGV ——
            //   `libfvp.so nativeSetSurface+1512` ← `surfaceDestroyed`（上游 UAF），
            //   平台视图不能做默认；而双面常驻靠纹理就能做到（两块 `Texture` 并存，
            //   换主只改 `Stack` 顺序）。单实例开关同轮置 false，见 `kMdkSingleInstance`。
            //   回滚：改回 `MdkViewType.platformView` + `kMdkSingleInstance = true`。
            viewType: MdkViewType.textureView,
          );
    trace(
        'player.new',
        'hwdec=$_hwdec degraded=$_degraded blk=$hwdecUnavailable '
            'stored=${readHwdecBlocked?.call()} ios=${Platform.isIOS} '
            'eff=$hwdecActive soft=$_hwSoftOnce '
            'sinceDispose=${PlaybackLifecycle.sinceLastDispose?.inMilliseconds ?? -1}ms');
    PlaybackLifecycle.engineBorn(isStandby ? 'standby' : 'active');
    return _PoolEntry(backend: backend);
  }

  // ---------- S3 双播放器池（2026-11-30，对照沃TV TvboxNextPlayer） ----------

  /// 池②：预热下一集到 standby。
  ///
  /// **静音播放中**的实例（play:true + volume 0）：首帧持续流出、管线保持热；
  /// 换台在 [_swapToStandby]（seek 回 0 + 恢复音量）。沃TV 对应打点：`PrepareStart/Ready/Hit`。
  /// 老 playlist-next 路径的缺陷（2026-11-29 真机）：media_kit 在切换瞬间
  /// 把 playing 翻 false，补 play 常落空 → 800ms 后全量重开。
  /// 首帧落地后，把被 hold 住的预热请求补做（2026-12-01 改 B）。
  void _flushWarmAfterFrame() {
    final u = _warmAfterFrame;
    _warmAfterFrame = null;
    if (u == null || _disposed || preload) return;
    trace('pool.warm.release', u.length > 60 ? u.substring(0, 60) : u);
    unawaited(_warmStandby(u));
  }

  /// 预热就绪判据：尺寸非 null 即「解出首帧」。
  ///
  /// **必须在 `open()` 之前调用** —— 它一调用就订阅（`firstWhere` 内部立刻
  /// `listen`），订阅晚了会错过 MDK 在 open 里那唯一一次推送（见调用点注释）。
  ///
  /// 这里**不能**先读 `videoSize` getter 走捷径：本方法在 open 之前被调用，
  /// 那一刻 getter 读到的是**上一集/旧媒体**的尺寸，会把预热直接判成就绪，
  /// 结果秒切过去是错的画幅。只认流事件。
  Future<Size?> _warmSizeWait(PlayBackend b) {
    return waitForMediaValue(b.videoSizeStream);
  }

  /// 池方案没有「切换瞬间」——新实例**一直在播的前一刻**，只是没画面没声音。
  /// open 结束后把压下的预热补发。
  ///
  /// 延迟 400ms 是有意的：open 之后紧接着要抢音频焦点（`AudioRouteController`），
  /// 预热如果同帧起播，还是会和主路撞在同一段音频初始化上。
  void _flushWarmAfterOpen() {
    final String? u = _warmAfterOpen;
    _warmAfterOpen = null;
    if (u == null || u.isEmpty) return;
    unawaited(() async {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (_disposed) return;
      trace('pool.warm.flush', 'after open');
      await _warmStandby(u);
    }());
  }

  /// 阶段 A（2026-12-08）：发一次「预热结束」信号（成功/失败/被顶掉/取消都发）。
  ///
  /// 纪律：① 幂等（`isCompleted` 检查），重复调用不抛 StateError；
  /// ② **不新增打点事件名**，也不改任何既有决策分支 —— 纯信号。
  void _warmSignal(_PoolEntry? e) {
    final c = e?.warmCp;
    if (c == null || c.isCompleted) return;
    c.complete();
  }

  /// 预热下一集（唯一入口）。2026-12-08 方案 A3：**warm 单例闸**。
  ///
  /// ## 为什么要有这一层（C1 竞态）
  ///
  /// 崩溃实锤：`ff_mediacodec_surface_ref+128 → ff_mediacodec_dec_init+128 →
  /// avcodec_open2+1252`（`artifacts/stageA/tombstone_16.txt`；11-22 同三帧同偏移
  /// 见 `docs/优化执行记录-20261122.md:914`）。根因是「一台实例的 surface 正在
  /// 被释放，同一时刻 mediacodec 正在 init」这段重叠 —— 而 `_warmStandby` 是
  /// 三处 dispose 里**唯一连 `settle()` 都没有**的路径：`_standby = entry` 发生在
  /// `open()` **之前**，所以第二个 warm 一来就能看到「在暖但 open 未返回」的旧 entry，
  /// 把它当旧待机 dispose 掉。
  ///
  /// ## 这一层做什么（只做序，不改任何判据）
  ///
  /// 1. **单例**：同一时刻只允许一路 warm 在飞；后来的排队到 `_pendingWarm`，
  ///    由在飞那一路的 `finally` 补发（与 `_swapToStandby` 的补发同一套纪律）；
  /// 2. 真正 `open()` 之前补 `settle()`（见 `_warmStandbyRun`）。
  ///
  /// 回退：`kC1DisposeGateEnabled = false` ⇒ 以下单例逻辑变死代码，
  /// 行为逐字回到 2026-12-07 的形态。
  /// T131 测试钩子：**人为把一条地址暖进待机槽并挂住 holdMs**，只给调试桥用。
  ///
  /// 为什么要它：首页推荐流里待机槽不会长期挂着（切集那一刻才 `pool.warm.start`，
  /// ready 后 1.2~1.3 秒就被 `pool.swap` 用掉），所以「停放 90 秒再扶正」这个
  /// 自然场景不存在。要复验 2026-11-30 那条「暂停态管线暖不住」，只能人为制造。
  ///
  /// 返回一行摘要，供 `/warmpark` 直接回给调用方。
  /// **正式路径不会调用它**：唯一调用点是 `debug_bridge.dart` 的 `/warmpark`，
  /// 而那条路由只在 `--dart-define=DEBUG_BRIDGE=1` 时存在。
  Future<String> warmParkProbe(String url, int holdMs) async {
    if (_disposed || url.isEmpty) return 'bad-args';
    final sw = Stopwatch()..start();
    await _warmStandby(url);
    // 等就绪：warmReady 由 `_warmSizeWait` 的回调翻，最长 12 秒判定超时。
    final deadline = sw.elapsedMilliseconds + 15000;
    while (!_disposed && !(_standby?.warmReady ?? false)) {
      if (sw.elapsedMilliseconds > deadline) {
        trace('warmpark.ready', 'timeout +${sw.elapsedMilliseconds}ms');
        return 'ready-timeout +${sw.elapsedMilliseconds}ms';
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final readyMs = sw.elapsedMilliseconds;
    final parkedUrl = _standby?.warmUrl ?? '';
    trace('warmpark.ready',
        '+${readyMs}ms ${parkedUrl.length > 40 ? parkedUrl.substring(0, 40) : parkedUrl}');
    await Future<void>.delayed(Duration(milliseconds: holdMs));
    final stillThere =
        !_disposed && (_standby?.warmUrl == parkedUrl && _standby != null);
    final bool readyNow = _standby?.warmReady ?? false;
    int posMs = -1;
    try {
      posMs = _standby?.backend.position.inMilliseconds ?? -1;
    } catch (_) {}
    trace('warmpark.held',
        'ms=$holdMs still=$stillThere ready=$readyNow pos=${posMs}ms');
    return 'parked ready=+${readyMs}ms held=$holdMs still=$stillThere '
        'readyNow=$readyNow pos=${posMs}ms';
  }

  Future<void> _warmStandby(String url) async {
    if (_disposed || url.isEmpty) return;
    // T133：待机池预热统一在这里收口（enqueueNext / openUrl / 调试暖池都过）。
    if (_gateBlocks(url)) {
      // T144/C22：与其它旁路统一用 lic.block.prefetch，保留具体旁路名。
      trace('lic.block.prefetch', 'where=warmStandby $url');
      return;
    }
    // 2026-12-27：有 openUrl 已经在转场队列里等微任务执行 —— 预热一律让路，
    // 否则「下一集」会先把当前要切的这一集待机顶掉（黄果切集 swap.miss）。
    final String? po = _pendingOpenUrl;
    if (po != null) {
      if (po == url) return; // 就是要打开的那条地址，openUrl 自己会消费/换待机
      _pendingWarm = url;
      trace('pool.warm.defer',
          'open pending, queued ${url.length > 50 ? url.substring(0, 50) : url}');
      return;
    }
    if (_recycling) {
      _pendingWarm = url;
      trace('pool.warm.defer', 'recycle in flight, queued $url');
      return;
    }
    // ── T114：单实例下**不建 standby** ────────────────────────────
    //
    // 单实例的全部收益来自「进程里只有这一台引擎」：再暖一台 standby 就是
    // 双实例（T95 的 `live` 会到 2、mediacodec 又要抢 surface），而换集也
    // 不再需要它（同一台上 `open()`）。所以这里直接 return，留一条能数得
    // 出来的打点 —— 验收时 `/trace` 里 `pool.warm.start` 必须是 0 条，
    // `pool.warm.skip why=single-instance` 每次预热各一条。
    if (_singleInstanceMode) {
      trace('pool.warm.skip',
          'why=single-instance ${url.length > 50 ? url.substring(0, 50) : url}');
      return;
    }
    // 与 openUrl 的质量地板逻辑对齐：预热按「最终会被请求的档位」记 key。
    // 否则低端机 floor 生效后 openUrl 拿到的是 q=360P、standby 记的是
    // q=1080P，`_swapToStandby` 永远 miss（同一坑 openUrl 也踩过，见 floor 注释）。
    url = _applyQualityFloor(url);
    if (_retained.contains(url)) return;
    if (_standby?.warmUrl == url) {
      trace('pool.warm.dup', 'already warming $url');
      return;
    }
    final bool warmBusy = kC1DisposeGateEnabled && _warmInFlight;
    if (_poolBusy || _openInFlight || warmBusy) {
      _pendingWarm = url;
      // `_warmAfterOpen` 只表示「等活跃路 open 完再补」；warm 在飞不是这件事，
      // 借用它会让 `_flushWarmAfterOpen` 在 400ms 后再发一次重复暖。
      if (!warmBusy) _warmAfterOpen = url;
      trace(
          'pool.warm.defer',
          _openInFlight
              ? 'open in flight, queued $url'
              : (_poolBusy
                  ? 'busy, queued $url'
                  : 'warm in flight, queued $url'));
      return;
    }
    if (!kC1DisposeGateEnabled) return _warmStandbyRun(url);
    _warmInFlight = true;
    _warmInFlightDone = Completer<void>();
    try {
      await _warmStandbyRun(url);
    } finally {
      _warmInFlight = false;
      final done = _warmInFlightDone;
      _warmInFlightDone = null;
      if (done != null && !done.isCompleted) done.complete();
      // 闸期间被推迟的 warm 补做（先摘牌再发：谁先读到谁补，不会发两路）。
      final String? pend = _recycling ? null : _pendingWarm;
      if (!_recycling) _pendingWarm = null;
      if (pend != null && !_disposed) {
        unawaited(_warmStandby(pend));
      }
    }
  }

  /// `_warmStandby` 的执行体（单例/排队/地板/dup 判据已在包装层做完）。
  Future<void> _warmStandbyRun(String url) async {    if (_disposed || url.isEmpty) return;
    // 2026-12-01 晚（**推翻改 B**）：原来这里 `!firstFrame` 就 `return`，
    // 把预热攒到当前集首帧之后再发。当晚实测打脸 —— 当前集首帧要 1.2~2.3s，
    // 用户 2.2s 就滑走了，预热永远排在首帧之后 = 等于没做
    // （18:32 那轮连续快滑 5 次，池命中 0/5，全是 `src=open` 冷开）。
    //
    // 21:xx 第二轮再改：先试了「错开 700ms」，1.0.29 实测 8 次快滑仍只有
    // 2 次 `pool.warm.ready`（`+863ms` / `+1190ms`）。算时间就明白：
    // 滑动 t=0 → 错开 700ms → open → ready 要 1.5~1.9s，而用户 2.2s 就滑走，
    // 差 0.3s 赶不上。所以**不再错开，滑动即刻开暖**：
    // 代价是这一条的首播可能慢 0.2~0.3s，换下一条 95~158ms 秒切（用第一次慢换后面快）。
    // 带宽冲突交给 mpv 自己排队 —— warm 只拉首片几百 KB，不是整集。
    if (!preload && !firstFrame) {
      trace('pool.warm.direct', 'firstFrame pending, warm now');
    }
    final sw = Stopwatch()..start();
    trace('pool.warm.start', url.length > 60 ? url.substring(0, 60) : url);
    // 旧 standby（换剧了 / 没用上）：先静音再异步销毁，
    // 串行闸 `PlaybackLifecycle.settle` 保证它和活跃路不抢解码器。
    _warmLoop?.cancel();
    _warmLoop = null;
    final old = _standby;
    _standby = null;
    if (old != null) {
      // 阶段 A：被新 warm 顶掉的旧待机项，它的等待者（下一阶段）必须被唤醒。
      _warmSignal(old);
      try {
        await old.backend.setVolume(0);
      } catch (_) {}
      // C1（2026-12-08 方案 A2）：先看「这台旧待机自己的 open 是否还在飞」。
      // 单例闸已让正常情况下 open 早已返回，这里只是兼底（重叠时最多 300ms）。
      try {
        PlaybackLifecycle.trackDispose(_gatedDispose(old, who: 'pool.standby'),
            who: 'pool.standby');
      } catch (_) {}
    }
    final real = await _directUrlOf(url, seedSize: false);
    if (_disposed) return;
    if (real.isEmpty || real == url) {
      trace('pool.warm.skip', 'unresolved $url');
      return;
    }
    // ── T130-B 对照臂：只预取数据，不建解码资源 ──────────────────────
    //
    // 到这里「地址」已经解出来了（`durl.*`），字节预取由首页那条
    // `hgpf.warm` 独立完成 —— 两者都属于「数据预取」。这一段之后才是
    // 建播放器 / open / 静音解码，即「解码预热」。开关只砍后半段。
    // 打点必须能数出来：验收时 A 组应为 `pool.warm.dataonly` N 条、
    // `pool.warm.ready` 0 条；B 组反之。
    if (kMdkDataPrefetchOnly) {
      trace('pool.warm.dataonly',
          'url-resolved only ${real.length > 40 ? real.substring(0, 40) : real}');
      return;
    }
    final entry = _createPoolEntry(isStandby: true);
    // 阶段 A：就绪信号要在 open **之前**建好（与尺寸订阅同一条纪律）。
    entry.warmCp = Completer<void>();
    _standby = entry;
    entry.warmUrl = url;
    entry.warmReal = real;
    entry.warmStart = Duration.zero;
    // 预热的「就绪 future」：必须在 open 之前建立（订阅时机决定能不能收到
    // MDK 那唯一一次尺寸推送）；同时声明在 try 外面，因为 open 抛异常时
    // catch 里要把它收掉，否则 12 秒后是一个没人接的 TimeoutException。
    late final Future<Size?> warmSizeFut;
    try {
      warmSizeFut = _warmSizeWait(entry.backend);
      await _applyPlayerOptions(target: entry.backend);
      final playUrl = await _proxied(real,
          canonical: url, keyHex: _keyFor(real));
      // 密钥先落：`demuxer-lavf-o` 只在 open 那一刻被读一次。
      // S2：解密路由出明文 ⇒ 清 key（见 _open 同一注释）。
      await _applyHgKey(real,
          on: entry.backend,
          clear: HgProxyServer.instance.isDecryptUrl(playUrl));
      // 先静音再 open：warm 期间全程无声。
      // **必须 play:true（2026-11-30 真机教训）**：play:false 停放 88 秒后
      // play() 恢复时 mpv 卡死（position 冻在 40ms、buf=1 黑屏转圈，
      // 数据明明已全缓存）——暂停态管线暖不住。沃TV 的 NextPlayer 是
      // 「真在播只是静音」，对齐它：静音播放 + 换台时 seek(0)。
      await entry.backend.setVolume(0);
      // ★ 2026-12-03 修复「预热永不 ready」：订阅必须发生在 open **之前**。
      // 真机 trace 实证：`pool.warm.open` 1960ms → `pool.warm.timeout` 13962ms，
      // 正好是订阅后的 12.000 秒，说明这 12 秒里尺寸流上一个事件都没有。
      // 原因两条叠加：
      //   ① MDK 的尺寸只在 `open()` 里推一次，`_sizeCtrl` 又是 broadcast（不重放）
      //      ⇒ open 之后才订阅，等于错过唯一那次推送；
      //   ② MDK 只在「值变化」时推，错过之后永远不会再推。
      // 现在改成 open 前就把 future 挂上（在 try 开头，见上），open 里那次
      // 推送就有人听了。
      // ★ C1（2026-12-08 方案 A1）：warm 的 open 也必须过进程级串行闸。
      // `_open()` 早就有这把闸（见 `_open` 里的 settle 注释），这里从来没有 ——
      // 「上一路 dispose（surface release）还没收尾，新的 mediacodec 已经 init」
      // 正是 C1 的栈。上限 [kC1WarmSettleWait]：正常 0~3ms，超时照旧往下走。
      final Stopwatch gateSw = Stopwatch()..start();
      await PlaybackLifecycle.settle(timeout: kC1WarmSettleWait);
      if (_disposed || !identical(_standby, entry)) {
        // 实例建好了却已不是待机（会话被销毁 / 被换剧抢走）⇒ 别把实例漏在这里。
        _warmSignal(entry);
        try {
          PlaybackLifecycle.trackDispose(
              _gatedDispose(entry, who: 'pool.warm.dropped'),
              who: 'pool.warm.dropped');
        } catch (_) {}
        return;
      }
      if (gateSw.elapsedMilliseconds >= 40) {
        trace('pool.warm.defer',
            'settle gate ${gateSw.elapsedMilliseconds}ms before open');
      }
      final Completer<void> openCp = Completer<void>();
      entry.openCp = openCp;
      try {
        await entry.backend.open(
            playUrl, headers: _headersFor(playUrl),
            play: !kWarmOpenPaused || kWarmLoopHead,
            start: entry.warmStart);
        // T131 探针：把「这一次预热用的哪种形态」打成可数的一条，验收时按它分组。
        trace('pool.warm.openmode',
            'paused=$kWarmOpenPaused loophead=$kWarmLoopHead start=${entry.warmStart.inMilliseconds}');
      } finally {
        if (!openCp.isCompleted) openCp.complete();
      }
      // 2026-12-03 17:05 回退：1.0.40 试过 `setAudioEnabled(false)` 让预热彻底让出音频，
      // 但 MDK 关掉音轨后再 `setActiveTracks` 开回来**不生效**
      // （1.0.41 实测 `audio.off/audio.on` 各 1 次，声音依然没有）。
      // 只保留静音；抢音频靠 `_openInFlight` 串行化解决。
      trace('pool.warm.mute', 'volume=0 only');
      // 静音要**校验**：MDK 的 volume 在 load 前后可能被重置，
      // 只设一次不够。这里设完读回，不为 0 就再设一次。
      try {
        if (entry.backend.volume > 0.5) {
          await entry.backend.setVolume(0);
          trace('pool.warm.mute.retry', 'vol=${entry.backend.volume}');
        }
      } catch (_) {}
      trace('pool.warm.open', '+${sw.elapsedMilliseconds}ms');
      // 首帧落地 → ready。copy 模式下没有 surface 也能解码出帧（这正是
      // 当初选 auto-copy-safe 的原因），videoSize 非 null（宽高都 > 0）即算就绪。
      unawaited(() async {
        try {
          final size = await warmSizeFut;
          if (_disposed || !identical(_standby, entry)) return;
          if (size == null) {
            _warmSignal(entry);
            trace('pool.warm.timeout', '+${sw.elapsedMilliseconds}ms');
            return;
          }
          // 2026-12-31（龙哥定，照沃TV 3 秒）：预热「就绪」的门槛从「首帧」提到
          // 「缓冲 ≥ kWarmBufferReadyMs(3000)」。沃TV logcat 实证：
          //   TvboxShortDramaBufferReady targetMs=3000 → TvboxNextPlayerReady
          //   → 切集 TvboxNextPlayerHit player=10 → ≤113ms 出画面。
          // 我们只等首帧，换主后 play() 还要 0.3~0.4s 才动。
          // 轮询 backend.bufferedMs；上限就是 3000ms，超时记 trace 照旧 ready（不堵主链路）。
          {
            final Stopwatch bw = Stopwatch()..start();
            int bms = 0;
            while (bw.elapsedMilliseconds < kWarmBufferReadyMs) {
              if (_disposed || !identical(_standby, entry)) return;
              try {
                bms = entry.backend.bufferedMs;
              } catch (_) {
                bms = 0;
              }
              if (bms >= kWarmBufferReadyMs) break;
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
            trace('pool.warm.buffer',
                'buffered=${bms}ms waited=${bw.elapsedMilliseconds}ms ok=${bms >= kWarmBufferReadyMs}');
          }
          entry.warmReady = true;
          _warmSignal(entry);
          trace('pool.warm.ready', '+${sw.elapsedMilliseconds}ms');
          // 遗留①（2026-12-01）：待机只保住前 10 秒的「活管线」，
          // 不再放任它整集播完（白烧流量 + 换台还要 seek 回来）。
          // 用 seek(0) 循环而不是暂停：暂停久了唤醒会卡死，这是踩过的坑。
          // T131：`play:false` 冻结形态下位置恒为 0，这条保活循环没有意义
          // （而且它正是「冻结态还要动一下」的多余动作），直接不建。
          if (kWarmLoopHead) {
            // 路线1（2026-12-31）：待机全程静音在播 + 片头小回环。
            // 每 80ms 看一下，位置过了 400ms 就 seek(0)；换主时
            // [_swapToStandby] 会 cancel 这个 timer。用闭包 seeking 防重入。
            bool seeking = false;
            int ticks = 0, seeks = 0;
            _warmLoop?.cancel();
            _warmLoop = Timer.periodic(const Duration(milliseconds: 80), (_) async {
              if (_disposed || !identical(_standby, entry)) {
                _warmLoop?.cancel();
                _warmLoop = null;
                return;
              }
              ticks++;
              if (seeking) return;
              try {
                if (entry.backend.position > const Duration(milliseconds: 400)) {
                  seeking = true;
                  seeks++;
                  await entry.backend.seek(Duration.zero);
                  seeking = false;
                  if (seeks == 1 || seeks % 10 == 0) {
                    trace('pool.warm.loophead',
                        'ticks=$ticks seeks=$seeks pos=${entry.backend.position.inMilliseconds}ms');
                  }
                }
              } catch (_) {
                seeking = false;
              }
            });
            trace('pool.warm.loop', 'head-loop 400ms');
          } else if (kWarmOpenPaused) {
            trace('pool.warm.loop', 'skip paused-mode');
          } else {
            _warmLoop?.cancel();
            _warmLoop = Timer.periodic(const Duration(seconds: 2), (_) {
              if (_disposed || !identical(_standby, entry)) {
                _warmLoop?.cancel();
                _warmLoop = null;
                return;
              }
              try {
                if (entry.backend.position > const Duration(seconds: 10)) {
                  unawaited(entry.backend.seek(Duration.zero));
                }
              } catch (_) {}
            });
          }
        } catch (_) {
          // 阶段 A：超时也要解除等待（失败也是信号）。
          _warmSignal(entry);
          if (!_disposed && identical(_standby, entry)) {
            trace('pool.warm.timeout', '+${sw.elapsedMilliseconds}ms');
          }
        }
      }());
    } catch (e) {
      // open 失败时 warmSizeFut 没人 await，12 秒后会抛一个没人接的
      // TimeoutException（Dart 会报 unhandled async error）。这里顺手收掉。
      unawaited(warmSizeFut.then<void>((_) {}, onError: (Object _) {}));
      _warmSignal(entry);
      trace('pool.warm.err', '$e');
      // 2026-12-31（iOS 真机）：预热失败 = 这条直链已经不好用（实测
      // `url open error elapsed 5055ms` + `mdk.prepare 未返回 9000ms` ×3~4 轮，
      // 每次重试都命中 `hgpf.memo` 同一条缓存坏线 → 全程卡 42.6 秒才靠 12s 后的
      // open.wd.reopen→reline 换线）。失败即丢缓存 + 点名下次 force=1 重取，
      // 下一轮 warm/重开就会换一条新 CDN 线。
      final wu = entry.warmUrl;
      if (wu != null && !_disposed) _forceRelineForUrl(wu);
    }
  }

  /// 池③：切集 = 换实例（沃TV `TvboxNextPlayerHit`，实测 Ready 255ms）。
  ///
  /// 返回 true = 命中且换台成功；false = 池没热，调用方落回 `_open()` 全量开。
  Future<bool> _swapToStandby(String url, Duration? startAt) async {
    if (_poolBusy) return false;
    final ticket = _feedTicket;
    _PoolEntry? st = _retainFeedPlayers ? _retained.take(url) : null;
    final retainedHit = st != null;
    st ??= _standby;
    if (st == null || st.warmUrl != url || !st.warmReady) return false;
    if (retainedHit) {
      startAt = st.backend.position;
      st.warmStart = startAt;
      trace('pool.swap.retained', 'url=$url at=${startAt.inMilliseconds}');
      final backend = st.backend;
      if (backend is MdkBackend) backend.resumeFeedCover();
    }

    // 并发闸 + 立即摘牌（2026-11-30 真机事故）：swap 和 warm 并发时，
    // warm 会把「正在被扶正的 standby」当旧 standby dispose 掉
    // （pool.swap.err Assertion failed: [Player] has been disposed）。
    // 所以：先置忙、先把 _standby 清空，**再进任何 await**。
    _poolBusy = true;
    if (!retainedHit) _standby = null;
    _warmLoop?.cancel();
    _warmLoop = null;
    // 2026-12-01 修「切集后没声音」：`volume` getter 读的是**当前活跃实例**的
    // `player.volume`，而 standby 预热时被我们设成了 0 —— 换主之后再读，
    // 拿到的是 0，于是「恢复音量」恢复成了静音。必须在换主**之前**从旧实例取。
    final double volBefore = volume;
    final sw = Stopwatch()..start();
    try {
    trace('pool.swap.enter', 'ready=${st.warmReady}');
    // 1. 旧活跃下线：先静音再异步销毁（不 await，后续 open 走 settle 闸）。
    final old = _active!;
    try {
      await old.backend.setVolume(0);
      if (_retainFeedPlayers) await old.backend.pause();
    } catch (_) {}
    final keepOld = _retainFeedPlayers && old.warmUrl != null &&
        old.warmUrl != url && old.backend.videoSize != null &&
        (old.openCp == null || old.openCp!.isCompleted);
    if (keepOld) {
      old.warmReady = true;
      old.warmStart = old.backend.position;
      for (final evicted in _retained.put(old.warmUrl!, old)) {
        PlaybackLifecycle.trackDispose(
            _gatedDispose(evicted, who: 'feed.cache.evict'), who: 'feed.cache.evict');
      }
    }
    if (!kMdkSwapHoldOldSurface && !keepOld) {
      // C1（2026-12-08 方案 A2）：旧活跃自己的 open 在飞时先把 `_active` 换掉，
      // 再交给 `_gatedDispose` 有界等（≤300ms）——**换台正身不等它**，
      // 所以热池命中 159~179ms 不被拖。
      // T109 回退口：`kMdkSwapHoldOldSurface=false` 时逐字走这一条（旧行为）。
      PlaybackLifecycle.trackDispose(_gatedDispose(old, who: 'pool.swap'),
          who: 'pool.swap');
    }
    // 2. 换主：`_subs` 里的监听全指向旧实例，取消后向新实例重绑。
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    _active = st;
    _bindStreams();
    // 3. 状态基线 + 无缝窗口（沿用 queue.hit 的 1.5s：UI 不弹播放键）。
    _seamlessUntil = DateTime.now().add(const Duration(milliseconds: 1500));
    this.url = url;
    this.startAt = startAt;
    _prefetchRetried = false;
    _resetPlaybackState(keepFrame: true);
    // 2026-12-31 00:30 根因修复（续播切集「闪一下」）：静帧垫片 transitionFrame
    // 换主时必须清掉，否则会变成「陈年老图」——
    //   ① 清垫片的代码只在 videoSizeStream 首帧分支里（`if (_frameLogged) return;`
    //      之后），而换主路径在 [_swapToStandby] 里自己就置了 `_frameLogged=true`，
    //      那段永远走不到 ⇒ 垫片从进程内第一次抓成功后**再也不换**；
    //   ② 之后每集片尾 `atTail` 一为真（距结尾 ≤450ms）就把那张旧图盖在画面上
    //      0.37~0.45s，用户看到的就是切集前闪一下旧画面（真机 trace：pad 身份
    //      全程不变、pad.skip has=true 连续 6 集）。
    // 换主走纹理路（新实例纹理已就绪、首帧 instant），本来就不需要垫片；
    // 清掉后下一集片尾 `_maybeSkipTail` 才会重新抓当前集自己的帧。
    transitionFrame = null;
    playing = player.playing;
    if (player is MdkBackend) buffering = (player as MdkBackend).buffering;
    _spansSrc = 'pool';
    _fetchDoneMs = 0;
    _frameSw
      ..reset()
      ..start();
    // 3b. 状态基线补齐（2026-12-01 release 实测卡死的主因）：
    // media_kit 的 stream 是**热**的 —— 换实例后不会回放当前状态，
    // `duration` 停在 `_resetPlaybackState` 归零后的 0，导致播到 66s 时
    // completed 被当成 spurious（`dur=0:00:00 gap=-1:06`）、整条连播链断掉。
    // 必须手动从新实例的 state 灌一次（并推进两个出口）。
    try {
      final d0 = player.duration;
      if (d0 > Duration.zero) {
        duration = d0;
        durationOut.value = d0;
      }
      final p0 = player.position;
      position = p0;
      positionOut.value = p0;
      trace('pool.swap.seed',
          'dur=${d0.inMilliseconds}ms pos=${p0.inMilliseconds}ms pad=${transitionFrame != null ? transitionFrame!.length : 0}');
    } catch (_) {}
    // 2026-12-01 修「全屏胶囊出现在竖屏视频」：swap 后 `videoParams` 热流不会再报
    //（流是热的，只报一次），`videoSize` 停在上一条剧的尺寸（或 null）⇒ feed 的
    // land 判定拿不到实测宽高，回退到 ctype 推断（漫剧=横屏）——而漫剧里混着
    // 竖屏剧，于是竖屏漫剧也挂上「⛶全屏观看」。standby 预热时 videoParams 已经
    // 解过帧（pool.warm.ready 等的就是它），state.width/height 有值，这里直接灌。
    try {
      // 阶段 1：`state.width/height` 的 0 已由 backend 归一成 null，
      // 这里只需要判 null（不再重复 `> 0`）。
      final s0 = player.videoSize;
      if (s0 != null) {
        videoSize = s0;
        trace('pool.swap.vsize', '${s0.width.round()}x${s0.height.round()}');
      }
    } catch (_) {}
    // 3c. T109：先把新实例的渲染面挂上去，**再**起播。
    //
    // 顺序就是这一次的全部：`_retiring` 让渲染层继续挂着旧面（最下层），
    // `_notify()` 触发重建 ⇒ 新实例的 `PlatformView` 开始创建、旧面原地不动；
    // 然后等 `surfaceAttached`（≤300ms，超时照旧往下）。这之后 `play()` 发出的
    // 帧才有窗口可落 —— T108 的定性就是这一点没做到。
    if (kMdkSwapHoldOldSurface) {
      _retiring = old;
      trace('pool.swap.retire',
          'hold=1 who=pool.swap wait=${kMdkSwapWaitSurface ? 300 : 0}ms');
    }
    _notify();
    if (kMdkSwapWaitSurface) {
      final Stopwatch swAttach = Stopwatch()..start();
      bool attached = true;
      // 只有 MDK 的 platformView 有「面还没 attach」这回事；mpv/纹理路径
      // 没有这个口子 ⇒ 立即完成（`surfaceAttached` 在这种模式下本来就直接返回）。
      final PlayBackend active = player;
      try {
        if (active is MdkBackend) {
          await active.surfaceAttached
              .timeout(const Duration(milliseconds: 300));
        }
      } catch (_) {
        // 有界兜底：等不到新面也照旧起播，只留痕（验收判据要数这条）。
        attached = false;
      }
      trace('mdk.swap.surface',
          'attached=${attached ? 'yes' : 'timeout'} '
          'wait=${swAttach.elapsedMilliseconds}ms');
    }
    // 4. 起播：standby 是「静音播放中」的实例（play:true 预热），
    //    已经自己走了 88 秒都有可能 —— 先拽回起点，再恢复音量。
    //    数据全在本机缓存（warm 时已拉完），seek(0) 接近零成本。
    if (_disposed || ticket != _feedTicket) return true;
    try {
      final prepared = player;
      await startPreparedPlayback(
        play: prepared.play,
        seek: prepared.seek,
        position: () => prepared.position,
            target: startAt ?? Duration.zero,
            preparedAt: (kWarmOpenPaused || kWarmLoopHead) ? st.warmStart : null,
          );
        } catch (error) {
      // 2026-12-29（iOS 红果源 P0 问题②）：`startPreparedPlayback` 里的 seek
      // 在引擎还没完全就绪时可能回 -2/-10（`StateError: MDK seek failed`）。
      // 这不是片尾 EOS —— 原来这里**任何**错误都清 startAt 并按「EOS 从头重开」
      // 抛出去（真机 trace：快退后 1.9s 换主 seek r=-2 → eos-restart → pos 1.4s
      // 从头播）。现在先隔 250ms 重试一次；仍失败也只抛普通错误（保留 startAt，
      // 让上层冷开从原位接上），不再伪造 MdkEosRestart。
      if (error is StateError && '$error'.contains('MDK seek failed')) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (_disposed || ticket != _feedTicket) return true;
        try {
          await startPreparedPlayback(
            play: player.play,
            seek: player.seek,
            position: () => player.position,
            target: startAt ?? Duration.zero,
            preparedAt: (kWarmOpenPaused || kWarmLoopHead) ? st.warmStart : null,
          );
          trace('pool.swap.resume.retry', 'ok after seek-fail');
        } catch (e2) {
          trace('pool.swap.resume.failed',
              '$e2 target=${startAt?.inMilliseconds ?? 0} seekFail=true');
          throw StateError('swap resume seek failed: $e2');
        }
      } else {
        trace('pool.swap.resume.failed',
            '$error target=${startAt?.inMilliseconds ?? 0}');
        this.startAt = null;
        throw MdkEosRestart(fromMs: startAt?.inMilliseconds ?? 0, url: url);
      }
    }
    if (_disposed || ticket != _feedTicket) return true;
    // 旧实例的音量（通常 100；用户静音过就是 0），换主前取的快照
    final double v = volBefore <= 0 ? 100 : volBefore;
    setVolume(v);
    // 预热阶段只静音、不动音轨（见 `pool.warm.mute`），这里也不用重开。
    trace('pool.swap.audio', 'keep');
    trace('audio.vol', 'set=$v state=${player.volume}');
    // 2026-12-01（用户「换剧没声音」）：换主必须**重新绑定音频焦点**。
    // `activate()`（预建会话转正那条路）里有这两步，池换台这条没有 ——
    // 真机现象：画面在走、`dumpsys audio` 里没有本包的播放器 ⇒ 声音根本没起。
    AudioRouteController.instance.bind(this);
    unawaited(AudioRouteController.instance.requestFocus());
    _bumpSurfaceEpoch('swap');
    await player.play();
    // 4b. T109：旧面晚拆。`play()` 之后才开始计时：等新实例出现「在出帧的迹象」
    //     （`positionStream` 走起来，与走台看门狗同一判据）或 [kMdkRetireHoldMax]
    //     兜底，取先到者，然后才撤旧面 + dispose 旧实例。
    //     **不 await**：换台正身耗时与 T108 一致，最坏也只是旧实例多活 1s。
    if (kMdkSwapHoldOldSurface) {
      _retiring = old;
      if (_retireScheduled.add(old)) {
        unawaited(_releaseRetired(old, player, keep: keepOld));
      }
    }
    // 换台看门狗：2.5s 后 position 没动 = 管线没起来（2026-11-30 的
    // play:false 版就死在这），回退一次全量 open，绝不留在黑屏。
    unawaited(() async {
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      if (_disposed || this.url != url) return;
      // 用户自己暂停的不算（playing 字段是用户意图，不是 mpv 状态）。
      if (playing && player.position < const Duration(milliseconds: 500)) {
        trace('pool.swap.stall', 'pos=${player.position.inMilliseconds}ms → reopen');
        await _open();
      }
    }());
    // 2026-12-01（第二次修正，用户反馈「换剧黑屏」）：
    // 上一版在换台瞬间就 `firstFrame = true`，遮罩（旧帧/海报）立即透明，
    // 但**新实例的 Flutter 纹理还没出帧** → 用户看到 0.4~0.9s 纯黑。
    // 现在改成：先保持遮罩，等**播放位置真的走起来**再翻 true。
    // standby 是「静音播放中」的实例，位置每 ~250ms 一跳，最多多盖 250ms，
    // 期间显示的是旧剧最后一帧（抖音/红果同款过渡），不黑也不等 3 秒。
    if (!_frameLogged) {
      _frameLogged = true;
      // 双纹理常驻（2026-12-01）之后，新实例的纹理**已经在屏上**（挂在活跃层下面），
      // 所以直接置首帧已出：既不盖封面，也没有黑窗。
      firstFrame = true;
      firstFrameMs = 0;
      trace('player.firstframe', 'swap-texture-ready (instant)');
    }
    // 阶段 1：尺寸统一走 `videoSize`（0 已在 backend 里归一成 null）。
    final vs = player.videoSize;
    final int? w = vs?.width.round();
    final int? h = vs?.height.round();
    if (w != null && h != null && firstFrameMs == 0) {
      _frameLogged = true;
      firstFrame = true;
      firstFrameMs = _frameSw.elapsedMilliseconds;
      _frameSw.stop();
      _decodeDoneMs = firstFrameMs;
      _firstFrameWallMs = bootWatch.elapsedMilliseconds;
      trace('player.firstframe', '${w}x$h +${firstFrameMs ?? '-'}ms (pool)');
      PlaybackDiag.I.firstFrame(costMs: firstFrameMs, w: w, h: h);
    }
    trace('pool.swap.done', '+${sw.elapsedMilliseconds}ms');
    _notify();
    return true;
    } finally {
      _poolBusy = false;
      // T109 兜底：3c 之后、4b 之前抛出（比如 `play()` 抛）⇒ 退位实例没排上收尾，
      // 这里补一次，绝不留第三台引擎在池外。
      final _PoolEntry? leak = _retiring;
      if (leak != null && !_retireScheduled.contains(leak)) {
        if (!identical(leak, _active) && !identical(leak, _standby) &&
            !_retained.values.contains(leak)) {
          _retiring = null;
          PlaybackLifecycle.trackDispose(_gatedDispose(leak, who: 'pool.swap'),
              who: 'pool.swap');
        }
      }
      // 闸期间被推迟的 warm 请求补做（见 _pendingWarm 注释）。
      final pend = _pendingWarm;
      _pendingWarm = null;
      if (pend != null && !_disposed) {
        unawaited(_warmStandby(pend));
      }
    }
  }


  /// T109：撤掉退位的旧面，然后 dispose 旧实例。
  ///
  /// 「新实例出帧的迹象」= `fresh.positionStream` 报出比起播前更靠后的位置
  /// （与 2.5s 走台看门狗同一判据）。它不是「像素真的上屏」的证明 —— 那要靠
  /// 上机后 `/mpv not rendered` 的增量，见 `docs/RESULTS/djshort-T109.md`。
  /// 判据拿不到就 [kMdkRetireHoldMax] 兜底，**绝不无限期留着**。
  Future<void> _releaseRetired(_PoolEntry old, PlayBackend fresh, {bool keep = false}) async {
    final Stopwatch sw = Stopwatch()..start();
    final Duration posBase = fresh.position;
    final Completer<void> moved = Completer<void>();
    final StreamSubscription<Duration> sub =
        fresh.positionStream.listen((Duration p) {
      if (p > posBase && !moved.isCompleted) moved.complete();
    });
    bool byFrame = true;
    try {
      await moved.future.timeout(kMdkRetireHoldMax);
    } catch (_) {
      byFrame = false;
    } finally {
      unawaited(sub.cancel());
    }
    if (identical(_retiring, old)) {
      _retiring = null;
      if (!_disposed) _notify();
    }
    trace('pool.swap.old.release',
        'why=${byFrame ? 'playing' : 'timeout'} hold=${sw.elapsedMilliseconds}ms');
    if (!keep) {
      PlaybackLifecycle.trackDispose(_gatedDispose(old, who: 'pool.swap'),
          who: 'pool.swap');
    }
    _retireScheduled.remove(old);
  }

  /// open 之前必须先落的 mpv 选项。
  ///
  /// `cache-on-disk=yes` 是 media_kit 的硬编码默认值，但它**没设 `cache-dir`**
  /// —— Android 上没有 XDG cache 目录，mpv 建缓存文件必然失败，实测每次起播
  /// 都有一条 `[mpv/lavf/error] Failed to create file cache.`。
  /// 这里显式给一个可写的应用私有目录，把磁盘缓存真正打开。
  ///
  /// ## 起播提速（`ROADMAP.md` #33）
  ///
  /// 真机分段打点：`player.open.done 4661ms` → `player.firstframe 11298ms`，
  /// 同期 PC 直连同一 CDN 拉三跳：master 0.53s + variant 1.65s + 首片 4.83s
  /// = 7.01s ≈ 实测 6.64s ⇒ **mpv 是把整个首片拉完才吐第一帧的**。
  /// 根因不是 mpv，而是它把探测权交给 libavformat：
  /// `analyzeduration` 默认 5 秒、`probesize` 默认 5MB，
  /// `avformat_find_stream_info` 要读完额度之一才返回 → 对这个片源
  /// 就是「读完 6.4 秒的第一个分片」。收紧到 0.5s / 1MB 即可：
  /// 0.5 秒的 H.264/TS 已足够拿到 SPS/PPS 与真实分辨率。
  Future<void> _applyPlayerOptions({PlayBackend? target}) async {
    try {
      final dir = await getTemporaryDirectory();
      final mpvCache = Directory('${dir.path}/mpv-cache');
      if (!await mpvCache.exists()) {
        await mpvCache.create(recursive: true);
      }
      // 阶段 1（2026-12-02）：落到 native 的动作下沉进 [MpvBackend.setProperty]
      // （内部仍判 `platform is NativePlayer`，落不进就静默跳过 —— 与改前一致）。
      // 这里只负责「落哪一组参数」，以及临时目录 / 会话字段 / trace 这些副作用。
      // S3：预热实例也要落同一组选项，所以允许显式指定目标。
      final b = target ?? player;
      if (b.hasNativeProperties) {
        await b.setProperty('cache-dir', mpvCache.path);
        // 2026-12-04：新版 mpv 把 `cache-dir` 改名成 `demuxer-cache-dir`，
        // 只设旧名会被**静默忽略**（每次 open 都有一条
        // `Warning: property 'cache-dir' was replaced with 'demuxer-cache-dir'`）。
        // 旧名失效后 mpv 会退回 XDG 默认目录 —— Android 上不存在，
        // 于是流缓存建不出来，4G 的网盘 mp4 读几十 KB 就停（`buf=0`）。
        // 两个名字都设，新旧版本都覆盖。
        await b.setProperty('demuxer-cache-dir', mpvCache.path);
        // 网盘（`pan://`）：直链是 206 分段源，但 mpv 走本地代理时不一定能得出
        // 「可 seek」的结论 —— 于是它从头顺序读；4G 的 mp4（moov 索引在尾部）
        // 就永远出不了首帧（2026-12-04 真机：直链 206 全量拿到了，仍「播放卡住」）。
        // `force-seekable=yes` 直接告诉 mpv「这源能跳」，让它去读尾部索引。
        final bool isPan = url.startsWith('pan://');
        if (isPan) {
          await b.setProperty('force-seekable', 'yes');
        }
        // **关键（2026-11-28 真机实测）**：给 mpv 一个浏览器 UA。
        //
        // 采集站的 CDN 校验 UA，mpv 默认的 `libmpv` 会被拒（403/404）。
        // 之前为了绕过这个，把整条链路改成「本机 loopback 代理 + 分片改写」，
        // 结果代理层自己成了瓶颈：手机 curl 直连同一个 CDN 能跑
        // **366~498 KB/s**，走代理只剩 **98 KB/s**（`seg.stream.ok` 里
        // `t=9134ms/893376B`）。差 3.7 倍，全耗在 Flutter 的
        // HttpClient + 每块 flush + 落盘上。
        //
        // 直接给 mpv 设 UA，让它自己直连源站，这一层就整个不需要了。
        // UA 字符串与 `probe_on_device.sh` 实测通过的那个保持一致。
        await b.setProperty('user-agent',
            'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/122.0.0.0 Mobile Safari/537.36');
        // **证书不校验（2026-11-28 起播 4 次 stall 的头号嫌疑）**。
        //
        // 采集站的证书链普遍不完整（缺中间证书）。Dart 那边早就踩过：
        // `LocalHlsServer` 的图片/分片/playlist 三条路都加了
        // `badCertificateCallback => true` 才通，注释里写着「不放宽就握手到超时」。
        //
        // mpv/ffmpeg 的 TLS 校验是严格的，遇到同一种证书会直接失败 ——
        // 真机表现形式正是「open 立刻返回、之后 8.0 秒一个字节都没有」
        // （`player.stall.zero` 精确每 8 秒一次，连切三条线路都一样）。
        // 数据是公开影片流，不涉及凭据，关掉校验没有额外风险。
        // `tls-verify=no` 与 `msg-level=all=warn` 都试过，**已移除**：
        // 加上之后起播从「8 秒后能播」退化成「40 秒还不出画，7 次 stall」。
        // 怀疑是 `msg-level` 让 mpv 往 log 流疯狂输出拖慢解码线程。
        // 需要 mpv 日志时临时打开，**不要留在常驻路径上**。
        await b.setProperty('demuxer-lavf-analyzeduration', '0.5');
        // 续播 seek 提速（2026-11-02，由 libmpv 全量日志定位）。
        //
        // 日志原文：`hr-seek, skipping to 123.103000 (no framedrop)` ——
        // 说明当前 `hr-seek-framedrop=no`，精确跳转要**逐帧解码**到目标位置
        // 才肯出画。真机对比：从头播 1679ms，续播到 02:03 要 3951ms，
        // 多出来的两秒几乎全在这一段。
        //
        // 改成 yes：seek 目标之后直接丢帧解到目标处，不再逐帧解中间内容。
        // 落点仍精确（丢的是中间的帧，不是目标帧），画面不会错位。
        // 【已否决，留档】`hr-seek=no` + `hr-seek-framedrop=yes`：
        // 曾判断「seek 到 128.9s 后那 4656ms 是在逐帧解码」，试图用不精确
        // seek 省掉它。基准实测（`artifacts/bench/hrseek.txt`）：
        //   基线 11173ms → 改后 11450ms，**无改善**。
        // 真相：那 4.6s 不在解码，在**建连拉 seek 目标那片分片**
        //（同 find_stream_info 那 4.7s 一样，日志里一行都没有、
        // `after 0 bytes`）。改了只会让进度条跳 10 秒，不划算。
        // 【已否决，留档】probesize 从 1MB 降到 128KB：
        // 假设「ffmpeg 为了流参数读完整个分片」，实测基准
        // （`artifacts/bench/probe128.txt`）11173 → 11923ms，**无改善**。
        // 因为那 4.7s 里 `avformat_find_stream_info` 报的是 `after 0 bytes` ——
        // 它压根没在读 body，是在建连。probesize 管不到这一段。
        //
        // 【2026-12-04 网盘源重新启用 128KB】上面那条否决针对的是**采集站 HLS**；
        // 网盘是另一回事：mp4 的 `moov` 就在文件头（实测前 64 字节内），
        // 而我们的本地代理吞吐只有 ~100KB/s（历史实测 98KB/s，直连 366~498KB/s），
        // 1MB 探测要读 10 秒 —— 正好撞上 stall 看门狗，于是永远 open 失败。
        // 128KB 只要 1.3 秒，足够拿到 ftyp+moov。
        // 2026-12-09（批C 首帧归因）：允许运行期覆盖这一个字节数，
        // 用来分辨「读首片找流参数」与「真解码」。默认 null ⇒ 与原来逐字一致。
        final int probeBytes =
            debugProbeSizeOverride ?? (isPan ? 131072 : 1000000);
        await b.setProperty('demuxer-lavf-probesize', '$probeBytes');
        // P1（2026-11-16）：seek 目标之后**丢帧**解到目标处，不再逐帧解中间内容。
        // 原来只有 seek_local_main.dart:213 设了，主链路一直是 mpv 默认的
        // hr-seek-framedrop=no —— 日志里那句
        //   `hr-seek, skipping to 123.103000 (no framedrop)`
        // 就是它。落点仍精确：丢的是中间帧，不是目标帧。
        // 注意**不要**改成 hr-seek=no：基准已否（11173→11450ms，还会让进度条跳 10 秒）。
        await b.setProperty('hr-seek-framedrop', 'yes');
        // #52 缓冲设置：河豚「缓冲时长」三档落成 mpv 的 `cache-secs`。
        // 注意 mpv 的 0 表示「无限」，所以最小值兜到 1，别把 0 透进去。
        final int bufSecs = bufferSecs <= 0 ? 60 : bufferSecs;
        await b.setProperty('cache-secs', '$bufSecs');
        // 2026-12-05 龙哥问「SVIP 为什么还卡」时查出来的真凶：
        //
        // mpv 默认 `demuxer-max-bytes = 150 MiB` —— 而 4K 10bit 60fps 的
        // 码率常在 30~60 Mbps（≈3.8~7.5 MB/s）。也就是说 `cache-secs=60`
        // 只是「允许缓存 60 秒」，实际被字节上限卡在 **20~40 秒**，
        // 一遇到夸克 CDN 抖动（日志里成片的 41011/41012 重连）就烧穿缓冲 → 卡一下。
        //
        // 放大到 512 MiB：4K 能实打实缓存 ~1 分钟以上，抗抖动能力差好几倍。
        // 代价是内存，现代手机（8G+）吃得下；低端机由 mpv 自己按可用内存收缩。
        await b.setProperty('demuxer-max-bytes', '512MiB');
        await b.setProperty('demuxer-max-back-bytes', '256MiB');
        // 2026-11-29：这条是**新引擎**落的，记下来 —— 之后 `VideoPlayerView`
        // 每次 mount 都会 `applyBuffer(60)`，有了它就能跳过（见 [applyBuffer]）。
        _bufferOnEngine = bufSecs;
        // 新引擎的 `speed` 是默认值，之前那次下发不算数了（见 [setRate]）。
        _rateOnEngine = null;
        // 【已否决的实验，留档】`cache-pause=no` + `cache-pause-wait=0`：
        // 曾假设「续播 seek 后 mpv 等缓存填满才渲染，导致 7 秒不出画」。
        // 实测（2026-10-31 20:13，同一部片同一位置）：
        //   改前 warm→firstframe = 7.13s，总 12.27s
        //   改后 warm→firstframe = 5.40s，总 11.56s
        // 差值落在波动范围内（同一配置多次测 8.5~12.3s），且关掉缓存暂停会
        // 让弱网下更容易卡顿 ⇒ 不采用。根因见 VERIFICATION §8：那 7 秒是
        // 「3 次 CDN 请求 × 2.06s」，属源侧带宽，不是 mpv 的缓冲策略。
        // R1 首帧空窗：Android 上 `enableHardwareAcceleration: true` 落成
        // `hwdec=auto-safe`，那是 mediacodec **直出（零拷贝）** —— 解码器
        // 必须有 native_window 才肯开工。实测 open 那一刻 surface 其实还没建：
        //
        //   15:11:00.132  open now | wid=12466 vo=gpu hwdec=auto-safe
        //   （之后 6.3 秒，mpv 一条日志都没有 = 纯盲等）
        //   15:11:06.655  h264_mediacodec: Both surface and native_window are NULL
        //   15:11:06.937  VideoOutputManager.setSurfaceSize ... 1080 450  ← 才真建
        //   15:11:06.928  player.firstframe 1080x450 +6792ms
        //
        // 河豚（同为 media_kit + libmpv，7.0.0.2）的 playbackdiagnostics.hive
        // 里 `surface` **零命中**，first_frame 的 costMs p50 = 1350ms（n=99，
        // min 841 / p90 2063）⇒ 它的 mediacodec 不靠 native_window 直出。
        //
        // copy 模式把解出的帧拷回内存再上传 GPU，不等 surface 就位；
        // 代价是一次回拷（1080p 无感），换掉这段 6.8s 盲等。
        // 仅在硬解开启时覆盖，软解路径不受影响。
        // 段 1：热窗口软解兜底时**不能**再把它盖回硬解（[hwdecActive] 已含判据）。
        if (hwdecActive) {
          await b.setProperty('hwdec', hwdecMode);
          trace('player.hwdec.mode', '${hwdecMode} ios=${Platform.isIOS}');
        }
        // 倍速也要在 open 前落一次：硬解降级会重建 Player，`speed` 会回到 1.0，
        // 用户在面板里选的 1.5x 不能因为一次降级就悄悄丢掉。
        if (rate != 1.0) await b.setProperty('speed', '$rate');
        // 解除 mpv 的倍速上限 —— 河豚 `_createVideoController()` 原句：
        //   `await pp.setProperty("af", "scaletempo2=max-speed=8");`
        // 不设的话 libmpv 默认 `scaletempo2` 在 >2x 会退回 `scaletempo`
        // 甚至丢音；`max-speed=8` 让我们能跑到 4x（长按 3x 稳过）。
        await b.setProperty('af', 'scaletempo2=max-speed=8');
        // #73：音量口径统一到**系统**音量（河豚依赖
        // `com.yosemiteyss.flutter_volume_controller`），mvp 内部音量必须锁满，
        // 否则「系统 50% × mpv 50%」会变成 25%，用户滑到头也听不清。
        await b.setProperty('volume', '100');

        trace('player.probe.cfg',
            'analyzeduration=0.5 probesize=${isPan ? '131072' : '1000000'} pan=$isPan');
        trace('player.buffer.cfg', 'cache-secs=$bufferSecs');
        trace('player.opts.done');
        debugPrint('[player] cache-dir=${mpvCache.path}');
      } else {
        debugPrint('[player] platform is ${b.platformName}, skip cache-dir');
      }
    } catch (e) {
      debugPrint('[player] cache-dir setup failed: $e');
    }
  }

  /// 记下「这个真地址要用哪把 key」，顺带控容量。
  ///
  /// 满了淘汰最早的一条：一集约 2 小时过期，用户在一次会话里连续刷几十集
  /// 才会触发淘汰，而那时最早的地址早就失效了，淘汰它没有副作用。
  /// 后台预取红果**下一集**（2026-11-07）。
  ///
  /// 全链路吞异常、不阻塞调用方：任何一步失败都只是「没有预取」，
  /// 切集时照旧走源站 —— 行为与没有预取时完全一致，绝不会更差。
  ///
  /// 为什么在这里取 `hg/play` 而不是让上层传进来：`hg://` 伪协议只有
  /// series/集号，没有地址；地址又带签名、每次现取才安全。多这一次请求
  /// 是 0~5ms（服务端有 5 小时缓存），代价可以忽略。
  /// **只取地址、不下载数据**的轻量预热（2026-12-01 晚，切剧 1s 目标的第二刀）。
  ///
  /// 为什么需要它：池 warm 从 `start` 到 `open` 实测要 **0.7~1.7s**，
  /// 其中跨境 `hg/play`（取签名地址）占一截。而用户 2.2s 就滑一次，
  /// 这 1s 的开销直接导致 `pool.warm.ready` 追不上（1.0.29-A 轮 8 次 warm，
  /// ready=0）。把地址提前拿回来放进进程内缓存，warm 那一刻
  /// `_hgPlayOnce` 直接命中 `_hgPlayCache`（0ms），省的就是这截。
  ///
  /// 为什么不下数据：同轮实测，整集下载（3~14MB）会把带宽从 warm 手里抢走，
  /// 反而让 ready 归零（见 `warmHg` 里 needHgpf 的注释）。地址是几十字节，不抢带宽。
  ///
  /// 全链路吞异常：拿不到等于没拿，绝不影响播放。
  static Future<void> prefetchAddr(int sid, int ep) async {
    if (sid <= 0 || ep <= 0) return;
    // T133：被激活门拦住的集不预取（参数 ep 为 1-based）。
    if (shouldBlockPrefetch(activated: License.activated, epIndex: ep - 1)) {
      trace('lic.block.prefetch', 'where=prefetchAddr sid=$sid ep=$ep');
      return;
    }
    if (_hgPlayCache.containsKey('$sid/$ep')) return;
    try {
      final r = await _hgPlayOnce(sid, ep, '');
      if (r != null && r.ok) _hgPlayStore(sid, ep, r);
    } catch (_) {}
  }

  /// **预热下一条的“文件头”到本地缓存**（2026-12-01 晚，第三刀 · 实测未采用）。
  ///
  /// 设计意图：冷开的 2.1~2.4s 拆开是三段 —— moov 解析 0.4~1.4s + 首字节
  /// 0.7~1.6s + mpv 建解码器解首帧 ~1.5s。前两段是网络，本可以提前做完。
  ///
  /// **实测结论：不划算，已停用。** build 32/33 两轮真机（各 8 次快滑）：
  /// | 版本 | 池命中 | 冷开 |
  /// |---|---|---|
  /// | b31（只取地址） | 3/8 | 2103 / 2382ms |
  /// | b32（+预取头 1.5MB） | 2/8 | 2095 / 1456 / 2087ms |
  /// | b33（+串行化） | 1/8 | —（并发 moov 解析 +2733/+5202/+6811ms） |
  /// 原因：跨境带宽只有 ~2.5MB/s，1.5MB 的预取和池 warm 抢同一根管子，
  /// 把唯一能秒切的手段拖死。**冷开没明显变快，命中率塌了。**
  /// 留在这里只作为「此路不通」的记录，不再是调用路径。
  static Future<void> prefetchData(int sid, int ep, {String def = '720P'}) {
    if (sid <= 0 || ep <= 0) return Future<void>.value();
    // T133：被激活门拦住的集不预取（参数 ep 为 1-based）。
    if (shouldBlockPrefetch(activated: License.activated, epIndex: ep - 1)) {
      trace('lic.block.prefetch', 'where=prefetchData sid=$sid ep=$ep');
      return Future<void>.value();
    }
    final gen = ++_headGen;
    // **串行 + 只跑最新一轮**（2026-12-01 晚，第四刀）。
    //
    // 第一版是每个滑动各发一路，结果 8 次滑动并发 3~4 路 moov 解析，
    // 互相抢带宽：`proxy.dec.ready` 实测 +2733 / +5202 / +6811ms，
    // 比不做还慢。现在排成一条链：手里的做完，下一个才动；
    // 排队期间用户又滑走了（代数变了）就直接跳过 —— 队里永远只有最新那条。
    _headChain = _headChain.then((_) async {
      if (gen != _headGen) return;
      // B 路线（2026-12-01 晚，实测追加）：**先等 1.2 秒再动手**。
      //
      // 20:40 那轮 5s 间隔测试里，每次滑动都会同时跑「当前集解析」和
      // 「下一集预热解析」，两条 1MB 跨境请求互相抢带宽：
      // `proxy.dec.ready` 被顶到 1227~2502ms，`proxy.dec.ttfb` 从 481ms
      // 涨到 1380~2080ms，`pool.warm.ready` 也拖到 +2774/+4207ms。
      // 用户真实节奏是「停下来看」，不是每秒一滑 —— 所以停留不足 1.2s
      // 就别预热（这时预热本来也来不及），停了才值得为下一集付这 1MB。
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      if (gen != _headGen) return;
      await _doPrefetchData(sid, ep, def);
    });
    return _headChain;
  }

  static int _headGen = 0;
  static Future<void> _headChain = Future<void>.value();

  static Future<void> _doPrefetchData(int sid, int ep, String def) async {
    // 代理关了就别预热 moov：解析出来的表只有代理用得上，白烧 1MB 跨境流量，
    // 还会跟播放抢带宽（2026-12-01 20:50 实测：关掉 kHgLocalProxyEnabled 的
    // 对照包里 `proxy.on.dec` 仍然出现 13 次，就是这条路径没看开关）。
    if (!kHgLocalProxyEnabled) return;
    try {
      final r = await _hgPlayOnce(sid, ep, '');
      if (r == null || !r.ok) return;
      _hgPlayStore(sid, ep, r);
      final cand = r.streams
          .where((e) => e.url.isNotEmpty && e.playable && e.url.startsWith('http'))
          .toList();
      if (cand.isEmpty) return;
      // B 路线（2026-12-01 晚）：档位必须与播放侧**完全一致**。
      // 播放侧是 `playable.first`（服务端按真实编码排序，能解的在前）；
      // 这里原来按 `def='720P'` 找同名档，会正好挑中红果的 bytevc2/VVC 档
      // —— 那是 libmpv 没有解码器的编码，解析完也播不了，纯白烧 1MB。
      final PlaybackStream pick = cand.first;
      if (r.key.isEmpty) return;
      final canonical = 'hg://$sid/$ep?q=${pick.definition.toUpperCase()}';
      final id = 'hg${canonical.hashCode.toRadixString(16)}';
      await HgProxyServer.instance.ensure();
      HgProxyServer.instance.publishDecrypt(id, pick.url, r.key);
      // B 路线：只解析 moov（拉 1MB 找表），**不下载整集、也不预取 1.5MB**。
      //
      // 实测代价：b32 预取 1.5MB → 和池 warm 抢同一根跨境管子，命中率塌到 2/8；
      // b33 串行化更差 1/8。moov 这一趟是 1MB，且解析完这 1MB 会被
      // `_seedHead` 解密成 192KB 明文落盘 —— 冷开时直接读盘，不再是纯成本。
      unawaited(HgProxyServer.instance.prepareDecrypt(id));
      trace('hgpf.head',
          'sid=$sid ep=$ep def=${pick.definition} id=$id (moov only)');
    } catch (e) {
      trace('hgpf.head.err', 'sid=$sid ep=$ep $e');
    }
  }

  void _warmNextHg(int sid, int ep) {
    unawaited(warmHg(sid, ep + 1));
  }

  /// 预热**任意一集**（1 基）。首页换剧时也走这里预热下一部剧的第 1 集。
  ///
  /// 全链路吞异常：预热只是旁路，失败等于没预热，绝不会让播放变差。
  static Future<void> warmHg(int sid, int ep, {bool delayFirst = true}) async {
    if (sid <= 0 || ep <= 0) return;
    // T133：被激活门拦住的集不预热（参数 ep 为 1-based）。
    if (shouldBlockPrefetch(activated: License.activated, epIndex: ep - 1)) {
      trace('lic.block.prefetch', 'where=warmHg sid=$sid ep=$ep');
      return;
    }
    {
      try {
        final r = await _hgPlayOnce(sid, ep, '');
        // 播到最后一集时 `ok != true`，静默返回即可
        if (r == null || !r.ok) return;
        // 顺手把结果记进本地缓存：紧接着播放器要的 `?q=1080P` 就能本地挑档
        _hgPlayStore(sid, ep, r);
        final streams = r.streams;
        if (streams.isEmpty) return;
        // 2026-11-21（iOS 真机 trace）：预取原来固定拿 `streams.first`，
        // 也就是最高码率 1080P —— 单集几十 MB，在手机上两分钟都下不完：
        //
        //   313243ms hgpf.stream.err e…_1080P TimeoutException after 0:02:00
        //   313243ms hgpf.fail e…_1080P 120003ms
        //   314454ms player.stall.recorded pos=0     ← 切过去时本地没缓存，卡死
        //
        // 预取只求「切过去能立刻起播」，不需要最高画质：选中间档，
        // 720P > 480P > 360P > 1080P > 任意。文件小 2~3 倍，成片也更快到首帧。
        final List<PlaybackStream> cand = streams
            .where((e) => e.url.isNotEmpty)
            // 2026-11-24：确证不可播（bvc2）的档不许进预取 —— 下回来是密文
            // 却解不了的整文件，白烧流量还让切集必挂。
            .where((e) => e.playable)
            .toList();
        // 2026-12-01 晚：档位必须与**播放侧完全一致**，否则白下。
        //
        // `lookup` 的缓存键含 `def`（见 `_directUrlOf` → `hgpf.lookup`），
        // 播放侧选档是 `playable.first`（服务端按真实编码排好序，可播的在前），
        // 这里原来自己排了一套「720P 优先」——两边一旦不一致，缓存键对不上，
        // 整集 3~6MB 下完没人用，切剧还是冷开。
        // 另外 720P 档在红果源上可能是 bytevc2（VVC，libmpv 无解码器），
        // 排它第一等于主动下一个解不了的文件（11-27 实测确定性失败）。
        // ⚠️ 同 F2 的坑（2026-12-11 T61）：红果 streams 是**升序**（T55 实测），
        // `cand.first` 拿到的是 360p，不是想要的中间档。当前无害只是因为下面
        // `needHgpf=false` 把整集预取硬关了；**打开 needHgpf 之前必须先按
        // `_pickHgStream`（detail_page.dart:1049）的规则取档**，否则缓存键 def
        // 对不上，detail 侧下的那份没人用 —— 那就是第二个 F2。
        final PlaybackStream pick =
            cand.isNotEmpty ? cand.first : streams.first;
        final u = pick.url;
        final def = pick.definition;
        final size = pick.size;
        // v5 不给 size（size=0）也要预取：走流式下载，切集才能快。
        if (u.isEmpty || def.isEmpty) return;
        // 2026-11-20：把这一跳的结果也存下来 —— 切集时就不用再发
        // `hgPlay`（跨境一次 100~400ms，正是「切集卡 1s」里查不到的那半截）。
        // 地址带签名、约 2 小时有效，这里 10 分钟就当它过期。
        _hgWarmMeta['$sid/$ep'] = <String, dynamic>{
          'at': DateTime.now().millisecondsSinceEpoch,
          'def': def,
          'url': u,
          'key': r.key,
          'size': size,
          'epId': r.episodeId,
          'streams': streams.map((e) => e.toJson()).toList(),
        };
        trace('hgpf.warm', 'sid=$sid ep=$ep def=$def '
            'size=${(size / 1048576).toStringAsFixed(1)}MB');
        // 2026-12-01 21:xx **再关回去**（第二次反转，留证据）：
        // 整集预取恢复后，1.0.29 实测反而更差 —— 40 秒内 `hgpf.warm` 被调了
        // **86 次**、`hgpf.busy` 33 次，其中一集 13.8MB 下了 8.8 秒。
        // 结果：池 warm 的 `open` 从 0.7s 涨到 1.2~1.7s（带宽被抢），
        // `pool.warm.ready` 8 次里 **0 次**达成，`pool.swap.enter` 也是 0。
        // 结论：**整集下载和「2 秒一滑」不能共存**，它会拖死唯一能秒切的池。
        // 起播提速改走「只预取地址、不预取数据」——见 [prefetchAddr]。
        final bool needHgpf = false;
        final ok = !needHgpf || await HgPrefetch.instance.warm(
          sid: sid,
          ep: ep,
          epId: r.episodeId,
          def: def,
          url: u,
          key: r.key,
          expectBytes: size,
          w: pick.width,
          h: pick.height,
          delayFirst: delayFirst,
        );
        trace('hgpf.warmend', 'ep=$ep ok=$ok');
      } catch (e) {
        trace('hgpf.next', 'sid=$sid ep=$ep $e');
      }
    }
  }

  /// 进程内的 `hg/play` 结果缓存（键 `'$sid/$ep'`，10 分钟）。
  ///
  /// 2026-11-22：真机日志里同一部剧同一集会出现两条请求 ——
  ///   hg/play?series=X&ep=1          ← 预热（warmHg，不带 q）
  ///   hg/play?series=X&ep=1&q=1080P  ← 播放（带 q）
  /// 两者要的是同一份 streams，只是挑的档不同。这里按 (sid,ep) 存住结果，
  /// 后到的一路直接本地挑档，省掉一次跨境往返（100~400ms，冷时 1~4s）。
  static final Map<String, Map<String, dynamic>> _hgPlayCache = {};
  static const int _hgPlayTtlMs = 10 * 60 * 1000;

  /// 同一 (sid,ep) 的**并发**请求合并成一次（真机日志里会有多个组件同时要同一集：
  /// feed 预热、播放器、详情页预取）。缓存只能挡住「后到的」，挡不住「同时的」，
  /// 所以这里按 (sid,ep) 缓存 Future。
  static final Map<String, Future<PlaybackResult?>> _hgPlayInflight = {};

  static Future<PlaybackResult?> _hgPlayOnce(int sid, int ep, String q) {
    final key = '$sid/$ep';
    final memo = _hgPlayCached(sid, ep);
    if (memo != null) return Future<PlaybackResult?>.value(memo);
    final inf = _hgPlayInflight[key];
    if (inf != null) return inf;
    final bool forceNext = PlaybackSession._forceNextFetch ||
        PlaybackSession._forceFreshKeys.remove(key);
    PlaybackSession._forceNextFetch = false;
    final f = Api.hgPlay(sid, ep,
            q: (PlaybackSession._qOverride ?? q), force: forceNext).then((m) {
      if (m == null) return null;
      // 边界转换：Api 层仍返回 Map（对外契约），这里一次性转成对象。
      final r = PlaybackResult.fromJson(m);
      _hgPlayStore(sid, ep, r);
      // 黄果：记下这一集的 CDN 认证值，起播时注入 mpv 的 httpHeaders。
      final a = r.cdnAuth;
      if (a != null) _hyAuth = '${a['value'] ?? ''}';
      return r;
    }).whenComplete(() {
      _hgPlayInflight.remove(key);
    });
    _hgPlayInflight[key] = f;
    return f;
  }

  /// 丢掉某集的取流缓存（重试前调用；否则 `_hgPlayOnce` 直接把缓存里那条
  /// 失败结果再还给你，重试成了空转）。
  static void _hgPlayDrop(int sid, int ep) {
    final key = '$sid/$ep';
    _hgPlayCache.remove(key);
    _hgPlayInflight.remove(key);
  }

  /// 2026-12-27：把某个 `hg://sid/ep` 的取流缓存全部丢掉，并点名让下一次
  /// `hg/play` 带 `force=1` 重新 mint 一条新地址（上游每次 mint 会轮换 CDN 主机：
  /// 同一集实测三次分别回 alismart / zjnbtc / v95 三个不同主机）。
  ///
  /// 起因（b251 真机）：《困兽之战》ep3 在 `zjnbtc` 那条链接上开流 12s 超时、
  /// 恢复后每秒只进几十 KB。`_hgPlayCache` 只在「取流本身失败」时丢，
  /// 「取到了但这条链接不好用」不清 ⇒ 重开 6 次全命中 `hgpf.memo` 同一条坏线，
  /// 一路拖到 `player.recover.fail` →「播放卡住，请点击重试」。
  static void _forceRelineForUrl(String u) {
    if (!u.startsWith('hg://')) return;
    var raw = u.substring(5);
    final qi = raw.indexOf('?');
    if (qi >= 0) raw = raw.substring(0, qi);
    final seg = raw.split('/');
    final sid = int.tryParse(seg.isNotEmpty ? seg[0] : '') ?? 0;
    final ep = seg.length > 1 ? (int.tryParse(seg[1]) ?? 0) : 0;
    if (sid <= 0 || ep <= 0) return;
    final key = '$sid/$ep';
    _hgPlayDrop(sid, ep);
    _hgWarmMeta.remove(key);
    _forceFreshKeys.add(key);
    trace('player.reline', 'sid=$sid ep=$ep 丢缓存 + 强制重取 → 换 CDN 线');
  }

  static PlaybackResult? _hgPlayCached(int sid, int ep) {
    final hit = _hgPlayCache['$sid/$ep'];
    if (hit == null) return null;
    final at = (hit['_at'] as int?) ?? 0;
    final age = DateTime.now().millisecondsSinceEpoch - at;
    // 2026-11-29 四轮：**快过期的命中不要**。
    //
    // 签名地址远端约 2 小时有效，但本地缓存 10 分钟就到期 —— 临界点上复用的
    // 那条链接一旦被 CDN 判失效，返回的是错误页；mpv 会把它当「纯文本播放列表」
    // 读（日志原文 `warn/playlist Reading plaintext playlist.`），于是逐帧
    // `Failed to initialize a decoder` / `Invalid NAL unit size`，用户看到
    // 「转圈 + 播放键 + 顿一下」。
    // 剩不到 60 秒就当作未命中，宁可多一次取流（服务端有结果缓存，几乎零成本）。
    const int guardMs = 60 * 1000;
    if (age > _hgPlayTtlMs || age > _hgPlayTtlMs - guardMs) {
      _hgPlayCache.remove('$sid/$ep');
      if (age <= _hgPlayTtlMs) {
        trace('durl.ttl.expiring', 'sid=$sid ep=$ep age=${age ~/ 1000}s 剩<60s → 重取');
      }
      return null;
    }
    return PlaybackResult.fromJson(hit);
  }

  static void _hgPlayStore(int sid, int ep, PlaybackResult r) {
    if (!r.ok) return;
    if (r.streams.isEmpty) return;
    if (_hgPlayCache.length > 60) _hgPlayCache.clear();
    _hgPlayCache['$sid/$ep'] = <String, dynamic>{
      ...r.toJson(),
      '_at': DateTime.now().millisecondsSinceEpoch,
    };
  }

  /// 预热时顺带记下的「切集直用」元信息（见 [_warmNextHg]）。
  /// 键 `'$sid/$ep'`，10 分钟过期（签名地址 ~2 小时有效，留足余量）。
  static final Map<String, Map<String, dynamic>> _hgWarmMeta = {};

  /// 命中就返回预热时抓到的 streams（可省一次 `hgPlay`），否则 null。
  static Map<String, dynamic>? _warmMetaOf(int sid, int ep) {
    final m = _hgWarmMeta['$sid/$ep'];
    if (m == null) return null;
    final at = (m['at'] as int?) ?? 0;
    if (DateTime.now().millisecondsSinceEpoch - at > 10 * 60 * 1000) {
      _hgWarmMeta.remove('$sid/$ep');
      return null;
    }
    return m;
  }

  void _rememberHgKey(String url, String key) {
    if (key.isEmpty || url.isEmpty) return;
    _hgKeyOf[url] = key;
    while (_hgKeyOf.length > _hgKeyMax) {
      _hgKeyOf.remove(_hgKeyOf.keys.first);
    }
  }

  /// 把 [target] 对应的红果 AES key（或空串）落到 libmpv 的 `demuxer-lavf-o`。
  ///
  /// 为什么走这个属性而不是 media_kit 的 `Media.extras`：
  /// media_kit 1.2.6 的 native player 根本没读 `extras`（`grep extras
  /// player/native/player/real.dart` 零命中），只能经 `platform.setProperty`
  /// 直落 libmpv —— 和上面 `cache-dir` / `demuxer-lavf-probesize` 同一条路。
  ///
  /// 服务端已实测（mpv 0.37 + ffmpeg 6.1.1）：带 key 时 `VO: [null] 720x1280`
  /// 正常出帧，不带 key 报 `Invalid NAL unit size` 直接解码失败。
  ///
  /// 空串必须显式下发：`demuxer-lavf-o` 是会话级属性，上一部红果片留下的
  /// `decryption_key` 不清掉，下一部普通片会被强行套一个错误的 key，
  /// 表现为「能拉流但画面花屏/卡死」—— 这种故障最难查，所以宁可每次清。
  /// 本地文件直读开关（2026-11-20）。
  ///
  /// 切集命中预取后播的是**手机里的密文 mp4**，这时候 mpv 那套网络缓冲
  /// 纯属碍事：`cache=yes` 会先攒一段再吐帧，`probesize=1MB`+`analyzeduration=0.5`
  /// 还要再读一遍头。真机实测切集 `open → firstframe` 268ms，其中大半是这两样。
  /// 本地文件改成 `cache=no` + 128KB 探测 + 零分析，目标是 100ms 级。
  /// 换回网络地址时必须**还原**（同一实例会接着播下一集）。
  Future<void> _applyLocalFastPath(String target) async {
    final b = player;
    if (!b.hasNativeProperties) return;
    final bool local = !target.contains('://');
    try {
      await b.setProperty('cache', local ? 'no' : 'yes');
      await b.setProperty(
          'demuxer-lavf-probesize', local ? '131072' : '1000000');
      await b.setProperty('analyzeduration', local ? '0' : '0.5');
      trace('player.fastpath', 'local=$local');
    } catch (e) {
      debugPrint('[player] set fastpath failed: $e');
    }
  }

  /// 队列切换后持续没起来 ⇒ 先补 `play()`，实在不行才回退全量重开。
  ///
  /// 2026-11-29 真机（1.0.10 / iPhone18,3）：**每一次翻片**都是
  /// ```
  /// player.queue.hit
  /// player.queue.add                    ← 预排
  /// （800ms 空白）
  /// player.queue.fallback not playing after 800ms
  /// player.open.call → firstframe.lost → decode 290~2068ms
  /// ```
  /// 也就是「预排」这条快路径从来没真正命中过：`playlist-next` 之后
  /// media_kit 把 `playing` 翻成 false，我们那次 `play()` 打在「上一项已结束、
  /// 下一项还没 load 完」的空档上成了空操作，于是 800ms 后只能全量重开 ——
  /// 用户看到的就是翻片动画末尾卡一下。
  ///
  /// 现在改成三段式：200 / 320 / 440ms 各补一次 `play()`（读原生
  /// `player.playing`，不信本地缓存的那个布尔），累计约 1 秒还没起来
  /// 才认输去重开。正常情况第一次补就起来了，成本接近零。
  Future<void> _queueWatchdog(String url) async {
    const List<int> waits = <int>[200, 320, 440];
    for (int i = 0; i < waits.length; i++) {
      await Future<void>.delayed(Duration(milliseconds: waits[i]));
      if (_disposed || this.url != url) return;
      if (player.playing) {
        trace('player.queue.ok', 'after=${i == 0 ? '1st' : '${i + 1}th'} nudge');
        return;
      }
      try {
        await player.play();
      } catch (_) {}
      trace('player.queue.nudge', 'i=${i + 1} playing=${player.playing}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    if (_disposed || this.url != url) return;
    if (player.playing) return;
    trace('player.queue.fallback', 'not playing after ~1s');
    try {
      await _open();
    } catch (e) {
      trace('player.queue.fallback.err', '$e');
    }
  }

  Future<void> _applyHgKey(String target,
      {PlayBackend? on, bool clear = false}) async {
    final b = on ?? player;
    // 2026-11-24 鸭主⑩ 首播失败兜底：
    // `_hgKeyOf` 按播放地址字符串存 key，而红果地址带签名、每次 re-sign 都变，
    // 精确查不到就下发空串 → CENC 密文没钥匙 → codec '' → 首播报错；
    // 第二次播放地址命中已注册那条才正常。这里查不到就回退到最近注册的 key
    // （一个会话只播一部剧，同剧所有分集 decryption_key 相同）。
    var key = clear ? '' : (_hgKeyOf[target] ?? '');
    if (!clear && key.isEmpty && _hgKeyOf.isNotEmpty) {
      key = _hgKeyOf.values.last;
      debugPrint('[hgkey] miss->fallback(${key.length}) keys=${_hgKeyOf.length}');
      trace('player.hgkey.fallback', 'keys=${_hgKeyOf.length}');
    } else {
      debugPrint('[hgkey] ${key.isEmpty ? 'clear' : 'set(${key.length})'}');
    }
    try {
      // 2026-12-02 23:1x：这里以前有一道 `if (!b.hasNativeProperties) return;`，
      // 那是把「能不能吃 mpv 调参」当成了万能闸。iOS 走 MDK 时它返回 false，
      // 结果 CENC key 从来没设进去 → 密文喂给解码器 → state=stopped → 全黑。
      // 钥匙是「能不能播」，和调参不是一回事，所以改调 setDecryptionKey：
      // libmpv 内部落 `demuxer-lavf-o`（两个名字都设，POC 实证新版名才生效），
      // MDK 落 `avformat.decryption_key` + 全局选项。
      await b.setDecryptionKey(key.isEmpty ? null : key);
      trace('player.hgkey', key.isEmpty ? 'clear' : 'set(${key.length})');
    } catch (e) {
      debugPrint('[player] set decryption_key failed: $e');
    }
  }

  /// HLS 主播放列表解析结果的进程级缓存（`url → 解析结果`）。
  ///
  /// 缓存的是 **Future 而不是值**：`start()` 里踢一脚、`_open()` 里再 await
  /// 一次，必须是同一个 Future，否则等于发两次 HTTP，把省下来的一跳又赔回去。
  /// 静态是因为会话可能会换（详情页退出重进），实例级缓存活不过一次页面重建。
  ///
  /// 缓存内容从 `String` 升级成 [_MasterInfo]（`#39` 第二层）：分辨率提示
  /// 必须在 `_ensureSurface()` 之前落到**当前实例**上，而命中的是上一个实例
  /// 留下的 Future —— 只缓存 URL 的话，第二次进详情页 hint 就丢了。
  static final Map<String, Future<_MasterInfo>> _masterCache = {};

  /// 把「HLS 主播放列表」在 Dart 侧解析掉，直接给出真正有分片的 variant 地址。
  ///
  /// mpv 起一条 HLS 是**串行三跳**，每跳都要等一次 CDN 的 TTFB（1.2~1.5s）：
  /// ```
  /// index.m3u8       (master, 96B)   ← 只有一条 #EXT-X-STREAM-INF
  ///   2000k/index.m3u8 (variant, 14KB) ← 真正的分片表
  ///     seg0.ts        (814KB)
  /// ```
  /// 第一跳拿到的只是**一个纯文本行**，完全不需要 mpv 参与。
  /// 失败一律**原样返回入参**：任何异常/超时/格式不认识，都退化成
  /// 「让 mpv 自己从 master 开始解析」，最多是没提速，绝不会更慢或播不出来。
  /// [seedSize] = 是否用取流响应里的宽高去预置 `videoSize`。
  ///
  /// **预热下一集时必须传 false**（2026-11-22 实测）：`enqueueNext` 是为
  /// 「下一集」取流，它却把下一集的宽高写进了**当前正在播这一集**的
  /// `videoSize`，于是画面按下一集的比例排版。取证包抓到的一串翻转：
  ///   `vs.set 360x640 FLIP from 640x360 :: _directUrlOf:2045 | enqueueNext:3187`
  /// 同一部竖屏剧反复在 360x640 / 640x360 / 480x854 / 854x480 之间跳，
  /// 全是从这条预热路径上打进来的。
  Future<String> _directUrlOf(String url, {int? startSec, bool seedSize = true}) async {
    // 2026-12-03 双通道分流：来源先在入口判一次，后面各分支不再重复认前缀。
    final origin = StreamOrigin.fromUrl(url);
    trace('durl.enter', url.startsWith('http')
        ? (url.length > 60 ? url.substring(0, 60) : url)
        : origin.name);

    // ── 网盘（夸克）：pan://<fid> → 本机代理地址 ──────────────────────
    //
    // **不受 `kHgLocalProxyEnabled` 控制**：红果直连更快所以那条开关保持 false，
    // 但网盘直链必须带 Cookie，不走代理根本拿不到流。两条路各走各的。
    // 这里是 pan 唯一的出口；其余源（hg/cms/hy）下面一行没改。
    if (origin == StreamOrigin.pan) {
      trace('durl.pan', url.length > 48 ? url.substring(0, 48) : url);
      return PanProxy.instance.publishFromPseudo(url);
    }

    // ── 采集源（苹果CMS）：伪协议 → m3u8 直链 ─────────────────────────
    //
    // 详情页把分集写成 `cms://<gid>/<集号>`，这里换成真地址。
    // 与红果不同的是：采集源没有签名、没有加密，取一次就能直接播；
    // 所以不需要预热缓存，也不需要密钥。
    if (url.startsWith('cms://')) {
      final seg = url.substring(6).split('/');
      final gid = seg.isNotEmpty ? seg[0] : '';
      final ep = seg.length > 1 ? (int.tryParse(seg[1]) ?? 1) : 1;
      // 线路号（2026-11-28）：`cms://gid/ep/<线路号>`。
      // 详情页「播放源」面板切线路时就是这个下标 —— 原来协议里没这一位，
      // 用户点了三条线路，三次都走到同一个「测速选快」结果，看起来像没反应。
      final line = seg.length > 2 ? (int.tryParse(seg[2]) ?? -1) : -1;
      if (gid.isEmpty) throw ApiException('采集源剧集 id 无效');
      final m = await Api.get('/api/j/hg/play', <String, String>{
        'series': gid,
        'ep': '$ep',
        if (line >= 0) 'line': '$line',
      });
      if (m is! Map) throw ApiException('采集源取流失败');
      final streams = m['streams'];
      if (streams is! List || streams.isEmpty) {
        throw ApiException('${m['msg'] ?? m['error'] ?? '采集源没有可用地址'}');
      }
      final first = streams.first;
      final u = first is Map ? '${first['url'] ?? ''}' : '';
      if (u.isEmpty) throw ApiException('采集源地址为空');
      trace('durl.cms', 'gid=$gid ep=$ep');
      return u;
    }
    // ── 红果（番茄）短剧：伪协议 → 真地址 + 解密密钥 ─────────────────
    //
    // 服务端在红果详情里把分集 url 写成 `hg://<series_id>/<集号>`，
    // （见 `xpg_server2._hg_detail`）。这里换成真正的 CDN 地址，
    // 并把 AES key 存下来给 open 之前的 `demuxer-lavf-o` 用。
    //
    // 为什么不把真地址写在详情里：红果的 URL 带签名，`expires_at` 只有
    // 约 2 小时。详情缓存（客户端 10 分钟 / 服务端更久）里躺着的地址
    // 到用户点播放时可能已经过期 —— 每次播放现取才安全。
    if (url.startsWith('hg://') || url.startsWith('hy://')) {
      // 支持 `hg://<sid>/<ep>?q=720P`：详情页按清晰度拆成多条线路，
      // 用户在「播放源」面板里换档时就是换这条 query。
      var raw = url.substring(5);
      var q = '';
      final qi = raw.indexOf('?');
      if (qi >= 0) {
        final qs = raw.substring(qi + 1);
        raw = raw.substring(0, qi);
        for (final kv in qs.split('&')) {
          if (kv.startsWith('q=')) q = kv.substring(2);
        }
      }
      // 根治 bytevc/AVS3：这条档位已确认解不了，放弃 q 显式指定，改走
      // 默认选档（下游 pick 会再排除黑名单档，选能解的最高码率档）。
      if (q.isNotEmpty && _badCodecUrls.contains(url)) {
        trace('player.codec.black.hit', 'url=$url 已确认不可解，改走默认选档');
        q = '';
      }
      final seg = raw.split('/');
      final sid = int.tryParse(seg.isNotEmpty ? seg[0] : '') ?? 0;
      final ep = seg.length > 1 ? (int.tryParse(seg[1]) ?? 1) : 1;
      if (sid <= 0) throw ApiException('红果剧集 id 无效');
      // 2026-11-20：切集时先看预热有没有把这一集的地址记下来。
      // 命中就**跳过 `hgPlay`**（跨境一次 100~400ms）—— 这是「切集卡 1s」
      // 里除了弹幕/布局之外最大的一块。q 非空（用户手动换档）时不去命中。
      // 注意 q：`nextpf.pick` 会自动拼成 `hg://sid/N?q=1080P`（不是用户手动换档），
      // 第一版按「q 非空就不命中」写，结果一次都没命中过（trace 里 `hgpf.meta` 零条）。
      // 正确判据：q 为空，或 q 正好等于预热时的定义，都算命中。
      final warmMeta = _warmMetaOf(sid, ep);
      // 2026-11-22：q 非空不再一律落空。预热把**全部档位**都存在 meta 里，
      // 只要里面有用户要的那一档就算命中（下游按 q 重新挑一条），
      // 这样「滑到下一部 → hgPlay(?q=1080P)」不会再发第二次跨境请求。
      var warmHit = warmMeta;
      if (warmHit != null && q.isNotEmpty) {
        final ws = (warmHit['streams'] as List?) ?? const [];
        final has = ws.any((e) => e is Map && '${e['definition'] ?? ''}' == q);
        if (!has) warmHit = null;
      }
      if (warmHit == null) _hgWarmMeta.remove('$sid/$ep');
      PlaybackResult? r;
      if (warmHit != null) {
        r = PlaybackResult.fromJson(<String, dynamic>{
          'ok': true,
          'streams': warmHit['streams'],
          'key': warmHit['key'],
          'episode_id': warmHit['epId'],
        });
        trace('hgpf.meta', 'sid=$sid ep=$ep 命中预热元信息，跳过 hgPlay q=$q');
      } else {
        final memo = _hgPlayCached(sid, ep);
        if (memo != null) {
          r = memo;
          trace('hgpf.memo', 'sid=$sid ep=$ep 命中本地结果缓存 q=$q');
        } else {
          r = await _hgPlayOnce(sid, ep, q);
        }
      }
      // 首取失败自动重试一次（2026-11-22）：冷启动第一条实测 100% 失败、点重试就好，
      // 说明是**一次性的取流失败**（上游抖动 / 预热占用了并发名额）。
      // 服务端对同一 (sid,ep) 有 60 分钟结果缓存，重试几乎零成本；下架剧不重试。
      // login_required 也不重试（W2 闸门是确定性拒绝，重试只会白等 220ms）。
      if ((r == null || !r.ok) &&
          (r?.errCode ?? '') != 'gone' &&
          (r?.errCode ?? '') != 'premiere' &&
          (r?.errCode ?? '') != 'login_required' &&
          // T150：限流是**本机闸门**，220ms 后再打一次只会再撞一次
          // （T148 冷启动实测：3 次重试把 V5Guard 顶成 30 秒全局熔断）。
          (r?.errCode ?? '') != 'rate_limit') {
        trace('durl.retry', 'sid=$sid ep=$ep first=${r?.ok} err=${r?.error}');
        await Future<void>.delayed(const Duration(milliseconds: 220));
        _hgPlayDrop(sid, ep);
        try {
          final r2 = await _hgPlayOnce(sid, ep, q);
          if (r2 != null && r2.ok) r = r2;
        } catch (_) {}
      }
      if (r == null || !r.ok) {
        // 服务端给了机器可读原因就用它：编码不支持是「换线路」，下架是「别再试」。
        final ec = r?.errCode ?? '';
        if (ec == 'codec') {
          throw ApiException('这条线路的编码不支持，换一条试试',
              detail: 'codec_unsupported', code: 'codec');
        }
        if (ec == 'gone') {
          throw ApiException('源已失效（上游下架）', code: 'gone');
        }
        // 预约剧（2026-11-24）：上游 0 集，`listEpisodes` 空响应。不是故障，
        // 别显示「红果取流失败」，也别让用户反复点重试。
        if (ec == 'premiere') {
          throw ApiException('该剧尚未上线，敬请期待', code: 'premiere');
        }
        // W2 前 5 集闸门（2026-11-23）：服务端对 ep>5 且未登录/非会员回
        // body.code=403 + errCode=login_required + need=login|member。
        // 文案直接用服务端 msg（「登录后免费看前 5 集，开通会员看全集」/
        // 「免费试看前 5 集，开通会员看全集」），不自造。
        if (ec == 'login_required') {
          final need = r?.need ?? '';
          throw ApiException(
              (r != null && r.msg.isNotEmpty) ? r.msg : '登录后免费看全集',
              code: 'login_required',
              detail: 'need=$need ep=$ep free=5');
        }
        // T150（2026-12-16）：本机限流/通道冷却。改前 `local_source` 把它压成
        // 「上游无响应」，错误页上只有「播放失败」，用户不知道要等多久，
        // 一着急就点重试 —— 而重试在冷却期内是空转（T148 F08）。
        // 现在原样把「请求过于频繁，N 秒后可重试」交给界面。
        if (ec == 'rate_limit') {
          final String m = r?.error?.toString() ?? '';
          throw ApiException(
              m.isNotEmpty ? m : '请求过于频繁，稍后可重试',
              code: 'rate_limit',
              detail: 'local_rate_limit ep=$ep');
        }
        // T150：分集没取到 / 设备身份没注册上 —— 都是本机侧的原因，
        // 别再说成「上游无响应」。
        if (ec == 'noep' || ec == 'nodev') {
          final String m = r?.error?.toString() ?? '';
          throw ApiException(
              m.isNotEmpty
                  ? m
                  : (ec == 'noep'
                      ? '这部剧的分集没取到（上游分集接口没返回）'
                      : '这台手机的设备身份注册失败，稍后重试'),
              code: ec,
              detail: 'local_$ec ep=$ep');
        }
        throw ApiException(
            (r?.error?.toString().isNotEmpty ?? false)
                ? r!.error.toString()
                : '红果取流失败');
      }
      final List<PlaybackStream> streams = r.streams;
      if (streams.isEmpty) throw ApiException('红果没有返回可播清晰度');
      // 2026-11-19（**前提已作废，2026-12-11 T61 更正**）：这里原本写着
      // 「直接取第一条」，理由是「服务端已按真实码率（hg_decrypt._rank）把
      // streams 排成最高→最低」——**这个判断是错的**，也正是 F2 的错误信念来源。
      // T55 实测：红果 streams 是**升序**（360p → 1080p），取 first 拿到的是
      // **最低档**，不是最高档；同一文件下文「红果的 streams 是升序」那段才是
      // 事实。取档规则现已统一到 `_pickHgStream`（detail_page.dart:1049），
      // 详见 T58 的对齐；下文按 size 降序在可播档里挑，与那边逐条一致。
      // 仍然成立的一点：早期乱贴的标签（旧数据 1080P=360×642）确实被
      // hg_decrypt._rank 重贴成了真实分辨率 —— 但「顺序是降序」不成立。
      // 2026-11-26：跳过**确证不可播**的档（bytevc1 / bvc2）。
      //
      // 之前这里是 `streams.first`，不看 `playable` —— 只要上游把 bvc2 档排在
      // 第一位（真机日志：`player.url.retry codec err` 然后黑屏重试三次），
      // 这部剧就废了。用户感受就是「首页推荐隔几个就有一个播放失败」。
      //
      // 注意：`streams` 是 `List<dynamic>`，直接对它调 `firstWhere` 时
      // `orElse` 的返回类型会和形参 `Map<String,dynamic>` 打架
      // （`type '() => dynamic' is not a subtype of ...`，且异常会把整个
      // 取流结果吞掉 → 播放器拿不到 URL → 所有档 open failed）。
      // 所以先落成强类型列表再挑。
      final List<PlaybackStream> casts = List<PlaybackStream>.from(streams);
      if (casts.isEmpty) throw ApiException('红果没有返回可播清晰度');
      // 2026-11-29 四轮取证：把候选档全貌记一笔（清晰度:编码:字节:可播）。
      // 上一轮的 `Failed to initialize a decoder for codec ''` 就是靠它才能
      // 一眼看出「选中的那档编码本身就是解不了的」。
      trace(
          'durl.streams',
          casts
              .map((e) =>
                  '${e.definition}:${e.codec}:${e.size}:${e.playable ? 'ok' : 'no'}')
              .join(' | '));
      // 在**可播档**里取码率最高的一条，而不是「第一个可播的」。
      //
      // 红果的 streams 是升序（360p → 1080p），第一个可播的往往是 360p；
      // 用户看到的就是「能播但糊」。按 size 降序取，720p 的 bytevc2 才会被选中。
      // 黄果那边 streams 的 size 都是 0（HLS 不给），这时保持原顺序不动。
      final List<PlaybackStream> playable =
          casts.where((e) => e.playable).toList();
      PlaybackStream pick;
      if (playable.isEmpty) {
        // 全都判了不可播 —— 别直接拿 first（红果 first 是 1080p 的 bytevc1，
        // 必挂）。选**码率最低**那条搏一把：通常是 360p，很多时候它其实能解，
        // 只是标签被上游打成了 bytevc2。
        final sortedLow = List<PlaybackStream>.from(casts)
          ..sort((a, b) => a.size - b.size);
        pick = sortedLow.first;
        trace('player.pick.allunplayable',
            'n=${casts.length} → 取最低码率 def=${pick.definition} '
            'codec=${pick.codec} size=${pick.size}');
      } else {
        if (playable.every((e) => e.size > 0)) {
          playable.sort((a, b) => b.size - a.size);
        }
        pick = playable.first;
        trace('player.pick', 'def=${pick.definition} '
            'codec=${pick.codec} size=${pick.size} '
            'playable=${playable.length}/${casts.length}');
      }
      // 预热命中时 streams 是「全档位」，用户 q 指定的那一档要显式挑出来，
      // 否则会拿第一条（最高档）当 q=1080P 用，档位与实际不符。
      //
      // 2026-11-24（真机 bvc2 事故，24069RA21C）：q 指名的那一档可能是
      // **bvc2**（字节自研编码，libmpv 没解码器，只报 `codec ''`）。
      // 旧代码按 definition 名字硬挑，等于把用户直接送进错误屏。
      // 规则：命中的那条只有**不是确证不可播**（`playable != false`）才采用；
      // 否则退回 first —— 服务端已按真实编码把可播档排在首位。
      if (q.isNotEmpty) {
        PlaybackStream? wantPick;
        for (final s in streams) {
          // 大小写不敏感：上游 definition 是小写（720p），url 的 q 是大写（720P），
          // 直接 == 永远 miss → 压档（q=720P）失效、退回 1080p（2026-12-01 真机）。
          if (s.definition.toUpperCase() == q.toUpperCase()) {
            wantPick = s;
            break;
          }
        }
        if (wantPick != null && wantPick.playable) {
          pick = wantPick;
        } else if (wantPick != null) {
          trace('player.pick.skip',
              'def=$q playable=false codec=${wantPick.codecReal} → 退回 first');
        }
      }
      // 2026-11-29 五轮：打开前实测，挡住「403 的 HTML 被 mpv 当播放列表」。
      final PlaybackStream? good = await _firstGoodStream(casts, pick);
      if (good != null && good.url != pick.url) {
        trace('durl.degrade',
            'from=${pick.definition}(${pick.codec}) '
            'to=${good.definition}(${good.codec})');
        pick = good;
      } else if (good == null) {
        trace('durl.probe.allbad', 'n=${casts.length} 保留原档 ${pick.definition}');
      }
      // 根治 bytevc/AVS3：最终选中的档若已确认不可解（黑名单由 libmpv 实测
      // 报错写入，不靠不可靠的 codec_type 标签），换一个非黑名单档。
      final String pickKey =
          '${url.split('?').first}?q=${pick.definition.toUpperCase()}';
      if (_badCodecUrls.contains(pickKey)) {
        for (final alt in casts) {
          final String altKey =
              '${url.split('?').first}?q=${alt.definition.toUpperCase()}';
          if (!_badCodecUrls.contains(altKey) && alt.url != pick.url) {
            trace('player.codec.black.skip',
                '${pick.definition}→${alt.definition}（黑名单档）');
            pick = alt;
            break;
          }
        }
      }
      final u = pick.url;
      if (u.isEmpty) throw ApiException('红果清晰度缺少地址');
      // 选中的这档是什么编码 —— 坏流/`codec ''` 的现场全靠这条判定
      trace(
          'durl.pick',
          'def=${pick.definition} codec=${pick.codec} real=${pick.codecReal} '
          'size=${pick.size} playable=${pick.playable} '
          'q=${q.isEmpty ? '-' : q}');
      final k = r.key;
      final def = pick.definition;
      final size = pick.size;
      // 2026-11-20：抖音/红果都在**播放前**就知道横竖 —— 依据是播放接口里
      // 跟着地址一起下发的宽高。服务端已透传（`streams[].width/height`），
      // 这里先占住 `videoSize`，全屏方向与 fit 就不必等首帧。
      final _w = pick.width;
      final _h = pick.height;
      // 两个条件缺一不可：
      //   ① seedSize —— 预热下一集不能改当前这一集的显示尺寸；
      //   ② videoSize 还空着 —— 已经有实测尺寸（或本集已预置过）就别再被
      //      上游不同档位的宽高来回冲（实测同一集不同档位有 360x640 与 854x480）。
      if (_w > 0 && _h > 0 && seedSize && videoSize == null) {
        videoSize = Size(_w.toDouble(), _h.toDouble());
        trace('player.aspect.hint', '${_w}x$_h');
      }

      // 下一集预取命中（2026-11-07）：直接播本地文件。
      //
      // 实测（`lib/local_hls_main.dart`）：同一集从本地文件起播 **879ms**，
      // 走源站要 2~6s —— 差别全在「跨境建连 + 首包 + 填缓冲」。
      // 切集卡顿就是这三样，换成本地文件后一起消失。
      //
      // AES key 必须跟着走：mp4 是整文件加密的，本地文件同样是密文，
      // `_applyHgKey` 按「播放地址」查 key，所以这里要用**本地路径**当键。
      trace('hgpf.lookup', 'sid=$sid ep=$ep def=$def size=$size');
      final cached = await HgPrefetch.instance.lookup(sid, ep, def, size,
          epId: r.episodeId);
      if (cached != null) {
        _rememberHgKey(cached.path, cached.key.isNotEmpty ? cached.key : k);
        // 本地文件没有 streams 元数据：用盘上记的像素把比例补回来，
        // 否则横屏剧会按 9:16 猜，画面被裁成一条（真机见过一次就是这种镜面）。
        if (cached.w > 0 && cached.h > 0) {
          if (videoSize == null ||
              videoSize!.width.round() != cached.w ||
              videoSize!.height.round() != cached.h) {
            videoSize = Size(cached.w.toDouble(), cached.h.toDouble());
            trace('player.aspect.local', '${cached.w}x${cached.h}');
          }
        }
        trace('hgpf.local', 'sid=$sid ep=$ep ${cached.path}');
        _warmNextHg(sid, ep);
        return cached.path;
      }

      _rememberHgKey(u, k);
      // 这一集走网络播，后台把下一集下到手机 —— 用户切集时就是本地起播
      _warmNextHg(sid, ep);
      return u;
    }
    // 本地文件（离线缓存）**原样返回**：不能当远程 m3u8 去嗅探 master，
    // 更不能拼成任何服务端地址 —— 本地路径一旦出网就是必然 404。
    if (!url.startsWith('http://') && !url.startsWith('https://')) return url;
    if (!url.contains('.m3u8')) return url;
    // 缓存键保留**身份维度**：`_masterCache` 是进程级静态缓存，历史上
    // 沿用过「游客解析结果被会员复用」的事故（variant 地址里带 `&t=`）。
    // 现在直连源站、地址里不再有 token，但探针/续播仍可能因身份走不同
    // 线路，键里留着这一维不会错，成本为零。
    final mk = Api.appToken.isEmpty ? '$url|guest' : '$url|member';
    var fut = _masterCache[mk];
    if (fut == null) {
      fut = _resolveMaster(url);
      _masterCache[mk] = fut;
      // 失败不进缓存，下次重试（换线路/重试按钮走的就是这条路）
      fut.catchError((Object _) {
        _masterCache.remove(mk);
        return _MasterInfo(url, null);
      });
    }
    final info = await fut;
    // 命中缓存也要补一次：hint 是**实例字段**，缓存是进程级
    if (info.res != null) videoSizeHint = info.res;
    // 续播起点由 mpv 的 `start` 属性负责（见 `_open` 里 `wantStart` 那段），
    // 地址本身不再拼 `&s=` —— 那个参数是给服务的 m3u8 中继窗口用的，
    // 短剧的整段 mp4 不认它，带着只会让签名地址多一个无用 query。
    return info.url;
  }

  /// 解析 master playlist，返回第一条码率档的**绝对地址** + `RESOLUTION`。
  /// **只发一次 HTTP，不递归。**
  ///
  /// 2026-11-19：老 xpg 的 `/api/hls` 中转已摘除，这一跳回到**直连源站**。
  /// 短剧链路（本站 `/api/v1/file` 的整段 mp4、红果 CDN 直链）根本不进这里：
  /// `_directUrlOf` 只对「含 `.m3u8` 的 http 地址」调用它。留着的意义是
  /// 万一哪天接了 m3u8 源，还能从 variant 表里白拿一个 RESOLUTION。
  ///
  /// 3 秒硬超时：解析不出就退回让 mpv 自己走，绝不能比原来更慢。
  Future<_MasterInfo> _resolveMaster(String url) async {
    final sw = Stopwatch()..start();
    String body;
    try {
      final r = await http
          .get(Uri.parse(url))
          .timeout(const Duration(seconds: 3));
      if (r.statusCode != 200) {
        trace('hls.master.miss',
            'code=${r.statusCode} ${sw.elapsedMilliseconds}ms');
        return _MasterInfo(url, null);
      }
      body = utf8.decode(r.bodyBytes, allowMalformed: true);
    } catch (e) {
      trace('hls.master.err', '$e ${sw.elapsedMilliseconds}ms');
      return _MasterInfo(url, null);
    }
    // 不是 master（是分片表 / 单码率流 / 干脆是别的东西）→ 原样用，分辨率未知
    if (!body.contains('#EXT-X-STREAM-INF')) {
      trace('hls.master.plain', '${sw.elapsedMilliseconds}ms');
      return _MasterInfo(url, null);
    }
    // 取第一条 STREAM-INF 之后的第一个非注释行 = 最高码率档
    final lines = const LineSplitter().convert(body);
    for (var i = 0; i < lines.length; i++) {
      if (!lines[i].startsWith('#EXT-X-STREAM-INF')) continue;
      // `#39`：同一行上的 RESOLUTION=WxH 是**起播前唯一**能拿到的真实尺寸
      //（variant 表里没有它）。必须在这一行取，下一行只有相对路径。
      Size? res;
      final m = RegExp(r'RESOLUTION=(\d+)x(\d+)').firstMatch(lines[i]);
      if (m != null) {
        final rw = int.tryParse(m.group(1)!);
        final rh = int.tryParse(m.group(2)!);
        if (rw != null && rh != null && rw >= 64 && rh >= 64) {
          res = Size(rw.toDouble(), rh.toDouble());
        }
      }
      for (var j = i + 1; j < lines.length; j++) {
        final l = lines[j].trim();
        if (l.isEmpty || l.startsWith('#')) continue;
        // 相对路径按**源地址**展开（没有中转层了，不再需要区分 `/api/` 前缀）。
        final next = Uri.parse(url).resolve(l).toString();
        trace('hls.master.ok',
            '${sw.elapsedMilliseconds}ms → $next res=${res ?? '-'}');
        return _MasterInfo(next, res);
      }
    }
    return _MasterInfo(url, null);
  }

  // ---------- 绑流 ----------

  void _bindStreams() {
    // 起播链路打点 ⑤：`videoParams` 第一次回报 = **首帧已解出**
    //（宽高只有解出一帧才知道）。这是用户真正「看到画面」的时刻。
    //
    // 用字段而不是闭包局部变量：[_bindStreams] 只在 `start()` 里跑一次，
    // 换集走的是同一个实例（复用 native），闭包里的 flag 会永远停在 true，
    // 第 2 集起 [firstFrame] 就再也不会复位成 false → 海报再也不出现、
    // 空窗重新裸露。复位统一交给 [_resetPlaybackState]。
    // ── mpv 自己的日志（2026-11-28 起播 8 秒空白的取证用）────────────
    //
    // 起播时 `player.open.done` 50ms 就返回，之后精确 8.0 秒 position 一直是 0
    // 且 `buffering=true`（`_checkStall` 分支 A 命中）。这期间 Flutter 侧
    // **一行日志都没有** —— 说明卡在 mpv/ffmpeg 内部（握手、playlist 解析、
    // 分片请求），只能让它自己说话。
    //
    // 只收 warn 及以上：debug/info 每秒几十条，会把 400 条的环形缓冲冲掉。
    _subs.add(player.logStream.listen((e) {
      final lv = e.level;
      if (lv.contains('warn') ||
          lv.contains('error') ||
          lv.contains('fatal')) {
        final t = e.text;
        trace('mpv.log', '[$lv] ${e.prefix}: '
            '${t.length > 200 ? t.substring(0, 200) : t}');
      }
    }, onError: (Object _) {}));
    _subs.add(player.videoSizeStream.listen((v) {
      // 阶段 1：`videoSizeStream` 已经把 `dw/dh == 0` 归一成 null，
      // 这里再拆回 int 是为了让下面整段判据（`== 0` / `toDouble` /
      // `PlaybackDiag(w: dw, h: dh)`）逐字不动。
      final dw = v?.width.round();
      final dh = v?.height.round();
      // `#39` 第二层兜底：`dw/dh` 掉成 null/0 = VO 正在被拆。
      //（尺寸变化 → 原生 `onSurfaceAvailable` → `VideoOutput.Resize` →
      //  `widListener()` 里 `vo=null` + `seek(Duration.zero)` → 重建解码器。）
      // 实测这段是 1900ms 纯黑（7345→9245ms，run4）：把海报请回来占位，
      // 等重建后的真首帧再撤，用户就不会看见空窗。
      // 预置尺寸命中 `isSame` 时这条根本不会触发（正常路径 0 成本）。
      if (dw == null || dw == 0 || dh == null || dh == 0) {
        // 拆之前的位置，独立于 firstFrame 记录：即使是「自己触发的重建」
        // 也要能补回来（那种情况不翻海报，但位置照样会被 mpv 吃掉）。
        final p0 = player.position;
        // keepFrame 可能保留上一集的 firstFrame；主动换源清空尺寸不是意外丢面。
        if (player is MdkBackend && (_openInFlight || !_frameLogged)) {
          trace('player.vo.skip', 'seq=$_openSeq src=$_spansSrc');
        } else if (_posBeforeVoLoss == null &&
            p0 > const Duration(seconds: 5)) {
          _posBeforeVoLoss = p0;
          trace('player.vo.lost.pos', 'pos=${p0.inSeconds}s');
        }
        if (firstFrame) {
          // 自己刚触发过尺寸纠正（3 秒窗口内）：这次拆是我们造成的，
          // 只黑一下，不把海报翻回来 —— 那才是用户嘴里的「闪一下」。
          if (DateTime.now().isBefore(_selfRebuildUntil)) {
            _lostFrames++;
            trace('player.firstframe.lost',
                'suppressed self-rebuild lost=$_lostFrames '
                'pos=${position.inSeconds}s reason=self-rebuild');
            return;
          }
          _frameLogged = false;
          firstFrame = false;
          firstFrameMs = null;
          _lostFrames++;
          trace('player.firstframe.lost',
              '${_frameSw.isRunning ? _frameSw.elapsedMilliseconds : '-'}ms '
              'lost=$_lostFrames pos=${position.inSeconds}s reason=vo-lost');
          _notify();
        }
        return;
      }
      // `#90`：先把真实帧尺寸落下来（早于 `_frameLogged` 早退）。
      // 换清晰度 / 换集时 `videoParams` 会重报，这里跟着更新 ⇒ 全屏 fit
      // 策略（见 `video_player_view` 的 `_resolveVideoFit`）自动跟着换。
      final sz = Size(dw.toDouble(), dh.toDouble());
      // R1：把真实解码尺寸按 CDN host 记下来，下次同源起播直接预建对尺寸
      // ⇒ media_kit 的 `isSame` 早退 ⇒ 不触发 `VideoOutput.Resize`
      // ⇒ 不再「首帧出来又丢、再等 2.8s」。见 [_sizeMemo]。
      if (dw >= 64 && dh >= 64) {
        // key 用「主机 + 目录」，同片同线路才命中（见 `_cacheKeyOf` 注释）
        final hk = _cacheKeyOf(url);
        if (hk.isNotEmpty && _sizeMemo[hk] != sz) _sizeMemo[hk] = sz;
        // 全局兜底也记一份（并落盘）：换片/换线路没命中 `_sizeMemo` 时用它
        if (_lastGood != sz) {
          _lastGood = sz;
          _saveLastGood(sz);
        }
      }
      if (videoSize != sz) {
        trace('player.videoparams', '${dw}x$dh');
        _applyStableVideoSize(sz);
      }
      // T154：原来这里在「学到的真实尺寸 ≠ 预建 surface 尺寸」时调
      // `_syncSurfaceSize()` 纠正 mpv surface —— 随旧内核删除。
      _holdTimer?.cancel();
      _holdTimer = null;
      // 补位要和「是不是首帧」解耦：自己触发的重建不翻海报、也不重置
      // `_frameLogged`，所以这里必须在早退之前判。
      final restoreTo = _posBeforeVoLoss;
      if (restoreTo != null && !_voRestoreDone) {
        _voRestoreDone = true;
        _posBeforeVoLoss = null;
        final current = _resumeGuard();
        unawaited(() async {
          await Future<void>.delayed(const Duration(milliseconds: 800));
          if (!current()) return;
          final p = player.position;
          if (restoreTo - p > const Duration(seconds: 20)) {
            trace('player.vo.restore',
                'from=${p.inSeconds}s to=${restoreTo.inSeconds}s');
            await _resumeTo(restoreTo);
          }
        }());
      }
      if (_frameLogged) return;
      _frameLogged = true;
      firstFrame = true;
      // T95（2026-12-11 黑屏）：**每次首帧都把表面代数推一格**。
      //
      // 现场：`pos` 在走、音频在出、`player.firstframe 1080x1920 +255ms` 也报了，
      // 屏幕整块是黑的（`.tmp_t95_c1.png`）。VO 被拆过（`reason=vo-lost`）之后
      // media_kit 会重新 `create()` 一条 video output，`textureId` 跟着换，
      // 而渲染层只在 `_swapToStandby` 那一处（`surface.epoch … why=swap`）被通知过
      // —— 冷开 / 硬重开 / VO 重建都没有推代数，Texture 还绑着旧 id，画的自然是黑。
      // 代数一变，`VideoPlayerView` 用新 key 重建 Texture，重新读 `textureId`。
      // ★ 2026-12-12 05:00 复核更正：`surfaceEpoch` 在整个 lib 里**没有消费者**
      // （`grep -rn surfaceEpoch app/lib` 只命中定义与这里的自增），推代数不产生
      // 任何渲染效果 —— T96 那条「补推代数后出画」的因果链不成立。
      // 本处「无条件推」已撤回，恢复原判据（保留给将来接线用）。
      if (_lostFrames > 0 || _surfaceEpoch == 0) {
        _bumpSurfaceEpoch('firstframe lost=$_lostFrames');
      }
      // 2026-12-01 改 B：首帧出来了，把被 hold 的下一集/下一剧预热补上。
      _flushWarmAfterFrame();
      // 段 1：出首帧 = 这条解码流水线是健康的 ⇒ 作废热窗口标记，
      // 下一路恢复 `hwdec=auto-copy-safe`（trace: hwdec.fallback.exit）。
      PlaybackLifecycle.clearHotWindow('firstframe');
      // 画面出来了，等待提示必须立刻撤（否则会盖在画面上）。
      loadingHint = '';
      firstFrameMs = _frameSw.isRunning ? _frameSw.elapsedMilliseconds : null;
      _frameSw.stop();
      // C26 ②：解码段 = `_frameSw`（地址确定 → `videoParams` 首报）。
      // ③ 渲染段留一个绝对时刻，等渲染器在 postFrameCallback 里回报。
      _decodeDoneMs = firstFrameMs;
      _firstFrameWallMs = bootWatch.elapsedMilliseconds;
      trace('player.firstframe', '${dw}x$dh +${firstFrameMs ?? '-'}ms');
      // 首帧已经盖上来，垫片再留 180ms 走淡出（长度与渲染器的 AnimatedOpacity 对齐）。
      if (transitionFrame != null) {
        final pad = transitionFrame;
        unawaited(Future<void>.delayed(const Duration(milliseconds: 200), () {
          if (!_disposed && identical(transitionFrame, pad)) {
            transitionFrame = null;
            trace('player.pad.drop', 'first-frame shown');
            _notify();
          }
        }));
      }
      // 自诊断：首帧落地，costMs 即 open→firstframe 的空窗
      PlaybackDiag.I.firstFrame(costMs: firstFrameMs, w: dw, h: dh);
      // T154：R1 那条 `DIAG.decode hwdec-current/vo-configured` 随旧内核删除 ——
      // 那三个 key 是 libmpv 的属性名，MDK 侧的解码器名走 `_statsTick()` 的
      // `hwdec=` 字段（mdk_backend.dart）。
      // 画面真的解出来了 ⇒ 之前那条错误作废（`#83` 改动 A）。
      //
      // 这是唯一「客观证据表明播放已恢复」的时刻。改前这里只置
      // `firstFrame = true`，一个字都不碰 `error` ⇒ 上游报一次错、mpv
      // 自己重连成功出了画，遮罩却永久盖在正在播的视频上。实测
      // 2026-10-30 15:09:45 报错 → 15:09:47 `player.firstframe
      // 1920x1080 +5912ms` → 15:21:59 还在播，错误态挂满 12 分钟；
      // 用户手点重试（seq=3）15:33 那一轮又原样复现。
      if (error != null) _clearErrorOnRecover('firstframe');
      _notify();
    }));
    _subs.add(player.playingStream.listen((v) {
      if (_disposed) return;
      if (v) {
        trace('player.playing');
        // 后台不许「自己开播」（2026-11-30 用户反馈③）。
        //
        // 现场：影视源详情页的内嵌播放器会自动起播；如果用户在 open 完成前
        // 就按了 Home，这路会话会在**后台**开始出声，屏幕上什么都看不到
        // —— 用户听到的就是「切到影视源后后台自动播放，只有声音」。
        // 生命周期回调拦不住这一刀（那时还没开播），只能在这里再判一次。
        _stopIfBackground();
      } else if (!switchingSeamless) {
        // 2026-11-29 用户反馈③：进出视频页会「短暂暂停」。这条把**谁**让它
        // 停下来的调用栈带上，下轮真机 trace 就能直接指认，不用再猜。
        trace('player.playing.off',
            'buffering=$buffering quiet=$inQuiet :: ${_myStack()}');
      }
      playing = v;
      _notify();
      _syncMedia();
    }));
    _subs.add(player.bufferingStream.listen((v) {
      if (_disposed) return;
      if (v && !buffering) trace('player.buffering.on', 'quiet=$inQuiet');
      buffering = v;
      _notify();
    }));
    _subs.add(player.durationStream.listen((v) {
      if (_disposed) return;
      trace('sess.dur', '${v.inMilliseconds}');
      duration = v;
      durationOut.value = v;
      // ND-7 正片时长锚：中插广告会把 `duration` 报成**分片自己的短时长**
      //（几十秒），拿它当基准就会把「广告放完」判成「正片播完」。
      // 这里始终记住会话内**见过的最长** duration —— 广告分片一定比正片短，
      // 所以这个最大值就是正片时长。
      if (v > (_maxSeenDuration ?? Duration.zero)) _maxSeenDuration = v;
      _notify();
      _syncMedia();
      // 注意：这里**不要**顺手 seek 到 startAt。HLS 的 demuxer 在 duration
      // 刚就绪时还会 reload 一次 playlist，此刻 seek 必被冲掉，位置掉回片头，
      // 而且 `state.position` 会先「假报」目标值，把续播校验也骗过去。
      // seek 统一交给 _resumeTo()：等流真的跑起来再跳。
    }));
    _subs.add(player.positionStream.listen((v) {
      position = v;
      // 换台后「真实出帧」= 位置真的往前走了（纹理此时已经贴上新帧）。
      // 见 _swapToStandby 里第二次修正的注释：不能靠 firstFrame 立刻翻 true。
      if (_awaitSwapFrame && v > _swapPosBase) {
        _awaitSwapFrame = false;
        firstFrame = true;
        firstFrameMs = bootWatch.elapsedMilliseconds - _swapFrameAt;
        trace('player.firstframe',
            'swap-shown +${bootWatch.elapsedMilliseconds - _swapFrameAt}ms');
        _notify();
      }
      // 画面在动的硬证据（2026-11-30 用户反馈②，见 [liveMoving]）。
      if (v != _lastSeenPos) {
        _lastSeenPos = v;
        _movedAt = DateTime.now();
      }
      // 弹幕层靠这个值对齐时间轴；它不触发整树 rebuild
      positionOut.value = v;
      // 报错后位置还在往前走 ⇒ 流已经自己恢复了（`#83` 改动 A 第二判据）。
      // 兜住 `videoParams` 不重报的场景：同一路流重连成功时宽高没变，
      // 上面那个监听可能一次都不触发，只剩 position 在走。
      // `#91` ND-3：光看「位置超过报错点 1 秒」会误清 —— 断网后 mpv 把本地
      // 缓存烧完之前，position 一直以 1x 前进（实测 errAt=0:03:12.606 →
      // pos=0:03:13.646，报错后恰好 1 秒即误判「已恢复」），遮罩撤了、
      // 画面却冻在那儿，用户连「重试」都点不到。
      // 加两个否决：① 报错流未静默（`_errAtWall`）⇒ 网络还没回来，这是烧缓存；
      // ② 仍在 buffering ⇒ demuxer 在等数据，同样不构成恢复证据。
      final e0 = _errAtPos;
      if (e0 != null) {
        // 判据合成收进纯函数 [judgeByPosition]：三个基准 + 两个否决全走参数，
        // 页面这边只负责把当前状态喂进去。为的是让「遮蔽」这类缺陷能被单测
        // 直接钉死（见 `test/nd2_beyond_cache_test.dart` 的 `judgeByPosition` 组）。
        final verdict = PlaybackSession.judgeByPosition(
          pos: v,
          // `position-forward` 的基准：最近一次报错的位置
          lastErrPos: e0,
          // `beyondCache` 的基准：本段错误第一枪的位置（[_errFirstPos]）
          firstErrPos: _errFirstPos ?? e0,
          errAtWall: _errAtWall,
          now: DateTime.now(),
          buffering: buffering,
          bufferSecs: bufferSecs,
          quietWin: _errQuietWin,
        );
        if (verdict != PositionRecovery.none) {
          _clearErrorOnRecover(PlaybackSession.whyOf(verdict));
          _notify();
        }
      }
      _maybeSkipTail(v);
    }));
    // ★ T78：内核因为「起播位置撞 EOS」退到片头重开了（`-8`）。
    // 只做两件事：留痕 + 把 `startAt` 清掉（否则下一次 open 还会往同一个洞里 seek）。
    // 不改历史记录、不跳下一集、不弹任何 UI —— 那是产品决策，不在这包里。
    _subs.add(player.resumeMissedStream.listen((fromMs) {
      if (_disposed) return;
      trace('player.resume.missed',
          'from=$fromMs startAt=${startAt?.inMilliseconds ?? '-'} pos=$position');
      if (startAt != null && startAt!.inMilliseconds > 0) {
        startAt = null;
      }
      // T171：T158 那条「迟到 `-8` 顺手撤掉错误态（`late-eos`）」已撤掉 ——
      // 它治的不是真根因（T168/T169 证明是进程级全局 decryption_key 互相覆盖），
      // 现场 0 触发。错误态交给原来的「位置往前走 → position-forward」那条路。
    }));
    _subs.add(player.completedStream.listen((v) {
      if (_disposed) return;
      if (!v) return;
      // ★ T76：换集瞬间的 `completed` 是旧媒体的尾巴 —— `open()` 还在飞，
      // 新流连 prepare 都没回，`position` 是旧值、`duration` 已被清 0。
      // 这种事件既不能判「播完」（会把用户硬拽走），也不能判「断流」
      // （会画「播放失败」）。直接丢，让 open 自己走完。
      if (PlaybackSession.isStaleCompleted(openInFlight: _openInFlight)) {
        trace('player.completed.inopen',
            'pos=$position dur=$duration seq=$_openSeq');
        return;
      }
      if (PlaybackSession.isCompletedAfterTail(tailFired: _tailFired)) {
        trace('player.completed.aftertail',
            'pos=$position dur=$duration seq=$_openSeq');
        return;
      }
      // `#91` ND-3：**先分清真播完还是流被掐断**。
      //
      // 断网后缓冲耗尽，mpv 把「没数据了」当 EOF 抛 `completed`。若照原样
      // 往下走，会连着错两次：① `_fireEpisodeEnd()` 把用户硬拽去下一集；
      // ② `completed = true` 画「已播完 / 重播」遮罩，并把 `finished` 写进
      // 观看历史 —— 一部没看完的片子记成看完，续播点也一起丢了。
      //
      // 判据两条，任一成立即判伪 EOF：
      //   ① 错误态还挂着（`_errAtPos` / `error` / `errorOut`）⇒ 流是报错终止的；
      //   ② position 离 duration 还差一大截 ⇒ 根本没播到尾
      //     （`#91` 实测 pos=0:03:13，而片子几十分钟）。
      //
      // `#91` 回归修正（12:08:43 实测）：判据②的容差必须按 `cache-secs` 的
      // 物理上限取，不能取 3s。首版取 3s，结果把「正常播到流尾」也拦了 ——
      //   12:08:42.512  [player] resume ok at 0:05:55.766222 (landed 0:05:55.618000)
      //   12:08:43.420  player.completed.spurious pos=0:05:56.606222
      //                 dur=0:06:22.360000 errAt=- err=false
      // 网络完全正常、`errAt=-`、`err=false`，mpv 续播落地 0.9 秒后报 completed，
      // 却因 `6:22 - 0:05:56 = 26s > 3s` 被判伪 EOF ⇒ 用户对着「播放失败」
      // 被卡在片尾前 26 秒，点「重试」永远到不了终点。
      //
      // 根因：mpv 的 `duration` 是**元数据**，源站会虚标（该片实际流到 0:05:56
      // 就没了，元数据写 0:06:22）。拿元数据当基准，容差再宽也可能撞上。
      // 物理依据：`cache-secs=60` ⇒ 断流瞬间起最多再推进 60 秒。所以
      // `duration - position > 60s` 时 completed 必为伪（缓冲不可能填满剩余）；
      // 反之两义，按真结束放行 —— 宁可漏拦一次元数据虚标的尾部，也不要让
      // 每一部虚标时长的片子在片尾画「播放失败」。
      final errPending = _errAtPos != null || error != null || errorOut.value;
      // ★ T76：容差从写死的 60 秒改成 `min(60s, 时长 15%)`。
      // 改前 `duration - 60s` 在整集 < 60 秒时是负数 ⇒ `nearEnd` 恒真
      // ⇒ 36 秒的卡片在 58 秒的集里被判「播到片尾」，自动跳集。
      var nearEnd = PlaybackSession.isNearEnd(pos: position, dur: duration);
      // 2026-12-27：片源「名义时长 > 实际数据」时 MDK 已在 `_eosAtMs` 判过 EOS -
      // 播到它那就按真播完算，不落 spurious、不再死循环重开。
      if (!nearEnd &&
          _eosAtMs > 0 &&
          duration.inMilliseconds > _eosAtMs &&
          position.inMilliseconds >= _eosAtMs - 1500) {
        nearEnd = true;
      }

      // ND-7：中插广告分片结束时 mpv 也抛 `completed`，而那条分片的
      // `duration` 只有几十秒 —— `nearEnd` 拿它自己当基准，天然成立；
      // `errPending` 又是 false（健康流）。两个判据都拦不住，于是屏上画
      // 「已播完 / 重播」，而正片还剩大半个小时。
      //
      // 目标值：河豚实测（2026-10-31 17:46，《小城良方》第07集，中插 AD
      // 播完那一刻连拍 12 帧）**不弹「已播完」，正常续播**，见
      // artifacts/rrr_hetun/n9/f01..f12.png。⇒ 我方缺陷，要拦。
      //
      // 判据：当前 duration 明显短于「本会话见过的最长 duration」⇒ 这是广告
      // 分片，不是正片。30 秒的余量：正片和广告的时长差远大于这个数，
      // 而超短剧（整集 40 秒级）不会被误判（40s - 30s < 广告 20s 不成立，
      // 宁可漏拦也不误伤）。
      final anchor = _maxSeenDuration;
      final adSegment = PlaybackSession.isAdSegmentCompleted(
        duration: duration,
        anchor: anchor,
      );
      if (adSegment) {
        trace('player.completed.ad',
            'pos=$position dur=$duration anchor=$anchor '
            'δ=${anchor! - duration}');
        // 不置 completed、不换集、不写 finished：让 mpv 自己接着放下一段。
        _notify();
        return;
      }

      if (errPending || !nearEnd) {
        trace('player.completed.spurious',
            'pos=$position dur=$duration gap=${duration - position} '
            'errAt=${_errAtPos ?? '-'} err=${error != null}');
        // 2026-12-03（16:10 真机）：下滑到上一部，首帧出来后位置**停在 0**，
        // 约 0.7s 内核就报 end/stopped，旧逻辑直接判「播放失败」。
        // pos≈0 时绝不可能是真播完 —— 先自动重开一次，别把假死当断流。
        final bool atZero = position <= const Duration(seconds: 1) &&
            duration > const Duration(seconds: 5);
        if (atZero && !_retriedAtZero) {
          _retriedAtZero = true;
          trace('player.completed.retry',
              'pos=${position.inMilliseconds}ms dur=${duration.inMilliseconds}ms');
          unawaited(_open());
          return;
        }
        // ★ T76：首帧还没落地就收到的 `completed`，不能拿来判断流 ——
        // 没有画面等于这段流没开始播，它不可能「播到一半断了」。
        // 真断流由 `errorStream` 或首帧看门狗（`_ffWatchdog`）负责报。
        if (!PlaybackSession.mayJudgePremature(firstFrame: firstFrame)) {
          trace('player.completed.nofirst',
              'pos=$position dur=$duration errAt=${_errAtPos ?? '-'}');
          return;
        }
        // ★ T172（2026-12-17）(d) 出口兜底：`end` 就落在「本次 open 的起点」上、
        // 位置一步没走、也没有任何错误态 —— 那是一次没兑现的定位（`prepare(X)`
        // 的 `EosReached(-8)` 迟到 2.6~24 s，而 0.9 s 的旁证早已放行：T172 §1）。
        // 判「没播到」而不是「播完了」：清起点、从 0 重开一次（只一次）。
        if (!errPending &&
            _openWantMs > 3000 &&
            !nearEnd &&
            (position.inMilliseconds - _openWantMs).abs() <= 2000 &&
            !_retriedOnStart) {
          _retriedOnStart = true;
          trace('player.completed.onstart',
              'pos=${position.inMilliseconds}ms want=${_openWantMs}ms '
              'dur=${duration.inMilliseconds}ms -> reopen from 0');
          startAt = null;
          _startAtWanted = null;
          unawaited(_open());
          return;
        }
        // 断得无声无息（mpv 只报 EOF、不报 error）时补一条错误态，
        // 否则用户对着冻住的画面连「重试」都无处可点。
        if (error == null) {
          error = 'premature end of stream';
          errorText = '播放失败';
          errorCode = null;
          errorNeed = null;
          _errFirstPos = position; // 本段错误的第一枪（此处 error 必为 null）
          _errAtPos = position;
          _errAtWall = DateTime.now();
          errorOut.value = true;
        }
        _notify();
        return;
      }
      // `#84` 连播取证埋点：completed 真到了，且记下当时有没有人接。
      trace('player.episode.completed',
          'hook=${onTailReached != null} fired=$_tailFired');
      // 真播到结尾 —— 页面接「下一集」就直接换集（`#84`）。
      //
      // **不能先置 `completed`**：那个标记一翻，UI 立刻画出「已播完 / 重播」
      // 遮罩（`video_player_view._buildCompleted`），而换集是异步的
      //（取地址 + `open` 要几百毫秒），遮罩会先闪一下再被新集盖掉。
      if (_fireEpisodeEnd()) return;
      completed = true;
      _notify();
    }));
    // 调试用：把 mpv 原生日志整体转进 logcat。
    // `stream.error` 只透传部分 prefix 的 error 行、且**不带 prefix** ——
    // 光看一句 "Could not open codec." 分不清是视频还是音频解码器起不来。
    {
      // ND-1：mpv 自己也会以 ~10Hz 重报同一条（`[mpv/ffmpeg/error]`），
      // 与我们的 `[player] error` 是**两条独立日志**，合起来每秒 20 行，
      // 40 秒冲爆 MIUI 的 2MB logd。这里按「同文本 + 1 秒窗」压一道，
      // 默认只留第一条 —— 风暴期间日志量降到约 1Hz，取证窗口从 40 秒
      // 恢复到分钟的级别。
      String? lastText;
      DateTime? lastTextAt;
      _subs.add(player.logStream.listen((l) {
        // info 也收（debug 包才有）：R1 这类起播问题必须能看到 mpv 自己
        // 判定的 hwdec / VO / 分片进度 —— 只留 error+warn 的话，open 之后
        // 那 5 秒是一条日志都没有的纯盲区，根因无从下手。
        if (l.level == 'error' ||
            l.level == 'warn' ||
            l.level == 'info' ||
            l.level == 'v') {
          // `_setProperty(osc, 1)` 是 media_kit 无条件设 osc 造成的噪音
          //（当前 libmpv 构建没编 OSC），无害，别让它盖住真正的报错。
          if (l.text.contains('_setProperty(osc')) return;
          final t = DateTime.now();
          if (PlaybackSession.isDuplicateError(
            incoming: l.text,
            last: lastText,
            lastAt: lastTextAt,
            now: t,
          )) {
            return;
          }
          lastText = l.text;
          lastTextAt = t;
          recentMpvLog.add('${l.level}/${l.prefix} ${l.text}');
          if (recentMpvLog.length > 200) recentMpvLog.removeAt(0);
          if (kDebugMode) {
            debugPrint('[mpv/${l.prefix}/${l.level}] ${l.text}');
          }
        }
      }));
    }

    _subs.add(player.errorStream.listen((e) {
      // 接口层的 error 是 `String?`（阶段 2 的 MDK 可能不发正文）；mpv 从不为 null。
      if (e == null || e.isEmpty) return;
      // 2026-11-24 鸭主⑫：首播用的是缓存里几分钟前 mint 的签名地址，红果 CDN
      // 拒了它，mpv 侧表现就是 `Failed to initialize a decoder for codec ''`。
      // 这条错误是 **stream.event** 而不是异常（`_open` 的 catch 根本进不去），
      // 所以自动重解析必须挂在这里：清掉进程内 hg/play 记忆，当场重解析一次再开。
      if (_staleUrlTries < 3 && e.toLowerCase().contains('codec')) {
        // 2026-11-24：同一条签名地址重取也可能打不开（上游按档位给不同 CDN
        // 路径）。沿档位阶梯换一档重新取流再开，三次都失败才交给 UI。
        //
        // 这一轮改动：`codec ''` 的另一大来源是**拿到了 bvc2 档**（字节自研
        // 编码，libmpv 无解码器）。档位阶梯只是在 definition 上做文章，越换越
        // 可能再踩 bvc2。第一次重试改成**清掉 q**，让服务端按「确证可播」重新
        // 排序给首个；第二、三次才继续走阶梯。
        _staleUrlTries++;
        _qOverride = _staleUrlTries == 1
            ? ''
            : _defLadder[_staleUrlTries % _defLadder.length];
        _forceNextFetch = true;
        _hgPlayCache.clear();
        _hgPlayInflight.clear();
        trace('player.url.retry',
            'codec err try=$_staleUrlTries q=${_qOverride ?? "default"}');
        unawaited(_open());
        return;
      }
      if (_disposed) return;
      // 三次换档都解不开 ⇒ libmpv 对这条码流无能为力（实测：全 bytevc 的剧）。
      // 标记出来，渲染器会在错误态给一个「用兼容内核播放」的出口。
      if (e.toLowerCase().contains('codec')) {
        codecUnsupported = true;
        trace('player.codec.unsupported', 'tries=$_staleUrlTries $e');
      }
      _onStreamError(e);
    }));
  }

  /// `mm:ss` —— 起播提示里给用户看的「定位到哪一分哪一秒」。
  static String fmtClock(Duration d) {
    final total = d.inSeconds < 0 ? 0 : d.inSeconds;
    final m = (total ~/ 60).toString().padLeft(2, '0');
    final s = (total % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  /// ND-1 纯判据：这条 error 是不是「1 秒内刚处理过的同一条」。
  ///
  /// 现场（artifacts/82/VERIFICATION.txt §8.7）：网络一断，mpv 以 **~10Hz**
  /// 无限重报同一条 `tcp: Failed to resolve hostname`，持续 2 分钟不停。
  /// 原实现对每条都 `debugPrint` + `_notify()` ⇒ 播放器 UI 每秒重建 10 次
  /// （耗电/掉帧的真凶），同时 MIUI 的 `ro.logd.size=2M` 约 40 秒被冲干净
  ///（取证窗口直接消失，`logcat -d` 事后取证必失败）。
  ///
  /// 只在**内容完全相同**且**距上次 1 秒内**才判重：错误串一变（例如从 DNS
  /// 失败变成连接拒绝）必须立刻放行，那是新信息，不能吞。
  static bool isDuplicateError({
    required String incoming,
    required String? last,
    required DateTime? lastAt,
    required DateTime now,
    Duration window = const Duration(seconds: 1),
  }) {
    if (last == null || lastAt == null) return false;
    if (incoming != last) return false;
    return now.difference(lastAt) < window;
  }

  /// 纯判据：这条 `mdk.state.stopped` 是不是**播完的正常收尾**（T71）。
  ///
  /// 为什么要第二层：内核侧（`MdkBackend.isSpuriousStateStop`）已经用
  /// `_eofFired` 豁免了「end 先到、stopped 后到」。但两条回调都是原生 post
  /// 进同一个 ReceivePort 的（`fvp player.dart:30` 单端口按到达顺序派发），
  /// 内核**先发 stopped 后发 end** 时，那一瞬间 `_eofFired` 还是 false，
  /// 错误已经出手 —— 这是竞态，不是内核判据写错。
  ///
  /// 判据（两条，任一成立）：
  ///   ① 位置已在片尾 60 秒内 —— 与 `completedStream` 的 `nearEnd` 同源
  ///     （`cache-secs=60` 的物理上限，见 `:4219-4222`）。60 秒内落 stopped
  ///     只可能是播完收尾，不可能是「刚起播就挂」；
  ///     ⚠️ T76 把 `nearEnd` 的容差改成了 `min(60s, 时长 15%)`，**这里故意
  ///     不动**：这层是内核豁免没接住时的兜底，宁可宽一点也不能把 T71 修好
  ///     的「播完落 stopped」又放回来。两侧口径不一致的理由写在 T76 报告 §7。
  ///   ② 已经有伪 EOF 记账（`_errAtPos != null`）—— 这一轮已经判过错，
  ///     再补一条只会把文案从具体原因改成笼统的「播放失败」。
  ///
  /// ⚠️ **不是**「所有 stopped 都吞」：片头 / 中途的 stopped（位置离片尾
  /// 远、且没有报错记账）照样往下走，`errorOut` 照样置、遮罩照样画 ——
  /// 否则真故障就再也看不见了（T71 验收测试 3 就是钉这一条）。
  static bool isBenignStop({
    required String e,
    required Duration pos,
    required Duration dur,
    required bool errPending,
  }) {
    if (e != 'mdk.state.stopped') return false;
    if (dur > Duration.zero && pos >= dur - const Duration(seconds: 60)) {
      return true;
    }
    if (errPending) return true;
    return false;
  }

  /// 实例版：把当前 `position` / `duration` / `_errAtPos` 喂给纯判据。
  bool _isBenignStop(String e) => PlaybackSession.isBenignStop(
        e: e,
        pos: position,
        dur: duration,
        errPending: _errAtPos != null,
      );

  /// 硬解降级判定的**唯一入口**：真实 `stream.error` 与故障注入都走这里。
  ///
  /// 抽成方法而不是留在 `listen` 闭包里，是为了让
  /// `--dart-define=FORCE_HWDEC_FAIL_MS` 的注入能复用同一条判定链
  /// （`_isCodecFailure` → `_degraded` → `_rebuildAsSoftware`），
  /// 否则注入只能绕过判定直接调重建，验证的就是另一条路径了。
  void _onStreamError(String e) {
    if (_disposed) return;
    // ★ T71：自然播完会落 `mdk.state.stopped`（内核已豁免一层，这里兜
    // 「stopped 早于 end」那条竞态）。只吞**能证明在片尾**的那条，
    // 不置 `errorOut`、不换 `errorText`、不 notify ⇒ 不画黑遮罩。
    if (_isBenignStop(e)) {
      trace('player.stop.benign', 'e=$e pos=$position dur=$duration');
      return;
    }
    final now = DateTime.now();
    // ND-1 节流：重复报错**仍然**刷新两个基准，只是不再打印、不再 notify。
    //
    // 为什么基准不能省：`_errAtWall` 是 ND-2 的静默判据（`quiet`）的一半，
    // `_errAtPos` 是 position-forward 的基准 —— 两者都依赖「最近一次报错」。
    // 省掉它们会让遮罩在网络还没回来时就被撤掉，那是另一个更严重的缺陷。
    if (PlaybackSession.isDuplicateError(
      incoming: e,
      last: error,
      lastAt: _errAtWall,
      now: now,
    )) {
      _errAtPos = position;
      _errAtWall = now;
      return;
    }
    debugPrint('[player] error: $e');
    // 硬解起不来（MediaCodec 拿不到 AndroidSurface）就自动降级软解重来一次。
    if (_hwdec && !_degraded && _isCodecFailure(e)) {
      // 2026-11-21 上游砍了 v5 取流路径 → 返回 0 字节 → mpv 打不开流，
      // 抛的错里带 `decoder`（它在初始化解码器那一步就失败），于是被判成
      // 「硬解不支持这个编码」⇒ 拉黑硬解 + 转软解 ⇒ 软解同样拿不到流 ⇒
      // 用户看到「设备可能无法播放」。**一次网络侧故障被放大成机器永久降级**。
      //
      // 加前置条件：只有**真的出过帧**（证明流打开过、解码器跑通过）才可能是
      // codec 问题。一帧都没有 + 时长还是 0，那是流没打开，跟解码器无关。
      final bool opened = firstFrame || durationOut.value.inMilliseconds > 0;
      // 2026-11-22（P0-3 连带修）：`codec ''` 这类**明说解码器初始化失败**的
      // 串，即使还没出帧也是 codec 问题 —— 它正是红果 bvc2 流在 mpv 里的原话
      //（`Failed to initialize a decoder for codec ''.`，实测 11:38）。
      // 老判据「没出帧就不算 codec」是给「0 字节流」准备的，但它把 bvc2 也一起
      // 挡在门外 ⇒ 服务端 probe 一旦没探出来（预算打满），用户就只能看到
      //「设备可能无法播放」并停在那儿。这里改成：明说的解码器失败，允许降一档
      // 再试一次（只一次，`_degradeSteps` 兜住），仍不行才落错误态。
      final bool explicitCodec = e.contains('decoder for codec') ||
          (e.contains('initialize a decoder') &&
              (e.contains("codec ''") || e.contains('codec ""')));
      // 根治 bytevc/AVS3：libmpv 明说「初始化解码器失败」= 这条档位编码
      // 解不了。把它记进黑名单，降档/重试/重开时选档跳过，不再卡死在
      // 「降到 AVS3 档 → 又报 codec '' → 软解也解不了 → 错误态」的死循环。
      if (explicitCodec) {
        _badCodecUrls.add(url);
        trace('player.codec.black', 'url=$url 记不可解档，本进程跳过');
      }
      if (!opened && !explicitCodec) {
        trace('player.hwdec.misjudge',
            'no-frame yet → 不按 codec 处理: ${e.substring(0, e.length > 60 ? 60 : e.length)}');
      } else {
        // C25：先降档（硬解不动），降到最低档还失败才转软解。
        // 理由：软解 1080P HEVC 在中端机上首帧出不来，用户看到的是
        // 「设备可能无法播放」；而降一档往往硬解就能跑，代价只是清晰度。
        // 没出过帧的降档**只给一次**：这时多半是「流根本不对」（bvc2/坏源），
        // 多降几档只是把「错误态」往后推 —— 实测连降两档后用户要等 10s 才看到
        // 提示。出过帧的（真·解码跟不上）保持原样给两次。
        // 根治 bytevc/AVS3：明说的解码器失败（当前档编码解不了）放宽到 3 步，
        // 因为中间可能还夹着 AVS3 档（如 720P），要再往下跳一档才到能解的。
        final int maxSteps = opened ? 2 : (explicitCodec ? 3 : 1);
        final String? lower =
            _degradeSteps < maxSteps ? _nextLowerQuality() : null;
        if (lower != null) {
          unawaited(_degradeQuality(lower));
          return;
        }
        _degraded = true;
        unawaited(_rebuildAsSoftware());
        return;
      }
    }
    // 网络/TLS 类错误：**不再改走分片代理**（2026-11-19 摘除老 xpg 的
    // `/api/hls` 中转）。短剧没有任何 m3u8，能换的只有「同一集重取一次
    // 签名地址」—— 那条路在 `_hardReopen` / 起播卡死的分支里，判据是
    // 「位置一直是 0」，不是引擎错误码。这里直接落到错误页，让用户看到
    // 人话文案并手动重试，比套一个必然 404 的代理诚实。
    if (_isNetworkFailure(e)) {
      debugPrint('[player] net fail (no hls proxy anymore): $e');
    }
    errorOut.value = true;
    error = e;                        // 原始串：只进日志 / 排障
    // T78：prepare 失败（`mdk.prepare.failed r=-4`）把返回码带进文案；
    // 其余引擎错误仍走河豚口径。
    errorText = PlaybackSession.prepareErrorTextOf(e) ?? _userFacingError(e);
    // 引擎层错误不是闸门：上一条如果留着 login_required，UI 会误判成门页。
    errorCode = null;
    errorNeed = null;
    // 记下报错位置的快照：它是「播放真的恢复了」的唯一基准（见 [_errAtPos]）。
    //
    // `_errFirstPos` 只在**本段错误的第一枪**写入（`_errAtPos == null` 即
    // 上一段已清账）：`isBeyondCache` 要的是「这轮报错累计走了多远」，
    // 基准一动就恒为 0 —— 这正是 `position-beyond-cache` 此前成死代码的原因
    // （详见 [_errFirstPos] 的实测记录）。
    if (_errAtPos == null) _errFirstPos = position;
    _errAtPos = position;
    // 同一刻的墙上时钟：静默判据的另一半（见 [_errAtWall]）。每次重报都刷新
    // ⇒ 只要报错还在涌，就别急着把遮罩撤掉。
    _errAtWall = now;
    buffering = false;
    _notify();
  }

  /// prepare 失败串里的引擎返回码（T78）。
  ///
  /// 认两种来源，都是同一个码：
  ///   - 内核 `errorStream`：`mdk.prepare.failed r=-4` / `… r=-8 (restart)`；
  ///   - `_open()` catch 拿到的 `StateError('MDK prepare failed: r=-4')`。
  ///
  /// 不是 prepare 相关的串返回 null（调用方继续走原映射）。
  static String? prepareCodeOf(String? msg) {
    if (msg == null || !msg.contains('prepare')) return null;
    final m = RegExp(r'r=(-?\d+)').firstMatch(msg);
    return m?.group(1);
  }

  /// prepare 失败的**用户文案**：把引擎返回码带出来（T78 第 4 步）。
  ///
  /// 改前一律走 `Api.friendly` ⇒ 压成「出了点问题，请重试」，屏幕上没有
  /// 任何引擎信息，只能靠人肉复现去猜（T71 猜了两轮）。
  /// 现在至少能看到 r 值；「已尝试从片头重播」只在 -8 降级那条路上出现，
  /// 让用户知道系统已经自己救过一次，不是什么都没做。
  static String? prepareErrorTextOf(String? msg) {
    final String? code = prepareCodeOf(msg);
    if (code == null) return null;
    final bool restarted = msg!.contains('restart');
    return restarted
        ? '播放器初始化失败（r=$code），已尝试从片头重播'
        : '播放器初始化失败（r=$code），请重试';
  }

  /// 引擎原始报错 → **河豚口径**的用户文案（`ROADMAP.md` #81 改动②）。
  ///
  /// 每条分支都直接取河豚原文整句，不做拼接、不自造（规则 13）：
  /// `设备可能无法播放` / `当前视频暂不支持播放` / `当前播放源加载失败` /
  /// `视频可能失效了` / `播放失败` —— 全部在 `.tmp/hetun_libapp_strings.txt`
  /// （UTF-16LE 提取，1,116,632 B）里命中。
  ///
  /// 判据按 mpv 实际会吐的串分词，**不按我们自己的错误类型分** ——
  /// 上游给什么就归到哪一类，认不出的统一落「播放失败」，绝不回显原文。
  static String _userFacingError(String e) {
    // T150：「请求过于频繁，N 秒后可重试」是本机限流自己写的整句人话，
    // 过一遍关键词匹配会被压成「播放失败」—— 用户连「要等」都看不出来。
    if (e.contains('请求过于频繁')) return e;
    final s = e.toLowerCase();
    // 解码器 / surface：`Could not open codec.`、
    // `h264_mediacodec: Both surface and native_window are NULL`、
    // `Failed to initialize a decoder`
    if (s.contains('codec') ||
        s.contains('mediacodec') ||
        s.contains('surface') ||
        s.contains('decoder')) {
      return '设备可能无法播放';
    }
    // 容器 / 编码格式：`Invalid data found when processing input`、
    // `Failed to recognize file format`
    if (s.contains('format') ||
        s.contains('invalid data') ||
        s.contains('demux') ||
        s.contains('unsupported')) {
      return '当前视频暂不支持播放';
    }
    // 源站 / 网络：`Failed to open ...`、`Connection refused`、`timed out`
    if (s.contains('open') ||
        s.contains('connect') ||
        s.contains('network') ||
        s.contains('timeout') ||
        s.contains('timed out') ||
        s.contains('http') ||
        s.contains('resolve')) {
      return '当前播放源加载失败';
    }
    // 文件没了 / 404
    if (s.contains('404') ||
        s.contains('not found') ||
        s.contains('no such file') ||
        s.contains('gone')) {
      return '视频可能失效了';
    }
    return '播放失败';
  }

  // ── C25 硬解降档 ────────────────────────────────────────────────
  /// 档位阶梯（红果源只有这四档，见 `models/vod.dart` 的 `kQualityRank`）。
  static const List<String> _kQualityLadder = ['1080P', '720P', '480P', '360P'];

  /// 进程级「硬解跑通过的最低档」。一旦某档降档后跑通，后续换集直接从
  /// 这档起播（见 [openUrl]），不再每集先撞一次 1080P。
  static String? _hwQualityFloor;

  /// 本实例已经降过几档（上限 2，防止 1080P→720P→480P 无限循环）。
  int _degradeSteps = 0;

  // ── P0-3 起播看门狗（2026-11-22）───────────────────────────────
  /// 首帧看门狗。**单例**：切集 / 退出 / 重开一律 cancel —— 不 cancel 就会
  /// 在下一集已经出画后突然把上一集那次 open 判成失败（动手写最容易出的 bug）。
  Timer? _ffWatchdog;

  /// 本轮 open 是否已经因「无首帧」降过档（只降一次，防止降档→看门狗→降档死循环）。
  /// 只在**换集**时复位（换档不清，见 openUrl 里的 _epKeyOf 判据）。
  bool _ffWdDegraded = false;

  /// 看门狗是否已经走过「静默重开」这一级（每集只用一次）。
  bool _ffWdReopened = false;

  /// 2026-12-01 改 C：到点时数据还在进（buffering）已经顺延过一次（每集只用一次）。
  /// 立刻降档 = 再解析一个新文件 moov、和慢的那次抢带宽，越降越慢。
  bool _ffWdBufferingDeferred = false;

  /// 起播看门狗窗口（毫秒）。默认 2500；`--dart-define=FF_WD_MS=600` 可在真机上
  /// 把窗口压到 600ms 来**受控复现**「首帧没赶上看门狗」，不必等线上偶发。
  static const int _ffWdMs = int.fromEnvironment('FF_WD_MS', defaultValue: 2500);

  /// 看门狗到点后是否先静默重开一次（`--dart-define=FF_REOPEN=0` 关掉，用于 A/B）。
  static const bool _ffReopen = bool.fromEnvironment('FF_REOPEN', defaultValue: true);

  // ── T150 · open 阶段看门狗（F26）────────────────────────────────
  //
  // 上面那个 `_ffWatchdog` 是**挂在 `player.open.done` 之后**的（见 `_open()` 里
  // 的 `_armFirstFrameWatchdog(seq)`）。可 T148 真机抓到的一种失败是：`player.open`
  // 这个 Future **永远不返回** —— `/trace` 里 `player.open.call seq=1` 之后只有
  // `firstframe.probe … tracks-ready`，再没有 `player.open.done`，也没有首帧、没有
  // 错误；界面停在「正在定位到 00:04…」+ 海报，30 秒轮询 `/player` 始终
  // `firstFrame=false errOut=false`。看门狗根本没被武装，所以永不触发。
  //
  // 修法：给 open 本身一个上限。超了先静默重开一次（与首帧看门狗同一策略），
  // 还是超时就落错误态 —— 宁可让用户看到「当前播放源加载失败」，也不能无限转圈。
  bool _openWdReopened = false;

  /// open 阶段超时（毫秒）。`--dart-define=OPEN_WD_MS=800` 可受控复现这条链。
  static const int _openWdMs =
      int.fromEnvironment('OPEN_WD_MS', defaultValue: 12000);

  /// 故障注入：让「本次 open」假装永远等不到首帧（`--dart-define=FF_FAKE_MS=1` 打开），
  /// 用来**受控复现**线上那次「就是不起帧」。`_hardReopen()` 会清掉它 ——
  /// 语义就是「第一次 open 起不来、重开一次就好」，跟线上现象一致。默认 0 = 死代码。
  static const int _ffFakeOn = int.fromEnvironment('FF_FAKE_MS', defaultValue: 0);
  bool _ffFakeActive = false;

  /// 从 `hg://sid/ep?q=720P` 里取档位，取不到返回 null。
  static String? _qualityOf(String u) {
    final int i = u.indexOf('q=');
    if (i < 0) return null;
    var s = u.substring(i + 2);
    final int amp = s.indexOf('&');
    if (amp >= 0) s = s.substring(0, amp);
    return s.isEmpty ? null : s.toUpperCase();
  }

  /// 换档但保留 `hg://` 的其余部分。
  static String _withQuality(String u, String q) {
    final int i = u.indexOf('?');
    return '${i < 0 ? u : u.substring(0, i)}?q=$q';
  }

  /// 起播档位地板：只在「本进程已降过档」时生效，把高于地板的档压下来。
  /// **不主动压 720P**：红果的「720P」档是 bytevc2（VVC）编码，这台 Redmi
  /// 硬解必崩（实测 `hwdec.blocked persisted=true` → 拉黑硬解 → 全软解 → 降到
  /// 480P，比 1080P 还糟）；而「1080P」档是 bytevc1（HEVC），实际分辨率就是
  /// 1280x720（红果虚标），硬解稳定。所以保持 1080P 档才是真正的 720P 画质。
  String _applyQualityFloor(String url) {
    if (!url.startsWith('hg://')) return url;
    final String? floor = _hwQualityFloor;
    if (floor == null) return url;
    final String? cur = _qualityOf(url);
    if (cur != null &&
        _kQualityLadder.indexOf(cur) >= 0 &&
        _kQualityLadder.indexOf(cur) < _kQualityLadder.indexOf(floor)) {
      trace('player.floor', 'q=$cur→$floor');
      return _withQuality(url, floor);
    }
    return url;
  }

  /// 下一档（1080P→720P→480P→360P）；已到最低档返回 null。
  String? _nextLowerQuality() {
    if (!url.startsWith('hg://')) return null;
    final String cur = _qualityOf(url) ?? '1080P';
    final int idx = _kQualityLadder.indexOf(cur);
    if (idx < 0) return null;
    // 根治 bytevc/AVS3：往下找，跳过已确认不可解的档（黑名单由 libmpv 实测
    // 报错写入）。否则 1080P 降档会盲降到同样是 AVS3 的 720P，再报一次 codec。
    final String base = url.split('?').first;
    for (int i = idx + 1; i < _kQualityLadder.length; i++) {
      final String candidate = _kQualityLadder[i];
      if (!_badCodecUrls.contains('$base?q=$candidate')) return candidate;
    }
    return null;
  }

  /// 降一档重开（硬解不动）。位置接着走，用户只会看到清晰度变了。
  Future<void> _degradeQuality(String lower) async {
    final String from = _qualityOf(url) ?? '?';
    _degradeSteps++;
    _hwQualityFloor = lower;
    trace('player.degrade',
        'q=$from→$lower step=$_degradeSteps pos=${position.inSeconds}s');
    await openUrl(_withQuality(url, lower), startAt: position);
  }

  /// 按 `--dart-define=FORCE_HWDEC_FAIL_MS` 安排一次伪解码失败。
  ///
  /// 每次 `_open()` 成功后重新计时：注入点必须落在「流已经跑起来、
  /// 位置已越过 3 秒」之后，否则会被 [startAtAfterRebuild] 的
  /// `> 3s` 门槛挡掉（那是刻意的设计，测不到接盘就白测）。
  /// 起播看门狗：open 之后 **2.5s 无首帧 → 降一档重开**；
  /// 再 2.5s 仍无首帧 → **出可见错误态**（「当前播放源加载失败」）。
  ///
  /// 为什么需要（2026-11-22 真机实测）：切到「第05集」后 **10s 无首帧**、
  /// stalled=true、界面**没有任何提示**；点「重试」也无效（/player 仍报
  /// playing=true，重试判据被它骗过）。用户只能干等。
  ///
  /// 只降一次：降到地板（360P）或已经降过档，就老老实实报错，
  /// 让用户看到「重试 / 换源 / 下一部」，而不是无限重开把电量烧光。
  void _armFirstFrameWatchdog(int seq) {
    _ffWatchdog?.cancel();
    if (_disposed) return;
    // 注入只作用于**第一次** open：重开之后不再假（真实场景就是「重开一次就好」）
    if (_ffFakeOn > 0 && _hardReopenTries == 0) _ffFakeActive = true;
    // 采集源的 m3u8 是「master → 二级 → 分片」三层，手机到 CDN 又慢，
    // 实测首帧 9~15 秒（红果只要 1~2 秒）。用 2.5 秒的阈值会直接判成
    // 「播放失败」，其实它只是还在拉 —— 给采集源放宽到 9 秒。
    // 网盘（`pan://`）也要放宽：夸克直链是跨境 CDN，而且 4G 的 mp4 常把
    // moov 索引放在文件尾部，mpv 得先 seek 到尾部再回来读 —— 2.5 秒必挂
    // （2026-12-04 真机：直链 206 已拿到全量，2.5 秒没出首帧就报「播放源加载失败」）。
    final isPan = url.startsWith('pan://');
    final wdMs =
        SourceStore.isCms ? 9000 : (isPan ? 12000 : _ffWdMs);
    _ffWatchdog = Timer(Duration(milliseconds: wdMs),
        () => _onFirstFrameWatchdog(seq, wdMs));
  }

  /// 看门狗到点的处理（抽出来是为了 buffering 顺延能重臂同一个逻辑）。
  void _onFirstFrameWatchdog(int seq, int wdMs) {
    _ffWatchdog = null;
    // 被更新的一次 open 取代了 / 已经出画 / 已经报过错：都不该再插手
    if (_disposed || seq != _openSeq) return;
    if ((firstFrame && !_ffFakeActive) || error != null) return;
    // 2026-12-01 改 C：数据还在进（buffering）说明不是卡死、只是慢。立刻降档
    // 会再解析一个新文件 moov 和慢的那次抢带宽，越降越慢（实测连环 degrade）。
    // 顺延一次再判。
    if (buffering && !_ffWdBufferingDeferred) {
      _ffWdBufferingDeferred = true;
      trace('player.ff.wd.defer', 'buffering=true 顺延 ${wdMs}ms seq=$seq');
      _ffWatchdog = Timer(
          Duration(milliseconds: wdMs), () => _onFirstFrameWatchdog(seq, wdMs));
      return;
    }
    if (_ffFakeActive) {
      trace('player.ff.fake', 'FAKE no-frame（注入），按无首帧处理 seq=$seq');
    }
    if (!_ffWdDegraded) {
      final String? lower = _nextLowerQuality();
      if (lower != null) {
        _ffWdDegraded = true;
        trace('player.ff.wd', 'no-frame ${wdMs}ms → degrade q→$lower');
        unawaited(_degradeQuality(lower));
        return;
      }
    }
    // 2026-11-22：**先静默重开一次，再谈报错**。
    // 实测两次线上首条失败，用户点「重试」立刻就好 —— 说明源是好的，
    // 只是这一次 open 没起来（冷启动跨境建连 / mediacodec 首次 init）。
    // 让用户手点，不如我们自己重开一次；两次都起不来才把错误交给他。
    if (_ffReopen && !_ffWdReopened && _hardReopenTries < 2) {
      _ffWdReopened = true;
      // 重开 = 新的一次机会：把「已降档」也复位，让新窗口能按正常阶梯走
      // （否则重开后的第一次超时会直接落到报错）。
      _ffWdDegraded = false;
      trace('player.ff.wd.reopen',
          'no-frame ${wdMs}ms → 静默重开（等价用户点重试）');
      unawaited(_hardReopen());
      return;
    }
    trace('player.ff.wd', 'no-frame ${wdMs}ms（已重开/已降档）→ 错误态');
    loadingHint = '';
    error = 'no-first-frame-after-watchdog';
    errorText = '当前播放源加载失败';
    errorCode = null;
    errorNeed = null;
    if (_errAtPos == null) _errFirstPos = position;
    _errAtPos = position;
    _errAtWall = DateTime.now();
    errorOut.value = true;
    buffering = false;
    playing = false;
    _notify();
  }

  /// 只留 sid/ep，丢掉档位（?q=）。用来判断「这次 open 是换了集，还是只换了档」。
  static String _epKeyOf(String u) {
    final int i = u.indexOf('?');
    return i < 0 ? u : u.substring(0, i);
  }

  void _armFaultHwdecFail() {
    // 2026-11-22：允许 release 包也注入（define 默认 0 ⇒ 生产包里这段是死代码），
    // 否则 C25 的降档链在 release 里没法真机验证。
    if (_faultHwdecFailMs <= 0) return;
    _faultTimer?.cancel();
    _faultTimer = Timer(Duration(milliseconds: _faultHwdecFailMs), () {
      _faultTimer = null;
      if (_disposed || !_hwdec || _degraded) return;
      debugPrint('[player] FAULT inject hwdec fail '
          '(dart-define=$_faultHwdecFailMs ms, pos=$position)');
      _onStreamError('$_faultMsg (FAULT-INJECTED)');
    });
  }

  // ---------- surface ----------

  /// 渲染面诊断串（打点用）。
  ///
  /// T154：原来这里还有 `_mpvSurfaceHandleReady`（等 mpv 的 `wid`/`id` 非 0）和
  /// `_mkChannel`（直接调 media_kit_video 的 `VideoOutputManager.SetSurfaceSize`），
  /// 都随旧内核删除 —— 渲染面就绪现在只由 `player.waitSurfaceReady()` 判定，
  /// MDK 侧对应物是 `textureSize` + 补建纹理。
  String get _surfaceDebug => 'backend=${player.platformName}';


  /// 纠正期间「压住海报」的安全阀（超时强制揭幕，避免永远挂占位图）
  Timer? _holdTimer;

  /// 自己触发 VO 重建的时间窗：窗口内的 teardown 不翻海报（避免闪占位图）
  DateTime _selfRebuildUntil = DateTime.fromMillisecondsSinceEpoch(0);

  // T154：`_syncSurfaceSize()` / `_ensureSurface()`（直接调 media_kit_video 的
  // `VideoOutputManager.SetSurfaceSize` 去预建/纠正 native surface）随旧内核删除。
  // MDK 的对应物是 `textureSize` + 补建纹理（mdk_backend 的 T81 补建器）。

  /// 等 AndroidSurface 真正挂上再 `open()`。
  ///
  /// `id` 与 `wid` 是同一个原生回调里赋的值，拿它当「surface 就绪」信号。
  Future<void> _openWhenSurfaceReady() async {
    final sw = Stopwatch()..start();

    // master 解析在构造函数里就已经踢出去了（见 `unawaited(_directUrlOf(url))`）。
    // `#39` 第二层：`_ensureSurface()` 必须拿到真实分辨率再建 surface，
    // 所以这里把它和 platform.future **并行等齐**，谁慢等谁 ——
    // 串行 await 会白赔一次 CDN 的 TTFB（实测 1.24s）。
    final masterFut = _directUrlOf(url);

    // platform.future 完成 = VideoOutputManager.Create + setProperties 已落地，
    // 此时才有 VideoOutput 对象可以 setSurfaceSize。
    // 阶段 3·C 类：渲染面就绪改走 backend 的等价物。
    // mpv 内部仍然等 `controller.platform.future`（超时异常打印留在 MpvBackend 里，
    // 原文案带 `$e`）；MDK 走 `textureSize` + 补建纹理。
    final bool surfaceOk = await player.waitSurfaceReady(
        timeout: const Duration(seconds: 5));
    if (!surfaceOk) {
      trace('player.surface.timeout', 'backend=${player.platformName}');
    }
    trace('player.platform.done');
    if (_disposed) return;

    // ★ P-08 修复（2026-11-02）：**surface 创建不再等 master 解析**。
    //
    // 原顺序是「platform → await masterFut（跨境 1.3s）→ _ensureSurface()」，
    // 但 `_ensureSurface()` 取尺寸只用 `_sizeFor(url)`（`_sizeMemo` 按 host 记忆
    // + `_lastGood`），**跟本次 master 结果一点关系都没有** —— 白等。
    //
    // 本地走 adb reverse 时 master 只要 60ms，串行无感；上了公网后每次
    // master 要 1.3s，surface 就绪被推到 1280ms（实测），而 mpv 的 `vo`
    // 配置窗口被拖过去，出现：
    //   `h264_mediacodec: Both surface and native_window are NULL`
    //   `DIAG.decode vo-configured=no` → firstframe 照常触发但**画面是黑的**
    //   （P-08，重进详情页才好，因为第二次 surface 只花 312ms）。
    //
    // master 仍然并行推进：`_open()` 内部会 `await _directUrlOf(url)`，
    // 命中同一个 `_masterCache` future，不会二次请求，只是把等待挪到 open 里。
    // P-08 的结论保持不变：surface 不等 master 解析。
    // （2026-11-02 试过「给 master 150ms 窗口，用它的 RESOLUTION 建 surface」，
    //  实测反而更差：RESOLUTION 与真实解码尺寸差 1 像素仍会 resize，
    //  白等 150ms 还照赔 2 秒。换成 [_lastGood] 兜底。）
    // T154：`_ensureSurface()`（mpv 的 SurfaceProducer 预建）随旧内核删除。

    // 尺寸打点改成异步补记，不阻塞 surface/open。
    unawaited(masterFut.then((_) {
      if (_disposed) return;
      trace('player.size.hint',
          '${videoSizeHint ?? '-'} sw=${sw.elapsedMilliseconds}ms');
    }).catchError((Object e) {
      debugPrint('[player] master parse failed: $e');
    }));

    // T154：原来这里等 mpv 的 `wid`（4s 上限）+ 200ms 落定延迟，随旧内核删除 ——
    // MDK 的渲染面就绪已由上面 `player.waitSurfaceReady()` 判定，不再二次等待。
    trace('player.surface.ready', 'sw=${sw.elapsedMilliseconds}ms');
    if (_disposed) return;
    // setProperty 必须在 open 之前落地（见 `_optsReady` 注释）
    try {
      await _optsReady;
    } catch (_) {}
    if (_disposed) return;
    debugPrint('[player] open now | $_surfaceDebug');
    // **起播先不建视频链（2026-11-29）**
    //
    // 现场：`vo=gpu` 渲染要 Flutter texture，而 texture id 在起播瞬间还没建好
    //（`wid=14726 id=0` 持续 6 秒以上）。mpv 一 open 就去建 video chain，
    // 撞上 `h264_mediacodec: Both surface and native_window are NULL` +
    // `vo/gpu/opengl: INVALID_OPERATION`，之后 8 秒黑屏、reopen、才出画。
    //
    // 对策：先 `vid=no`，让 mpv 只拉流 / 跑音频 / 建立 demux 缓冲（不碰渲染面），
    // texture id 就位后再 `vid=auto` 让它建视频链 —— 那时 surface 已经在了。
    // 数据不会白拉：mpv 的 demuxer cache 在这段时间照常填充。
    // **`vid=no` 已停用（2026-11-29 00:28）**。
    // 试过之后出现更严重的问题：`vid=auto` 在页面切走 / `_disposed` 提前返回时
    // 不执行，结果**只有声音、没有画面，UI 也停在详情页不进播放页**。
    // 用它换来的 30s→14s 起播优化，不值这个代价。
    // 方法 [_setVidOff] / [_enableVideoWhenTextureReady] 保留，将来若要用，
    // 必须先保证「无论走哪条路径都一定恢复 vid=auto」（例如在 dispose 里兜底）。
    //
    // 保险：每次 open 前显式把 `vid` 置回 auto。万一上一轮被设成 `no`
    // 而 `vid=auto` 没走到（正是上面那个 bug），这里能自愈 ——
    // 否则会一直「只有声音没画面」，用户只能杀进程。
    try {
      if (player.hasNativeProperties) {
        await player.setProperty('vid', 'auto');
      }
    } catch (_) {}
    await _open();
    // open 之后再打一次：mpv 处理完 --wid 之后的值才是解码器看到的。
    Future<void>.delayed(const Duration(milliseconds: 800), () {
      if (!_disposed) debugPrint('[player] after open | $_surfaceDebug');
    });
  }

  // T154：`_setVidOff()` / `_enableVideoWhenTextureReady()`（mpv 的 `vid=no` →
  // `vid=auto` 时序）随旧内核删除。它们本来就没有调用方；上面那段 `vid=auto`
  // 自愈仍留着 —— `PlayBackend.hasNativeProperties` 对 MDK 为 false，是空转。

  static bool _isCodecFailure(String e) {
    final s = e.toLowerCase();
    return s.contains('codec') ||
        s.contains('mediacodec') ||
        s.contains('surface') ||
        // `#83` 改动 C：与 [_userFacingError] 的解码器分支对齐。
        // 改前这里不认 `decoder`，而文案映射认 —— 于是
        // `Failed to initialize a decoder` 这类真·硬解失败被判成「非 codec」：
        // 既不降级软解，又直接把错误糊到用户脸上。
        s.contains('decoder');
  }

  /// 这条错误是不是**网络/TLS 层**的，用「改走全代理」能救。
  ///
  /// 现场（2026-11-03/04《尚公主》高清·非凡，真机复现两次）：
  /// 起播第 1 片由服务端中继（`_head_relay()` 只中继头部 N 片），能播；
  /// 第 2 片起 `filter_hls` 给的是源站绝对地址，mpv 直连 —— 而 libmpv 内置
  /// mbedtls 与该源站 TLS 不兼容，报 `-0x7280`。表现就是「播到 2 秒就
  /// 播放失败」，且**每次都能重现**。同一地址用 curl（OpenSSL）是 200。
  ///
  /// 看门狗（[_checkStall] 分支 A）只在 `position == 0` 时切代理，
  /// 这里 position 已经到 2 秒，永远够不着，所以必须在错误入口补一刀。
  ///
  /// 只认明确的网络/TLS 词：宁可不救，也不要把「403 源站封了」这种
  /// 救不活的错误反复重试成死循环。
  static bool _isNetworkFailure(String e) {
    final s = e.toLowerCase();
    return s.contains('tls') ||
        s.contains('mbedtls') ||
        s.contains('ssl') ||
        s.contains('certificate') ||
        s.contains('failed to resolve') ||
        s.contains('connection refused') ||
        s.contains('connection reset') ||
        s.contains('timed out') ||
        s.contains('tcp:') ||
        s.contains('unable to open url') ||
        s.contains('failed to open');
  }

  /// 硬解失败 → 用软解把整套会话重建一遍并重开。
  Future<void> _rebuildAsSoftware() async {
    debugPrint('[player] hwdec failed → rebuild with software decode');
    // 自诊断：硬解失败→软解，记一笔（哪个源、多少次，靠日志与 summary 汇总）
    PlaybackDiag.I.degrade('hwdec_fail');
    // ★ 重建会 `player.dispose()`，位置状态随之销毁。崩之前用户已经看到的位置
    //   必须**先捞出来**塞回 `startAt`：`_open()` 里 `startAt = null` 是一次性
    //   消费（换线/重试不能又跳回入口位置），重建走的是**新的一次** `_open()`，
    //   拿不到旧值 ⇒ `seekTo=null` ⇒ 从 0 播。
    //   实测 `run8.log`：11:00:04 硬解崩重建 ⇒ `opened url, seekTo=null`，
    //   用户看到的是「看了 16 分钟，闪一下，回到片头」。
    final resumeFrom = player.position;
    // 拉黑到进程级 + **落盘**（`#81` 改动①）：后续新会话（换集退出重进 /
    // 点别的片）直接软解，不再每路流都黑屏 1~2 秒；重启 App 也从盘里读回，
    // 不再冷启就重踩一遍。
    unawaited(writeHwdecBlocked?.call(true) ?? Future<void>.value());
    trace('player.hwdec.fail',
        'blacklisted=1 persisted=${writeHwdecBlocked != null}');
    _progressTimer?.cancel();
    // ★ 旧哨兵必须在这里撤掉。`_watchAfterResume` 的 Timer 闭包里捕获的是
    //   **重建前那次** `_resumeTo` 的目标 `s`（如 0:02:24），它只看
    //   `player.position`——重建后 `position` 归零，2 秒后旧哨兵必然判定
    //   「掉回片头」并 `re-seek 0:02:24`；与此同时新 `_open()` 已经用
    //   `startAt=0:02:33` 起了**另一条** `_resumeTo`。两条 seek 链互相把对方
    //   的落点当成 drift，各自重试。
    //   实测 `run16.log`：5320 行 `fell back to 0:00:00, re-seek 0:02:24 (fix=1)`
    //   → 5726 行 `seek drift round=0 k=0` → 拖到 5968 行才收敛到 2:33，
    //   用户看到画面回跳一次、多花约 13 秒。
    _resumeWatch?.cancel();
    _resumeWatch = null;
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    // ★ `player.dispose()` 必须加超时（`#81` 改动③）。
    //   它走 native：mpv 销毁要停 demux / 解码 / vo 三条线程，surface 正被
    //   mediacodec 占着时（正是我们要降级的这个场景）join 可能不返回。
    //   裸 await 一旦挂住，整条降级链就永久停在上面那句 `buffering = true`
    //   —— 用户看到的是无限转圈，比一条明确的错误更糟。
    //   2 秒没销毁完就弃掉旧实例往下走：native 侧可能漏一个 mpv context，
    //   这个代价远小于「播放器卡死」。
    try {
      final Future<void> closing = player.dispose();
      // 段 1：这条路径同样是一次原生销毁，别的新会话在它收尾前不许 open。
      PlaybackLifecycle.trackDispose(closing, who: 'rebuild');
      await closing.timeout(const Duration(seconds: 2));
    } catch (err) {
      debugPrint('[player] dispose timeout/err → abandon old instance: $err');
    }
    if (_disposed) return;
    _hwdec = false;
    error = null;
    errorText = null;
    errorCode = null;
    errorNeed = null;
    _errFirstPos = null;
    _errAtPos = null;
    _errAtWall = null;
    completed = false;
    buffering = true;
    playing = false;
    position = Duration.zero;
    duration = Duration.zero;
    _resumeFix = 0;
    positionOut.value = Duration.zero;
    durationOut.value = Duration.zero;
    errorOut.value = false;
    // 3 秒以内不值得补：那多半是刚起播就崩，硬解降级本身要 1~2 秒，
    // 再为「片头 3 秒」多等一轮 warm-up 反而更慢。
    final keep = startAtAfterRebuild(resumeFrom);
    if (keep != null) {
      startAt = keep;
      debugPrint('[player] rebuild keeps position $keep');
    }
    // 新 controller → 渲染器重建 `Video`（`controller` 变了必须重画）
    _createPlayer();
    _notify();
    _started = false; // 让 start() 重新绑流 + 重新等 surface + 重新 open
    start();
  }

  // ---------- 开流 ----------

  /// 换地址：在**同一个 native 实例**上重新 `open()`（不重建解码器）。
  ///
  /// 与河豚一致（`PlPlayerController.setDataSource` 复用 `Player`），
  /// 也与 #32「换集串音」的修法同一原则：换 key 会让旧 Player 到帧末才
  /// dispose、新实例已经抢了声卡，中间那段两路音频同时响。
  /// 队列里预排的下一条（见 [enqueueNext]）。
  String? _queuedUrl;          // 伪协议地址（hg://…），用于命中判断
  /// 预排的是否解密路由（S2）：命中时要把 mpv 的 key 清掉。
  bool _queuedDec = false;
  String? _queuedReal;         // 播放列表里真正排进去的地址（http/本地文件）
  String? get queuedUrl => _queuedUrl;

  /// 把下一条排进 mpv 播放列表（**不打断当前播放**）。
  ///
  /// 这是「对齐抖音/红果」的核心：他们的切换不是重建播放器，而是在同一个
  /// Player 里换 MediaItem —— 渲染面不动，所以没有重建纹理、没有音频重绑、
  /// 没有黑帧。mpv 对应动作是 `loadfile ... append`（media_kit `Player.add()`
  /// 就是它）：当前项继续播，下一项只进列表；切换时 `player.next()` 走
  /// `playlist-next`，vo/ao 全程不重建。
  /// **注意**：`hg://` 是我们自己的伪协议，mpv 不认识 —— 直接 add 进去，
  /// 切过去时 mpv 会把 `hg://` 当未知文件，「播放失败/不支持播放」。
  /// 所以必须先 `_directUrlOf()` 换成真实地址（顺带把 CENC 密钥登记进
  /// `_hgKeyOf`），再把真实地址排进播放列表。
  Future<void> enqueueNext(String url, {String? title, int? epIndex}) async {
    if (_disposed || url.isEmpty) return;
    // T133：预取/预热同样过激活门（被拦的集不进待机池）。
    if (_gateBlocks(url, epIndex)) {
      trace('lic.block.session', 'where=enqueueNext ep=$epIndex');
      return;
    }
    final guarded = Platform.isAndroid && !kPlayerPoolEnabled;
    final ticket = guarded ? ++_queueTicket : 0;
    final seq = _openSeq;
    bool stale() => _disposed || (guarded && (seq != _openSeq || ticket != _queueTicket));
    // 2026-12-27：`url == this.url` 要按「即将切到的地址」比 —— 下滑回上一集时
    // 同一同步帧里 openUrl 只立了 `_pendingOpenUrl`，`this.url` 还是旧值，于是
    // 「下一集 = 刚看过的那集」被误判成当前集直接 return（连打点都没有），待机槽
    // 空着，再上滑就 swap.miss 冷开 1.2s+（b244 真机：下滑后 299289 起无 warm 打点）。
    final String curUrl = _pendingOpenUrl ?? this.url;
    if (_queuedUrl == url || url == curUrl) return;
    // 2026-11-29 真机：同一条地址被**加了两次**（feed 的 `_preloadNext` 和
    // 渲染器的 `nextUrl` 各踢一脚），playlist 变成 [当前, 下一条, 下一条]。
    // 两个并发调用都在 `await` 之前通过上面的判据，所以必须再加一道 in-flight 闸。
    if (!guarded && _queueAdding) return;
    if (!guarded) _queueAdding = true;
    try {
      // S3：池开关打开时，「预排」升级成「预热一台 standby 实例」；
      // 关掉则走老 playlist-next 路径（回滚用）。
      if (kPlayerPoolEnabled) {
        await _warmStandby(url);
        return;
      }
      final real = await _directUrlOf(url, seedSize: false);
      if (stale()) return;
      if (real.isEmpty || real == url) {
        trace('player.queue.skip', 'unresolved $url');
        return;
      }
      // S1：预排的下一条同样走代理（真实地址登记 + key 映射照旧用 real）。
      // `_queuedReal` 必须保留原始地址：`_applyHgKey` 按它查 `_hgKeyOf`。
      final playUrl = await _proxied(real,
          canonical: url, keyHex: _keyFor(real));
      if (stale()) return;
      await player.add(playUrl, headers: _headersFor(playUrl));
      if (stale()) return;
      _queuedUrl = url;
      _queuedReal = real;
      _queuedDec = HgProxyServer.instance.isDecryptUrl(playUrl);
      trace('player.queue.add', real.length > 70 ? real.substring(0, 70) : real);
    } catch (e) {
      trace('player.queue.err', '$e');
    } finally {
      if (!guarded) _queueAdding = false;
    }
  }

  bool _queueAdding = false;
  int _queueTicket = 0;
  int _feedTicket = 0;
  bool _feedCoverArmed = false;

  ValueListenable<bool>? get feedReady {
    final backend = _active?.backend;
    if (!_feedCoverArmed || backend is! MdkBackend) return null;
    return backend.feedReady;
  }

  /// 无缝切换窗口：队列命中后 1.5 秒内为 true（UI 据此不弹播放键/控制条）。
  bool get switchingSeamless =>
      _seamlessUntil != null && DateTime.now().isBefore(_seamlessUntil!);
  DateTime? _seamlessUntil;
  String? _seamlessUrl;

  /// 从当前位置重开（iOS 回前台画面冻住的急救）。
  ///
  /// 为什么不用 [retry]：那个会先清错误态再 open，而这里**没有任何错误**，
  /// 只是「回前台后 VO 被系统拆了 / 解码器停了」。走 [openUrl] 而不是
  /// `_hardReopen()`，是因为后者带「重试两次就抬错误态」的计数，
  /// 而回前台是高频且正常的动作，不该消耗那个名额。
  Future<void> reopenAt(Duration pos) async {
    if (_disposed) return;
    trace('player.reopen.at', 'pos=${pos.inSeconds}s');
    await openUrl(url, startAt: pos > const Duration(seconds: 3) ? pos : null);
  }

  final _transitions = PlaybackTransitionQueue();

  Future<void> openUrl(String url, {Duration? startAt, bool feedHandoff = false, int? epIndex}) {
    if (epIndex != null) this.epIndex = epIndex;
    // 2026-12-31（iOS 真机 · 假播死循环）：换集/换线（url 变了）→ 旧集的水位与假播计拍立即作废。
    // 12-29 只在 seek() 里降了 `_maxPlayMs`；换集走的是 openUrl，而真正的
    // `_resetPlaybackState` 要等 `_openUrlSerial` 里池回收/warm 到位才跑，
    // 中间这段时间 `_checkStall` 还在拿旧集水位比（`_pendingOpenUrl` 那道闸负责跳过）。
    if (url != this.url) {
      _maxPlayMs = 0;
      _fakeStartTicks = 0;
    }
    final ticket = ++_feedTicket;
    if (feedHandoff) ++_openSeq;
    // 2026-12-27：进转场队列前先立牌 —— 同一同步栈里随后跟来的 enqueueNext 预热
    // 必须给这次 openUrl 让路（见 [_pendingOpenUrl] 注释），否则会把待机槽顶掉。
    _pendingOpenUrl = url;
    return _transitions.run(() async {
      try {
        await _openUrlSerial(url,
            ticket: ticket, startAt: startAt, feedHandoff: feedHandoff);
      } finally {
        if (_pendingOpenUrl == url) _pendingOpenUrl = null;
        // 只有「最新一笔」才负责补发被让路排队的 warm；老票的 finally 不碰。
        if (ticket == _feedTicket) {
          final pend = _pendingWarm;
          _pendingWarm = null;
          if (pend != null && !_disposed) unawaited(_warmStandby(pend));
        }
      }
    });
  }

  Future<void> _openUrlSerial(String url, {required int ticket, Duration? startAt, bool feedHandoff = false}) async {
    if (_disposed || ticket != _feedTicket) return;
    // T133：换集/换线也走同一个门禁（首页连播、选集、断点续播、兜底都在这里收口）。
    if (_gateBlocks(url)) {
      _blockByGate('openUrl', u: url);
      return;
    }
    _retainFeedPlayers = feedHandoff;
    _active?.warmUrl ??= this.url;
    if (feedHandoff) {
      ++_queueTicket;
      ++_openSeq;
      pause();
      transitionFrame = null;
      _ffWatchdog?.cancel();
      _resetPlaybackState();
      final backend = _active?.backend;
      if (backend is MdkBackend) {
        _feedCoverArmed = true;
        backend.armFeedCover();
      }
      final previous = _active?.openCp;
      if (previous != null && !previous.isCompleted) {
        await previous.future;
        if (_disposed || ticket != _feedTicket) return;
        pause();
        _resetPlaybackState();
      }
    }
    // ── T99-P0（2026-12-12）：**同一条地址不许并发 open 两次** ──
    //
    // 现场（b147，切剧后）：同一秒里出现两条 `mdk.texture.ret`
    //   `ret=11 id=11` → 约 1 秒后 `ret=12 id=12`
    // `updateTexture()` 是「先拆后建」⇒ 第二次把 11 释放、建出 12；
    // 解码器的 video output 绑到 12（所以帧有地方去、`/mpv` 的
    // `not rendered` 计数是 0），而渲染层还显示 11 —— **全黑，进度和声音照走**。
    // 只要这一段里有第二次 open 落到同一实例上，纹理就必然错位一次。
    // 闸：同 url 的 open 还在飞 ⇒ 直接跳过（在飞那一路会走完并出首帧）。
    if (!feedHandoff && !preload && _openInFlight && _flyingUrl == url) {
      trace('player.open.dedup',
          'startAt=${startAt?.inSeconds}s url=${url.length > 50 ? url.substring(0, 50) : url}');
      return;
    }
    // 第二道：**刚刚**用同一地址开过（1.5 秒内）也不许再开。
    // b147 现场两条 `mdk.texture.ret` 相隔约 1 秒，那时第一路 open 已经返回，
    // 第一道闸拦不住它；而第二次 open 照样会再调一次 `updateTexture` 把
    // 已建好的纹理拆掉重建 —— 页面绑旧 id，画面就黑了。
    if (!feedHandoff && !preload &&
        startAt == null &&
        _lastOpenUrl == url &&
        _lastOpenAt != null &&
        DateTime.now().difference(_lastOpenAt!) <
            const Duration(milliseconds: 1500)) {
      trace('player.open.dedup.recent',
          'ago=${DateTime.now().difference(_lastOpenAt!).inMilliseconds}ms '
          'url=${url.length > 50 ? url.substring(0, 50) : url}');
      return;
    }
    _staleUrlTries = 0;
    _retriedAtZero = false;
    _retriedOnStart = false;
    _qOverride = null;
    // T154：多视频轨切 original 那条（mpv-only）随旧内核删除，见构造函数处注释。
    // 2026-11-24：每次开播都强制重新 mint 直链（force=1）。
    // 选集/首播复用几分钟前甚至几十分钟前的签名地址，红果会 403，
    // 客户端只看到 codec 空。多花 0.5~2s，换 100% 拿到设备自己的地址。
    _forceNextFetch = true;
    if (_disposed) return;
    // C25 + 2026-12-01 压档：起播默认 720P（见 _applyQualityFloor）。
    url = _applyQualityFloor(url);
    // ── S3 池命中快路径（2026-11-30）────────────────────────────────
    // standby 已把下一集解到首帧：换实例，不走 playlist-next、不走全量 open。
    // 没热（用户秒滑 / 预热超时）返回 false，落回下面的旧路径。
    //
    // ★ T114：单实例（`kMdkSingleInstance` + MDK + platformView）下**整块旁路**。
    // 这一段的两条腿（`_swapToStandby` / `_recycleViaPool`）都是「换实例」，
    // 换实例 ⇒ 平台视图重建 ⇒ 空窗回来。单实例的换集/换剧直接走下面的
    // 全量 `_open()` —— 它对 `_active` 的 `open()` 是**原地重开**
    //（`player.open(...)`，handle 不变），取流 / CENC key / 头 / 档位全保留。
    if (kPlayerPoolEnabled && !preload && !_singleInstanceMode) {
      try {
        final swapped = await _swapToStandby(url, startAt);
        if (_disposed || ticket != _feedTicket || swapped) return;
        trace('pool.swap.miss', 'cold fallback url=$url');
        // ── T118（2026-12-13）换集不许现暖 ────────────────────────────
        //
        // feed 的待机槽**永远装下一部剧**（`feed_page._preloadNext` 的分工是死的），
        // 所以换集那一刻 `warmUrl != url` 恒成立 ⇒ miss ⇒ 下面这条
        // `_recycleViaPool` 会先拆待机、再**现暖一整台**（ready 实测 1.5~1.9s）
        // 才换主。换集只需要「同一台实例原地 `open()`」，这一趟现暖是白付的。
        //
        // 开（`kMdkNoAdhocWarm = true`）：地址对不上就直接落回下面的冷开
        // `_open()`（`grabTransitionFrame` 垫片照旧），把 1.5~1.9s 省掉。
        // 关：逐字回到 T101「miss 就换引擎」的行为，一键回滚。
        final bool warmMismatch = _standby?.warmUrl != url;
        if (kMdkNoAdhocWarm && warmMismatch) {
          trace('pool.swap.miss.nowarm',
              'standby=${_standby == null ? 'none' : 'other'} → cold open');
        } else if (!_recycling) {
          // ── T101（2026-12-12）换引擎判决：miss 之后先**换一台引擎**，再谈冷开 ──
          //
          // 黑屏烧了 10 包没闭合的就是这一段：miss 之后仍在**原来那台实例**上
          // `_open()` —— 只换解码器/纹理 id，不换渲染器（T99-P0 注释：`updateTexture()`
          // 先拆后建，解码器绑到新 id，页面还显示旧 id ⇒ 全黑、进度和声音照走）。
          // `_recycleViaPool` 是**唯一一条已验证的换引擎通道**（`hwdec-dead` /
          // `resume-giveup` 两条腿都走通过）：内部 = 按目标地址现暖一台 +
          // `_swapToStandby` 扶正 ⇒ 换实例 ⇒ 换渲染器。
          //
          // 成了：换台链已经把 url/startAt/seek/音量/音频焦点/表面代数/play 全包了，
          //       这里直接 return，不再让 `_open()` 在同一台上再开一次。
          // 没成（暖失败 / 切片闸 / 并发）：`url` 与 `startAt` 原样放回，落回下面的
          //       冷开 —— 逐字等于改前的行为，不新增失败面。
          //
          // T118：这一段现在只在 `kMdkNoAdhocWarm = false`，或待机地址**正好**
          // 就是目标（正在暖同一集）时才走；换集（地址不等）直接落冷开。
          final String prevUrl = this.url;
          final Duration? prevStartAt = this.startAt;
          // ── 起点必须按「换源」算，不能沿用 `_posBeforeVoLoss ?? position` ──
          // b160 实测（同剧换集：seek 到片尾 → 自动下一集）：不传起点时
          // `_recycleViaPool` 拿到的是**上一集**的播放位置，`at=442s` /
          // `at=495s` 被判进新一集 ⇒ `position-beyond-cache` +
          // `mdk.state.stopped`（B1 直接落到「播放失败」）。所以：
          //   同一个 url 重开（`recover.reopen` 那条）→ 传 null，沿用老语义；
          //   换了 url（换集/换片）→ 传 `startAt`，没有就从头（`Duration.zero`）。
          final bool sameUrl = url == prevUrl;
          try {
            this.url = url;
            this.startAt = startAt;
            await _recycleViaPool('swap-miss',
                atOverride: sameUrl ? null : (startAt ?? Duration.zero));
          } finally {
            if (!_recycleOk) {
              this.url = prevUrl;
              this.startAt = prevStartAt;
            }
          }
          if (_disposed || ticket != _feedTicket) return;
          if (_recycleOk) {
            trace('pool.swap.miss.recovered', 'engine=swap-miss');
            return;
          }
          trace('pool.swap.miss.coldopen', 'recycle failed → same engine');
        }
      } catch (e) {
        trace('pool.swap.err', '$e');
        if (e is MdkEosRestart) {
          // 2026-12-27：记下 MDK 判 EOS 的位置（虚标时这就是真实片尾），
          // 本次清掉 startAt 按「从头重开」继续；之后播到该点当播完。
          if (e.fromMs > 0) _eosAtMs = e.fromMs;
          startAt = null;
          this.startAt = null;
        }
      }
    }
    if (_disposed || ticket != _feedTicket) return;
    // ── 无缝切换快路径 ─────────────────────────────────────────────
    // 目标正好是预排好的下一条 ⇒ 走 `playlist-next`，不重建解码器/纹理。
    // 完整 `open` 是 245~465ms（真 EOF 更慢），这一段目标是几十毫秒。
    if (url == _queuedUrl && (!feedHandoff || startAt == null)) {
      // 2026-11-20 用户：「续播下集时还是会出现播放键和进度条」。
      // `playlist-next` 的一瞬间 `playing` 会翻成 false，UI 就按「暂停态」
      // 把中央播放键和整条控制条弹出来。这里打一个 1.5 秒的「无缝切换窗口」，
      // 窗口内的 UI 一律按「正在播」处理 —— 这才是真无感。
      _seamlessUntil = DateTime.now().add(const Duration(milliseconds: 1500));
      _queuedUrl = null;
      final queueSeq = ++_openSeq;
      this.url = url;
      this.startAt = startAt;
      _prefetchRetried = false;
      _resetPlaybackState(keepFrame: !feedHandoff);
      trace('player.queue.hit', url);
      // C26 修复（S0-A 2026-11-30）：队列命中路径以前 spans 全 null ——
      // `_frameSw` 只在 `_open()` 里启动，滑动切集走 playlist-next 根本不
      // 经过 `_open()`。实测 4 次滑动 fetch/decode 全丢。
      // 这里以「切集意图」为起点补一次计时：decode 段 = 意图 → 首帧；
      // 取流在预排时已完成，记 fetch=0，src 标 'queue' 与冷开区分开。
      _spansSrc = 'queue';
      _fetchDoneMs = 0;
      _frameSw
        ..reset()
        ..start();
      // 密钥必须在 `playlist-next` **之前**落到 mpv：`demuxer-lavf-o` 只在
      // 打开文件那一刻被 libavformat 读一次。
      try {
        if (_queuedReal != null) {
          await _applyHgKey(_queuedReal!, clear: _queuedDec);
        }
      } catch (_) {}
      if (_disposed || queueSeq != _openSeq) return;
      _queuedReal = null;
      try {
        final opening = _active;
        final done = feedHandoff ? Completer<void>() : null;
        if (done != null) opening?.openCp = done;
        try {
          await player.next();
        } finally {
          if (done != null && !done.isCompleted) done.complete();
        }
        if (_disposed || queueSeq != _openSeq) return;
        // `playlist-next` 之后 mpv 通常自动续播，但 media_kit 的 playlist 流
        // 会把切换当成一次 stop/pause 事件；显式 `play()` 幂等，兜住这一下，
        // 否则用户会看到「画面换了但停住」。
        await player.play();
        // 起播看门狗（2026-11-20 真机）：`playlist-next` 落空时 mpv 不报错、
        // 直接给一个 premature EOF，界面就停在「播放失败」。这里 800ms 内没
        // 起来就**回退一次全量 open**（多等 ~250ms，但绝不留在错误页）。
        if (!_disposed && queueSeq == _openSeq) {
          unawaited(_queueWatchdog(url));
        }
        return;
      } catch (e) {
        if (_disposed || queueSeq != _openSeq) return;
        trace('player.queue.next.err', '$e');
      }
    } else if (_queuedUrl != null) {
      trace('player.queue.miss', 'want=$url have=$_queuedUrl');
      _queuedUrl = null;
    }
    // 2026-11-20 真机：用户点「第 3 集」而队列里排的是第 2 集 ⇒ miss ⇒
    // 全量 open（重建解码器）⇒ `firstFrame=false` + `playing=false`，
    // 界面在这 200~600ms 里是「黑屏 + 中央播放键」。
    // 手动切集和自动连播都要无感，所以 miss 分支同样开一个无缝窗口：
    // 窗口内 UI 一律按「正在播」处理，不弹播放键、不弹控制条。
    if (url != _seamlessUrl) {
      _seamlessUntil = DateTime.now().add(const Duration(milliseconds: 1500));
      _seamlessUrl = url;
    }
    // 只有「真的换了地址」才重置恢复看门狗的重开计数。
    // 看门狗自己也是走这个入口（同地址重开），否则计数会被它自己清零，
    // 变成无限重开 —— 那样比卡住更糟（一直在转圈，什么都放不出来）。
    if (url != this.url) {
      // P0-3：只有**换了集**才允许再降一次档；只换 q（降档/地板）不复位，
      // 否则「降档 → 看门狗 → 又降档」会一直循环下去。
      if (_epKeyOf(url) != _epKeyOf(this.url)) {
      _ffWdDegraded = false;
      _ffWdReopened = false;
      // T150：换集了，open 阶段那次「静默重开」的额度也跟着重置。
      _openWdReopened = false;
      _ffWdBufferingDeferred = false;
    }
      _hardReopenTries = 0;
      _autoResumeGaveUp = false;
      // 换了源就允许下一次卡顿再触发一次自动换源（见 [onStallSwitch]）。
      _stallSwitched = false;
      // 2026-12-27：换了地址（换集/换剧）⇒ 上一份的 EOS 位置作废。
      _eosAtMs = 0;
    }
    this.url = url;
    // P8（2026-11-17）：startAt 校正 —— 这是「拖到从头又被拽回续播」的直接闸门。
    //
    // 现场 trace：pos=3s 时仍有一次 target=870s 的续播把它拽回 869s。
    // 根因是 startAt 来自「页面保存的进度」，用户拖到 0 只改了播放器位置、
    // 没改页面里那个数；于是任何一次重新 open（换线/重连/硬解降级/VO 重建）
    // 都会拿旧的 870s 覆盖用户「我想从头看」的明确意图。
    //
    // 判据：startAt < 5 秒（用户就是在片头附近）或与当前位置相差 > 30 秒（用户刚拖走）
    // ⇒ 以当前位置为准；当前位置也接近 0 时干脆不续播。
    var _sa = startAt;
    try {
      final _cur = player.position;
      if (!feedHandoff && _sa != null && _sa > Duration.zero) {
        final _diverge = _cur > Duration.zero &&
            (_cur - _sa).abs() > const Duration(seconds: 30);
        if (_sa < const Duration(seconds: 5) || _diverge) {
          _sa = _cur > const Duration(seconds: 1) ? _cur : null;
          trace('player.startat.fixed',
              'from=${startAt?.inSeconds ?? 0}s to=${_sa?.inSeconds ?? 0}s cur=${_cur.inSeconds}s');
        }
      }
    } catch (_) {}
    this.startAt = _sa;
    // 换集/换线是新的正片：允许重新判定一次「缓存是否可用」
    _prefetchRetried = false;
    // 2026-12-01：手动切剧（池 miss → 冷开）也抓上一帧当垫片。冷开重建解码器期间
    // `firstFrame=false`，没垫片渲染层就露海报（龙哥：切剧先展示海报）；有垫片则
    // 显示上一集最后一帧，首帧落地再淡出，对齐红果「切剧直接接画面」。抓帧必须在
    // reset/open 之前 —— 此刻画面还活着，decoder 还没拆。
    if (!preload && !feedHandoff) {
      await grabTransitionFrame();
      if (_disposed || ticket != _feedTicket) return;
    }
    _resetPlaybackState();
    // 还没有渲染器挂上来（没 `start()` 过）：交给 start() 一并开流
    if (!_started) return;
    await _open();
  }

  /// 换集/换线/重试前的状态归零（UI 立刻回到「缓冲中」）。
  /// [keepFrame] = true：**队列命中**时用。此时 mpv 没有停止解码，旧帧还挂在
  /// 纹理上，下一帧通常 1~2 个 GOP 内就到 —— 再把 `firstFrame` 置 false 会让
  /// 渲染器重新盖上海报，用户看到「切过去先闪一张海报」（第 28 批实测）。
  void _resetPlaybackState({bool keepFrame = false}) {
    _resumeWatch?.cancel();
    _resumeWatch = null;
    error = null;
    errorText = null;
    errorCode = null;
    errorNeed = null;
    // 换片/换集 = 新的画幅基准：上一部的实测尺寸不能拿来跟这一部比
    //（否则这一部的首个真实尺寸会被当成「抖动」压 320ms，期间版式按上一部排）。
    _vSizeTimer?.cancel();
    _vSizeTimer = null;
    _pendingVSize = null;
    _videoSize = null;
    _errFirstPos = null;
    _errAtPos = null;
    _errAtWall = null;
    completed = false;
    codecUnsupported = false;
    buffering = true;
    playing = false;
    position = Duration.zero;
    duration = Duration.zero;
    // ND-7：换集/换线是新的正片，正片时长锚必须重取。
    // 不清的话，从 46 分钟的剧集切到 3 分钟的预告，预告的 completed 会被
    // 判成广告分片而永远不结束。
    _maxSeenDuration = null;
    // `#39`：新一集/新线路的首帧还没到，海报必须重新挂上
    // （队列命中除外：解码没停，旧帧仍在，见 [keepFrame]）
    if (!keepFrame) firstFrame = false;
    // 换集时要重新走一遍提示流程（open 里会重新设）
    loadingHint = '';
    firstFrameMs = null;
    _frameLogged = false;
    // C26：三段打点跟着「一次播放」走，换集/换线重来
    _fetchDoneMs = null;
    _decodeDoneMs = null;
    lastRenderMs = null;
    _firstFrameWallMs = null;
    _paintReported = false;
    _resumeFix = 0;
    // 恢复看门狗的节拍计数跟着新流重来（`_hardReopenTries` 故意不在这里清，
    // 见 [openUrl]：否则同地址重开会把重试次数清零，变成无限重开）
    _pausedTicks = 0;
    _fakePlayTicks = 0;
    // 2026-12-27：换集/换线 = 新流，假播换线计数也归零
    _fakePlayStalls = 0;
    _fakePlayStallWallMs = 0;
    _zeroTicks = 0;
    // T95：换了流就是新的水位与新的计拍
    _fakeStartTicks = 0;
    _maxPlayMs = 0;
    _lostFrameTicks = 0;
    // T79：换集/换线 = 新的流，起播零进展的计拍必须重来
    _stallPolicy.reset();
    _frozenFor = Duration.zero;
    _lastShowBuffering = false;
    // 换集/换线是新的播放意图，重建补位的那份位置必须作废
    _posBeforeVoLoss = null;
    _voRestoreDone = false;
    _selfRebuildUntil = DateTime.fromMillisecondsSinceEpoch(0);
    _holdTimer?.cancel();
    _holdTimer = null;
    // 片尾哨兵必须复位：否则第 1 集跳完片尾，第 2 集到尾也不会再跳
    _tailFired = false;
    errorOut.value = false;
    positionOut.value = Duration.zero;
    durationOut.value = Duration.zero;
    _notify();
  }

  /// 片尾跳过（`ROADMAP.md` #52 片头尾面板）。
  ///
  /// 判据是**「距结尾还剩 `skipTail`」**，不是绝对位置 —— 每集时长不同，
  /// 用绝对位置在 45 分钟的正片和 3 分钟的预告上表现完全不一样。
  ///
  /// 触发后先撤哨再回调：回调里页面会 `openUrl()` 换下一集，
  /// 而那会走 [_resetPlaybackState] 复位哨兵；两处都复位是刻意的冗余，
  /// 但**回调前必须自己置位**，否则 position 流在换集的空档里还会再触发一次
  ///（出现「连跳两集」）。
  void _maybeSkipTail(Duration pos) {
    if (_disposed || _tailFired) return;
    final sk = skipTail;
    final dur = duration;
    // 2026-12-02：垫片预抓**与跳片尾解耦**。
    //
    // 原来这段藏在 `sk <= 0` 之后，默认值归零（改回真播完才切）之后整段
    // 跑不到 —— 真 EOF 那条路只剩 `_fireEpisodeEnd()` 里的兜底抓帧，
    // 而那时 mpv 已经到结尾，抓到的是定格帧/黑帧，换集空窗就没东西盖了。
    // 现在只要「距片尾还剩 2 秒」就抓，跟跳不跳片尾无关：
    // 画面还在正常播，截图 30~70ms 也不算抢 mpv 线程。
    if (dur > const Duration(seconds: 3) &&
        transitionFrame == null &&
        pos >= dur - const Duration(seconds: 2)) {
      unawaited(grabTransitionFrame());
    }
    if (sk <= Duration.zero) return;
    if (dur <= sk + const Duration(seconds: 1)) return;
    if (pos < dur - sk) return;
    trace('player.skip.tail', 'pos=$pos dur=$dur skip=$sk');
    // 兜底：上面提前 2 秒那次没抓成（`_padGrabbing` 忙/截图失败）就在这里再来一次。
    unawaited(grabTransitionFrame());
    if (_fireEpisodeEnd()) return;
    // 没人接「下一集」：跳到结尾让 `completed` 自然触发，显示出重播按钮
    _tailFired = true;
    unawaited(seek(dur));
  }

  /// 本集结束的**唯一出口**：跳片尾触发 与 真播到结尾，两条路都汇到这里（`#84`）。
  ///
  /// 返回 `true` = 页面接走了（挂过 [onTailReached]，正在换下一集）；
  /// `false` = 没人接，调用方各自收尾（跳片尾 → `seek` 到末尾；播完 → 进播完态）。
  ///
  /// [_tailFired] 是两条路共享的哨兵：跳过片尾之后 mpv 照样会把 `completed`
  /// 报上来，没有它就是「连跳两集」—— 第 2 集刚起播就被再判一次结束。
  bool _fireEpisodeEnd() {
    if (_disposed || _tailFired) return false;
    final cb = onTailReached;
    if (cb == null) return false;
    _tailFired = true;
    trace('player.episode.end', 'pos=$position dur=$duration');
    // 真 EOF 这条路也要静帧垫片（`skipTail` 归零后 `_maybeSkipTail` 直接返回，
    // 抓帧那一句跑不到）。双实例转正通常 10ms 级，用不上；但预载没赶上
    //（用户手点选集 / 预载还没完成）时仍有 400~1300ms 的空窗，靠它兜底。
    unawaited(grabTransitionFrame());
    cb();
    return true;
  }

  /// 段 1：立刻作废当前这次 open（不等它自然失败）。
  ///
  /// `_open()` 是一条长 await 链（取流 → master 解析 → 等 surface → loadfile），
  /// 每一段回来都验 `seq != _openSeq`。加一次 `_openSeq` 就让整条链在下一个
  /// 检查点原地返回 —— 这才是「cancel」，而不是坐在那儿等它超时或报错。
  ///
  /// 调用点：切频道时那一路 `firstFrame == false` 或 `error != null`，说明它
  /// 正卡在取流/建 surface 的中间态；此时立刻收掉，避免它和下一路抢 mediacodec。
  void cancelOpen(String why) {
    if (_disposed) return;
    final int before = _openSeq;
    _openSeq++;
    _ffWatchdog?.cancel();
    _ffWatchdog = null;
    try {
      player.pause();
    } catch (_) {}
    trace('player.open.cancel', 'seq=$before->$_openSeq why=$why ff=$firstFrame');
  }

  Future<void> _open() async {
    // T133：重试 / 自动恢复 / reopen 也绕不过激活门禁。
    if (_gateBlocks(url)) {
      _blockByGate('_open', u: url);
      return;
    }
    // 重新拉流 = 退出错误态，弹幕层要跟着回来。
    //
    // `#83` 改动 B：改前这里**只清 `errorOut`，不清 `error`** —— 而 UI 的
    // 判据是 `if (_s.error != null)`（`video_player_view` 的错误态分流），
    // 于是「重试」/「换线」成功后遮罩照样撤不掉。四个字段同生同灭，一起清。
    errorOut.value = false;
    error = null;
    errorText = null;
    errorCode = null;
    errorNeed = null;
    _errFirstPos = null;
    _errAtPos = null;
    _errAtWall = null;
    // P0-3：新一次 open 一进来就先毙掉上一次的看门狗（连点选集/降档重开）
    _ffWatchdog?.cancel();
    _ffWatchdog = null;
    // 连点选集时 `_open()` 会被接连调用，只认最后一次的结果
    final seq = ++_openSeq;
    _posBeforeVoLoss = null;
    _voRestoreDone = false;
    _resumeWatch?.cancel();
    _resumeWatch = null;
    // C26 ①：取流段从这一刻开始计时（预热查表 / hgPlay / master 解析全算在内）
    _fetchSw
      ..reset()
      ..start();
    _spansSrc = 'open';
    _fetchDoneMs = null;
    _decodeDoneMs = null;
    lastRenderMs = null;
    _firstFrameWallMs = null;
    _paintReported = false;
    // 本次是否走了本地预取（catch 里靠它判断「是不是缓存脏了」）
    var cachedPl = '';
    try {
      _resumeFix = 0;
      // **先停掉正在播的这路，再 open 新的。**
      // `open()` 落到 libmpv 是一次 `loadfile replace`，不是原子的：
      // 新流的 audio 输出已经开始出声、旧流的还没拆干净，中间那一小段
      // 就是两路声音叠着响 —— 用户反馈的「切集串音」。
      try {
        player.pause();
      } catch (_) {}
      // ── T115：`video_pool` 0.3.0 `swapSource` 的换源顺序 ──────────────
      //
      // 顺序（照抄，别改）：volume=0 → pause（上面那一步）→ 按媒体状态重置
      // （首帧 / 进度 / 防幽灵帧）→ `open(新地址, play:false)` → 恢复音量 → 起播。
      //
      // 为什么先静音：`open()` 落到内核不是原子的，新流的 audio 输出先响、
      // 旧流还没拆干净 ⇒ 那一段就是「切集串音」。旧路径只在 open 前 `pause()`，
      // 声音仍会在 open 里漏出来；先落 0 再恢复才是 swapSource 的做法。
      // 为什么先重置再 open：`firstFrame=false` + 进度归零 = 渲染层立刻挂海报，
      // 不让上一集的最后一帧当成「新集的画面」（幽灵帧）。
      final double volBefore = _dualSwapOrder ? volume : 0;
      if (_dualSwapOrder) {
        try {
          // 2026-12-27：EOS 失败的实例上 setVolume 可能永不回 —— 不设上限会把
          // `_openUrlSerial` 永远卡在这里（queue 队头就死了，之后所有换剧排队不动）。
          // 真机：一次 eos-restart 后首页 16 次上滑全停在 poster。
          await player.setVolume(0).timeout(const Duration(milliseconds: 600));
        } catch (_) {}
        _resetPlaybackState();
        trace('player.swap.order',
            'vol=0 pause=1 reset=1 open=play:false vol=$volBefore');
      }
      // #52 片头跳过：只在没有续播位置时生效。续播优先 —— 用户上次看到
      // 12:30，不能被片头跳过拽回第 90 秒。
      //
      // 这段必须在 `_directUrlOf` **之前**算：续播点要直接进 mpv 的
      // `start` 属性（见下方 `wantStart`），晚算就变成「先从头播再 seek」。
      final skip = skipHead > Duration.zero ? skipHead : null;
      Duration? s = startAt ?? skip;
      // T98（2026-12-12）：**续播点越界守卫（起播前）**。
      //
      // 现场：历史里被写进了越界进度（黑屏那几轮 `pos=95s` 而 `dur=0`，见
      // `feed_page._saveHist` 的 T98 注释）。带着这种起点 open，mpv 一上来就
      // 落在片尾 ⇒ 立刻 EOF / 立刻判完播 ⇒ 「续播后提前好几秒切下一集」。
      // 这里用**已知的**时长先夹一次（同一会话换集时 `duration` 是上一集的，
      // 只要起点没顶到它就不会误伤；真顶到了本来就是越界值）。
      //
      // ★ T114：单实例下**必须**跳过这一夹 —— 同一台实例换集时 `duration`
      // 还挂着**上一集**的值（`_resetPlaybackState` 不是每条进来路都跑），
      // 拿它夹新集的起点就是拿错了尺子。单实例改为 **open 之后**用新集的
      // 真时长夹一次（见下面 `resume.clamp.fresh`）。
      if (!_singleInstanceMode &&
          s != null &&
          duration > Duration.zero &&
          s >= duration - const Duration(seconds: 3)) {
        trace('resume.clamp',
            'want=${s.inSeconds}s dur=${duration.inSeconds}s -> head');
        s = null;
        startAt = null;
      }
      _startAtWanted = s;
      final seekSec = (s != null && s > const Duration(seconds: 5))
          ? s.inSeconds
          : null;

      // 起播预取命中检查（2026-11-02，PREFETCH P2/P2.5）。
      //
      // 详情页停留期间已把「playlist + 开头 3 片 +（有历史时）落点 3 片」
      // 下到本地，命中则让 mpv 播 `http://127.0.0.1:<port>/h/<key>.m3u8`。
      // 实测（`lib/seek_local_main.dart` 三轮）：从头播 879ms，续播 302ms，
      // 对比全源站的 7.5s / 11.5s。
      //
      // 续播也要走这条路：`seek_local_main` 证明只缓存落点片不够（只快一半），
      // 必须「开头 3 片 + 落点 3 片」都在本地 —— mpv 打开 HLS 时先读第 1 片
      // 拿流参数，然后才 seek 到目标片。两段都由 [PrefetchStore] 保证。
      //
      // 2026-11-19：原来这里还有一脚 `Api.warmHls`（服务端预热 playlist +
      // 续播片），随老 xpg 的 HLS 代理一起删掉了。短剧没有 playlist 可预热，
      // 起播优化靠的是 [HgPrefetch]（下一集本地密文 mp4）和连接复用。
      // 红果源直接跳过本地分片查表（2026-11-19）：`playUrlFor` 对 `hg://` 永远
      // 查不到（分片引擎只认 http(s) 的 playlist），但每次起播都要白等一次
      // `_ensure()` 的微任务 —— 起播路径上一点余量都别浪费。
      cachedPl = url.startsWith('hg://')
          ? ''
          : await PrefetchStore.instance.playUrlFor(url, seekSec: seekSec) ?? '';
      final target = cachedPl.isNotEmpty
          ? cachedPl
          : await _directUrlOf(url, startSec: seekSec);
      if (seq != _openSeq || _disposed) return;
      // C26 ① 取流段到此结束：地址已确定，往后全是 mpv 的事（② 解码段）
      _fetchSw.stop();
      _fetchDoneMs = _fetchSw.elapsedMilliseconds;
      // `#39` 空窗量测起点：从真正发出 loadfile 这一刻算，不含 master 探测耗时
      _frameSw
        ..reset()
        ..start();
      // S0-A ② decode 段内部拆解（2026-11-30）：decode 615ms 里
      // 「demuxer 出轨道 vs codec 启动 vs 首帧上交」各占多少，原来只有一个总数。
      // probe 点 = 轨道列表首次可用的时刻，位于解码段前段（demuxer/probe），
      // 之后的差值即 codec init + 首帧解码。一次性监听，seq 守卫防止串台。
      final probeSeq = seq;
      unawaited(() async {
        try {
          await player.tracksReadyStream
              .firstWhere((ready) => ready)
              .timeout(const Duration(seconds: 10));
          if (_disposed || probeSeq != _openSeq) return;
          trace('firstframe.probe',
              '+${_frameSw.isRunning ? _frameSw.elapsedMilliseconds : -1}ms '
              'tracks-ready');
        } catch (_) {}
      }());
      // #67：起播点必须在 open **之前**定下来。
      //
      // mpv 的 `start` 属性是 media_kit 在 loadfile 之前就写进去的
      // （media_kit-1.2.6/lib/src/player/native/player/real.dart:2205-2218
      //  `mpv_set_property_string(ctx, 'start', '743.406')`），加载完直接
      // 定位到该位置。而 open 之后再 `player.seek()` 就变成「先从 0 播 →
      // 等 warm（>3 秒）才跳」—— 用户看到的那段片头就是它。
      // 实测证据（§9.10）：`warm at 0:00:03.183222` → `seek#0 -> 0:04:17`。
      //
      // HLS 只能从切片边界起播，实际落点常偏 +2~4s，往前多要 1 秒 ——
      // 与 `_resumeTo` 里那条老规则保持一致，落点才落在 s 附近。
      final wantStart = (s != null && s > const Duration(seconds: 5))
          ? s - const Duration(seconds: 1)
          : s;
      trace('player.open.call', 'seq=$seq');
      // 自诊断：记一次 open（URL 已脱敏），首帧耗时从这里起算
      PlaybackDiag.I.open(
          url: target, start: wantStart, hwdec: hwdecActive, seq: seq);
      // 等待提示①：告诉用户现在是在「打开」还是在「定位到某一秒」。
      // 有续播点时直接把目标时间念出来 —— 用户看到「正在定位到 05:31」
      // 就知道系统记住了他的进度，而不是卡住了。
      loadingHint = wantStart != null
          ? '正在定位到 ${PlaybackSession.fmtClock(wantStart)}…'
          : '正在打开播放源…';
      _notify();
      // 红果的 CENC 密钥必须在 loadfile **之前**落到 mpv ——
      // `demuxer-lavf-o` 只在打开文件那一刻被 libavformat 读一次，
      // open 之后再设对本次播放完全无效（和 cache-dir 同一类）。
      // 2026-11-20 实测（同一台机、同一条目）：开快路径 349ms，关掉 268ms ——
      // `cache=no` 反而更慢（mpv 每次读都要回盘/回解码器），所以**不开**。
      // 函数留着，将来换 demuxer 时可以快速试。
      // await _applyLocalFastPath(target);
      // S1（2026-11-30）：红果直链换成 127.0.0.1 代理地址（开关在
      // ui_switches.kHgLocalProxyEnabled，代理起不来自动回退直连）。
      // key 映射在 `_proxied` 里跟着地址复制，`_applyHgKey` 查表不受影响。
      // 网盘（`/pan/`）是**明文** mp4，绝不能套红果的 CENC key：
      // `_keyFor` 在查不到时兜底 `_hgKeyOf.values.last`，一旦命中就会走
      // `publishDecrypt` 把代理地址再包成 `/d/` 解密路由 —— 播放器拿到的是
      // 一条上游是"自己"的假地址，40ms 内 open 失败且代理收不到请求。
      // （2026-12-04 真机：`avformat_open_input failed` 早于 `pan.open`。）
      final bool panTarget = target.contains('/pan/');
      // 网盘地址是 `_directUrlOf` 刚发出来的**本机代理地址**，不能再进
      // `_proxied` —— 那会把它再包成 `/v/` 一层（上游指回自己的 `/pan/`），
      // 变成两层转发：吞吐砍半，Range 语义也过两道。
      final String openTarget = panTarget
          ? target
          : await _proxied(target, canonical: url, keyHex: _keyFor(target));
      trace('player.open.target',
          '${openTarget.length > 60 ? openTarget.substring(0, 60) : openTarget}');
      if (seq != _openSeq || _disposed) return;
      // S2：解密路由出明文 ⇒ 必须清掉可能残留的 decryption_key，
      // 否则 ffmpeg 会把明文再解一遍，画面成噪点。
      // 2026-12-03：网盘（/pan/）也是明文，同理要清 —— 否则会走到
      // `_hgKeyOf.values.last` 兜底，把上一部红果的 key 当成本片的。
      await _applyHgKey(openTarget,
          clear: HgProxyServer.instance.isDecryptUrl(openTarget) ||
              openTarget.contains('/pan/'));
      // 预载实例 `play:false`：只到「首帧已解出来、停在原地」为止。
      // 真机行为：paused 打开也会把首帧解出来并贴到 vo 上，所以转正时
      // 用户看到的是**直接接着放**，而不是又等一次 demux + decode。
      if (preload) {
        try {
          await player.setVolume(0);
        } catch (_) {}
      }
      // ★ 段 1：**进程级串行闸门**。
      // 上一路 `Player.dispose()` 真正收尾之前，这里一律不许 loadfile：
      // 否则就是「旧 surface 还在拆、新 mediacodec 已经在 init」——
      // crash-1448.txt 里 ff_mediacodec_surface_ref 踩的就是这张 surface。
      // 等得过久要留痕（正常情况是 0~3ms，因为切流那边已经先 settle 过）。
      final Stopwatch gateSw = Stopwatch()..start();
      // T95（2026-12-11 黑屏）：先把「进程里还活着几台引擎」亮出来，再决定等不等。
      // 现场判据：`mpv.stats` 两条流交替（`bitrate` 843423 / 721024）= 换集时
      // 旧引擎没死。正常情况这里 live 只该是 1（活跃）或 2（活跃 + 待机预热）。
      final int liveBefore = PlaybackLifecycle.liveEngines;
      // T114：单实例下进程里只该有 1 台（standby 不建了，见 `_warmStandby`
      // 的 `pool.warm.skip why=single-instance`）⇒ 上限按 1 判，超了才等。
      final int liveCap =
          (preload ? 2 : (kPlayerPoolEnabled && !_singleInstanceMode ? 2 : 1)) +
          _retained.values.length;
      if (liveBefore > liveCap) {
        trace('player.engine.leak',
            'live=$liveBefore pend=${PlaybackLifecycle.pendingDisposes} '
            'cap=$liveCap seq=$seq');
        // 多给一拍：可能是「销毁已发起、回执还没到」，也可能压根没发起。
        // 只在超限时等，正常路径 0 额外代价。
        await PlaybackLifecycle.settle(timeout: const Duration(milliseconds: 300));
        if (seq != _openSeq || _disposed) return;
      }
      await PlaybackLifecycle.settle();
      if (seq != _openSeq || _disposed) return;
      if (gateSw.elapsedMilliseconds >= 40) {
        trace('player.open.gate',
            'waited=${gateSw.elapsedMilliseconds}ms seq=$seq live=$liveBefore');
      }
      _openInFlight = true;
      _flyingUrl = url;
      _lastOpenUrl = url;
      _lastOpenAt = DateTime.now();
      // C1（2026-12-08 方案 A2）：把「这一台自己的 open 在飞」记在实例上。
      // 进程级 settle 只保「新 open 等旧 dispose」；反向那一半
      //（dispose 撞上**自己**的 open）只能靠实例级标记，见 `_gatedDispose`。
      final _PoolEntry? opening = _active;
      opening?.warmUrl = url;
      if (kC1DisposeGateEnabled) opening?.openCp = Completer<void>();
      // ── T115：起播屏障的**订阅**必须建在 open 之前 ──────────────────
      //
      // MDK 的 `videoParams` 只在解出/换分辨率时推一次，而 `open()` 内部
      //（prepare）就可能已经推过 —— open 之后再订阅会永远等不到（同一个坑
      // `_warmSizeWait` 踩过，注释在那儿）。所以这里先挂 firstWhere，open 返回
      // 后再有界等它，超时照旧起播。
      Future<bool>? ffGate;
      if (_dualSwapOrder && kMdkStartBarrier) {
        ffGate = player.videoSizeStream
            .firstWhere((Size? v) => v != null)
            .then<bool>((_) => true)
            .timeout(const Duration(milliseconds: 300), onTimeout: () => false)
            .catchError((Object _) => false);
      }
      final deferResume = _dualSwapOrder &&
          _retainFeedPlayers &&
          s != null &&
          s > Duration.zero;
      final userSeekAtOpen = _userSeekSeq;
      // ── T172（2026-12-17，方案 A）：续播不把起点交给 `prepare` ──────────
      //
      // 现场（docs/RESULTS/T172 §8）：`prepare(X)` 那一次，硬解实例
      // `c2.qti.hevc.decoder` 收帧不出帧（5 s `Qin 1396~3550` / `Render 0`），
      // 引擎等首帧等到 2.6~24 s 才发 EOS → `MediaStatus.end` → 回调 `-8`。
      // 改成 `prepare(0)`，等真出一帧之后再 `seek(X)`（T162/T165 档 B 已验）。
      // 开关：`kResumeFromZero`（ui_switches.dart），关掉即回到改前。
      final bool resumeFromZero = kResumeFromZero &&
          !deferResume &&
          s != null &&
          s > const Duration(seconds: 5);
      // 「真出一帧」的基线（MDK 的 `render.video` 事件计数；A 类现场这一路恒为 0）。
      final int rvBaseBeforeOpen = player.eventStats?['render.video'] ?? 0;
      // T172(d) 出口兜底要认「本次 open 的起点」，记下来（`_startAtWanted` 会被
      // `_checkStall` 的越界守卫提前清掉，靠不住）。
      _openWantMs = wantStart?.inMilliseconds ?? 0;
      try {
        // T150（F26）：这里的 Future 可能**永不返回** —— 见 `_openWdMs` 的注释。
        // 有上限才谈得上重开/报错，否则界面无限转圈且无任何提示。
        await player
            .open(
                openTarget,
                start: (deferResume || resumeFromZero)
                    ? Duration.zero
                    : wantStart,
                headers: _headersFor(openTarget),
                // T115：双面常驻时**只加载不播**，等首帧确认（或 300ms 超时）再起播。
                // 其余路径逐字保持 `play: !preload`。
                play: _dualSwapOrder ? false : !preload)
            .timeout(const Duration(milliseconds: _openWdMs));
      } finally {
        _openInFlight = false;
        _flyingUrl = null;
        final Completer<void>? cp = opening?.openCp;
        if (cp != null && !cp.isCompleted) cp.complete();
        _flushWarmAfterOpen();
      }
      if (seq != _openSeq || _disposed) return;
      // ── T115：起播屏障 + 恢复音量 + 起播（swapSource 的后三步）──────────
      if (_dualSwapOrder) {
        if (ffGate != null) {
          final bool got = await ffGate;
          trace('mdk.start.barrier',
              'first=${got ? 'yes' : 'timeout'} seq=$seq');
          if (seq != _openSeq || _disposed) return;
        }
        trace('mdk.start.play', 'vol=$volBefore seq=$seq');
        final prepared = player;
        if (deferResume && userSeekAtOpen == _userSeekSeq) {
          final target = feedResumeTarget(s, prepared.duration);
          trace('feed.resume.prepared', 'seq=$seq target=${target.inMilliseconds}');
          try {
            await startPreparedPlayback(
              play: prepared.play,
              seek: (position) async {
                if (_disposed || seq != _openSeq || userSeekAtOpen != _userSeekSeq) return;
                await prepared.seek(position);
              },
              position: () => prepared.position,
              target: target,
              preparedAt: Duration.zero,
            );
          } on StateError {
            throw MdkEosRestart(fromMs: target.inMilliseconds, url: url);
          }
        } else {
          await prepared.play();
        }
        if (seq != _openSeq || _disposed) return;
        try {
          await prepared.setVolume(volBefore <= 0 ? 100 : volBefore);
        } catch (_) {}
        if (seq != _openSeq || _disposed) return;
      }
      // 只消费一次：换线/重试不能再跳回入口位置。
      //
      // **必须放在 open 成功之后**：open 失败会走 catch，用户点重试再进来时
      // 还要靠这个 `startAt` 续播；提前清掉的话，重试就变成从头播了。
      startAt = null;
      // ── T114：单实例的会话复位 + 时长重灌（补齐 swap 里丢掉的那一段）──
      //
      // 双实例池的 `_swapToStandby` 有 3b 段 `pool.swap.seed`：换主之后从
      // **新实例**手动灌 duration / position / videoSize —— 因为"流是热的、
      // 不会重放当前状态"，不灌就停在 `_resetPlaybackState` 归零后的 0，
      // 播到片尾 `completed` 被当成 spurious，连播链整条断掉。
      //
      // 单实例不走 swap，这一段必须在这里补回来。顺带把 T98 的「用新集时长
      // 夹起点」补上：open 之前拿不到新集的时长，只能 open 之后夹。
      if (_singleInstanceMode) {
        try {
          final Duration d0 = player.duration;
          if (d0 > Duration.zero) {
            duration = d0;
            durationOut.value = d0;
          }
          if (s != null &&
              s > const Duration(seconds: 5) &&
              d0 > Duration.zero &&
              s >= d0 - const Duration(seconds: 3)) {
            trace('resume.clamp.fresh',
                'want=${s.inSeconds}s dur=${d0.inSeconds}s -> head '
                '(single-instance, fresh dur)');
            s = null;
            startAt = null;
            await player.seek(Duration.zero);
          }
          final Duration p0 = player.position;
          position = p0;
          positionOut.value = p0;
          final Size? vs0 = player.videoSize;
          if (vs0 != null) videoSize = vs0;
          trace('pool.single.seed',
              'dur=${d0.inMilliseconds}ms pos=${p0.inMilliseconds}ms '
              'vs=${vs0?.width.round()}x${vs0?.height.round()}');
        } catch (_) {}
      }
      // `#78`：**起播成功**才抢音频焦点。
      //
      // 放在 `open()` 之后而不是之前：open 之前抢，加载失败时焦点会挂在
      // 会话上不放，用户切去别的 App 会发现自己放不出声（源头是我们占着
      // `AUDIOFOCUS_GAIN`）。这里失败就是 catch 分支，`bind` 也不会发生。
      //
      // `bind` 只有一路会话能成一个 owner（`identical` 判），换线/重试复用
      // 同一实例时是幂等的；`requestFocus` 在原生侧已持有则直接返回 true。
      // 预载实例不抢音频焦点：它只是备着，用户还没滑到它。
      // 抢了就会出现「在 A 上刷着，B 被别的 App 打断/被系统 duck」这种怪事；
      // 真正的焦点在 [activate] 里拿。
      if (!preload) {
        AudioRouteController.instance.bind(this);
        unawaited(AudioRouteController.instance.requestFocus());
      }
      // 故障注入（默认关）：真机验证 `_rebuildAsSoftware` 的唯一手段，
      // 见 `_faultHwdecFailMs` 上的说明。
      _armFaultHwdecFail();
      // #52 片头跳过与续播点的取舍已在 open 之前完成，这里只落日志。
      trace('player.open.done', 'seq=$seq');
      // T89：这次起播成功了 ⇒ -8 重开配额清零（配额是「同一次起播」的，不是会话的）。
      _eosRestartTries = 0;
      // T95：硬重开 / VO 重建之后，纹理实例可能已经换了 —— 先把代数推一格，
      // 渲染层才会拿新 id 重建 Texture（否则首帧到了也画在黑屏上）。
      if (_lostFrames > 0) _bumpSurfaceEpoch('reopen lost=$_lostFrames');
      // P0-3：从这里起算 2.5s，没出画就降档 / 报错（见 [_armFirstFrameWatchdog]）。
      // 挂在 open.done 之后而不是 open 之前：取流段（跨境 1~3s）本来就不是
      // 「解码不出来」，把它算进看门狗会让正常慢网也挨一刀。
      if (!preload) _armFirstFrameWatchdog(seq);
      debugPrint('[player] opened url, start=$wantStart (seekTo=$s skipHead=$skipHead)');
      if (deferResume || s == null || s <= const Duration(seconds: 3)) return;
      // T172（方案 A）：这一路是 `prepare(0)` 起播 ⇒ 先等「真有一帧渲染出来」，
      // 再让 `_resumeTo` 发那一次 `seek(X)`（fromZero 会跳过「位置 >3s」的暖机等待）。
      if (resumeFromZero) {
        final bool gotFrame = await _waitRenderedAfterOpen(seq, rvBaseBeforeOpen);
        if (_disposed || seq != _openSeq) return;
        trace('player.resume.fromzero',
            'got=${gotFrame ? 1 : 0} target=${s.inMilliseconds}ms '
            'want=${wantStart?.inMilliseconds ?? 0}ms');
        await _resumeTo(s, fromZero: true);
        return;
      }
      await _resumeTo(s);
    } catch (e) {
      if (_disposed || seq != _openSeq) return;
      // ★ T89：`-8 (EosReached)` 的落点不在内核里，在这里。
      //
      // 现场（T88 钉死）：恢复点 108133 落在「容器 duration 声明之内、实际数据之外」
      // 那个窗口 ⇒ `mdk.prepare(108133)` 返回 -8。内核两种就地重开都验过、都不通：
      //   · 原实例 `prepare(0)`：17 条 `bad nal_len` + `premature end of stream`；
      //   · 换新实例 `prepare(0)`（b141）：`prepare` 返回 0，但解码出来的帧**一帧
      //     都没被渲染**（`player.firstframe.lost reason=vo-lost`），会话等不到
      //     首帧，26 秒后判死自己重开才出画。
      // 所以内核现在只抛请求（`MdkEosRestart`），由这里把 `startAt` 清掉、**整段**
      // 重跑一次 `_open()`：setMedia / prepare(0) / updateTexture / 首帧判定 /
      // 会话记账全部重来一遍。这条路是同一台机上 15.5s 那次 reopen 走过并且
      // 干净出画的（`player.firstframe +705ms`、`bad nal_len 0`）。
      //
      // 为什么在 catch 里而不是监听事件里：必须等 `open()` 那半截流程**退出**
      // 再重进，否则新旧两条 open 交错，`_openSeq` / `_openInFlight` /
      // dispose 闸门全乱。catch 就是那个「已经退出」的点。
      //
      // 次数上限 2：第一次 -8 是「恢复点选不出来」，从片头重开还 -8 = 这条流真的
      // 没数据，再重开只是耗时间，落错误态让用户换集。
      // ★ T150（F26）：open 自己卡死 —— `mdk.open` 的 Future 在 `tracks-ready`
      // 之后一直不返回。这时首帧看门狗还没武装（它挂在 `player.open.done` 之后），
      // 除了这个超时没有任何东西会把用户从转圈里捞出来。
      if (e is TimeoutException) {
        if (!_openWdReopened && _hardReopenTries < 2) {
          _openWdReopened = true;
          trace('player.open.wd.reopen',
              'open 未返回 ${_openWdMs}ms → 静默重开 seq=$seq');
          unawaited(_hardReopen());
          return;
        }
        trace('player.open.wd', 'open 未返回 ${_openWdMs}ms（已重开）→ 错误态');
        loadingHint = '';
        error = 'open-timeout';
        errorText = '当前播放源加载失败';
        errorCode = null;
        errorNeed = null;
        if (_errAtPos == null) _errFirstPos = position;
        _errAtPos = position;
        _errAtWall = DateTime.now();
        errorOut.value = true;
        buffering = false;
        playing = false;
        _notify();
        return;
      }
      if (e is MdkEosRestart) {
        if (_eosRestartTries < 2) {
          _eosRestartTries++;
          trace('player.eos.reopen',
              'from=${e.fromMs}ms try=$_eosRestartTries startAt=clear');
          startAt = null;
          // 不 await：这里还在原 `_open()` 的栈里，重进要等它彻底退完。
          unawaited(_open());
          return;
        }
        trace('player.eos.reopen.giveup', 'from=${e.fromMs}ms');
        error = '恢复点超出实际片长（-8），已从片头重试';
        errorText = error;
        loadingHint = '';
        _notify();
        return;
      }
      // 缓存脏（采集站把分片删了 / 文件写坏）→ 删掉它，立刻改走原路重试一次。
      //
      // 这是「优化不许伤害用户」的兑现：预取只是旁路，出了任何问题都要
      // 退回今天的行为，而不是把用户卡在错误屏上。
      if (cachedPl.isNotEmpty && !_prefetchRetried) {
        _prefetchRetried = true;
        trace('prefetch.dirty', 'cache open failed ($e) → retry via network');
        unawaited(PrefetchStore.instance.drop(url));
        unawaited(_open());
        return;
      }
      // 2026-11-24 鸭主⑪：首播 = 用缓存里几分钟前 mint 的签名地址。
      // 红果地址带签名（有时效、可能绑设备），缓存里那条打不开时 mpv 报
      // `Failed to initialize a decoder for codec ''`，于是「第一个/第一集」失败、
      // 而下一个（新解析出来的）正常。清掉进程内 hg/play 记忆（键 sid/ep，TTL 10 分钟）
      // 当场重解析一次再开，只重试一次。
      // T150：本机限流/通道冷却 —— 换档重取三次只会再撞三次同一个闸门
      // （真机 v2b 现场：`player.url.retry x3` + `local.play.enter x15` 全是空转）。
      if (_staleUrlTries < 3 &&
          !(e is ApiException && e.code == 'rate_limit')) {
        _staleUrlTries++;
        _qOverride = _defLadder[_staleUrlTries % _defLadder.length];
        _forceNextFetch = true;
        _hgPlayCache.clear();
        _hgPlayInflight.clear();
        trace('player.url.retry',
            'open failed try=$_staleUrlTries q=${_qOverride ?? "default"}');
        unawaited(_open());
        return;
      }
      // 失败时立刻撤掉等待提示：错误屏会接管，两行字叠在一起更乱。
      loadingHint = '';
      // ★ T78 第 4 步：prepare 失败要把引擎返回码带出来。
      // 以前一律走 `Api.friendly` ⇒ 统一压成「出了点问题，请重试」，
      // 现场没有引擎原文（T71 只能靠猜 r 值）。这里只对 prepare 失败特判，
      // 其余异常照旧走 `Api.friendly`。
      final String? prepText = e is StateError
          ? PlaybackSession.prepareErrorTextOf(e.message)
          : null;
      error = prepText ?? Api.friendly(e);
      // `Api.friendly` 已经把网络层异常翻成中文（`ROADMAP.md` #81 改动②），
      // 不再过一遍 `_userFacingError`——那会把「连接超时，请检查网络」
      // 这类具体结论压成笼统的「当前播放源加载失败」。两者同值即可。
      errorText = error;
      // W2 闸门（2026-11-23）：`Api.hgPlay` 走 `_unwrap`，`body.code != 200`
      // 时**在 Api 层就抛 ApiException**，`_directUrlOf` 里那些按 errCode
      // 分支的代码根本执行不到 —— 闸门只会从这里落地。把机器原因从异常里
      // 捞出来存住，UI 才能按 `login_required` 出专用门页（改前靠文案里
      // 有没有「试看」猜，未登录那句不含「试看」⇒ 被当成通用失败）。
      if (e is ApiException) {
        errorCode = e.code;
        final nm = RegExp(r'need=(\w+)').firstMatch(e.detail ?? '');
        errorNeed = nm?.group(1);
      } else {
        errorCode = null;
        errorNeed = null;
      }
      // `#83`：open 阶段抛异常同样要记基准位置 + 抬 `errorOut`，
      // 否则后面靠 position 前进判恢复时没有基准可比，错误态会挂死。
      if (_errAtPos == null) _errFirstPos = position;
      _errAtPos = position;
      // `#91`：open 阶段抛错同样要落墙钟，否则静默判据整天成立
      // ⇒ 位置一动就误清（见 [_errAtWall]）。
      _errAtWall = DateTime.now();
      errorOut.value = true;
      _notify();
    }
  }

  /// 复用当前实例重试（不重建 native，避免 dispose/init 竞争导致崩溃）
  Future<void> retry() async {
    if (_disposed) return;
    // T79：用户主动点重试 ⇒ 强制放行一次 v5 冷却。
    //
    // 改前为什么点不动：冷却期内 `hgPlayLocal` 在**发出任何请求之前**就抛
    // `local.play.v5cool`（`local_source.dart` ② 段），`retry()` 于是立刻
    // 再抛一次同样的异常 —— 用户点了跟没点一样，只能等 30 秒。
    // 用户主动重试 ≠ 自动重试，语义上必须放行（否则这个按钮是假的）。
    LocalSource.resetV5Cooldown();
    _resetPlaybackState();
    await _open();
  }

  /// 只把错误态撤掉（点「重试/切换线路」时先让错误浮层消失，
  /// 真正的重开由调用方决定走 `retry()` 还是换一条线路）
  void dismissError() {
    if (_disposed) return;
    if (error == null && errorOut.value == false) return;
    error = null;
    errorText = null;
    errorCode = null;
    errorNeed = null;
    _errFirstPos = null;
    _errAtPos = null;
    _errAtWall = null;
    errorOut.value = false;
    _notify();
  }

  /// **播放恢复 ⇒ 错误作废**（`ROADMAP.md` `#83` 改动 A）。
  ///
  /// 唯一的「非用户触发」清错出口。改前 `error` 只有 4 个清除点
  ///（[_resetPlaybackState] 换集换线 / [_rebuildAsSoftware] 硬解降级 /
  /// [dismissError] 用户点按钮 / [_open]）—— 全是外部触发；上游报一次错、
  /// mpv 自己重连成功、首帧照出，**没有任何人清它** ⇒ 遮罩永久盖在正在播
  /// 的视频上（实测 2026-10-30 15:09 → 15:21：12 分钟仍在；用户手点重试
  /// seq=3 又原样复现一次）。
  ///
  /// 调用点只认两种客观证据：`videoParams` 报出有效宽高（真首帧），
  /// 或 `position` 相对报错时刻前进 ≥1s（流真的在走）。不认 `playing`，
  /// 理由见 [_errAtPos]。
  ///
  /// 本方法**不自带 `_notify()`** —— 调用方紧接着都会 notify，
  /// 多一次只是让渲染器白重建一帧。
  void _clearErrorOnRecover(String why) {
    if (error == null && !errorOut.value) return;
    trace('player.error.recover',
        '$why pos=$position errAt=${_errAtPos ?? '-'}');
    debugPrint('[player] error cleared by recovery ($why)');
    error = null;
    errorText = null;
    errorCode = null;
    errorNeed = null;
    _errFirstPos = null;
    _errAtPos = null;
    errorOut.value = false;
  }

  // ---------- 播放控制 ----------

  /// 用户意图：是否被**用户手动**暂停。
  ///
  /// 为什么单独记：iOS 转屏时 media_kit 会把 `playing` 弄成 false。
  /// 若拿 `playing` 判断「该不该恢复播放」，就会把系统暂停当用户暂停、
  /// 或者把用户暂停当系统暂停 —— 两头都错。
  ///
  /// **唯一写入口是 [markUserPaused]**，只允许 UI 层的播放/暂停按钮调。
  /// [play] / [pause] / [playOrPause] 都是「执行动作」，**一律不碰这个字段**：
  /// 详情页盖住、pop 前、定时关闭、生命周期回调都会调它们，那些不是用户意图。
  bool _userPaused = false;

  /// 用户是否主动暂停。系统/转屏造成的暂停**不会**让它变 true。
  bool get userPaused => _userPaused;

  /// 页面级让位（网盘搜索页/网盘首页打开）是否把本会话按下了。
  /// 见 [onAudioYielded] / [onAudioYieldEnd]。
  bool _yieldPaused = false;

  /// 让位那一刻「本来应该出声」（在播 + 自动续播票在手）。
  /// 回来只续这一种；本来就暂停/不可见的会话不抢着起播。
  bool _yieldWasPlaying = false;

  /// 唯一写入口：UI 层用户点播放/暂停按钮时调。
  ///
  /// 不 `notifyListeners()` —— 这是被动作答式查询（切全屏、pop 回来时读一次），
  /// 没有 UI 需要跟着它重建，多通知一次就是多一次整树重建。
  void markUserPaused(bool v) {
    _userPaused = v;
    // 用户自己按了（暂停或播放）⇒ 「后台暂停待续播」这个意图作废，
    // 否则回前台会把他刚按的暂停又续回去（2026-11-30）。
    pausedByBackground = false;
    // 用户重新按了播放：把看门狗的「放弃」状态清掉，下一轮卡顿还要救
    if (!v) {
      _autoResumeGaveUp = false;
      _pausedTicks = 0;
      clearQuiet();
    } else {
      // 用户主动暂停：静默窗必须立刻作废，否则 UI 会假装还在播
      clearQuiet();
    }
  }

  void playOrPause() {
    if (_disposed) return;
    clearQuiet();
    player.playOrPause();
  }

  void pause() {
    if (_disposed) return;
    try {
      Probe.mark('mpv.pause');
      player.pause();
    } catch (_) {}
  }

  void play() {
    if (_disposed) return;
    try {
      Probe.mark('mpv.play');
      player.play();
    } catch (_) {}
  }

  /// App 不在前台就不许出声（2026-11-30 用户反馈③）。
  ///
  /// 现场：影视源（`cms`）的详情页/首页会自动起播；用户在 open 完成**之前**
  /// 按了 Home，这路会话就在后台开始播 —— 屏幕上看不到任何画面，
  /// 只有声音，而且切回前台前一直响。生命周期回调拦不住这一刀（那时还没开播），
  /// 所以每个「真正开始播」的时刻（`player.playingStream == true`）都要再判一次。
  ///
  /// 画中画例外：那时画面还挂在桌面上，声音本来就该跟着小窗走。
  ///
  /// 不碰 [userPaused]：这是系统造成的暂停，不是用户意图，
  /// 回前台该自动接着播（见 [pausedByBackground]）。
  void _stopIfBackground() {
    if (_disposed) return;
    final AppLifecycleState? ls = WidgetsBinding.instance.lifecycleState;
    final bool fg = (ls == null || ls == AppLifecycleState.resumed) &&
        !ScreenLock.locked.value;
    if (fg) return;
    if (PipController.instance.isInPip) return;
    if (pausedByBackground) return; // 已经停过，别每来一帧都打日志
    trace('player.bg.autostop', 'state=$ls pos=${position.inSeconds}s');
    pausedByBackground = true;
    pause();
  }

  /// 锁屏 / 解锁（2026-12-29）：原生 ScreenLock.locked 一翻就调这里。
  ///
  /// 为什么不用 `didChangeAppLifecycleState`：iOS 有 UIBackgroundModes=audio，
  /// 锁屏时 Flutter 只报 `inactive`，报不到 `paused` —— 11:16 锁屏后声音继续
  /// 放、自动连播 4 集就是这么来的（见 `docs/RESULTS/...P0测试.md` 问题⑤）。
  ///
  /// 锁屏：撤自动续播票（否则看门狗 4 秒后又 forceResume 把声音救回来）→
  /// 打 `pausedByBackground` 标记（解锁回前台该续播）→ pause。
  /// 解锁：只续「被系统停的」那一路；用户自己按过暂停的不碰。
  void _onScreenLockChanged() {
    if (_disposed) return;
    if (ScreenLock.locked.value) {
      if (_userPaused) {
        trace('app.lock.skip', 'userPaused');
        return;
      }
      allowAutoResume = false;
      pausedByBackground = true;
      pause();
      trace('app.lock.pause', 'pos=${position.inSeconds}s playing=$playing');
    } else {
      if (!pausedByBackground ||
          _userPaused ||
          completed ||
          error != null ||
          _disposed) {
        return;
      }
      // 还在后台（例如先按 Home 再锁屏、解锁后没切回 App）：只清锁屏标记，
      // 不要在这里起播 —— 真正回前台时视图的 lifecycle resumed 会续。
      final AppLifecycleState? ls = WidgetsBinding.instance.lifecycleState;
      if (ls != null && ls != AppLifecycleState.resumed) return;
      pausedByBackground = false;
      allowAutoResume = true;
      play();
      trace('app.lock.resume', 'pos=${position.inSeconds}s');
    }
  }

  /// 强制恢复播放：**先 pause 再 play**，不看 `playing`。
  ///
  /// 为什么不能直接 [play]：iOS 转屏后 `playing` 可能是 true，但 AVPlayer 的
  /// rate 已被图层尺寸变化打成 0 —— 实测 `pos` 卡死 8583ms 不动，
  /// 而 `buffering` / `stalled` 都是 false（2026-11-05 用调试桥 `/player` 抓的）。
  /// 这种「状态说谎」下 media_kit 的 `play()` 是空操作（它认为已经在播，
  /// 不会重新下 rate），所以必须先用 [pause] 把状态真正复位。
  ///
  /// 实测：pause → play 之后 `pos` 立刻从 8583 走到 11543。
  ///
  /// 60ms 是留一次 native 往返的余量。iOS 上调用点只有「全屏挂载」和
  /// 「退出全屏回详情页」两处，用户观感是一次极短的顿挫。
  Future<void> forceResume() async {
    if (_disposed) return;
    // iOS：**只在音频会话确实不在我们手里时**才重挂。
    //
    // 2026-11-29 二轮：原来这里无条件 `requestFocus()`，而它落到原生是
    // `AVAudioSession setActive(true)` —— 一次 AudioUnit 重建。mpv 以音频为主
    // 时钟，重建期间画面直接冻住。这条重锤又被「假播看门狗 / 视图重挂 / 转屏 /
    // 回前台」四处高频调用，于是每次进出视频页都要吃一次 2 秒左右的冻帧
    // （trace：`player.recover.fakeplay` → `audio.focus granted=true`
    //   → `player.stall.recorded` → 60ms 后 `player.playing`）。
    // 现在只有 `hasFocus == false`（被抢过 / 换过路由 / 主动放弃过）才补挂。
    if (defaultTargetPlatform == TargetPlatform.iOS &&
        !AudioRouteController.instance.hasFocus) {
      trace('player.forceResume.refocus', '');
      unawaited(AudioRouteController.instance.requestFocus());
    }
    // 这一锤自己就会让 `playing` 闪一下 false（pause→play 60ms）——
    // 用户不该看见播放键，所以整个重锤过程都压在静默窗里。
    quietFor(const Duration(milliseconds: 900));
    pause();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    if (_disposed) return;
    play();
  }

  /// 轻推恢复：**先不动 pause**，只有位置真的不走才用 [forceResume] 的重锤。
  ///
  /// 2026-11-29 用户反馈③的现场就是 `forceResume()` 用得太勤：视图重挂、
  /// 转屏落定、回前台这些**高频**时机都直接 pause→play，而它本身就会让
  /// `playing` 闪一次 false ⇒ 播放键 + 缓冲圈冒出来；真恢复后 `playing`
  /// 还要等 mpv 的事件回来，于是播放键再多停一拍。
  ///
  /// 现在改成「先探后锤」：补一脚 `play()`（已经在播时是空操作），
  /// 等 [grace] 看位置有没有往前走 —— 走了就什么都不做。
  Future<void> nudgeResume({
    Duration grace = const Duration(milliseconds: 700),
  }) async {
    if (_disposed || _userPaused || completed || error != null) return;
    quietFor(grace + const Duration(milliseconds: 400));
    final at = livePosition;
    try {
      await player.play();
    } catch (_) {}
    await Future<void>.delayed(grace);
    if (_disposed) return;
    if ((livePosition - at).abs() > const Duration(milliseconds: 200)) {
      trace('player.nudge.ok', 'pos=${livePosition.inSeconds}s');
      return;
    }
    trace('player.nudge.hammer', 'pos=${at.inSeconds}s');
    await forceResume();
  }

  /// 暂停/恢复由外层决定是否要顺带重排控制条隐藏（那是 UI 的事）
  bool get isPlaying => playing;

  Future<void> seek(Duration d) async {
    if (_disposed) return;
    // 用户主动拖进度 ⇒ 续播校正全部作废（见 [_userSeekSeq] 的说明）。
    _userSeekSeq++;
    _resumeWatch?.cancel();
    _resumeWatch = null;
    _resumeFix = 0;
    // 2026-11-19：原来这里有一脚 `Api.warmHls`（服务端预热 seek 目标分片）。
    // 短剧是**整段 mp4**（本站 `/api/v1/file` 或 CDN 直链），拖进度就是
    // 一次 HTTP Range，浏览器/mpv 自己会发；没有分片窗口需要预热，
    // 那个服务端预热接口随老 xpg 的 HLS 代理一起下线了。
    try {
      await Probe.seg('mpv.seek', () => player.seek(d), slowMs: 12);
    } catch (_) {}
    // 2026-12-29（iOS 红果源 P0 问题①）：往回拖进度后，位置低于历史最高水位
    // `_maxPlayMs`，`_checkStall` 的 `advanced`（posMs > _maxPlayMs + 1000）恒 false
    // ⇒ `_fakeStartTicks` 攒到 3 就把正常播放判成「假播」→ 撤首帧 → fake.reopen →
    // 换线重开同一集（真机 trace：快退 seek result=74533 后 1.9s 出现 fake.start
    // pos=76s max=83s）。seek 是用户主动改位置，水位/计拍都应跟着重置。
    final int seekPosMs = d.inMilliseconds;
    if (seekPosMs - 1000 < _maxPlayMs) {
      _maxPlayMs = seekPosMs > 1000 ? seekPosMs - 1000 : 0;
    }
    _fakeStartTicks = 0;
  }

  Future<void> replay() async {
    await seek(Duration.zero);
    play();
    completed = false;
    _notify();
  }

  /// 页面已经「接走」了本集结束，但其实换不了集 → 由页面调用这里收尾。
  ///
  /// 场景（2026-11-29 反馈 ⑤「播完一直循环当集」）：采集源把两集指到同一个
  /// 地址（或者下一集地址为空）。`onTailReached` 已经触发、[_tailFired] 已置位，
  /// 页面却打不开新流 —— 此时会话停在片尾，`_checkStall` 的恢复阶梯
  ///（[_hardReopen]，`startAt=null`）会**从 0 秒重开这一集**，
  /// 用户看到的就是「播完又从本集开头播」，而且是周而复始。
  ///
  /// 翻 `completed` 一次即可让恢复阶梯闭嘴（它第一行就排除 `completed`），
  /// 界面同时给出「已播完 / 重播」这个明确出口。
  void markCompleted() {
    if (_disposed || completed) return;
    completed = true;
    trace('player.completed.forced', 'pos=$position dur=$duration');
    _notify();
  }

  void setVolume(double v) {
    if (_disposed) return;
    try {
      player.setVolume(v);
    } catch (_) {}
  }

  // ---------- 音频路由（`#78` · `AudioRouteSink` 实现） ----------
  //
  // 原生侧（`MainActivity.kt` / `audio_events`）只负责把系统事件翻译成六个
  // 名字丢上来，**不碰播放器**；所有「停不停、续不续、音量还原到多少」的
  // 决策都在这里 —— 因为只有会话知道当前位置、是否在播、播放器是否已 dispose。
  //
  // | 原生事件 | 动作 |
  // |---|---|
  // | `loss` | 暂停，不自动续播（用户去听别的东西了） |
  // | `loss_transient` | 暂停，标记 `_resumeOnGain` |
  // | `duck` | 音量压到 30%，记原值 |
  // | `gain` | 若 `_resumeOnGain` 则续播；若在 duck 则还原音量 |
  // | `becoming_noisy` | 暂停（拔耳机，防外放社死） |
  // | `route_changed` | 重挂音频会话（重新 requestFocus） |

  /// 音频焦点丢失。
  ///
  /// `transient=true`（来电、闹钟、导航播报）→ 暂停并记「结束后要续播」；
  /// `false`（别的 App 起播、用户切走）→ 只暂停，标记清掉。
  /// 无论哪种都**不**在暂停里改 `playing` 之外的 UI 状态：控制条显不显示是
  /// `VideoPlayerView` 的事，会话不越界。
  @override
  void onAudioInterrupt({required bool transient}) {
    if (_disposed) return;
    _resumeOnGain = transient;
    trace('audio.interrupt', 'transient=$transient');
    pause();
  }

  /// 被别的页面接管音频（网盘播放器页打开/起播时）。见 `AudioRouteSink.onAudioSilenced`。
  ///
  /// 与 `onAudioInterrupt` 的区别只有一处、但很关键：**同时撤掉自动续播许可票**。
  /// 否则 `VideoPlayerView._recoverTick` 会把这个"让位"当成系统误暂停，
  /// 4 秒后 `forceResume()` 又把声音拉回来（真机实测：pause 后 5 秒 pos 继续涨）。
  @override
  void onAudioSilenced(String why) {
    if (_disposed) return;
    allowAutoResume = false;
    _resumeOnGain = false;
    trace('audio.silenced', 'why=$why');
    pause();
  }

  /// 页面级让位（网盘搜索页打开）：暂停 + 撤票，但**记住回来要续**。
  ///
  /// 2026-12-08 用户：“从首页直接切到网盘搜索界面，后台还有声音”。
  /// 与 [onAudioSilenced] 的区别只有“回来自动续”——网盘搜索是临时借道，
  /// 用户退回来应该还是刚才那一段，而不是一个卡住的画面。
  @override
  void onAudioYielded(String why) {
    if (_disposed) return;
    // 票要在 pause 前读：`onAudioSilenced` 会把它掀掉。
    _yieldWasPlaying = playing && allowAutoResume;
    _yieldPaused = true;
    trace('audio.yield.pause', 'why=$why was=$_yieldWasPlaying');
    onAudioSilenced(why);
  }

  @override
  void onAudioYieldEnd() {
    if (_disposed || !_yieldPaused) return;
    final bool was = _yieldWasPlaying;
    _yieldPaused = false;
    _yieldWasPlaying = false;
    if (!was || _userPaused) {
      trace('audio.yield.keep',
          'was=$was user=$_userPaused');
      return;
    }
    // 让位时已经 abandonFocus 过，续播前必须重新拿回焦点（幂等）。
    allowAutoResume = true;
    unawaited(AudioRouteController.instance.requestFocus());
    trace('audio.yield.resume', '');
    play();
  }

  /// 焦点回来（`AUDIOFOCUS_GAIN`）。
  ///
  /// 两件事可能同时成立：duck 期间压过音量、打断期间暂停过。所以先还原音量
  /// 再决定续播 —— 反过来的话 `play()` 会先用 30% 的音量出一帧声，audible。
  @override
  void onAudioResume() {
    if (_disposed) return;
    onAudioUnduck();
    if (_resumeOnGain) {
      _resumeOnGain = false;
      trace('audio.resume', 'play');
      play();
    }
  }

  /// 被别的 App 压低（`AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK`）→ 自己压到 30%。
  @override
  void onAudioDuck() {
    if (_disposed) return;
    final double cur = volume;
    _preDuckVolume = cur;
    AudioRouteController.instance.rememberPreDuck(cur);
    final double ducked = AudioRouteController.duckVolume(cur);
    setVolume(ducked);
    trace('audio.duck', '${cur.toStringAsFixed(1)} -> ${ducked.toStringAsFixed(1)}');
  }

  /// 解除压低 → 精确还原。没压过就什么都不做（幂等）。
  @override
  void onAudioUnduck() {
    if (_disposed) return;
    final double? pre =
        _preDuckVolume ?? AudioRouteController.instance.takePreDuck();
    if (pre == null) return;
    _preDuckVolume = null;
    setVolume(pre);
    trace('audio.unduck', 'restore=${pre.toStringAsFixed(1)}');
  }

  /// 拔耳机 / 断开蓝牙（`ACTION_AUDIO_BECOMING_NOISY`）。
  ///
  /// 必停：继续放就是从外放喇叭里放出用户以为只有自己听得到的声音。
  /// 也不记续播 —— 用户拔耳机通常是主动结束。
  @override
  void onAudioBecomingNoisy() {
    if (_disposed) return;
    _resumeOnGain = false;
    trace('audio.noisy', 'pause');
    pause();
  }

  /// 输出设备变了（插拔耳机 / 蓝牙连断 / USB 声卡）。
  ///
  /// 河豚对应 `_recoverAudioRoute`：设备切换后旧的 `AudioFocusRequest` 在部分
  /// MIUI 版本上会失效，表现为「插上耳机后音量键不再控本 App」。重新申请一次
  /// 是幂等的（原生侧已持有则直接返回 true），代价可以忽略。
  @override
  void onAudioRouteChanged(String detail) {
    if (_disposed) return;
    trace('audio.route', detail);
    unawaited(AudioRouteController.instance.requestFocus());
  }

  /// 打开前**实测**一眼：这条地址到底是不是媒体。
  ///
  /// 2026-11-29 五轮真机现场：`https://v9-reading-video.qznovelvod.com/<id>`
  /// 对 mpv 回的是 **403 的 HTML 页**，mpv 把这段 HTML 当「纯文本播放列表」读
  /// （日志原文 `warn/playlist Reading plaintext playlist.`），于是
  /// `pos=0 dur=0 video=-`，画面停在上一帧、既不报错也不动 —— 用户看到的就是
  /// 「卡住了，转圈，还冒出播放键」。
  ///
  /// 这里用**和 mpv 同一套请求头**先取头 1KB：
  ///   · 状态码 ≥ 400           → 坏
  ///   · `Content-Type: text/html` → 坏
  ///   · 正文以 `<` 开头         → 坏（HTML/XML 错误页）
  ///   · `#EXTM3U` / 二进制      → 好
  ///
  /// 探测本身超时/抛异常一律**当通过** —— 绝不让探测把本来能播的流挡掉。
  /// 返回空串表示通过，否则是坏的原因（进 trace）。
  static Future<String> _probeMediaUrl(String url) async {
    if (!url.startsWith('http')) return ''; // 本地文件/伪协议不探
    final HttpClient c = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5)
      ..badCertificateCallback = (_, __, ___) => true;
    try {
      final HttpClientRequest req = await c.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1023');
      _headersFor(url).forEach(req.headers.set);
      final HttpClientResponse res = await req.close();
      final int code = res.statusCode;
      final String mime =
          (res.headers.contentType?.mimeType ?? '').toLowerCase();
      if (code >= 400) {
        await res.drain<void>();
        return 'http$code';
      }
      if (mime.contains('html') || mime.contains('json')) {
        await res.drain<void>();
        return 'mime=$mime';
      }
      final BytesBuilder bb = BytesBuilder();
      await for (final List<int> chunk in res) {
        bb.add(chunk);
        if (bb.length >= 1024) break;
      }
      final List<int> head = bb.takeBytes();
      if (head.isEmpty) return 'empty';
      if (head[0] == 0x3C) return 'html-body'; // '<'
      return '';
    } catch (_) {
      return ''; // 探测失败不阻挡
    } finally {
      c.close(force: true);
    }
  }

  /// 按「首选档 → 其余档按码率降序」依次实测，返回第一条真能拿到媒体的档。
  ///
  /// 全都探不通就返回 null（调用方保留原 pick，让 mpv 再试一次 —— 探测可能
  /// 只是本机网络抖了）。
  static Future<PlaybackStream?> _firstGoodStream(
    List<PlaybackStream> casts,
    PlaybackStream prefer,
  ) async {
    final List<PlaybackStream> order = <PlaybackStream>[prefer];
    final List<PlaybackStream> rest = List<PlaybackStream>.from(casts)
      ..sort((PlaybackStream a, PlaybackStream b) => b.size - a.size);
    for (final PlaybackStream s in rest) {
      if (s.url == prefer.url) continue;
      order.add(s);
    }
    for (final PlaybackStream s in order.take(4)) {
      final String why = await _probeMediaUrl(s.url);
      trace(
          'durl.probe',
          'def=${s.definition} codec=${s.codec} size=${s.size} '
          'r=${why.isEmpty ? 'ok' : why}');
      if (why.isEmpty) return s;
    }
    return null;
  }

  /// 设置倍速（`ROADMAP.md` #52 倍速面板）。
  ///
  /// 落盘是页面的事（`Settings.setPlaybackRate`）；这里只保证
  /// 「引擎真的按这个速率在跑」。`player.setRate` 对 `media_kit` 是
  /// `setProperty('speed')`，对 HLS/软解都生效。
  void setRate(double v) {
    if (_disposed) return;
    if (v <= 0) return;
    // 2026-11-29 二轮：**值没变就不下发**。
    //
    // `player.setRate()` 在 mpv 上是 `setProperty('speed')` —— 每写一次，
    // mpv 都会重算音视频同步链（`af`/`vf` 重建），落地就是一次 1~3 秒的顿挫。
    // 而 `VideoPlayerView` 每次 mount（进出视频页、全屏、转屏）都会调
    // `setRate(Settings.rate)`，于是「进视频页卡一下」里就有它一份。
    // trace 实录（1.0.13，进视频页那一瞬）：
    // ```
    // 154468ms player.rate 1.0        ← 值本来就是 1.0，白写一次
    // 157175ms player.recover.fakeplay pos=118s   ← 2.7s 后位置冻住
    // ```
    final bool same = v == rate && _rateOnEngine == v;
    rate = v;
    if (!same) {
      try {
        player.setRate(v);
        _rateOnEngine = v;
      } catch (_) {}
    }
    trace('player.rate', same ? '$v (skip)' : '$v');
    _syncMedia();
  }

  /// 已经真正下发到引擎的倍速（幂等判据，见 [setRate]）。
  double? _rateOnEngine;

  /// 长按倍速专用：**只改引擎，不动 [rate]**。
  ///
  /// 复刻河豚 `PlPlayerController.setPlaybackSpeed()` 里的：
  /// ```dart
  /// // fix 长按倍速后放开不恢复
  /// if (!doubleSpeedStatus.value) { _playbackSpeed.value = speed; }
  /// ```
  /// 长按期间 `playbackSpeed`（= 我方 [rate]）必须保持用户选的那一档，
  /// 抬手时才能原样回去；如果长按也写 [rate]，抬手就只能靠外部暂存回滚，
  /// 而长按恰好跨过一次换集（`open()` 会用 [rate] 建流）时就会把倍速固化。
  void setRateTemporary(double v) {
    if (_disposed) return;
    if (v <= 0) return;
    try {
      player.setRate(v);
    } catch (_) {}
    trace('player.rate.temp', '$v (base=$rate)');
  }

  /// 设置缓冲时长（秒，`ROADMAP.md` #52 缓冲设置面板）。
  ///
  /// 河豚三档 `60/120/300`，落成 mpv 的 `cache-secs`。
  /// 这个属性 mpv 是**每条 loadfile 时读一次**（和 `demuxer-lavf-*` 同类），
  /// 所以：① 记进字段，`_applyPlayerOptions` 会在每次重建 Player 时落一次；
  /// ② 当场也落一次，让「已开着的这路」从下一次起播开始按新值缓冲。
  Future<void> applyBuffer(int secs) async {
    if (_disposed) return;
    if (secs <= 0) return;
    final bool same = secs == bufferSecs && _bufferOnEngine == secs;
    bufferSecs = secs;
    // 2026-11-29 二轮：同 [setRate]，值没变就**不下发**。
    // `cache-secs` 改动会让 mpv 重配 demuxer 缓存（`hg://` 这路是自建代理，
    // 重配等于让代理那边重新起一段流），实测 2~3 秒内 `player.buffering.on`。
    if (same) {
      trace('player.buffer', 'cache-secs=$secs (skip)');
      return;
    }
    try {
      final b = player;
      if (b.hasNativeProperties) {
        await b.setProperty('cache-secs', '$secs');
        _bufferOnEngine = secs;
        trace('player.buffer', 'cache-secs=$secs');
      }
    } catch (_) {}
  }

  /// 已经真正下发到引擎的 `cache-secs`（幂等判据，见 [applyBuffer]）。
  int? _bufferOnEngine;

  /// 从指定位置接着播（换渲染器/外部续播用）
  Future<void> seekTo(Duration d) async {
    if (_disposed || d <= Duration.zero) return;
    // 用户主动拖动 = 新的意图，必须让「续播看门狗」立刻闭嘴。
    // 否则用户在续播后 30 秒内往回拖，看门狗 2 秒后会把画面又拽回旧目标，
    // 表现为「拖了没反应 / 自己跳回去」。
    _resumeWatch?.cancel();
    _resumeWatch = null;
    try {
      await player.seek(d);
      await player.play();
    } catch (_) {}
  }

  /// T172（2026-12-17，方案 A）：等「**真有一帧渲染出来**」再发续播 seek。
  ///
  /// 为什么不看 `firstFrame` / `videoParams`：那是 `MediaStatus.loaded/prepared`
  /// 带出来的**尺寸**（MDK `size.emit`）—— A 类现场它照报 `player.firstframe
  /// 1080x1920 +1063ms`，可一帧都没出（`Render:0`）。
  /// 判据：MDK 的 `render.video` 事件（`1st_frame`）计数涨过 open 前的基线；
  /// 非 MDK 后端没有 `eventStats`，退回「位置越过 0」。
  /// 上限 2500 ms：超了照旧往下走（`_resumeTo` 那套 round/drift 判定接得住）。
  Future<bool> _waitRenderedAfterOpen(int seq, int rvBase) async {
    final Stopwatch sw = Stopwatch()..start();
    while (sw.elapsedMilliseconds < 2500) {
      if (_disposed || seq != _openSeq) return false;
      final Map<String, int>? st = player.eventStats;
      if (st != null) {
        if ((st['render.video'] ?? 0) > rvBase) return true;
      } else if (player.position > Duration.zero) {
        return true;
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    return false;
  }

  /// 起播后跳到指定位置（换线路/续播共用）。
  ///
  /// HLS 的坑（实测踩过）：刚 `open()` 完就 seek，mpv 会「接受」并让
  /// `state.position` 立刻跳到目标值，但 demuxer reload playlist 之后又从 0 播
  /// —— 日志上写着 resume ok，画面却回到片头。所以顺序必须是：
  ///   1) 等流真正跑起来（duration 就绪 + position 开始前进）
  ///   2) 再 seek，然后连续采样校验；位置掉了就重新 seek
  ///
  /// T172（2026-12-17）：加 `fromZero` —— 起播是 `prepare(0)`（方案 A）时，
  /// 本来就没有「位置 >3s」那一步（那要白播 3 秒片头）。调用方已用
  /// [_waitRenderedAfterOpen] 等到了真帧，这里直接进定位。
  Future<void> _resumeTo(Duration s, {int attempt = 0, bool fromZero = false}) async {
    // ── T99（2026-12-12）：**续播点越界守卫（入口）** ──
    //
    // 跨集残留的续播目标会被套到新的一集上。b151 实测：ep2 的 98.28s 落到
    // dur=86.05s 的 ep3 上，白跑两轮 seek（20 秒）才判死，最后才退回片头。
    // 已有那道守在 [_checkStall] 里（要位置已经贴到片尾才触发），入口这一道
    // 是它的前置：时长已知且目标已在片尾 2 秒内 ⇒ 直接按「从头播」处理。
    final Duration dNow = player.duration;
    if (dNow > Duration.zero && s >= dNow - const Duration(seconds: 2)) {
      trace('player.resume.clamp',
          'target=${s.inMilliseconds}ms dur=${dNow.inMilliseconds}ms -> 0');
      s = Duration.zero;
    }
    // 续播是个「等 15 秒 + 反复试」的长流程，中途用户可能已经换了集。
    // 一旦 url 变了就立刻收手，否则旧集的 seek 会把新流拖回旧位置。
    final current = _resumeGuard();
    // 发起时的 open 序号快照。硬解降级会**同 URL 重新 open**（ 一字未变），
    // 位置却归零 —— 光比  拦不住，会把归零当成 drift 白打 5 轮 seek
    //（实测  11:00:05~11:00:07：drift round 0..4 全 pos=0:00:00
    //  →  → 回片头）。序号变了就说明这轮作废，立刻收手。
    // 用户主动 seek 的序号快照：一旦变化，说明这段是「用户不要续播了」，
    // 立刻收手（见 [_userSeekSeq]）。
    final userSeq0 = _userSeekSeq;
    var warmed = false;
    if (fromZero) {
      // T172（方案 A）：`prepare(0)` 起播 → `_waitRenderedAfterOpen` 已经确认
      // 有帧渲染。这一步要是照老路等「位置 >3s && 时长 > 目标」，就得白播 3 秒
      // 片头才跳，用户看到的就是「续播先从头放」。
      warmed = true;
    } else {
      for (var i = 0; i < 30; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (!current()) return;
        if (_userSeekSeq != userSeq0) {
          debugPrint('[player] resume cancelled by user seek, drop target $s');
          return;
        }
        final p = player.position;
        final d = player.duration;
        // 位置真的往前走了 3 秒以上、且时长已就绪，才算「流跑起来了」
        if (p > const Duration(seconds: 3) && d > s) {
          warmed = true;
          debugPrint('[player] warm at $p dur=$d');
          // 等待提示②：位置已经就位，剩下的是解码出第一帧。
          loadingHint = '正在加载画面…';
          _notify();
          break;
        }
      }
      if (!warmed) {
        debugPrint('[player] warm-up timeout, pos=${player.position}');
      }
    }
    trace('player.resume.warm', 'warmed=$warmed pos=${player.position.inSeconds}s target=${s.inSeconds}s${fromZero ? ' zero=1' : ''}');
    // #67 配套：`Media.start` 已经让 mpv 在加载时定位了。落点如果本来就在
    // 目标附近，这里**必须直接收手**，否则会把画面往回拽 1 秒
    //（老逻辑的 `seekTo = s - 1s` 是为了抵消 HLS 关键帧往后偏）。
    // 2 秒容差：HLS 切片边界通常是 2~4 秒对齐，落点偏 1~2 秒属正常。
    final landed = player.position;
    // 用户在这段等待里已经拖走了 ⇒ 连「落点校正」都不许做。
    if (_userSeekSeq != userSeq0) {
      debugPrint('[player] resume cancelled by user seek (before seek), drop $s');
      return;
    }
    if ((landed - s).abs() <= const Duration(seconds: 2)) {
      debugPrint('[player] resume landed at $landed (target $s), skip seek');
      trace('player.resume.landed', 'pos=${landed.inSeconds}s target=${s.inSeconds}s');
      _watchAfterResume(s, userSeq0: userSeq0);
      return;
    }
    // HLS 只能从关键帧（切片边界）起播，seek 到 s 实际会落到 s 之后的下一个
    // 关键帧上，实测常偏 +2~4s。所以往前多要 1 秒，让落点落在 s 附近。
    final seekTo = s > const Duration(seconds: 5)
        ? s - const Duration(seconds: 1)
        : s;
    // P7（2026-11-17）：轮次 5 → 2。实测换源续播时 5 轮各 5.6 秒、拖到 87.6 秒
    // 才 giveup，用户看到的就是「切线路后卡住」。窗口也从 5 秒拉到 8 秒 ——
    // HLS seek 后 demuxer 要重建 mediacodec + 重拉分片，5 秒常来不及动，
    // 8 秒能覆盖绝大多数情况，2 轮足以判断「真挂了」。
    for (var round = 0; round < 2; round++) {
      if (_userSeekSeq != userSeq0) {
        debugPrint('[player] resume cancelled by user seek (round $round)');
        return;
      }
      await player.seek(seekTo);
      if (!current()) return;
      debugPrint('[player] seek#$round -> $seekTo (target $s, attempt $attempt)');
      var ok = true;
      var first = Duration.zero;
      var prev = Duration.zero;
      // 采样窗口内位置**有没有过任何一次前进**。判 frozen 只看这个，不看幅度。
      // HLS 首次 seek 后 demuxer 要重建 mediacodec，实测 5 秒只推进 400ms
      //（`run5.log` 09:54:27.052 → 09:54:32.111，913.103 − 912.703）；
      // 旧版按「≥600ms」判幅度，把这种正常慢启动当成冻结，白跑一轮 seek。
      var moved = false;
      for (var k = 0; k < 16; k++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (!current()) return;
        final p = player.position;
        if (k == 0) {
          first = p;
        } else if (p > prev) {
          moved = true;
        }
        prev = p;
        // 掉回目标之前（HLS reload 把位置丢回片头）→ 失败
        if (p < s - const Duration(seconds: 2)) {
          ok = false;
          debugPrint('[player] seek drift round=$round k=$k pos=$p target=$s');
          break;
        }
        // 已经明显越过目标，说明确实在往前播，收工
        if (p > s + const Duration(seconds: 10)) break;
      }
      final p = player.position;
      // 「假成功」：位置从头到尾**一个微秒都没动**（画面还没真解出来）。
      // 慢 ≠ 冻 —— 判据细节与实测数据见 `seek_guard.dart`。
      if (ok && seekLooksFrozen(moved: moved, pos: p, target: s)) {
        ok = false;
        debugPrint('[player] seek frozen at $p '
            '(first=$first, moved=$moved), retry');
      }
      trace('player.resume.round',
          'r=$round ok=$ok pos=${p.inSeconds}s first=${first.inSeconds}s target=${s.inSeconds}s moved=$moved');
      if (ok) {
        // first 才是真正的落点（第一帧采样），验收时看 first 和 target 的差
        debugPrint('[player] resume ok at $p (landed $first, target $s, '
            'round $round, attempt $attempt)');
        _watchAfterResume(s, userSeq0: _userSeekSeq);
        return;
      }
    }
    // P7：这两行原来用的是**单引号字符串**，`${...}` 不插值 —— 现场 trace 里
    // 就是原样打印的 `pos=${player.position.inSeconds}s`。改成插值。
    debugPrint('[player] resume gave up, pos=${player.position}');
    trace('player.resume.giveup',
        'pos=${player.position.inSeconds}s target=${s.inSeconds}s');
    // P7（2026-11-17）：放弃前先在「目标 -5s」再试一次。
    // 用户要的是继续看，不是从头 —— 原来直接 seek(0)，等于「切个线路就回片头」，
    // 比卡住更难受。这一枪只要位置动了就算成功，不再走完整的 frozen 判定。
    try {
      final retryTo = s > const Duration(seconds: 10)
          ? s - const Duration(seconds: 5)
          : Duration.zero;
      await player.seek(retryTo);
      if (!current()) return;
      await player.play();
      if (!current()) return;
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      if (!current()) return;
      if (player.position > retryTo) {
        trace('player.resume.lastchance',
            'pos=${player.position.inSeconds}s seekTo=${retryTo.inSeconds}s');
        _watchAfterResume(s, userSeq0: _userSeekSeq);
        return;
      }
    } catch (_) {}
    // 真不行才退回从头播：别把画面留在目标位置上（mpv 会停那儿一动不动，
    // 用户看到一张静止画面，以为播放器卡死）。
    //
    // ── T99（2026-12-12 黑屏）：**退回片头必须整段重跑 open，不许 seek(0)+play()** ──
    //
    // 本次现场（b149，00:36:22~00:36:52）就是这一句造成的：
    //   `player.vo.restore from=0s to=101s` → 重开到 101s 出不了帧
    //   → 本函数放弃 → 这里 `seek(0)+play()` 原地续播
    //   → `/mpv` 从此满屏 `VideoFrame… is not rendered`（帧没人渲染）
    //   → pos 一路 0→52s、声音正常、屏幕全黑，`mdk.texture.*` 再没出现一次。
    //
    // 为什么原地续播必然黑：脏实例上 `setMedia/prepare` 成功、帧却一帧都不被
    // 渲染 —— 这条结论 `mdk_backend.dart` 的 `-8` 注释里已经写死过（b141 实测，
    // 同一个 `is not rendered`）。那里给出的解法是「会话层清 startAt 后整段
    // 重跑一次 `_open()`（setMedia → prepare → updateTexture → 首帧判定）」。
    // 这里照同一条路走：只重建播放管线，不换集、不动用户进度意图。
    if (!current()) return;
    // 这轮 open 已经被别人换掉了（切集 / 换线）：这枪作废，别去踩新开的那条。
    if (_fullReopenGuard) return;
    _fullReopenGuard = true;
    try {
      trace('player.reopen.fromstart',
          'pos=${player.position.inMilliseconds}ms target=${s.inMilliseconds}ms');
      // ★ 换**一台干净引擎**，不是在这台脏实例上重 `open()`。
      //
      // b151 实测（本次验收）：同一实例 `openUrl(startAt:null)` 确实重建了纹理
      // （`mdk.texture.ret ret=4 id=4`、`player.firstframe +571ms`、pos 走到 14s），
      // 但 `/mpv` 依旧满屏 `VideoFrame… is not rendered by 0x…`，屏幕全黑；
      // 而同一条流冷重启（新进程=新实例）立刻出画。
      // ⇒ 脏的是**这台 native 实例的 video output**，重 open 救不回来，
      //   只有换实例（`_recycleViaPool` 会暖一台新的再扶正）才行。
      _posBeforeVoLoss = null; // 退回片头就真从头，别把旧恢复点又拽回来
      await _recycleViaPool('resume-giveup');
      debugPrint('[player] recycled engine after giving up');
    } catch (e) {
      trace('player.reopen.fromstart.err', '$e');
    } finally {
      _fullReopenGuard = false;
    }
  }

  /// 续播后复核：HLS 源偶发「seek 成功几秒后 demuxer reload、位置掉回片头」，
  /// 实测「高清·本站」在 5 分钟处会连续掉两次，所以不是一次性检查，
  /// 而是每 2 秒盯一次、最多补 3 次 seek；补到 3 次还掉就认命
  ///（有的源根本不支持 seek，无限重试只会让画面一直卡）。
  bool Function() _resumeGuard() {
    final media = url;
    final seq = _openSeq;
    final engine = _active;
    final seekSeq = _userSeekSeq;
    return () =>
        !_disposed &&
        _openSeq == seq &&
        url == media &&
        identical(engine, _active) &&
        _userSeekSeq == seekSeq;
  }

  void _watchAfterResume(Duration s, {int userSeq0 = 0}) {
    if (s <= const Duration(seconds: 10)) return;
    final current = _resumeGuard();
    _resumeWatch?.cancel();
    var checks = 0;
    _resumeWatch = Timer.periodic(const Duration(seconds: 2), (t) {
      if (!current()) {
        t.cancel();
        return;
      }
      // 用户拖走了（含拖到 0:00 = 要「从头播」）⇒ 兜底立刻放弃。
      // 这条是 iOS「从头播又被拽回记忆点」的正面修复点：
      // 原来这里只比对「落后 20 秒」就 re-seek，用户主动拖回片头
      // 恰好满足这个判据，于是被反复拉回记忆点（最多 3 次）。
      if (_userSeekSeq != userSeq0) {
        debugPrint('[player] resume watch cancelled by user seek');
        t.cancel();
        return;
      }
      checks++;
      final p = player.position;
      // 判据不能只看「是否掉到片头附近」。
      //
      // 2026-11-08 实测：续播目标 58s，VO 重建后位置落在 **4.2s**
      //（分片边界），旧判据 `p < 3s` 判不出来 —— 用户看到的是「续播没生效」，
      // 日志里却一切正常。改成「相对目标掉太多」：掉 20 秒以上就算失守。
      final tooFar = s - p > const Duration(seconds: 20);
      if (tooFar) {
        t.cancel();
        if (_resumeFix >= 3) {
          debugPrint('[player] fell back to $p again, give up (fix=$_resumeFix)');
          return;
        }
        _resumeFix++;
        debugPrint('[player] fell back to $p (target $s), re-seek (fix=$_resumeFix)');
        _resumeTo(s, attempt: _resumeFix);
        return;
      }
      // 已经稳稳越过目标，或者盯了 30 秒都正常 → 撤哨
      if (p > s + const Duration(seconds: 15) || checks > 15) t.cancel();
    });
  }

  // ---------- 销毁 ----------

  /// C1（2026-12-08 方案 A2）：**这台实例自己的 `open()` 还在飞时，不许立刻释放**。
  ///
  /// ## 为什么不能只靠 `PlaybackLifecycle.settle()`
  ///
  /// 那把闸保的是「新 open 等旧 dispose」。C1 还有另一半：同一台实例里的反向重叠 ——
  /// `open()` 里 mediacodec 正在 init（栈帧 `ff_mediacodec_dec_init`），同一时刻
  /// `dispose()` 把 surface 交还给 VO。Java 侧 `VideoOutput.dispose()` 里
  /// `surfaceProducer.getSurface().release()` 是**立即**执行的
  ///（`media_kit_video-1.3.1/.../VideoOutput.java:59-73`），而 mpv 上下文要 5s 后才
  /// `mpv_terminate_destroy` 且**不 await**
  ///（`media_kit-1.2.6/lib/src/player/native/player/real.dart:104-112`）⇒
  /// 「dispose() 的 Future 完成 ≠ native 收尾」。于是 `ff_mediacodec_surface_ref`
  /// 拿到的就是一张已 release 的 surface（crash：`tombstone_16.txt`）。
  ///
  /// ## 为什么不调 `stop()` 打断
  ///
  /// `PlayBackend`（`app/packages/playcore/lib/src/play_backend.dart`）没有 `stop()`，
  /// 为这一个闸去扩内核抽象层属于方案 B 的边界，本轮不做。所以只用有界等待：
  /// 等 open 自己返回（通常 0~30ms，open 在 mpv 侧本来就是「命令发完即回」）。
  ///
  /// 上限 [kC1OpenWaitBeforeDispose]（300ms）的依据见该常量注释；超时照旧释放、
  /// 不重试、不抛，只在 `lifecycle.state` 留痕（不新增事件名）。
  Future<void> _gatedDispose(_PoolEntry e, {required String who}) async {
    if (kC1DisposeGateEnabled && e.openInFlight) {
      final Stopwatch sw = Stopwatch()..start();
      await e.awaitOpen(kC1OpenWaitBeforeDispose);
      trace('lifecycle.state',
          'why=dispose.gate who=$who wait=${sw.elapsedMilliseconds}ms still=${e.openInFlight}');
    }
    await e.backend.dispose();
    PlaybackLifecycle.engineGone(who);
  }

  @override
  void dispose() {
    if (_disposed) {
      super.dispose();
      return;
    }
    // 最后一次进度：页面退出那一刻的位置也要落盘（原来在 widget.dispose 里做）
    try {
      onProgress?.call(position, duration);
    } catch (_) {}
    _disposed = true;
    ScreenLock.locked.removeListener(_onScreenLockChanged);
    ScreenWake.set(false);
    videoSizeOut.dispose();
    if (identical(current, this)) current = null;
    _stallTimer?.cancel();
    _stallTimer = null;
    // 先摘音频路由上的自己，再收播放器：否则 unbind 之前到达的 gain 事件
    // 会调到一个正在 dispose 的 player。
    AudioRouteController.instance.unbind(this);
    // C20：会话没了就把锁屏卡片收掉，别留一张点了没反应的卡
    if (_mediaAttached) {
      _mediaAttached = false;
      final m = MediaControls.instance;
      m.onPlay = null;
      m.onPause = null;
      m.onToggle = null;
      m.onNext = null;
      m.onPrev = null;
      m.onSeek = null;
      m.onStop = null;
      unawaited(m.stop());
    }
    _progressTimer?.cancel();
    _progressTimer = null;
    _resumeWatch?.cancel();
    _resumeWatch = null;
    _holdTimer?.cancel();
    _holdTimer = null;
    // 尺寸去抖定时器：会话没了还留着会在 320ms 后打到已销毁的实例上
    _vSizeTimer?.cancel();
    _vSizeTimer = null;
    _pendingVSize = null;
    _faultTimer?.cancel();
    _faultTimer = null;
    _ffWatchdog?.cancel();
    _ffWatchdog = null;
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    // 先同步 pause 再 dispose：`dispose()` 是异步收敛的（mpv 销毁要几帧），
    // 不等 pause 会有一小段「声音还在响」。
    try {
      player.pause();
    } catch (_) {}
    // ★ 段 1：`player.dispose()` 是**异步**收敛的（mpv 要停 demux / decode /
    //   vo 三条线程）。原来这里直接丢弃 Future，调用方 dispose 完就能立刻
    //   建下一个 Player —— 那正是崩溃窗口。现在登记进进程级闸门，
    //   下一次 `open()` 会先 `await PlaybackLifecycle.settle()` 等它收尾。
    try {
      // C1（2026-12-08 方案 A2）：退页/换会话时若这台的 open 还在飞，
      // 先有界等（≤300ms）再释放 —— 不再「无条件立即放」。
      final _PoolEntry? act = _active;
      if (act != null) {
        PlaybackLifecycle.trackDispose(_gatedDispose(act, who: 'session'),
            who: 'session');
      }
    } catch (e) {
      debugPrint('[lifecycle] track dispose failed: $e');
    }
    // S3：standby 也要一起收。先静音防「会话没了声音还响」，
    // dispose 同样登记进闸门（下一台实例的 open 会等 settle）。
    _warmLoop?.cancel();
    _warmLoop = null;
    final st = _standby;
    _standby = null;
    for (final retained in _retained.drain()) {
      PlaybackLifecycle.trackDispose(
          _gatedDispose(retained, who: 'feed.cache.session'), who: 'feed.cache.session');
    }
    if (st != null) {
      // 阶段 A：会话销毁时把在等预热的人叫醒（取消也是一种信号）。
      _warmSignal(st);
      try {
        st.backend.setVolume(0);
      } catch (_) {}
      try {
        PlaybackLifecycle.trackDispose(_gatedDispose(st, who: 'pool.session'),
            who: 'pool.session');
      } catch (_) {}
    }
    if (_ownsPositionOut) positionOut.dispose();    if (_ownsDurationOut) durationOut.dispose();
    if (_ownsErrorOut) errorOut.dispose();
    super.dispose();
  }
}

/// HLS master 一次解析的产物：真正有分片的地址 + 视频真实像素尺寸。
///
/// `#39` 第二层：`res` 是从 `#EXT-X-STREAM-INF:...RESOLUTION=WxH` 取的，
/// 是**起播前唯一**能拿到的真实分辨率；`null` 表示这源没写（或不是 master），
/// 调用方退回「渲染器尺寸 × dpr」并依赖首帧重建感知兜底。
@immutable
class _MasterInfo {
  const _MasterInfo(this.url, this.res);

  /// 给 mpv 的地址（已剥掉 master 那一跳）。
  final String url;

  /// 视频真实像素尺寸（`null` = 未知）。
  final Size? res;
}

/// S3 双播放器池里的一台实例（2026-11-30，对照沃TV TvboxNextPlayer）。
///
/// 活跃态与待机态共用：待机时 `play:false` 打开、静音、首帧解出停在原地；
/// 换台时把待机的扶正（见 `PlaybackSession._swapToStandby`）。
class _PoolEntry {
  _PoolEntry({required this.backend});

  /// 阶段 1（2026-12-02）：原来是 `Player` + `VideoController` 两个字段，
  /// 合并成一个内核。预热目标 / 首帧就绪标记仍在外面这层，池结构没动。
  final PlayBackend backend;

  /// 预热目标（伪协议 `hg://` 地址）与解析后的真实地址。
  String? warmUrl;
  String? warmReal;
  Duration warmStart = Duration.zero;

  /// 首帧已解码（静音停在原地）= 可以换台。
  bool warmReady = false;

  /// 阶段 A（2026-12-08）：预热就绪**信号**（`null` = 非 standby 实例）。
  ///
  /// 本轮**只发信号、不参与任何判据** —— `_swapToStandby` 仍然只看 `warmReady`，
  /// 行为与 1208 实测包一致。下一阶段才会有人 `await warmDone`。
  Completer<void>? warmCp;

  /// 就绪 future（供下一阶段 await；A 阶段只用于验证信号是否如期完成）。
  Future<void>? get warmDone => warmCp?.future;

  /// C1（2026-12-08 方案 A2）：**本实例自己的 `open()`** 是否还在飞。
  ///
  /// `null` / 已完成 = 没在飞。与 `PlaybackSession._openInFlight` 的区别：
  /// 那个是「整个会话有没有 open 在飞」，这个是「这台实例有没有」——
  /// 旧活跃换台、旧待机被顶掉时，两者会不一样，而 C1 只认后者。
  Completer<void>? openCp;

  bool get openInFlight => openCp != null && !openCp!.isCompleted;

  /// 有界等本实例的 `open()` 返回（**不是**等整条进程级串行链）。
  ///
  /// 抛错/超时一律吞：调用方（`_gatedDispose`）只关心「等过了多久」与
  /// 「还在不在飞」，超时后照旧释放就是旧行为。
  Future<void> awaitOpen(Duration limit) async {
    final Completer<void>? c = openCp;
    if (c == null || c.isCompleted) return;
    try {
      await c.future.timeout(limit);
    } on TimeoutException {
      // 有意沉默：留痕在 `_gatedDispose`。
    } catch (_) {}
  }
}




