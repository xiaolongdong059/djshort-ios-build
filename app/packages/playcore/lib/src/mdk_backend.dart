import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:fvp/mdk.dart' as mdk;

import 'play_backend.dart';
import 'mdk_offmain.dart';
// T78：`-8 (EosReached)` 的降级判据（纯函数，单测在 app/test/t78_eos_test.dart）。
import 'mdk_prepare.dart';
// T81：尺寸到位后补建纹理的有界重试（单测在 app/test/t81_texture_retry_test.dart）。
import 'mdk_texture_retry.dart';

/// MDK（fvp）实现。
///
/// **阶段 2（2026-12-02）：只写类，不接进 `PlaybackSession`。**
/// iOS 编译出来 new 的仍然是 `MpvBackend`；切换点是阶段 3。
///
/// ## 与 media_kit 实现的语义差异（都是实打实的，不是口味问题）
///
/// | 项 | media_kit | 本实现 |
/// |---|---|---|
/// | `volume` | 0..100 | fvp 是 **0..1**，这里做 `/100` 换算 |
/// | `position` | 流（内核主动推） | fvp 只有同步 getter ⇒ **100ms 轮询**喂流 |
/// | `error` | `stream.error` 一条流 | fvp 没有 error 流：只有 `prepare()` 负返回值 + `state→stopped` |
/// | `add/next` | playlist | fvp 只有 `setNext`（播完才切），见方法注释 |
/// | `setProperty` | mpv 属性名 | MDK 是**另一套命名空间**（`avformat.*`），见 [hasNativeProperties] |
/// T102：渲染面类型。
///
/// 为什么不用 fvp / `video_player_platform_interface` 的 `VideoViewType`：
/// playcore 没有直接依赖那个包（它只是 fvp 的传递依赖），直接用会让
/// `flutter analyze` 报 `depend_on_referenced_packages`；而这里只需要一个
/// 二值，自己定义免掉一次 pubspec / `pub get` 改动（纪律：不扩依赖）。
/// 语义与 fvp `video_player_mdk.dart:317/449` 的 `VideoViewType` 一一对应。
enum MdkViewType {
  /// Flutter `Texture(textureId:)` —— 历史行为，默认值，回滚即此处。
  textureView,

  /// 原生 `SurfaceView`（走 fvp 已经注册好的 `fvp/video-view` 平台视图）。
  platformView,
}

/// T105：删原生 player 之前，先等平台视图把 surface 摘掉。
/// playcore 不能反向 import app 的 ui_switches，故开关放这里；false = 回到 b164。
const bool kMdkSurfaceOrderGate = true;

/// T109：起播（`play()`）之前先等新实例的渲染面 attach 上。
///
/// 依据（T108 定性）：platformView 模式下黑窗 = 旧实例 surface 已 detach、
/// 新实例 surface 尚未 attach，而 `play()` 已经发出去
/// （`playback_session.dart:3330`）⇒ 帧落在没窗口的地方，`/mpv not rendered`
/// 涨到 130~198。红果 16:20~16:30 实测 18 次换剧、同时保持 1~3 块 SurfaceView
/// （`dumpsys SurfaceFlinger --list`），18/18 全程有画面：它换剧是「新的先挂好、
/// 旧的延后再收」，我们正好相反。
///
/// false = 不等（回到 T108 之前的行为，`play()` 立刻发）。
const bool kMdkSwapWaitSurface = true;


// ── T114（2026-12-12）：视图 key 去尺寸 + 容器 contain ──────────────

/// T114：平台视图的 key **不带视频尺寸**（镜像 app 层 `ui_switches.dart` 的
/// `kMdkViewKeyNoSize`；playcore 不能反向 import app，故在这里再声明一次，
/// 两边必须同值）。
///
/// 开 = key 只用 handle ⇒ 同一台实例上换源（含横↔竖）平台视图**原地不动**；
///      画幅交给内核 `setAspectRatio(keepAspectRatio)` 做 contain。
/// 关 = 逐字回到 T102 形态：key 带 `handle + w×h` + `Center + AspectRatio`。
const bool kMdkViewKeyNoSize = true;

/// T114：creationParams 的宽高策略。
///
/// - `true`  = 传 `0`：`FvpVideoView` 不调 `setFixedSize`，SurfaceView 跟随布局。
/// - `false` = 传**容器逻辑尺寸 × dpr**（默认，见 [MdkBackend._buildContainerSurface]）。
///
/// **为什么不选 0**：`0` 会被原样送进 `nativeSetSurface` →
/// `updateNativeSurface(surface, 0, 0)`，而 MDK 的
/// `setVideoSurfaceSize(0, 0)` 语义是 **destroy renderer**（`player.dart:685`
/// "Set video renderer size or destroy renderer"）——先拆再靠 `surfaceChanged`
/// 重建一次，正好是本轮要消掉的「面重建」。容器尺寸 × dpr 是施工单允许的
/// 回退值，且 `setFixedSize` 之后 `surfaceChanged` 基本变 no-op
/// （`FvpVideoView.java:43`），从根上不重建。
const bool kMdkSurfaceZeroSize = false;

class MdkBackend implements PlayBackend {
  /// [viewType] 只在 [buildSurface] 与 `_openInner` 的建纹理一步分流；
  /// 默认 [MdkViewType.textureView] ⇒ 与 T101 行为逐字一致。
  MdkBackend({this.viewType = MdkViewType.textureView}) {
    // 裸建 Player 绕过了 fvp 的 video_player 适配层，
    // 那条按平台取值的默认清单从未执行
    // （video_player_mdk.dart:196-221 建表，:397 只在 `_decoders != null` 时才下发），
    // /mpv 里只有 "creating video decoder: auto..." → FFmpeg。
    // 这一行补回清单。
    //
    // ★ T68 修正：清单**必须按平台取**，不能写死安卓那套。
    //   T44 在这里无条件写过 ['AMediaCodec','FFmpeg','dav1d']（= fvp 的 android
    //   默认表，video_player_mdk.dart:218）。AMediaCodec 在 iOS 上根本不存在，
    //   MDK 按列表顺序挑「第一个能用的」⇒ 直接落到 FFmpeg ⇒ **iOS 全程软解**，
    //   T66 在 /mpv 里看到的就是 `hwdec=FFmpeg`（安卓同一位置是 AMediaCodec）。
    //   iOS 的正确名字是 'VT'（= VideoToolbox），见 [videoDecodersForPlatform]。
    //
    // 语句只能放在构造体里：类体顶层不允许表达式语句。字段初始化先于构造体，
    // 所以这里 `_p` 已构造完成、且 `_bind()` 还没跑（早于任何 setMedia）。
    final List<String> decoders = videoDecodersForPlatform();
    if (decoders.isNotEmpty) _p.videoDecoders = decoders;
    _bind();
  }

  /// 渲染面类型（T102）。S4 的降级会把它从 [MdkViewType.platformView] 改回
  /// [MdkViewType.textureView]，所以不是 `final`。
  MdkViewType viewType;

  /// 视频解码器候选清单 —— **按平台取值**（T68）。
  ///
  /// 值照抄 fvp 0.40.0 自己的 `vd` 表（`video_player_mdk.dart:205-221`），
  /// 一个字都不改：iOS = `['VT','FFmpeg','dav1d']`（`:216`）、
  /// 安卓 = `['AMediaCodec','FFmpeg','dav1d']`（`:218`）。
  /// 我们绕开了 fvp 的适配层，只能自己把这张表的对应行搬过来。
  ///
  /// `'VT'` 就是 Apple 的 VideoToolbox：fvp 全仓用这个短名做 iOS 硬解，
  /// 本项目 iOS POC `app/lib/poc/mdk_poc_page.dart:253` 也是 `'VT'`，
  /// 且真机硬解验过（`docs/POC-MDK-iOS-硬解验证-20261202.md`）。
  /// 不用 `'VideoToolbox'` 长名 —— 那是类名，不是 MDK 的解码器名。
  ///
  /// 用 `defaultTargetPlatform` 而不是 `dart:io` 的 `Platform`：
  /// playcore 这个包还要能过 web 编译，`dart:io` 会让 web 构建直接断掉。
  ///
  /// **返回空表 = 不下发**（交给 MDK 自己选），用于 web 或本项目不上线的
  /// 平台：下发一个空 list 有把候选清空、反而播不了的风险，宁可不设。
  static List<String> videoDecodersForPlatform() {
    if (kIsWeb) return const <String>[];
    switch (defaultTargetPlatform) {
      case TargetPlatform.iOS:
        // 硬解优先；VT 失败自动退 FFmpeg 软解（这是 MDK 的挑选语义：
        // 按顺序试，第一个能用的胜出，不是「只许用这一个」）。
        return const ['VT', 'FFmpeg', 'dav1d'];
      case TargetPlatform.android:
        return const ['AMediaCodec', 'FFmpeg', 'dav1d'];
      case TargetPlatform.macOS:
        // 桌面端本项目不出包，但 macOS 与 iOS 同源，照 fvp 表给全。
        return const ['VT', 'hap', 'FFmpeg', 'dav1d'];
      case TargetPlatform.windows:
      case TargetPlatform.linux:
      case TargetPlatform.fuchsia:
        return const <String>[];
    }
  }

  /// 原生实例。
  ///
  /// T89 定稿（B 方案）**不换实例**：`-8` 由会话层清 `startAt` 后整段重跑一次
  /// `_open()` 来消化 —— 同一个 native 实例上 `setMedia + prepare(0) + updateTexture`
  /// 正是真机（b141）里 15.5s 那次 reopen 干净出画的路径。
  final mdk.Player _p = mdk.Player();

  // 2026-12-28：**别往 MDK 塞 fvp 内置的 `_kDefaultMdkKey`**。
  // 实测（2.1.22 b254）：把 fvp 0.40.0 的 key 用 `setGlobalOption('MDK_KEY', …)`
  // 设进去后，MDK 反而把二维码从「最后一帧」变成**整集常驻水印**（每帧中间
  // 一张大二维码）——那把 key 不认我们这套 0.41.0 的 SDK 本体。不设 key 时
  // 只在末帧贴一次。去掉二维码改在 UI 层用片尾静帧垫片盖住（见
  // `video_player_view.dart` 的 transitionFrame 叠层 `_atTail` 判断）。

  /// [_p] 的订阅集合（T89）。原来 [_bind] 里的 `listen` 返回值全丢了 ——
  /// 重开/销毁时会留下指向**已销毁实例**的回调，既是泄漏也是「对已 delete 的
  /// Player 取原生字段」那条 SIGSEGV 的入口。现在统一登记、[_unbind] 统一取消。
  final List<StreamSubscription<dynamic>> _subs = <StreamSubscription<dynamic>>[];

  bool _disposed = false;

  /// 原生实例是否已被释放（一次失败的 [open] 会提前释放它）。
  ///
  /// 为什么需要这个位：`_p` 是 `final`，一旦 `disposeAsync()` 过就不能再用。
  /// 失败后再调 [open] / [play] 之类，fvp 侧会撞到已销毁的 presenter
  /// （fvp #400：`Crash in VideoPresenter::setRenderCallback after failed
  /// prepare`，EXC_BAD_ACCESS）—— 与其 UB，不如抛一条能看懂的错误。
  bool _nativeReleased = false;

  /// 护栏判据：原生实例还能不能安全调用（2026-12-10，DJ-T13 改动五）。
  ///
  /// `_p` 是 `final`；fvp 在 `disposeAsync()` 里会
  /// `mdkPlayerAPI_delete(_pp)` 然后把 `_pp = nullptr`（`player.dart:196-198`）。
  /// 之后任何一次原生 getter/setter —— `position`、`mediaInfo`、`state=`、
  /// `setProperty`、`setActiveTracks`、`seek`、`snapshot` —— 都是**对已释放
  /// 对象解引用**，实测崩在 `mdk::abi::Player::state() const+44`（SIGSEGV，
  /// 状态位本身是 Dart 侧的 `_state` 字段，真正解引用的是它的 setter：
  /// `player.dart:355-361` → `setState` → native `Player::state()`）。
  bool get _safe => !_disposed && !_nativeReleased;

  /// 在飞的建纹理请求（fvp `Player.updateTexture()`），用于「删 player 前抽干」。
  ///
  /// 为什么需要这一笔（T130，2026-12-13 19:16 原生崩溃）：
  /// fvp-0.40.0 `player.dart:206-255` 的 `updateTexture()` 是「先拆后建」——
  /// 进门先 `await releaseTexture()`（平台通道，真异步），再
  /// `await _videoSize.future`（`:221`），最后 `createTexture(nativeHandle, …)`
  /// （`:227` / `:245`）。而 `disposeAsync()`（`:179-200`）在同一实例上
  /// `state = stopped` 之后**同步**走完 `mdkPlayerAPI_delete(_pp)` +
  /// `calloc.free(_pp)`，只把 `_pp` 置 null —— `nativeHandle` 读的是
  /// `_player.address`（`:23`），**不会跟着变 null**。
  /// 于是「删完 player 之后醒来的那条 `updateTexture`」会拿着**已释放的**
  /// `mdkPlayerAPI*` 发 `CreateRT`；原生侧
  /// `Java_..._nativeSetSurface`（`android/fvp_plugin.cpp:61-107`）拿它
  /// `make_shared<TexturePlayer>(player_handle)` 解引用，函数表全 0 ⇒ 跳 0。
  /// 现场 tombstone 与之逐条吻合：`pc 0` / `fault addr 0` /
  /// `nativeSetSurface+484` / `lr=+484` / `x2=1920 x3=1080`（CreateRT 的
  /// w/h）/ `x8` 指向一块全 0 的 scudo 块。
  Future<void>? _texInFlight;

  /// 打一道护栏：不可用就计数 + 打一行，**返回 false 让调用方原地返回**。
  ///
  /// 为什么不抛：这些入口（[play] / [pause] / [seek] / 各 getter）在会话层是
  /// 「尽力而为」的调用，抛出去会被包成 `player.ctl.err` 之类的假报错，把真正
  /// 的播放错误盖住。计数落在 `_evCats['guard.xxx']`，`/perf` 的 cats 直接看得到
  /// 哪一道被踩了多少次 —— **有痕，不算吞**。
  bool _guard(String who) {
    if (_safe) return true;
    _evCats['guard.$who'] = (_evCats['guard.$who'] ?? 0) + 1;
    debugPrint('[mdk] guard.$who skipped '
        '(disposed=$_disposed released=$_nativeReleased)');
    return false;
  }

  /// 会话侧已经认识的日志档位（`playback_session.dart:4300-4303` 只放行
  /// `error` / `warn` / `info` / `v`），MDK 的 debug 一律并到 `v`。
  static const String _lvError = 'error';
  static const String _lvWarn = 'warn';
  static const String _lvInfo = 'info';
  static const String _lvVerbose = 'v';

  // 位置轮询（fvp 没有 position 流）
  Timer? _posTimer;
  Duration _lastPos = Duration.zero;

  // 视频尺寸缓存只用于「变化时才推流」，**不用于渲染**
  // （渲染层必须在 build 里跟 textureId 一起取 textureSize，见 buildSurface）。
  Size? _lastSize;

  /// 渲染层订阅的尺寸（**不是** Stream）。
  ///
  /// 为什么不用 `FutureBuilder(future: _p.textureSize)`：那个 future 是
  /// `_videoSize.future`，每个 media 一个；一旦它先以 null 完成（建 surface 时
  /// 视频轨还没解出来），FutureBuilder 会**一直**拿着这个已完成的旧 future，
  /// 后面换了媒体也不会重订 —— 表现就是首页卡片永久黑屏，而播放页（widget 建得晚）
  /// 正常。2026-12-03 00:10 实测就是这个现象。
  final ValueNotifier<Size?> _surfaceSize = ValueNotifier<Size?>(null);

  /// 纹理 id 的**稳定代理**（T89）。
  ///
  /// UI 在 `build()` 里调 [buildSurface] 时会把这个 notifier 抓进
  /// `ValueListenableBuilder` —— 如果直接给 `_p.textureId`，[_p] 一换实例，
  /// 那个 builder 就永远盯着**旧实例**的 notifier（已随实例销毁），画面不再更新。
  /// 代理的生命周期跟着 backend，[bindings] 负责把它镜像到当前实例上。
  final ValueNotifier<int?> _texId = ValueNotifier<int?>(null);

  /// 当前挂在 `_p.textureId` 上的镜像回调（换实例前必须摘掉）。
  VoidCallback? _texIdListener;

  void _syncTexId() {
    final int? v = _p.textureId.value;
    if (_texId.value != v) _texId.value = v;
  }

  final _posCtrl = StreamController<Duration>.broadcast();
  final _durCtrl = StreamController<Duration>.broadcast();
  final _playingCtrl = StreamController<bool>.broadcast();
  final _bufferingCtrl = StreamController<bool>.broadcast();
  final _completedCtrl = StreamController<bool>.broadcast();
  final _errorCtrl = StreamController<String?>.broadcast();
  final _sizeCtrl = StreamController<Size?>.broadcast();

  /// T89：轨道就绪广播。**跟 backend 走、不跟 native 实例走** —— 原来那条是
  /// `_p.onMediaStatus.map(...)`，`-8` 换实例后旧订阅悬空，新实例的信号没人听。
  final _tracksReadyCtrl = StreamController<bool>.broadcast();

  /// T152：最近一次 mediaStatus 判出的「轨道已就绪」（与 [_pushTracksReady] 同一判据）。
  ///
  /// 为什么要留这一份标量：`_p.prepare()` 返回的 Future 只在 fvp 的原生
  /// `prepared` 回调（`player.dart:73-99` case 3）里 complete，**那个回调会丢**。
  /// T152 真机现场（`artifacts/t152/mx/E2K1_1.trace.txt`）：
  /// `player.open.call seq=1` → `firstframe.probe +344ms tracks-ready` →
  /// 12 秒内既没有 `mdk.texture.call` 也没有 `player.open.done`，
  /// 最后靠会话层的 `player.open.wd.reopen` 兜底。也就是说**媒体已经 loaded/prepared、
  /// 轨道都出来了，只是那个回调没到，`open()` 白等**。有这份标量就能当场放行。
  bool _tracksReadyNow = false;

  /// T78：「恢复点没兑现」通知（`prepare` 撞 -8 后退到片头重开）。
  /// 值是被放弃的起播毫秒；会话层收到后清掉 `startAt`，避免下次又 seek 到同一个洞。
  final _resumeMissedCtrl = StreamController<int>.broadcast();

  /// 主动 stop 的标志：`state == stopped` 未必是错误（dispose 也会），
  /// 只有「非主动」的 stopped 才当错误报。
  bool _selfStop = false;

  /// 诊断用：内核事件按 category 计数（`decoder.video` 一类的频率）。
  final Map<String, int> _evCats = {};

  /// 最近一次媒体状态是否处于 buffering/stalled（片尾兜底要用）。
  bool _lastBuffering = false;

  /// 我们**对外发过**的 playing 值（状态自愈要靠它判断「要不要再发一次 true」）。
  bool _lastPlaying = false;

  /// 片尾兜底的连续命中计数（见 [_checkEofFallback]）。
  int _stalledTicks = 0;

  /// 本次媒体是否已经发过「播完」信号（`MediaStatus.end` 或兜底都算）。
  bool _eofFired = false;

  /// 2026-12-27（b236 实测）：`MediaStatus.end`（356）点亮的时机是**读线程
  /// 把整份文件解码进缓冲**，不是「播完」—— 它到的时候播放位置离片尾还有
  /// 3.7~4.6 秒（ep1：`lastPos=116083 dur=120579 buf=3866ms`；ep7：123183/127501）。
  /// 以前一见到 end 位就发 completed，会话层立刻切下一集，每集尾被掐掉 4 秒多。
  /// 现在：end 位到、但位置还差一大截 ⇒ 只置 [_eofFired] 并记本标记，等位置
  /// 真追到片尾（轮询追平 / 卸载态 end 回来）才发 completed。
  bool _endDeferred = false;

  /// 本次媒体是否已发过 completed（`_completedCtrl` 只允许一次）。
  bool _completedEmitted = false;

  /// 押着 end 位期间上一次轮询到的位置（判断「位置是否还在前进」）。
  Duration _deferPrevPos = Duration.zero;

  /// 2026-12-30：位置已贴尾（dur-100ms 内）后、还在等 `PlaybackState.stopped`
  /// 的连续轮询数。`stopped` 正常在贴尾后 ~0.3s 到；超过 20 tick（2s）没来
  /// 就按播完兜底，不让画面永远停在最后一帧。
  int _nearStopTicks = 0;

  /// 发一次「播完」信号（一次媒体只发一次）。
  ///
  /// 2026-12-27：改前 end 位和兜底各直接 `_completedCtrl.add(true)`；现在 end 位
  /// 可能先被押成 [_endDeferred]，由轮询追平或卸载态 end 来兑现，需要一个统一
  /// 出口防重。
  void _emitCompleted(String why) {
    if (_completedEmitted || _completedCtrl.isClosed) return;
    _completedEmitted = true;
    _evCats['eof.emit'] = (_evCats['eof.emit'] ?? 0) + 1;
    _mdkTrace('mdk.completed.emit',
        'why=$why pos=${_lastPos.inMilliseconds} dur=$_durMs');
    _completedCtrl.add(true);
  }

  /// 用户主动暂停（区别于内核自己卡住）。状态自愈逻辑不能把用户暂停改回播放。
  bool _userPaused = false;

  /// 最后一次有效的媒体时长（毫秒）。EOF 之后 `mediaInfo` 会变 0，得留个底。
  int _durMs = 0;

  /// 音轨是否被主动关掉（预热播放器用）。
  bool _audioDisabled = false;

  /// 本次媒体是否已经做过「首帧清缓冲」。
  bool _firstSizeCleared = false;

  /// 本次媒体是否已经打过 DV 身份那一条（一条媒体只打一次）。改动四。
  bool _dvTraced = false;

  /// 本次 open 里 `updateTexture()` 的返回值（`null` = 还没走到那一步）。
  ///
  /// T81：补建判据要靠它区分「纹理没建 = 失败」和「纹理没建 = open 正在建」。
  /// [_openInner] 每次复位成 null，`updateTexture()` 返回后写入真值。
  int? _openTexRet;

  /// T81：「尺寸到位了但纹理没建」的补建器。
  ///
  /// 为什么要有它：`_openInner` 里那一次 `updateTexture()` 是**唯一**的建纹理
  /// 调用点（T80 §1.2），而 fvp 在 `_videoSize` 已以 null 完成时直接回 -1
  /// （`fvp-0.40.0/lib/src/player.dart:221-224`）—— 那一拍过去之后，
  /// 这条媒体就再没有任何东西会去建纹理，症状是「有声音、有剧名、画面区黑」。
  ///
  /// 重试状态机放在 [MdkTextureRetrier]（纯 Dart + 注入回调），这里只接线：
  /// 原生调用、纹理 id、存活判据、打点、成功通知。
  late final MdkTextureRetrier _tex = MdkTextureRetrier(
    // T130：走 [_createTexture]（同一条出口：`_safe` 护栏 + 在飞登记）。
    // 原来直连 `_p.updateTexture()`，`isDisposed()` 只在两次尝试之间判 ——
    // 一笔已经挂在 `_videoSize` 上的调用没法收回，删 player 之后醒来就是
    // `nativeSetSurface` 里跳 0 的那条（见 [_texInFlight]）。
    update: _createTexture,
    readId: () => _safe ? _texId.value : null,
    isDisposed: () => !_safe,
    trace: _mdkTrace,
    onReady: _notifySizeChanged,
  );

  /// 10 秒一次的 `mpv.stats` 等价打点（2026-12-10，DJ-T53 阶段一）。
  ///
  /// 为什么要后端自己起表：会话侧的 `_traceMpvStats()` 在 MDK 下**第一行就
  /// return**（`_mpv` 恒 null，`playback_session.dart:1885-1886`），本阶段
  /// 边界又不许改会话层 —— 所以周期由本类自己扛。
  /// 生命周期跟着「一次开口」走：`_openInner` 开表，`_releaseNative` / [dispose] 停表。
  Timer? _statsTimer;

  /// 最近一次 `decoder.video` 事件给的解码器名（`AMediaCodec` / `FFmpeg` / `dav1d`…）。
  ///
  /// 来源：MDK 的 MediaEvent 表 `{0,"decoder.video",DecoderName,stream}`，
  /// fvp 侧 `MediaEvent.detail` 就是那个 `DecoderName`（`mdk_backend.dart` 的
  /// `onEvent` 里取）。它**只**用来填 `hwdec=`；拿不到就出 `-`，不猜。
  String? _decoderName;

  /// 被关掉之前的音轨号（重开时按它恢复；关掉后 mediaInfo 查不到）。
  int? _audioTrackIndex;

  /// 最后一次读到的音量（fvp 量纲 0..1）。原生没了之后 getter 用这个值兜住
  /// —— 不能返回 0：`0` 在会话层是「静音」，会把用户的音量设置抹掉。
  double _volCache = 1.0;

  /// `-8` 已经交回会话层（`MdkEosRestart` 在飞）。带着这个标记失败时
  /// [open] 的 finally **不许** `_releaseNative()`：会话层要在这个实例上立刻
  /// 整段重开一次，实例被收掉的话下一次 open 会直接撞 `_safe` 护栏。
  bool _eosRestartPending = false;

  @override
  Map<String, int>? get eventStats => Map<String, int>.unmodifiable(_evCats);

  /// 开关音轨：关 = `setActiveTracks(audio, [])`；开 = 选回首条音轨。
  ///
  /// ⚠️ MDK 要求 `setMedia()` 之后再调，所以预热里必须在 open 完成之后调用。
  /// 拿不到音轨列表（还没 loaded）时直接返回，不报错。
  @override
  Future<void> setAudioEnabled(bool on) async {
    if (!_guard('audio')) return;
    if (!on) {
      // ⚠️ 必须在**关闭之前**把音轨号记下来：关掉之后 `mediaInfo.audio`
      // 在 MDK 上会变空，再想按「第一条」开回来就永远开不回来了
      // —— 1.0.40 实测「切剧后没声音」正是这个坑。
      final tracks = _p.mediaInfo.audio;
      if (tracks != null && tracks.isNotEmpty) {
        _audioTrackIndex = tracks.first.index;
      }
      _p.setActiveTracks(mdk.MediaType.audio, const <int>[]);
      _audioDisabled = true;
      _evCats['audio.off'] = (_evCats['audio.off'] ?? 0) + 1;
      return;
    }
    final int? id = _audioTrackIndex ??
        (_p.mediaInfo.audio?.isNotEmpty == true
            ? _p.mediaInfo.audio!.first.index
            : null);
    if (id == null) {
      // 没有音轨就是没有，不算失败；但要留下痕迹便于排查。
      _evCats['audio.no_track'] = (_evCats['audio.no_track'] ?? 0) + 1;
      return;
    }
    _p.setActiveTracks(mdk.MediaType.audio, <int>[id]);
    _audioDisabled = false;
    _evCats['audio.on'] = (_evCats['audio.on'] ?? 0) + 1;
  }

  /// 预热阶段是否已关掉音轨（切正时要补回来）。
  bool get audioDisabled => _audioDisabled;


  /// 状态机落 `stopped` 到底算不算错误（纯判据，供单测直接钉死）。
  ///
  /// **自然播完也会落 `stopped`** —— MDK 在片尾把 state 从 playing 推到
  /// stopped，和「加载失败」是同一个终态。原判据只有 `_selfStop` 一个豁免，
  /// 于是每一次正常播完都往会话层送一条 `mdk.state.stopped`，会话层按错误
  /// 处理（`errorOut = true` + 「播放失败」+ 86% 黑遮罩），直到下一集首帧
  /// 才撤 —— 就是 T73 查到的 G2/G3。
  ///
  /// 三条豁免（任一成立即**不是**错误）：
  ///   · `selfStop` —— 我们自己释放原生（[_releaseNative] 先置位再销毁），
  ///     销毁途中的 stopped 是收尾噪声；
  ///   · `eofFired` —— 这条媒体已经确认播到尾（`MediaStatus.end`，或
  ///     [_checkEofFallback] 的片尾兜底）。`_eofFired` 在 [_openInner] 里
  ///     每次开流复位、[seek] 回退时复位，所以不会污染下一集；
  ///   · 非 stopped —— 别的状态值本来就不报。
  ///
  /// ⚠️ 这层豁免**不**覆盖「stopped 早于 end 到达」的竞态（两条回调都是
  /// 原生 post 过来的，顺序由内核决定）；那条路交给会话层的
  /// `PlaybackSession.isBenignStop()`（片尾 60 秒内 / 已有伪 EOF 记账）。
  static bool isSpuriousStateStop({
    required bool stopped,
    required bool selfStop,
    required bool eofFired,
    bool replacing = false,
  }) {
    if (!stopped) return true;
    return selfStop || eofFired || replacing;
  }

  /// 挂接原生实例的事件（**可重入**，T89 换实例时会再调一次）。
  ///
  /// 重入前先 [_unbind] 把上一轮的订阅 / timer / 纹理监听全部拆掉 —— 否则
  /// 那些回调会继续指着**已销毁的实例**取原生字段，正是 [_safe] 注释里那条
  /// SIGSEGV 的入口。
  void _bind() {
    _unbind();
    _subs.add(_p.onStateChanged.listen((e) {
      if (_disposed) return;
      _lastPlaying = e.newValue == mdk.PlaybackState.playing;
      _playingCtrl.add(_lastPlaying);
      // `prepare()` 的注释：出错时 state 会落到 stopped。
      // 主动 dispose 不算，别把正常收尾报成错误。
      //
      // ★ T71：**自然播完同样落 stopped**，这不是错误。判据加 `_eofFired`
      // 豁免 —— 见 [isSpuriousStateStop] 的注释。
      // 2026-12-30（根治前探针，只加打点不改行为）：
      // 确认红果源自然播完时 MDK 到底会不会报 `PlaybackState.stopped`、
      // 它比 `MediaStatus.end`（读尾 356）/ deferred.reach 晚多少毫秒。
      // 打点在 isSpuriousStateStop 之前 —— 被 eofFired 豁免的那条路原来看不到。
      if (e.newValue == mdk.PlaybackState.stopped) {
        _mdkTrace('mdk.state.stopped',
            '$_mediaTag stopped eof=$_eofFired deferred=$_endDeferred '
            'replacing=$_replacing selfStop=$_selfStop '
            'emitted=$_completedEmitted pos=${_lastPos.inMilliseconds} '
            'dur=$_durMs');
      }
      if (!isSpuriousStateStop(
        stopped: e.newValue == mdk.PlaybackState.stopped,
        selfStop: _selfStop,
        eofFired: _eofFired,
        replacing: _replacing,
      )) {
        _mdkTrace('mdk.stop.unexpected', _mediaTag);
        _errorCtrl.add('mdk.state.stopped');
      } else if (_replacing && e.newValue == mdk.PlaybackState.stopped) {
        _mdkTrace('mdk.stop.replacing', _mediaTag);
      } else if (e.newValue == mdk.PlaybackState.stopped &&
          _eofFired &&
          !_selfStop) {
        // 2026-12-30 根治：**自然播完就落 stopped** —— 这才是「这集真播完了」
        // 的主信号。实测（红果源 4 集）：stopped 在画面播到 dur 前 37~46ms 才来
        // （比旧的 deferred.reach 晚 ~0.3s）。以前拿 MediaStatus.end / 位置推算
        // 当播完，每集尾巴被砍 0.2~0.3 秒；现在只在 stopped 这里发 completed。
        _mdkTrace('mdk.stopped.complete',
            '$_mediaTag pos=${_lastPos.inMilliseconds} dur=$_durMs');
        _emitCompleted('stopped');
      }
    }));

    _subs.add(_p.onMediaStatus.listen((e) {
      if (_disposed) return;
      final s = e.newValue;
      // T156 埋点（**只加不改**）：`completed` 流的唯一来源是这里的
      // `MediaStatus.end` 位。F14 现场（T156 §4）里 completed 落在续播起点上，
      // 而位置根本没动过 —— 先把「内核报 end 那一刻的原文」留下来：
      // 是 end 单独一位，还是 end 连同 stalled/buffering 一起？状态是什么？
      if (s.test(mdk.MediaStatus.end)) {
        // T166 埋点（**只加不改**）：end 那一刻的缓冲读数。
        // `buffered()` = 未解码缓冲的毫秒数；`bufferedTimeRanges()` = 区间端点(ms)。
        // 判据：区间末端 ≈ position ⇒「数据只到这儿」；覆盖到 dur 附近 ⇒
        // 「数据读完了、位置还卡着」—— 这两条路决定补丁往哪写。
        _mdkTrace('mdk.status.end',
            '$_mediaTag ${s.rawValue} [$s] old=${e.oldValue.rawValue} '
            'replacing=$_replacing eofFired=$_eofFired '
            'lastPos=${_lastPos.inMilliseconds} dur=$_durMs state=${_p.state} '
            'buf=${_bufTag()}');
      }
      _lastBuffering = s.test(mdk.MediaStatus.buffering) ||
          s.test(mdk.MediaStatus.stalled);
      _bufferingCtrl.add(_lastBuffering);
      // T159：**`+unloaded+end`（raw 65）不是「播完」**。
      //
      // 依据（docs/RESULTS/T158）：b211 里 `late-eos` 刚把错误态撤掉 46ms，
      // 这条 `MediaStatus(+unloaded+end)` 又发一次 completed → 会话层看 `errAt=-`
      // 又判 `completed.spurious` → 「播放失败」重新上屏。点灯的是卸载位，不是片尾。
      // 真片尾是 `+loaded+prepared+buffered+end`（340/356），它先到、已经发过一次；
      // 卸载态上报的 end 只是卸载的伴生位（`eofFired=true` 就是证据）。
      //
      // 2026-12-27 补充：`356` 点亮时位置往往还在片尾前 4 秒（只是读到了文件尾，
      // 见 [_endDeferred] 注释）⇒ 不立刻发 completed；真正播到末尾时内核才会
      // 报 `65`（实测 `lastPos=120533 dur=120579`），那种「押着的 end 等来了
      // 卸载态」的 65 正是播完信号，发 completed。
      if (!_replacing &&
          s.test(mdk.MediaStatus.end) &&
          !s.test(mdk.MediaStatus.unloaded)) {
        _eofFired = true;
        // 2026-12-30 根治：end 位（356）只是「读线程读到了文件尾」，**不再**
        // 直接发 completed（以前贴尾就发、早 0.2~0.3 秒；更早以前早 4 秒多）。
        // 一律押着，等 `PlaybackState.stopped`（mdk.stopped.complete）发主信号；
        // stopped 万一不来，由 `_checkEofFallback` 的兜底在贴尾 2s 后兑现。
        _endDeferred = true;
        _deferPrevPos = _lastPos;
        _nearStopTicks = 0;
        _mdkTrace('mdk.end.deferred',
            '$_mediaTag pos=${_lastPos.inMilliseconds} dur=$_durMs '
            'buf=${_bufTag()} → 等 stopped 发 completed');
      } else if (!_replacing && s.test(mdk.MediaStatus.end)) {
        // 卸载态 end（65）：和 PlaybackState.stopped 几乎同毫秒到（实测同毫秒）。
        // 2026-12-30：这里不再发 completed —— 主信号统一归 stopped；这里只留痕。
        // 真播完（押着 end 且位置贴尾）时 stopped 会在同毫秒接走；
        // T158 那种「续播 -8 假 EOF」前面 356 是假点灯，同样不该由 65 发完成。
        _mdkTrace('mdk.status.end.unloaded',
            '$_mediaTag ${s.rawValue} [$s] eofFired=$_eofFired deferred=$_endDeferred '
            'pos=${_lastPos.inMilliseconds} dur=$_durMs → 等 stopped');
      }
      // 尺寸/时长：配流完成、以及每次换尺寸都会走到这里
      if (s.test(mdk.MediaStatus.prepared) || s.test(mdk.MediaStatus.loaded)) {
        _emitSize();
        _traceDv('prepared');
        final d = _infoDuration();
        if (d > Duration.zero) {
          _durMs = d.inMilliseconds;
          _durCtrl.add(d);
        }
      }
      // T89：轨道就绪信号由这里统一推（原来是 `_p.onMediaStatus.map(...)`，
      // 换实例后那条 getter 会指着旧实例，会话侧的 `firstWhere` 直接悬空）。
      _pushTracksReady(s);
    }));

    _subs.add(_p.onEvent.listen((e) {
      if (_disposed) return;
      // 诊断：按 category 计数（见 eventStats 注释）
      _evCats[e.category] = (_evCats[e.category] ?? 0) + 1;
      if (e.category == 'render.video' && !_replacing) _renderObserved = true;
      if (const String.fromEnvironment('TRACE') == '1' &&
          _observedEvents.add('${e.category}|${e.detail}')) {
        // T166 埋点（**只加不改**）：原来只打 category，`detail`/`error` 全丢。
        // `error` 对 reader.buffering 是进度(0~100)，其它 category 是错误码 ——
        // 不判，只照录；`detail` 里可能有换行，压成一行并截到 120 字符。
        final d = e.detail.replaceAll('\n', ' ').replaceAll('\r', ' ');
        _mdkTrace('mdk.event',
            '$_mediaTag category=${e.category} err=${e.error} '
            'detail=${d.length > 120 ? d.substring(0, 120) : d}');
      }
      // T53 阶段一：`decoder.video` 的 detail = 解码器组件名，存下来给
      // `mpv.stats` 的 `hwdec=` 用（等价 mpv 的 `hwdec-current`，只是没有
      // `-copy` 那一维 —— MDK 不区分 0-copy / copy，如实只给组件名）。
      if (e.category == 'decoder.video' && e.detail.isNotEmpty) {
        _decoderName = e.detail;
      }
      // `e.error` **不是错误码**：fvp 原文注释是
      //   `progress value [0, 100] if category is "reader.buffering"`
      // 所以绝不能 `if (e.error != 0) → error`，那会把缓冲进度当成报错。
      if (e.category == 'decoder.video') {
        _emitSize();
      }
    }));

    // 位置轮询：100ms。fvp 只有同步 getter（`player.position`，单位 ms），
    // 没有流。100ms 与 media_kit 的推送节奏接近，单次 FFI 调用成本极低。
    _posTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      // 护栏（改动五）：原生实例没了就**停表**，既不空转也不再碰原生。
      // 一次失败的 `open()` 会先 `_releaseNative()`（`_disposed` 仍是 false），
      // 这条 100ms 定时器原来只判 `_disposed`，于是继续对已 delete 的
      // Player 取 `position` —— 就是 SIGSEGV 那条路。
      if (!_safe) {
        _posTimer?.cancel();
        _posTimer = null;
        return;
      }
      if (_replacing) return;
      final p = Duration(milliseconds: _p.position);
      if (!_feedReady.value && _coverGeneration == _mediaGeneration &&
          _lastPlaying && (_p.textureId.value ?? -1) >= 0 &&
          (_renderObserved || (_coverWait.elapsedMilliseconds >= 1500 &&
              p > _lastPos && _firstSizeCleared))) {
        _coverWait.stop();
        _feedReady.value = true;
        _mdkTrace('mdk.cover.hide', '$_mediaTag render=$_renderObserved pos=${p.inMilliseconds}');
      }
      if (p != _lastPos) {
        _resyncIfAdvancing(p);
        _lastPos = p;
        if (!_posCtrl.isClosed) _posCtrl.add(p);
      }
      _checkEofFallback(p);
    });

    // T89：把当前实例的 `textureId` 镜像到稳定代理 [_texId] 上。
    _texIdListener = _syncTexId;
    _p.textureId.addListener(_texIdListener!);
    _syncTexId();
  }

  /// 拆掉与当前实例的所有接线（T89，换实例前必调）。
  ///
  /// 顺序有讲究：**先断回调再销毁实例**。反过来的话 `disposeAsync()` 途中会
  /// 收到 `stopped` / `end`，被当成播放错误报给会话层（见 [_releaseNative] 注释）。
  void _unbind() {
    for (final StreamSubscription<dynamic> s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    final VoidCallback? l = _texIdListener;
    if (l != null) {
      _p.textureId.removeListener(l);
      _texIdListener = null;
    }
    _posTimer?.cancel();
    _posTimer = null;
  }

  /// 轨道就绪判据（与改造前 `_p.onMediaStatus.map(...)` 里的那份**逐字等价**）。
  void _pushTracksReady(mdk.MediaStatus s) {
    bool ready = false;
    if (s.test(mdk.MediaStatus.loaded) || s.test(mdk.MediaStatus.prepared)) {
      // 护栏（改动五）：`mediaInfo` 是原生调用，实例已释放时别再碰。
      if (_safe) {
        final mdk.MediaInfo info = _p.mediaInfo;
        ready = (info.video?.isNotEmpty ?? false) ||
            (info.audio?.isNotEmpty ?? false);
      }
    }
    if (!_tracksReadyCtrl.isClosed) _tracksReadyCtrl.add(ready);
    _tracksReadyNow = ready;
  }

  /// 状态自愈：位置在推进 = 真的在播。
  ///
  /// 2026-12-03 实测（1.0.36）：播到中途后 `/player` 变成
  /// `playing=false buffering=true stalled=true`，可 `pos` 每次采样都在涨
  /// （188→192→196s）—— 内核状态位和事实脱节，UI 于是长期挂在「缓冲中」。
  /// 事件走 ReceivePort 回传，偶发丢一条就会留下这种脏状态。
  /// 位置前进是**行为证据**，比状态位可信：据此把状态拉回来。
  void _resyncIfAdvancing(Duration p) {
    if (p <= _lastPos) return;
    if (_lastBuffering) {
      _lastBuffering = false;
      if (!_bufferingCtrl.isClosed) _bufferingCtrl.add(false);
    }
    // 2026-12-03 修正：原来还加了 `_p.state != playing` 这个前提，结果
    // 内核缓存态本来就是 playing、只有我们**对外发的** playing=false 卡住，
    // 于是自愈一次都不触发（真机复现：切集后 playing=false 挂了 11 秒）。
    // 判据改成「位置在涨 且 我们没发过 true 且 不是用户暂停」。
    if (!_userPaused && !_lastPlaying) {
      if (!_guard('resync')) return;
      _p.state = mdk.PlaybackState.playing;
      _lastPlaying = true;
      if (!_playingCtrl.isClosed) _playingCtrl.add(true);
      _evCats['state.resync'] = (_evCats['state.resync'] ?? 0) + 1;
    }
  }

  /// ★ 2026-12-03：MDK 的片尾兜底。
  ///
  /// 真机实测（11:33，1.0.35）：播到片尾后 `/player` 是
  ///   `pos=106600 dur=106645 playing=false buffering=true stalled=true`
  /// 而 `player.episode.completed` **一次都没触发**（上一集正常触发过，是间歇的）。
  /// 原因：本后端的完成信号只认 `MediaStatus.end`，MDK 到片尾报的却是
  /// `stalled`（等一份永远不会来的数据）。上层等的是 completed，于是画面冻在
  /// 最后一帧、转圈、连 seek 都不响应。
  ///
  /// 判据（三条同时成立，避免误伤）：
  ///   ① 距结尾 300ms 以内；② 不在播放；③ **正在缓冲**（用户手动暂停时
  ///   buffering 是 false，不会误判成播完）。
  /// 连续 6 个轮询点（≈600ms）都成立才认，一次媒体只发一次。
  ///
  /// 2026-12-27：end 位（356）不一定是「播完」—— 读到文件尾时位置往往还差
  /// 约 4 秒（见 [_endDeferred]）。押着之后由这里兑现：位置追到片尾发 completed；
  /// 位置长时间不前进也发（真片尾卡住 / 续播 -8 那类假 EOF），交会话层去判。
  void _checkEofFallback(Duration p) {
    // 护栏（改动五）：`_p.mediaInfo` 是原生调用，实例已释放时直接返回。
    if (!_safe) return;
    // ⚠️ 不能只信 `_p.mediaInfo.duration`：1.0.36 真机复测（12:24）片尾仍卡，
    // 同一时刻上层打点是 `dur=0` —— 内核在 EOF 之后会把 mediaInfo 清掉。
    // 所以用「最后一次有效时长」兜住（`_durMs` 由 open/状态回调写入）。
    final int live = _p.mediaInfo.duration;
    final int durMs = live > 1000 ? live : _durMs;
    if (durMs <= 1000 || _completedEmitted || (_eofFired && !_endDeferred)) {
      _stalledTicks = 0;
      _nearStopTicks = 0;
      return;
    }
    // 2026-12-27：end 位到了但被押着（读到尾 ≠ 播完）——
    //   · 位置追到片尾 300ms 内 ⇒ 真播完了；
    //   · 位置连续 6 个轮询点（600ms）不前进 ⇒ 要么片尾卡住（真播完），
    //     要么是续播 -8 那类假 EOF（离片尾还远）—— 两种都发 completed，
    //     「播完 / 伪 EOF 要重开」的官司交给会话层原有的判据去打。
    if (_endDeferred) {
      // 2026-12-30 根治后：正常完播由 `PlaybackState.stopped` 发 completed
      // （实测贴尾后 ~0.3s 到、位置只差 37~46ms）。这里只剩兜底：
      //   ① 位置到 dur-100ms 内，连续 20 tick（2s）还等不到 stopped → 发；
      //   ② 位置连续 30 tick（3s）不前进（真卡死 / 假 EOF）→ 发（交会话层判）。
      // 原来的「到 dur-300ms 就发」已删 —— 那正是每集被砍 0.25s 的出处。
      if (p.inMilliseconds >= durMs - 100) {
        if (++_nearStopTicks >= 20) {
          _emitCompleted('deferred.nostop');
          return;
        }
      } else {
        _nearStopTicks = 0;
      }
      final bool advanced = p != _deferPrevPos;
      _deferPrevPos = p;
      if (advanced || _userPaused) {
        _stalledTicks = 0;
        return;
      }
      if (++_stalledTicks < 30) return;
      _emitCompleted(
          p.inMilliseconds >= durMs - 2000 ? 'deferred.stuck' : 'deferred.fake');
      return;
    }
    final bool nearEnd = p.inMilliseconds >= durMs - 300;
    // ⚠️ 也不能只靠缓冲位：1.0.36 那次除 `stalled` 外还有 `state=paused`
    // 与 `playing=false`，而缓冲位在别的路径上可能已经被清掉。
    // 改成「到尾巴 + 没在播 + 不是用户按的暂停」，三条就够，别再叠缓冲位。
    final bool stuckAtEnd = nearEnd && !playing && !_userPaused;
    if (!stuckAtEnd) {
      _stalledTicks = 0;
      return;
    }
    if (++_stalledTicks < 6) return;
    _eofFired = true;
    // 打进 /perf 的 cats 里，出包后能直接看到兜底有没有生效（debugPrint 读不到）。
    _evCats['eof.fallback'] = (_evCats['eof.fallback'] ?? 0) + 1;
    debugPrint('[mdk] eof.fallback pos=${p.inMilliseconds} dur=$durMs');
    _emitCompleted('fallback');
  }

  // ── 打开 / 控制 ────────────────────────────────────────────

  /// 打开媒体。**失败时先释放原生实例再抛异常**（fvp #400）。
  ///
  /// 为什么包一层 [_openInner]：释放必须发生在失败之后、异常交给调用方之前。
  /// 用 `finally` 是为了兜住「任何一步抛」（`avformat.*` 属性写入、
  /// `setMedia` 的 isolate 回退、`updateTexture` 都可能抛），而不是只在
  /// `prepare` 返回负值那一处手写 dispose —— 那会漏掉其余失败路径。
  @override
  Future<void> open(
    String url, {
    Duration? start,
    Map<String, String>? headers,
    bool play = false,
  }) async {
    if (!_safe) {
      // 护栏（改动五）：原来只挡 `_nativeReleased`，已 dispose 的实例照样能
      // 走进来对已 delete 的 Player 做 `media =` / `prepare()`。
      throw StateError(
          'MDK 原生实例已释放（released=$_nativeReleased disposed=$_disposed），'
          '必须重建 backend 实例');
    }
    bool ok = false;
    try {
      await _openInner(url, start: start, headers: headers, play: play);
      ok = true;
    } finally {
      _replacing = false;
      if (!ok) {
        // T89：`-8` 交回会话层时实例是好的，别收 —— 收掉之后会话层那次
        // 「整段重开」会先撞 `_safe` 护栏（必须重建 backend），多剥一层。
        if (_eosRestartPending) {
          _eosRestartPending = false;
          _mdkTrace('mdk.prepare.eos.keepalive', 'native kept for reopen');
        } else {
          await _releaseNative();
        }
      }
    }
  }

  /// 把一组 HTTP 头落到 MDK 的 `avio.headers` 上（`Key: value\r\n` 形式）。
  ///
  /// 为什么单独一个函数：[open] 与 [add] 必须走**同一条**序列化路径 ——
  /// 两份拷贝迟早漂移，而丢一个头（`x-cdn-auth` / UA）的症状是 403 或
  /// 「服务端认不出播放器」，不是「能不能播」。
  ///
  /// 空 / null = **显式清空**：不清的话上一集的头会残留到下一路，服务端按旧
  /// 鉴权值判定，症状同样是 403。
  void _applyHeaders(Map<String, String>? headers) {
    if (headers == null || headers.isEmpty) {
      _p.setProperty('avio.headers', '');
      return;
    }
    final sb = StringBuffer();
    headers.forEach((k, v) => sb.write('$k: $v\r\n'));
    _p.setProperty('avio.headers', sb.toString());
  }

  /// 收掉原生实例：**先停状态机，再销毁**。
  ///
  /// 反过来会在销毁途中收到 `onStateChanged(stopped)`，走到
  /// `_errorCtrl.add('mdk.state.stopped')` 把正常收尾报成错误。
  /// 幂等：重复调用只生效一次。
  Future<void> _releaseNative() async {
    if (_nativeReleased) return;
    _nativeReleased = true;
    _selfStop = true;
    // 护栏（改动五）：原生要先没了，100ms 轮询就没必要继续跑（它每次都在
    // 读原生 `position`）。先停表，再销毁。
    _posTimer?.cancel();
    _posTimer = null;
    _statsTimer?.cancel();
    _statsTimer = null;
    // T89：订阅也要断 —— 否则回调继续指着已销毁的实例。
    _unbind();
    if (!_disposed) {
      try {
        _p.state = mdk.PlaybackState.stopped;
      } catch (_) {}
    }
    try {
      await _disposePlayer();
    } catch (_) {}
  }

  /// T105：所有删 player 的路径都从这里走，保证「surface 先摘、player 后删」。
  ///
  /// T130 追加第二条前置：**在飞的建纹理请求先抽干**。删 player 和
  /// `updateTexture()` 抢跑就是 19:16 那条 `nativeSetSurface+484` 跳 0 的崩溃
  /// （见 [_texInFlight] 的注释）。有界等，超时照删并留痕 `mdk.tex.drain`。
  Future<void> _disposePlayer() async {
    if (kMdkSurfaceOrderGate) {
      await _awaitSurfaceDetached();
    }
    await _drainTextureOp();
    await _p.disposeAsync();
    _mdkTrace('mdk.disposed', _mediaTag);
  }

  /// 等在建的那一笔纹理请求落地（有界 400ms）。
  ///
  /// 为什么等它而不是直接删：`updateTexture()` 醒来后必打一次 `CreateRT`，
  /// 而 `nativeSetSurface` 只看 `player_handle` 非 0 就往里走 —— 那个值在
  /// `disposeAsync()` 之后仍然是旧的指针。所以「删」必须排在「建完/放弃」之后。
  ///
  /// 400ms 的来由：这一笔真正等的是平台通道回包（`ReleaseRT`）或
  /// `_videoSize` 完成，两者都是毫秒级；真挂死（`_videoSize` 永不完成）
  /// 时不许把释放无限期拖住 —— 那种情况下 `disposeAsync()` 里
  /// `state = stopped` 会把 `_videoSize` 以 null 完成，挂住的那条醒来只会
  /// `return -1`，不会再发 `CreateRT`。
  Future<void> _drainTextureOp() async {
    final Future<void>? op = _texInFlight;
    if (op == null) return;
    final Stopwatch sw = Stopwatch()..start();
    String result = 'done';
    try {
      await op.timeout(const Duration(milliseconds: 400));
    } catch (_) {
      result = 'timeout-or-error';
    }
    _mdkTrace('mdk.tex.drain',
        '$_mediaTag result=$result wait=${sw.elapsedMilliseconds}ms');
  }

  /// 建纹理的**唯一**出口（T130）。
  ///
  /// 三个职责，缺一就是留一条跳 0 的路：
  /// 1. 原生已释放（`_nativeReleased` / `_disposed`）⇒ **一次都不打原生**，
  ///    记 `guard.texture` + 一条 `mdk.tex.skip.released`；
  /// 2. 打 `mdk.tex.op.begin/end`，把 backend / gen / handle / 纹理 id 一次写全
  ///    —— 出问题时光凭这三条就能对上「哪个播放器、哪一代媒体、哪张纹理」；
  /// 3. 把这一笔挂到 [_texInFlight]，供 [_drainTextureOp] 在删 player 前抽干。
  Future<int> _createTexture() async {
    if (!_safe) {
      _evCats['guard.texture'] = (_evCats['guard.texture'] ?? 0) + 1;
      _mdkTrace('mdk.tex.skip.released',
          '$_mediaTag why=player-released disposed=$_disposed '
          'released=$_nativeReleased');
      return kMdkTextureFailed;
    }
    final int handle = _p.nativeHandle;
    _mdkTrace('mdk.tex.op.begin', '$_mediaTag handle=$handle');
    final Future<int> op = _p.updateTexture();
    // 只留「落地」这一位，别把 op 自己的错误再抛一次（调用方按返回码判）。
    _texInFlight = op.then<void>((_) {}, onError: (Object _) {});
    bool timedOut = false;
    try {
      // T150（F26 的落点）：`updateTexture()` 内部 `await _videoSize.future`
      //（fvp-0.40.0 `player.dart:206-255`）。「有轨道、但尺寸那一拍没报上来」时
      // 那一笔永远不完成 ⇒ `_openInner` 卡死在这里，`open()` 的 Future 也就永远
      // 不返回。真机现场（T148）：`/trace` 只有 `player.open.call seq=1` +
      // `firstframe.probe … tracks-ready`，没有 `player.open.done`、没有首帧、
      // 没有任何错误，界面停在「正在定位到 00:04…」转圈 30 秒以上。
      // 这里给一个上限：超时按「纹理没建」返回，让 open 走完 —— 后面的首帧
      // 看门狗（挂在 open.done 之后）才有机会武装并接手。
      final int ret = await op.timeout(
        const Duration(milliseconds: _texWdMs),
        onTimeout: () {
          timedOut = true;
          _mdkTrace('mdk.tex.op.timeout',
              '$_mediaTag handle=$handle ${_texWdMs}ms no-size-or-no-tex');
          return kMdkTextureFailed;
        },
      );
      if (ret >= 0 || timedOut) return ret;
      // ── 2026-12-31：-1 = fvp 那个 `_videoSize` Completer 已经以 null 完成（死了）。
      // 此时再调多少次 `updateTexture()` 都是 -1（T81 补建器重试 3 次全 -1 → giveup），
      // 所以这里绕开它，直接用 mediaInfo 的尺寸走平台通道建纹理。
      // 现场与机理见 [_createTextureWithoutCompleter] 的注释。
      return await _createTextureWithoutCompleter();
    } finally {
      _texInFlight = null;
      // 这里**不许**碰 `_p`：这一笔落地时 player 可能已经被别的路径删掉了。
      _mdkTrace('mdk.tex.op.end', '$_mediaTag handle=$handle');
    }
  }

  /// fvp 原生纹理通道（iOS `FvpPlugin.mm` / Android 同名实现：`CreateRT`、`ReleaseRT`）。
  ///
  /// 不走 `FvpPlatform.instance`：`package:fvp/fvp.dart` 没导出它，只能碰
  /// `package:fvp/src/...`（implementation_imports）。参数名与 fvp 自己的
  /// `MethodChannelFvp.createTexture` 逐字一致：player / width / height / tunnel。
  static const MethodChannel _fvpTexChannel = MethodChannel('fvp');

  /// 绕开 fvp 已死的 `_videoSize`，直接用 mediaInfo 的尺寸建一张纹理。
  ///
  /// ## 病根（fvp-0.40.0 `lib/src/player.dart`）
  ///
  /// - `updateTexture()` 的关键一步是 `final size = await _videoSize.future;`
  ///   —— 拿到 null 就 `return -1`（`:221-224`）；
  /// - `_videoSize` 是一个**每个 media 一个**的 Completer，它能以 null 完成的
  ///   路径全在 `onMediaStatus` 里（`:146-166`）：
  ///     · `loading → invalid|stalled`（流式加载被网络卡了一下就是这条）；
  ///     · `loaded → !loaded`；
  /// - 一旦以 null 完成，`_setVideoSize()` 第一句 `if (_videoSize.isCompleted) return;`
  ///   （`:909-912`）—— **这一条 media 再也不会被复活**，之后每次 `updateTexture()`
  ///   都立刻回 -1。
  ///
  /// ## 为什么本项目的路更容易踩
  ///
  /// fvp 自己给新 media 重发一个 Completer 的地方只有 `media=` setter
  /// （`:294-300`，`_media != value` 时重建）；而我们的 `setMedia` 走
  /// [setMediaOffMain]（隔离 isolate 里直接 FFI 调原生），**绕过了那个 setter**
  /// —— 换集/重开时不会有「新 Completer」。于是弱网下新一集在 loading 里撞一次
  /// `stalled`，这一集的纹理就永远建不出来（有声音、没有画面）。
  ///
  /// ## 现场（artifacts/ios-test-20261231/stuck，2026-12-31 16:17）
  ///
  /// ```
  /// 1331479ms mdk.prepare.native.late backend=289620602 gen=2 start=0 r=0 +822ms
  /// 1331479ms mdk.texture.call start=0 size=Instance of 'Size'
  /// 1331481ms mdk.texture.ret ret=-1 id=null size=Instance of 'Size'   ← 2ms 就回 -1
  /// 1331482ms mdk.size.emit backend=289620602 gen=2 w=1920 h=1080 texId=null
  /// 1331482ms mdk.texture.ensure ret=-1 id=null   （×4 次）
  /// 1332386ms mdk.texture.giveup retries=4 last=-1
  /// ```
  /// prepare 成功、mediaInfo 已经有 1920×1080，可 updateTexture 还是 -1 ⇒ 只能是
  /// `_videoSize` 已死（不是挂住：2ms 就返回了）。
  ///
  /// ## 兜底做法
  ///
  /// 尺寸从 [\_sizeFromInfo]（mediaInfo，与 `_emitSize` 同一个来源）取，直接调
  /// 平台通道 `CreateRT` —— 这正是 fvp `updateTexture()` 在 `:245-251` 干的事
  /// （iOS 端 `TexturePlayer` 会自己绑 renderAPI / surface / callback），只是不
  /// 经过那个已死的 Completer；拿到 id 后写回 `_p.textureId`（`_texId` 镜像 +
  /// `Texture(textureId:)` 重建都靠它）。
  Future<int> _createTextureWithoutCompleter() async {
    final int gen0 = _mediaGeneration;
    final Size? s = _sizeFromInfo();
    if (s == null || s.width <= 0 || s.height <= 0) return kMdkTextureFailed;
    final int w = s.width.round();
    final int h = s.height.round();
    final int handle = _p.nativeHandle;
    try {
      final Object? raw = await _fvpTexChannel.invokeMethod<Object?>(
          'CreateRT', <String, dynamic>{
        'player': handle,
        'width': w,
        'height': h,
        'tunnel': false, // 与 fvp updateTexture() 的 tunnel ?? false 一致
      });
      final int id = raw is int ? raw : -1;
      if (id < 0) {
        _mdkTrace('mdk.texture.direct.err', '$_mediaTag size=${w}x$h ret=$raw');
        return kMdkTextureFailed;
      }
      // 建好这段时间里换了媒体 / 实例被释放 ⇒ 立刻还回去，不留孤儿纹理。
      if (_disposed || !_safe || _mediaGeneration != gen0) {
        try {
          await _fvpTexChannel.invokeMethod<void>(
              'ReleaseRT', <String, dynamic>{'player': handle, 'texture': id});
        } catch (_) {}
        _mdkTrace('mdk.texture.direct.stale',
            '$_mediaTag size=${w}x$h id=$id gen0=$gen0 gen=$_mediaGeneration');
        return kMdkTextureFailed;
      }
      _p.textureId.value = id;
      _mdkTrace(
          'mdk.texture.direct', '$_mediaTag size=${w}x$h id=$id (bypass dead _videoSize)');
      return id;
    } catch (e) {
      _mdkTrace('mdk.texture.direct.err', '$_mediaTag size=${w}x$h e=$e');
      return kMdkTextureFailed;
    }
  }

  /// 建纹理这一步的上限（毫秒）。`--dart-define=TEX_WD_MS=800` 可受控复现。
  static const int _texWdMs = int.fromEnvironment('TEX_WD_MS', defaultValue: 4000);

  /// T152：`_p.prepare()` 的「旁证放行」上限（毫秒）。
  ///
  /// `--dart-define=PREPARE_WD_MS=800` 可受控复现这条链。
  /// 取 9000 而不是 12000：会话层那层 open 看门狗是 12 s，这里必须**先**有结论，
  /// 否则又是「两层赛跑、外层先到」，白丢一次本来能自己走完的 open。
  static const int _prepareWdMs =
      int.fromEnvironment('PREPARE_WD_MS', defaultValue: 9000);

  /// [_prepareBounded] 里「旁证也没有、原生也没回」的哨兵码（不会与 MDK 的
  /// 0 / -1 / -4 / -8 / -10 撞），只在本函数内部用，出门前就变成 TimeoutException。
  static const int _kPrepareWd = -99;

  /// T155：旁证放行的**宽限期**（毫秒）。
  ///
  /// b206 真机 4 轮起播实测：`mdk.prepare.sidecar` 每次 open 都命中（124–725ms），
  /// 说明正常路径上原生回调（~150–400ms）经常比旁证晚 ⇒ 真实返回码（尤其 `-8`）
  /// 被 -1 顶掉，T78/T89 那条「-8 整段重开」形同虚设。
  /// 所以宽限期内一律先等原生，过了宽限期原生还没回才用旁证。
  /// `--dart-define=PREPARE_GRACE_MS=0` 可回到 b206 的「谁先到算谁的」行为。
  static const int _prepareGraceMs =
      int.fromEnvironment('PREPARE_GRACE_MS', defaultValue: 900);

  /// T152：给 `_p.prepare()` 加一条「旁证」旁路，**不让 open 白等丢回调**。
  ///
  /// 病根（fvp-0.40.0 `player.dart:438-456`）：`prepare()` 返回的 `_prepared.future`
  /// **只**在原生回调 type=3 里 `complete`（`player.dart:73-99`）。那个回调丢了，
  /// 这个 Future 就永远不完成 —— `_openInner` 卡在 prepare 这一句，
  /// `open()` 也就永远不返回，界面无限转圈。
  ///
  /// 旁证：同一条 ReceivePort 上的 mediaStatus 事件是照到的，`_pushTracksReady`
  /// 已经据此判出「loaded/prepared 且有轨道」。T152 真机现场就是这个形态：
  /// `/trace` 有 `firstframe.probe +344ms tracks-ready`，却再没有 `mdk.texture.call`。
  /// 媒体其实已经加载好了 —— 所以这里让两条路赛跑：
  ///
  ///   · 原生回调先到 ⇒ 用它的**真实返回码**（`-8` EOS 语义原样保留，一个字不改）；
  ///   · 「轨道已就绪」旁证先到 ⇒ 按 `-1`（已加载/加载中，不算失败）放行，
  ///     让 `open()` 继续走建纹理 + 首帧判定，把流程还给正常路径；
  ///   · 两条都没有 ⇒ 到 [_prepareWdMs] 抛 `TimeoutException`，交给会话层已有的
  ///     「open 超时 → 静默重开」那条路（行为与改之前一致，只是更早、更确定）。
  ///
  /// 为什么用轮询而不是 `_tracksReadyCtrl.stream.firstWhere`：那是 broadcast 流、
  /// 不重放，订阅时机差一拍就永远等不到；标量没有这个问题。
  Future<int> _prepareBounded(int ms) async {
    final Stopwatch swPrep = Stopwatch()..start();
    // 2026-12-27 ANR 探针：`_p.prepare()` 是同步 FFI 调用（可能阻塞主线程），
    // 前后各一条 trace，卡死时一眼看出是不是它。
    _mdkTrace('mdk.prepare.begin', '$_mediaTag start=$ms');
    final Future<int> native = _p.prepare(position: ms);
    _mdkTrace('mdk.prepare.ret', '$_mediaTag start=$ms');
    // T156 埋点（**只读**）：旁证赢了以后，原生回调到底还回不回、回什么。
    // （T158 那条「迟到 -8 → resumeMissed」的兜底已按 T171 撤掉：根因是全局钥匙
    //  覆盖（T168/T169），这条兜底治的不是它，现场 0 触发。）
    unawaited(native.then((int code) {
      _mdkTrace('mdk.prepare.native.late',
          '$_mediaTag start=$ms r=$code +${swPrep.elapsedMilliseconds}ms '
          'afterGrace=${swPrep.elapsedMilliseconds >= _prepareGraceMs}');
    }, onError: (Object e, StackTrace st) {
      _mdkTrace('mdk.prepare.native.err',
          '$_mediaTag start=$ms e=$e +${swPrep.elapsedMilliseconds}ms');
    }));
    final int r = await prepareWithSidecar(
      native: native,
      tracksReady: () => _tracksReadyNow,
      wdMs: _prepareWdMs,
      pollMs: 120,
      sentinel: _kPrepareWd,
      graceMs: _prepareGraceMs,
      onSidecar: (int el) {
        _mdkTrace('mdk.prepare.sidecar',
            '$_mediaTag ${el}ms tracks-ready native-callback-missing → r=-1');
      },
      onTimeout: (int el) => _mdkTrace('mdk.prepare.wd',
          '$_mediaTag ${el}ms 既无 prepared 回调也无轨道就绪'),
    );
    if (r == _kPrepareWd) {
      throw TimeoutException('mdk.prepare 未返回 ${_prepareWdMs}ms',
          const Duration(milliseconds: _prepareWdMs));
    }
    return r;
  }

  /// 等平台视图 `dispose` 的平台通道回包。
  ///
  /// Android 引擎在回包前已经同步执行 `PlatformView.dispose()` →
  /// `FvpVideoView.release()` → `nativeSetSurface(0, surfaceId, null, …)`。
  /// 所以这个 Future 完成 = fvp 侧的 detach 已经做完，不是「等一帧碰运气」。
  Future<void> _awaitSurfaceDetached() async {
    final _MdkSurfaceLease? lease = _surfaceLease;
    if (lease == null) return;
    // 立刻切回纹理路径：platformView 分支不再执行，释放途中不会再挂新 surface。
    viewType = MdkViewType.textureView;
    _viewGen.value++;
    final Stopwatch sw = Stopwatch()..start();
    bool detached = false;
    try {
      await lease.dispose().timeout(const Duration(milliseconds: 500));
      detached = true;
    } catch (_) {
      // 有界兜底：异常/超时也只留痕，不改成「永不删」导致实例泄漏。
    }
    _mdkTrace('mdk.surface.release',
        'why=before-player-delete result=${detached ? 'detached' : 'timeout-or-error'} '
        'wait=${sw.elapsedMilliseconds}ms');
  }

  int _mediaGeneration = 0;
  bool _replacing = false;
  bool _renderObserved = false;
  final _feedReady = ValueNotifier<bool>(true);
  ValueListenable<bool> get feedReady => _feedReady;
  int _coverGeneration = 0;
  final Stopwatch _coverWait = Stopwatch();

  void armFeedCover() {
    _coverGeneration = _mediaGeneration + 1;
    _coverWait..stop()..reset();
    _feedReady.value = false;
  }

  void resumeFeedCover() {
    _coverGeneration = _mediaGeneration;
    _coverWait..reset()..start();
    _feedReady.value = _safe && (_texId.value ?? -1) >= 0 && _firstSizeCleared;
  }
  final Set<String> _observedEvents = {};
  String? _builtTexture;
  String get _mediaTag => 'backend=${identityHashCode(this)} gen=$_mediaGeneration';

  /// T166 埋点（**只加不改**）：`buffered()` + `bufferedTimeRanges()` 压成一行。
  /// 两条都是 fvp 0.40.0 现成 API（`player.dart` L570/L592），单位 ms。
  /// 只给 trace 用，任何失败都吞掉返回 `err(...)`，绝不影响播放判定。
  String _bufTag() {
    try {
      final int b = _p.buffered();
      final rs = _p.bufferedTimeRanges();
      final String r = rs.isEmpty
          ? '[]'
          : rs
              .map((e) =>
                  '${e.start.inMilliseconds}-${e.end.inMilliseconds}')
              .join(',');
      return 'buf=${b}ms ranges=[$r]';
    } catch (e) {
      return 'buf=err($e)';
    }
  }

  Future<void> _openInner(
    String url, {
    Duration? start,
    Map<String, String>? headers,
    bool play = false,
  }) async {
    // 改动三：open 一进来就装日志 —— 这样 prepare 里那批
    // `[FFmpeg:*]` / `mdk::` 行会先落进 [logRing]（500 条），
    // 等会话侧挂上监听（晚一拍）也能从环里取到，不会白丢。
    _installLog();
    _selfStop = false;
    _mediaGeneration++;
    _replacing = _mediaGeneration > 1 && defaultTargetPlatform == TargetPlatform.android;
    _renderObserved = false;
    if (!_feedReady.value) {
      _coverGeneration = _mediaGeneration;
      _coverWait..stop()..reset();
    }
    _observedEvents.clear();
    _mdkTrace('mdk.open.begin', '$_mediaTag play=$play');
    _lastPos = Duration.zero;
    _lastSize = null;
    _eofFired = false;
    _endDeferred = false;
    _completedEmitted = false;
    _stalledTicks = 0;
    _nearStopTicks = 0;
    _lastBuffering = false;
    _userPaused = !play;
    _lastPlaying = false;
    _durMs = 0;
    _audioTrackIndex = null;
    _firstSizeCleared = false;
    _dvTraced = false;
    _decoderName = null;
    // T81：新一次打开 ⇒ 补建计数清零（上一次媒体已经放弃的不许拖到这一次），
    // 并且把「open 那次建纹理的返回码」清成未知 —— 没走到之前不许补建。
    _tex.reset();
    _openTexRet = null;
    // T152：新一次打开 ⇒ 轨道就绪的旁证清零（上一次媒体的 ready 不许顶这一次）。
    _tracksReadyNow = false;
    // T102 S4：每一次开口都重开看门狗（`_platformViewBuilt` 是**累积**位，
    // 不随开口清零 —— 换源时平台视图原地不动，清掉它会把「一直好好的」
    // 误判成「建不起来」）。
    _viewFallbackTimer?.cancel();
    _viewFallbackTimer = null;
    _sizeCtrl.add(null);

    // HTTP 头必须在 `media =` 之前设，否则不作用于本次打开。
    // 属性名 `avio.headers`、格式 `Key: value\r\n` 是 fvp 自己的 video_player
    // 适配层用的写法（`video_player_mdk.dart:412-417`），不是猜的。
    //
    // 为什么不能「先忽略 headers」：会话层的 `_headersFor()` 除了 UA 还会给
    // 黄果（tjyyjk.cn）追加 `x-cdn-auth` —— 那是每集下发的 CDN 鉴权值，
    // 丢了就是 403，不是「能不能播」的问题。
    _applyHeaders(headers);

    // ★ 2026-12-03：`setMedia` 是**同步阻塞**的 FFI 调用（建连 + 读容器头），
    // iOS 上 Dart 就在 main thread 上，等于整条主线程停在这里。
    // 真机崩溃报告实证（12-03 00:13）：
    //   com.apple.main-thread → semaphore_wait_trap → mdk +520340
    //   → scene-update watchdog 满 10 秒 → SIGKILL
    // 所以挪到后台 isolate 跑；万一 isolate 那条路出问题，退回主线程老路
    // （宁可慢，不能不能播）。
    final swSet = Stopwatch()..start();
    bool offMain = true;
    String setErr = '';
    // 2026-12-27 ANR 探针：卡死现场 logcat 最后一行就是 setMedia 的 debugPrint，
    // 把它之前之后各打一条 trace（镜像到盘），出事后能分清卡在 setMedia 里面
    // 还是 setMedia 回来之后的那一步。
    _mdkTrace('mdk.setmedia.begin', '$_mediaTag offMain=$offMain');
    try {
      await setMediaOffMain(_p.nativeHandle, url);
    } catch (e) {
      offMain = false;
      setErr = '$e';
      _p.media = url;
    }
    debugPrint('[mdk] setMedia offMain=$offMain '
        '${swSet.elapsedMilliseconds}ms');
    // T166 埋点（**只加不改**）：这一步原来只有 debugPrint，`/trace` 拿不到。
    // 跟着 trace 走，才能看「setMedia 花了多久 / 有没有掉回主线程」。
    _mdkTrace('mdk.setmedia',
        '$_mediaTag url=${url.length > 60 ? url.substring(0, 60) : url} '
        'offMain=$offMain cost=${swSet.elapsedMilliseconds}ms'
        '${setErr.isEmpty ? '' : ' err=$setErr'}');
    // 注意：走 offMain 时 fvp 自己的 `_media` 字段没被更新（`Player.media` getter
    // 会返回空串）。本类不读它；fvp 内部只在 `setMedia(url, type)` 里比较，
    // 那条路本项目不用。副作用可接受，换来的主线程不阻塞。

    // prepare：加载 + 解出首帧后停在 paused。
    // 返回值：0 成功；-1 已在加载/已加载（**不算失败**）；-4 位置越界；
    // -8 seek 撞到 EOS（T78 专门处理，见 [prepareWithEosRestart]）；-10 内部错误。
    //
    // ★ T78：`-8 = MDK_SeekError_EosReached`（fvp-0.40.0
    // android/mdk-sdk/include/mdk/global.h:147-160）不是「打不开」，是
    // 「恢复点落在容器声明范围之内、实际数据之外」—— 现场 dur=58050ms /
    // 实际 36039ms / 恢复点 37321ms。换档改不了 duration 也改不了恢复点，
    // 所以老逻辑连试三次撞同一个洞，最后落「出了点问题，请重试」。
    // 现在改成退到片头重开一次（`startPosition == 0` 不走 seek，语义安全），
    // 并通过 `resumeMissedStream` 告诉会话层「续播点没兑现」。
    //
    // ★ T89：`-8` 之后**不在本函数里重开**（不管是在原实例上 `prepare(0)`，
    // 还是换一个新 `mdk.Player` 再 `prepare(0)`，两条路真机都验过、都不通）：
    //   · 原实例 `prepare(0)`：T88 实证 17 条 `bad nal_len` + `premature end of stream`；
    //   · 新实例 `prepare(0)`（b141 实测）：`prepare` 返回 0，但解码出来的帧
    //     **一帧都没被渲染**（`/mpv`：`VideoFrame… is not rendered`、
    //     `/log`：`player.firstframe.lost reason=vo-lost`），会话等不到首帧，
    //     26 秒后判死自己 reopen 一次才出画 —— 用户看到的是黑屏 + 播放失败。
    // 结论：脏的不是实例，是「open 流程走到一半就换流」。所以这里把结论抛给
    // 会话层，让它清 `startAt` 后**整段重跑一次 `_open()`**（setMedia → prepare(0)
    // → updateTexture → 尺寸/首帧判定 → 会话记账全重来）。同一次 run 里 15.5s 那次
    // 会话级 reopen 就是干净出画的那条路（`player.firstframe +705ms`、`bad nal_len 0`）。
    final MdkPrepareOutcome prep = await prepareWithEosRestart(
      prepare: (int ms) => _prepareBounded(ms),
      startMs: start?.inMilliseconds ?? 0,
      trace: _mdkTrace,
      inPlaceRestart: false,
      onError: (String line) => _errorCtrl.add(line),
      onResumeMissed: (int fromMs) {
        if (!_resumeMissedCtrl.isClosed) _resumeMissedCtrl.add(fromMs);
      },
    );
    if (prep.needsRestart) {
      // 实例是健康的（只是「这个偏移选不出来」），别让 [open] 的 finally 收掉它：
      // 会话层马上要在这个实例上整段重开一次。
      _eosRestartPending = true;
      throw MdkEosRestart(fromMs: prep.startMs, url: url);
    }
    if (!prep.ok) {
      // 这里**不**手写 dispose：交给 [open] 的 finally（`_releaseNative`）。
      // 手写只会覆盖这一条路径，其余失败路径照样漏。
      throw StateError(prep.errorDetail);
    }
    _replacing = false;
    // T130：prepare 这一路是**真异步**（`setMediaOffMain` 走后台 isolate，
    // `prepare` 也可能等网络）。这段时间里会话层完全可能因为换剧/换集把这个
    // backend 收掉（`_releaseNative` → `_disposePlayer` → `mdkPlayerAPI_delete`）。
    // 所以醒来第一件事是重新确认原生还在：后面的 `updateTexture()` / `mediaInfo`
    // 全是对这个实例的解引用，而 `nativeHandle` 在 `disposeAsync()` 之后仍然是
    // 旧的指针值（fvp `player.dart:23` 读 `_player.address`，只有 `_pp` 被置 null）
    // —— 19:16 那条 `nativeSetSurface+484` 跳 0 就在这条缝里。
    if (!_safe) {
      _mdkTrace('mdk.open.abort',
          '$_mediaTag step=after-prepare disposed=$_disposed released=$_nativeReleased');
      throw StateError('MDK 原生实例在 open 途中被释放（换台/换集抢跑）');
    }
    if (!_feedReady.value && _coverGeneration == _mediaGeneration) {
      _coverWait.start();
    }

    // 纹理必须主动建：fvp 注释「Texture will be created when media is loaded
    // and mediaInfo.video is not empty」，光等 textureId 不会自己变。
    //
    // T81：前后各一条 trace —— 这一步**只记录不改判**（单测全过 = 行为没变）。
    // `ret` 是这条假设的直接证据：`ret=-1` 且 `id=null` 就是「纹理没建」。
    // 注意 `size=` 打的是 `_surfaceSize.value`（真尺寸），不是 notifier 对象。
    //
    // ★ T102：platformView 模式下**一次都不建纹理**。
    //   SurfaceView 的 surface 由原生 `FvpVideoView` 自己造、自己 `setSurface`
    //   给 native player（`FvpVideoView.java:68-73` → `nativeSetSurface`），
    //   Dart 侧再建一张 Flutter 纹理纯属白烧一次平台通道往返，而且正是
    //   T101 判决里那条「纹理 id 8→9 交接后全黑」的来源。验收判据也钉死这点：
    //   platformView 模式下 `/trace` 里 `mdk.texture.ret` 必须 0 条。
    if (viewType == MdkViewType.platformView) {
      _mdkTrace('mdk.view.platform',
          'skip updateTexture handle=${_p.nativeHandle} size=${_surfaceSize.value}');
      // `_openTexRet` 留 null ⇒ [_emitSize] 里的 T81 补建判据（`openTexRet < 0`）
      // 永不成立，补建器在这一模式下彻底静默。
    } else if (defaultTargetPlatform == TargetPlatform.android &&
        (_p.textureId.value ?? -1) >= 0 &&
        _sizeFromInfo() != null) {
      _openTexRet = _p.textureId.value;
      _p.setAspectRatio(mdk.ignoreAspectRatio);
      _mdkTrace('mdk.texture.reuse',
          'id=$_openTexRet from=${_surfaceSize.value?.aspectRatio} to=${_sizeFromInfo()?.aspectRatio}');
    } else {
      _mdkTrace('mdk.texture.call',
          'start=${start?.inMilliseconds ?? 0} size=${_surfaceSize.value}');
      // T130：唯一出口 —— 内部先判 `_safe`、记在飞、供删 player 前抽干。
      final int texRet = await _createTexture();
      _openTexRet = texRet; // T81：补建判据要读它（>=0 = 这次建成功了）
      // `_texId` 可能已被 `dispose()` 收掉，读之前先看原生还在不在。
      _mdkTrace('mdk.texture.ret',
          'ret=$texRet id=${_safe ? _texId.value : null} size=${_surfaceSize.value}');
    }

    _emitSize();
    // ── T114：容器 contain ──────────────────────────────────────
    //
    // 视图 key 去尺寸之后，渲染区 = **容器**（feed 的竖屏框 / 播放页全屏），
    // 不再是视频分辨率那块 `AspectRatio`。所以画幅必须由内核自己算：
    // `setAspectRatio(keepAspectRatio)` = 保持帧比例、在渲染区内尽量放大
    // （letterbox）—— 横屏剧落在竖屏框里就是上下留黑。
    //
    // 位置必须在 prepare 之后：早于 `setMedia/prepare` 设，会被打开媒体时的
    // 默认值覆盖；`mediaInfo.video` 也还没解析出来。
    if (kMdkViewKeyNoSize && viewType == MdkViewType.platformView) {
      try {
        _p.setAspectRatio(mdk.keepAspectRatio);
        // 「上下留黑」那两条黑边得真的有颜色：MDK 的 `setBackgroundColor`
        // 默认 **不填**（`generated_bindings.dart:2038`：default 0，
        // `a == 0` 时背景不画），SurfaceView 的未覆盖区就是上一帧的残留。
        // 这里显式刷不透明黑 —— 用户看到的 contain 才是黑边，不是花屏。
        _p.setBackgroundColor(0, 0, 0, 1);
        _mdkTrace('mdk.aspect',
            'keep handle=${_p.nativeHandle} video=${_surfaceSize.value}');
      } catch (_) {}
    }
    // 改动四：prepared 后立刻试一次 DV 身份（拿不到 dv>0 时这条不打，
    // 留给首帧回调；见 [_traceDv] 的注释）。
    _traceDv('prepared');
    final d = _infoDuration();
    if (d > Duration.zero) {
      _durMs = d.inMilliseconds;
      _durCtrl.add(d);
    }

    // T53 阶段一：mediaInfo 已就绪（尺寸/时长都取过一次）⇒ 开 10 秒周期打点。
    _startStats();

    if (play) {
      _p.state = mdk.PlaybackState.playing;
    }
    // T102 S4：到这一步（prepared + 尺寸/时长都已取过）开兜底看门狗。
    _armViewFallback();
  }

  @override
  Future<void> play() async {
    _selfStop = false;
    _userPaused = false;
    if (!_guard('play')) return;
    _p.state = mdk.PlaybackState.playing;
  }

  @override
  Future<void> pause() async {
    _userPaused = true;
    if (!_guard('pause')) return;
    _p.state = mdk.PlaybackState.paused;
  }

  @override
  Future<void> seek(Duration position) async {
    if (!_guard('seek')) return;
    // 楔在片尾时（`stalled` 不动，seek 也不响应 —— 11:33 实测 seek 102000 后
    // pos 仍是 106600），必须先让内核回到播放态再 seek，否则这次 seek 直接被吞。
    if (_eofFired && !playing) {
      _eofFired = false;
      _stalledTicks = 0;
      _nearStopTicks = 0;
      _p.state = mdk.PlaybackState.playing;
    }
    // ⚠️ 接口是 Duration，MDK 要毫秒 int。写成 `.inSeconds` 会静默差 1000 倍。
    final result = await _p.seek(
      position: position.inMilliseconds,
      flags: const mdk.SeekFlag(mdk.SeekFlag.defaultFlags),
    );
    _mdkTrace('mdk.seek.result', '$_mediaTag target=${position.inMilliseconds} result=$result');
    if (result < 0) throw StateError('MDK seek failed: r=$result');
    _lastPos = Duration(milliseconds: result);
    if (!_posCtrl.isClosed) _posCtrl.add(_lastPos);
  }

  /// 阶段 2 极简实现：`kPlayerPoolEnabled` 是**编译期常量 true**（iOS 同样 true），
  /// 会话层的 `enqueueNext()` 第一句就转去 `_warmStandby()`，本组方法在两端都不可达。
  /// 只有手动把常量改 false 的回滚场景才会走到这里。
  @override
  Future<void> add(String url, {Map<String, String>? headers}) async {
    // MDK 的 `setNext` 语义是「当前媒体播完后接这个」，不是立刻切。
    _nextUrl = url;
    _nextHeaders = headers;
    if (!_guard('add')) return;
    if (defaultTargetPlatform == TargetPlatform.android) {
      _mdkTrace('mdk.queue.deferred', 'owner=session');
      return;
    }
    // ★ 2026-12-10：`setNext()` **没有 headers 参数**（fvp `player.dart:526`
    // 只收 `from` / `seekFlag`），MDK 唯一收头的通道是 player 属性
    // `avio.headers`（fvp 自己的 video_player 适配层也是这么做的：
    // `video_player_mdk.dart:412-417`，在 `media =` 之前 setProperty）。
    // 所以顺序必须是「先落头、再排下一条」：MDK 在片尾自己开下一条时，
    // 读到的就是这里落下去的头；不落 = 下一集裸请求（UA 透传断在这里）。
    _applyHeaders(headers);
    _p.setNext(url);
  }

  String? _nextUrl;

  /// [add] 存下来的请求头，交给 [next] 之后那次 [open] 重新落一遍。
  ///
  /// 为什么要存：`avio.headers` 是 player 级属性，[open] 每次都会重写它
  /// （见 [_applyHeaders]）；如果 [next] 走「重新开一路」时不带 headers，
  /// add 时落好的头就被空值覆盖回去了。
  Map<String, String>? _nextHeaders;

  @override
  Future<void> next() async {
    final u = _nextUrl;
    if (u == null) return;
    // 回滚场景下就是「重新开一路」——不等价 playlist-next（会重建解码器），
    // 但这是死路径，不做降级也不打点。
    // ★ 2026-12-10：必须把 [add] 存下来的头带进来，否则这次 open 会用空头
    // 覆盖掉 add 时落好的 `avio.headers`（UA / 黄果 x-cdn-auth 都在这条链上）。
    await open(u, headers: _nextHeaders);
  }

  @override
  Future<void> playOrPause() async {
    if (!_guard('playOrPause')) return;
    if (_p.state == mdk.PlaybackState.playing) {
      await pause();
    } else {
      await play();
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    if (!_guard('setVolume')) {
      // 原生没了也把数值记下来：重建 backend 后会话层会重新灌一次音量。
      _volCache = (volume / 100).clamp(0.0, 1.0);
      return;
    }
    // ⚠️ 量纲：接口 0..100，fvp 是 0..1。漏了这个除法就是 100 倍音量。
    _volCache = (volume / 100).clamp(0.0, 1.0);
    _p.volume = _volCache;
  }

  @override
  Future<void> setRate(double rate) async {
    if (!_guard('setRate')) return;
    _p.playbackRate = rate;
  }

  @override
  Future<void> setProperty(String key, String value) async {
    if (!_guard('setProperty')) return;
    // 直接透传。注意 MDK 期望的是 `avformat.*` 这类自己的命名空间，
    // mpv 那套 key（`hwdec` / `demuxer-lavf-o` / `cache-secs`…）对它是无效参数。
    _p.setProperty(key, value);
  }

  /// 对 MDK 来说，「open 之前的渲染面等待」没有意义 —— 直接放行。
  ///
  /// 2026-12-03 00:0x 实测：MDK 的纹理是在 [open] **里面**建出来的
  /// （`media =` → `prepare()` → `updateTexture()`），open 之前根本不存在，
  /// 拿 `textureSize` 去等必然等满 5 秒。iOS trace 里就是：
  ///
  /// ```
  /// player.surface.timeout backend=mdk
  /// player.surface.ready sw=5001ms      ← 白等 5 秒，起播被推后 5 秒
  /// player.open.call …
  /// ```
  ///
  /// 真正的「纹理可用」由 [buildSurface] 里的 `ValueListenableBuilder(textureId)`
  /// 自己处理：没就绪时先画黑，就绪后自动换上，不会丢帧也不会卡住调用方。
  ///
  /// 所以这里返回 true（=「不等了，可以往下走」），与 mpv 那条
  /// `controller.platform.future`（平台层对象创建，open 前就能完成）语义不同，
  /// 但调用方看到的契约一样：**最多等 timeout，返回是否可以继续**。
  @override
  Future<bool> waitSurfaceReady({
    Duration timeout = const Duration(seconds: 5),
  }) async =>
      true;

  /// MDK 的 CENC 通道。
  ///
  /// **只设本实例的 property**：`Player.setProperty('avformat.decryption_key', …)`。
  ///
  /// 2026-12-17 T168 真机实测（10 轮、0 乱码、0 中招）证明单设这一条就够用。
  /// 以前这里还同时调 `mdk.setGlobalOption('avformat', 'decryption_key=…')`，
  /// 那是**进程级**的：同一进程里同时活着 2 台以上 MDK（双实例池 + 待机预热 +
  /// feed）时，片 A 的 key 会被片 B 覆盖 → 打开时读到别人的 key → 整条 CENC
  /// 流解成乱码（`bad nal_len` / `[FFmpeg:aac]` / `Error ret @128`）→ 解码器
  /// 零产出 → reader 读完报 `BUFFERING END` + `MediaStatus.end`（0x154）
  /// → 假播完 → 「播放失败」。见 docs/RESULTS/T168。
  ///
  /// 必须在 `media =` 之前调用（与 `avio.headers` 同理）：设在之后不报错，
  /// 只是这次打开用的是旧 key（或没有 key），症状是花屏 / `codec ''`。
  @override
  Future<void> setDecryptionKey(String? keyHex) async {
    if (!_guard('setDecryptionKey')) return;
    final key = (keyHex ?? '').trim();
    final String v = key.isEmpty ? '' : key;
    _p.setProperty('avformat.decryption_key', v);
    // 这里**不许**再写进程级全局（原 mdk.setGlobalOption('avformat', …) 已删）：
    // 全局 key 会在多实例之间互相覆盖，见上面 T168 的说明。
    // 回读：读得到不代表生效，读不到一定能排除「写法没落进去」。
    final echo = _p.getProperty('avformat.decryption_key');
    debugPrint('[mdk] decryption_key ${v.isEmpty ? 'clear' : 'set(${v.length})'} '
        'echo=${echo == null ? '(null)' : echo.length}');
  }

  /// **返回 false 的含义只有一条：别把 mpv 那套参数灌进来。**
  ///
  /// 会话层用它决定「要不要批量套 mpv 调参」（`hwdec` / `vid` / `cache-secs` /
  /// `demuxer-lavf-o`…）。这些 key 对 MDK 全是无效参数 —— 返回 true 等于让上层
  /// 以为「参数落进去了」，实际一个都没生效。
  ///
  /// ⚠️ 它**不是** setProperty 的开关：MDK 的 [setProperty] 照样直通，
  /// CENC 钥匙走的是独立的 [setDecryptionKey]（`avformat.decryption_key`）。
  /// 阶段 2 曾把它当万能闸，差点把钥匙一起挡掉（2026-12-02 复盘）。
  @override
  bool get hasNativeProperties => false;

  @override
  String get platformName => 'mdk';

  /// **不支持指定格式：恒返回 PNG 字节，`format` 在本实现里不生效。**
  ///
  /// 证据链（读源码确认，不是推测）：
  ///   ① fvp 的 `Player.snapshot()` 只回**原始 RGBA**（`fvp-0.40.0/lib/src/
  ///      player.dart:863`，参数只有 `width` / `height`，没有格式位）；
  ///   ② 编码只能走 `dart:ui` 的 `Image.toByteData()`，而 `ui.ImageByteFormat`
  ///      只有 `png` / `rawRgba` / `rawStraightRgba` / `rawUnmodified` ——
  ///      **没有 JPEG**。要出 JPEG 得在 Dart 侧引编码器（如 `package:image`）
  ///      或改用 MDK 的 `record(format:)` 抓帧，两样都不在本轮范围。
  ///
  /// 影响面：调用方（`playback_session.dart` 的 `/screenshot` 命令、
  /// `video_player_view.dart` 的片尾垫片抓帧）只把字节丢给 `Image.memory`
  /// 解码，PNG 与 JPEG 都是合法输入 ⇒ **行为不变**，代价是同样画质下字节更大。
  ///
  /// 对照：mpv 后端（`MpvBackend.screenshot`）**支持**指定格式，那是
  /// media_kit 的能力差异；接口签名保持一致即可，调用方不需要分支。
  @override
  Future<Uint8List?> screenshot({String format = 'image/jpeg'}) async {
    if (!_guard('screenshot')) return null;
    // fvp `snapshot()` 返回的是 **raw RGBA**（stride = width*4），不是编码图片；
    // 而调用方（`Image.memory`）只吃编码字节。
    // 三段异步必须串成一条链，任何一段漏 await 都会静默拿到空数据。
    final Size? sz = _p.mediaInfo.video?.isNotEmpty == true
        ? _sizeFromInfo()
        : await _p.textureSize;
    if (sz == null || sz.width <= 0 || sz.height <= 0) return null;
    final int w = sz.width.round();
    final int h = sz.height.round();

    final Uint8List? rgba = await _p.snapshot(width: w, height: h);
    if (rgba == null || rgba.isEmpty) return null;

    final ui.Image img = await _decodeRgba(rgba, w, h);
    // 不支持指定格式：dart:ui 只能出 PNG（见方法注释），jpg/jpeg 一律按 PNG 回。
    final ByteData? png = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    return png?.buffer.asUint8List();
  }

  /// `decodeImageFromPixels` 是回调式 API，必须包成 Future 才拉得进链。
  Future<ui.Image> _decodeRgba(Uint8List rgba, int w, int h) {
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      rgba,
      w,
      h,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );
    return completer.future;
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    // 护栏（改动五）：先把「原生还在不在」算出来，再把 `_disposed` 置真 ——
    // 置真之后 [_safe] 恒 false，那一位在这里用不上。
    final bool nativeAlive = !_nativeReleased;
    _disposed = true;
    _selfStop = true;
    _posTimer?.cancel();
    _posTimer = null;
    _statsTimer?.cancel();
    _statsTimer = null;
    // T102 S4：兜底看门狗也要停（它会在 5s 后去动 viewType / 建纹理）。
    _viewFallbackTimer?.cancel();
    _viewFallbackTimer = null;
    // T89：订阅 / 纹理监听也要断（它们指着接下来要销毁的实例）。
    _unbind();
    _surfaceSize.dispose();
    _texId.dispose();
    // 一次失败的 [open] 可能已经释放过原生实例（fvp #400 的兜底），
    // 重复 `disposeAsync()` 在 fvp 侧会撞已销毁的 presenter。
    if (nativeAlive) {
      _nativeReleased = true;
      _p.state = mdk.PlaybackState.stopped;
      await _disposePlayer();
    }
    await _posCtrl.close();
    await _durCtrl.close();
    await _playingCtrl.close();
    await _bufferingCtrl.close();
    await _completedCtrl.close();
    await _errorCtrl.close();
    _feedReady.dispose();
    await _sizeCtrl.close();
    await _tracksReadyCtrl.close();
    await _resumeMissedCtrl.close();
  }

  // ── 状态 ───────────────────────────────────────────────────

  @override
  Duration get position =>
      // 护栏（改动五）：`_p.position` 是原生调用。原生没了给最后一次采样值
      // （`_lastPos` 由 100ms 轮询写），而不是 0 —— 0 会让会话层判成「回到开头」。
      _safe && !_replacing ? Duration(milliseconds: _p.position) : _lastPos;

  @override
  Duration get duration => _infoDuration();

  @override
  double get volume {
    if (!_safe) return _volCache * 100; // 护栏（改动五）：别把音量读成 0
    _volCache = _p.volume;
    return _volCache * 100;
  }

  /// 2026-12-31：已缓冲时长（ms）—— fvp `Player.buffered()`，与 `_bufTag` 同源。
  @override
  int get bufferedMs {
    if (!_safe) return 0;
    try {
      return _p.buffered();
    } catch (_) {
      return 0;
    }
  }

  @override
  bool get playing => _p.state == mdk.PlaybackState.playing;

  bool get buffering => _lastBuffering;

  @override
  Size? get videoSize => _sizeFromInfo();

  Duration _infoDuration() {
    // 护栏（改动五）：`mediaInfo` 是原生调用；原生没了用最后一次有效时长。
    if (!_safe) return Duration(milliseconds: _durMs);
    final int ms = _p.mediaInfo.duration;
    return ms > 0 ? Duration(milliseconds: ms) : Duration.zero;
  }

  Size? _sizeFromInfo() {
    // 护栏（改动五）：同上。给最后一次对外发布过的尺寸，保持与渲染层一致。
    if (!_safe) return _lastSize;
    final v = _p.mediaInfo.video;
    if (v == null || v.isEmpty) return null;
    final w = v.first.codec.width;
    final h = v.first.codec.height;
    // 与 MpvBackend 同一条铁律：0 一律变 null，绝不产出 Size(0,0)。
    if (w <= 0 || h <= 0) return null;
    return Size(w.toDouble(), h.toDouble());
  }

  void _emitSize() {
    final s = _sizeFromInfo();
    // ── T81：open 那次 `updateTexture()` 返回 -1 时，纹理没建、`textureId`
    // 会一直停在 null（有声音没画面）。尺寸到位后补建一次 —— 幂等 + 有界。
    //
    // ⚠️ 判据里那条 `openTexRet < 0` 是**必须**的：`updateTexture()` 一进门就把
    // `textureId` 置 null（fvp `player.dart:212-215`），所以在 open 还没走到
    // 建纹理那一步（或正在建）的时候，`textureId == null` 是**正常中间态**，
    // 不是失败。首版没有这条，实测 10/10 轮 cold open 都被补建抢跑，
    // 一个 open 建出 3 张纹理（`ensure ret=0/1/2`），画面一帧都没多。
    final int? texId = _safe ? _texId.value : null;
    if (_safe &&
        s != null &&
        mdkShouldBuildTexture(
          textureId: texId,
          w: s.width.round(),
          h: s.height.round(),
          openTexRet: _openTexRet,
        ) &&
        !_tex.gaveUp) {
      _mdkTrace('mdk.texture.late',
          'size=${s.width.round()}x${s.height.round()} id=$texId '
          'openRet=$_openTexRet');
      unawaited(_ensureTexture());
    }

    if (defaultTargetPlatform == TargetPlatform.android &&
        viewType != MdkViewType.platformView &&
        s != null &&
        (_openTexRet == null || texId == null || texId < 0)) {
      return;
    }
    if (s == _lastSize) return;
    _lastSize = s;
    _mdkTrace('mdk.size.emit',
        '$_mediaTag w=${s?.width.round() ?? 0} h=${s?.height.round() ?? 0} '
        'texId=${_safe ? _texId.value : null}');
    _surfaceSize.value = s;
    if (!_sizeCtrl.isClosed) _sizeCtrl.add(s);
    // 2026-12-03（录屏 32.45s 实锤）：首帧已经贴出来了，屏幕中央还转着圈，
    // 到 33.0s 才消失 —— `buffering` 标志没在出帧那一刻清掉。
    // 尺寸第一次到位 = 第一帧已经解出来，这时把缓冲位清一次；
    // 真卡住的话 MDK 会再发 buffering 事件，清错也会自己恢复。
    if (s != null && s.width > 0 && !_firstSizeCleared) {
      _firstSizeCleared = true;
      // 改动四：「首帧回调」这一档 —— prepared 阶段 dv 还没定案的，在这里定。
      _traceDv('firstframe');
      if (_lastBuffering) {
        _lastBuffering = false;
        if (!_bufferingCtrl.isClosed) _bufferingCtrl.add(false);
        _evCats['buffering.clear'] = (_evCats['buffering.clear'] ?? 0) + 1;
      }
    }
  }

  /// T81：尺寸到位后补建纹理。
  ///
  /// 真正的重试状态机在 [MdkTextureRetrier]（有界：最多 3 次、间隔 300ms、
  /// 超过就 `gaveUp` 不再打原生）—— 抽出去是为了让单测能跑，
  /// 和 T78 把 `-8` 判据抽成 `prepareWithEosRestart()` 是同一个理由。
  ///
  /// 这里**不做**「纹理已存在就不调」的判断：那是调用方（[_emitSize]）的
  /// [mdkShouldBuildTexture]，补建器只管「试到成功或到上限」。
  Future<void> _ensureTexture() async {
    // T130：原来只挡 `_disposed`。`_releaseNative()`（一次失败的 open 会先走它）
    // 之后 `_disposed` 仍是 false，那时补建照样会打原生 —— 换成 `_safe`。
    if (!_safe) return;
    await _tex.ensure();
  }

  /// 纹理建出来之后通知一次。
  ///
  /// `buildSurface()` 的**外层**是 `ValueListenableBuilder<int?>`
  /// （`_p.textureId`）—— 纹理一建出来它自己就会重建，所以画面不需要我们再推。
  /// 但会话侧听的是 `sizeStream`（宽高比 / 首帧判定），那一路在
  /// [_emitSize] 里已经发过，这里补发一次「尺寸仍然有效」的确认，
  /// 让「纹理晚到」的那一帧也走一遍完整通知链。
  void _notifySizeChanged() {
    if (_sizeCtrl.isClosed) return;
    _sizeCtrl.add(_lastSize);
  }

  /// DV 身份打点（2026-12-10，DJ-T13 改动四）。
  ///
  /// `codec.doviProfile` 直接来自 `mdkVideoCodecParameters.dovi_profile`
  /// （fvp `media_info.dart:126`/`:149`，绑定 `generated_bindings.dart:912-913`）：
  /// **0 = 非 DV，5 = Profile 5，8 = Profile 8**…——不依赖任何日志级别，
  /// 也不用等 `Dolby Vision X.X Profile N` 那行（它落在哪个 level 还没验，
  /// PLAN §7 待验 2）。
  ///
  /// 为什么要分 [src] 两处：[prepared] 那一刻 `mediaInfo.video` 可能已经有轨，
  /// 但 `dovi_profile` 还是 0（容器 DV 配置没解完）。直接信这个 0 等于把
  /// 「还不知道」写成「不是 DV」，那是伪造结论。所以 prepared 阶段只认
  /// `dv > 0`，`dv == 0` 留到首帧解出来之后再定案；仍拿不到就不打 ——
  /// 缺口要露出来，不能填一个猜的值。
  void _traceDv(String src) {
    if (_dvTraced || !_safe) return;
    final v = _p.mediaInfo.video;
    if (v == null || v.isEmpty) return;
    final cp = v.first.codec;
    final int dv = cp.doviProfile;
    if (dv == 0 && src != 'firstframe') return; // 还没定案，等首帧
    _dvTraced = true;
    final String line = 'profile=$dv src=$src '
        'codec=${cp.codec} hevc=${cp.profile}/${cp.level} '
        'wh=${cp.width}x${cp.height} '
        'fps=${cp.frameRate.toStringAsFixed(3)} '
        'cs=${cp.colorSpace.name} bitrate=${cp.bitRate}';
    _mdkTrace('mdk.dv', line);
    // 同一条也进 `/mpv`：会话侧已经在听 logStream，那边零改动就能看见。
    _ingestLog(_lvInfo, 'mdk.dv $line');
  }

  // ── mpv.stats 等价打点（T53 阶段一）────────────────────────

  /// 打点周期。与会话侧 `_traceMpvStats` 的 10 秒同频（`playback_session.dart:1811`），
  /// 这样两端的 `mpv.stats` 行在时间轴上能对齐比。
  static const Duration statsInterval = Duration(seconds: 10);

  /// 字段口径（对照 `docs/PLAN-MDK可观测性补齐-20261210.md` §2.2 的 12×对照表）：
  ///
  /// | 输出 key | 本后端的来源 | 与 mpv 的差 |
  /// |---|---|---|
  /// | `bitrate` | `codec.bitRate`，为 0 时退 `mediaInfo.bitRate` | mpv 的 `video-bitrate` 只算视频轨；`mediaInfo.bitRate` 是整条（含音轨），差 <5% |
  /// | `wh` | `codec.width` x `codec.height` | 同源同值（就是 `/player` 的 `video=`） |
  /// | `fps` | `codec.frameRate`（容器声明值） | 同 mpv 的 `container-fps`，**不是**实测帧率 |
  /// | `cachedur` | `Player.buffered()` ms ÷ 1000 | 同源（内存已缓存时长），单位更精确 |
  /// | `hwdec` | `decoder.video` 事件的 `detail` | 只有组件名，没有 `-copy` 那一维 |
  /// | `dv` | `codec.doviProfile` | mpv 侧没有这个字段；0 = 非 DV |
  /// | `pos`/`buf`/`play` | 本类自己的位置与状态位 | 同 mpv.stats 的会话量 |
  ///
  /// **拿不到的一律出 `-`，不估、不猜**（这是本轮「照实」的硬要求）：
  ///   · `drops` / `decdrops` / `mistimed` —— MDK 不对外暴露渲染/解码丢帧计数；
  ///   · `speed` —— MDK 不报下行速率（代理侧有真值，但那是 app 层，本阶段不动）；
  ///   · `thr` —— MDK 不暴露 lavc 线程数（mpv 侧实测也常年 `thr=0`）；
  ///   · `vffps` —— 实测帧率要靠 `decoder.video` 一帧一事件差分，**该前提未验**
  ///     （PLAN §7 待验 1），没验就不填数。
  void _startStats() {
    _statsTimer?.cancel();
    _statsTimer = null;
    if (_disposed || _nativeReleased) return;
    // 先打一拍：起播 10 秒内的现场也能留下一条（简验时不用等满 10 秒）。
    _statsTick();
    _statsTimer = Timer.periodic(statsInterval, (_) => _statsTick());
  }

  void _statsTick() {
    if (_disposed) return;
    // 护栏：原生没了就停表，别对已 delete 的 Player 取 mediaInfo / buffered。
    if (!_safe) {
      _statsTimer?.cancel();
      _statsTimer = null;
      return;
    }
    final mdk.MediaInfo mi = _p.mediaInfo;
    final List<mdk.VideoStreamInfo>? vs = mi.video;
    final mdk.VideoStreamInfo? v =
        (vs != null && vs.isNotEmpty) ? vs.first : null;
    final mdk.VideoCodecParameters? cp = v?.codec;
    final int bufferedMs = _p.buffered();
    final int posMs = _p.position;
    final int bitrate =
        (cp != null && cp.bitRate > 0) ? cp.bitRate : mi.bitRate;
    final String line = 'drops=- decdrops=- mistimed=- vffps=- '
        'cachedur=${(bufferedMs / 1000).toStringAsFixed(3)} speed=- '
        'hwdec=${_decoderName ?? '-'} bitrate=$bitrate '
        'wh=${cp?.width ?? 0}x${cp?.height ?? 0} '
        'pos=${posMs ~/ 1000}s '
        'thr=- fps=${(cp?.frameRate ?? 0).toStringAsFixed(3)} '
        'buf=${_lastBuffering ? 1 : 0} play=${_lastPlaying ? 1 : 0} '
        'dv=${cp?.doviProfile ?? 0} be=mdk';
    // 两处都落：`/trace`（会话侧 traceSink 已注入，见 playback_session.dart:2383）
    // 与 `/mpv`（会话侧在听 logStream，零改动可见）。
    _mdkTrace('mpv.stats', line);
    _ingestLog(_lvInfo, 'mpv.stats $line');
  }

  // ── 流 ─────────────────────────────────────────────────────

  @override
  Stream<Size?> get videoSizeStream => _sizeCtrl.stream;

  @override
  Stream<Duration> get positionStream => _posCtrl.stream;

  @override
  Stream<Duration> get durationStream => _durCtrl.stream;

  @override
  Stream<bool> get playingStream => _playingCtrl.stream;

  @override
  Stream<bool> get bufferingStream => _bufferingCtrl.stream;

  @override
  Stream<String?> get errorStream => _errorCtrl.stream;

  @override
  Stream<int> get resumeMissedStream => _resumeMissedCtrl.stream;

  /// MDK 的内核日志 → `PlayerLogLine` 流（2026-12-10，DJ-T13 改动三）。
  ///
  /// **原来的判定是错的**：这里曾写着「MDK 没有把内核日志吐到 Dart 的通道」，
  /// 直接返回 `const Stream.empty()` —— 于是 `/mpv` 恒空、`mpv.log` 一条都没有，
  /// 2026-12-10 排查 DV 品红时连 `Dolby Vision 1.0 Profile 5` 那行都拿不到。
  ///
  /// 实际通道一直在：官方文档（mdk-sdk wiki `Global-Options` 表的 `log`/`logLevel`
  /// 行）明写「默认 log 是关的，**必须再调 `setLogHandler()` 才启用**」；fvp 0.40.0
  /// 已经把这条路绑好并导出（`fvp/lib/src/global.dart:261` → `setLogHandler`，
  /// `:227` → `setGlobalOption`）；本项目 iOS POC 跑通过同一段
  /// （`app/lib/poc/mdk_poc_page.dart:60-76`，实测原文
  /// `docs/POC-MDK-iOS-硬解验证-20261202.md:247-255`）。
  ///
  /// 三条硬约束（照 `docs/PLAN-MDK可观测性补齐-20261210.md` 问题一 / 问题四）：
  ///  ① handler 是**全局单槽**（`global.dart:296` 就是 `_logCb = cb`）⇒ 只能装一次。
  ///     每个 backend 实例各装一次会互相覆盖，所以走 static 单例安装。
  ///  ② 会话侧 filter 只放行 `error`/`warn`/`info`/`v`
  ///     （`playback_session.dart:4300-4303`）⇒ MDK 的 `debug` 必须映射成 `v`，
  ///     否则 DV / 解码器那些行会被**静默丢掉** —— 改完还是看不见。
  ///  ③ 去重必须在 handler 里做：`Multiple Dolby Vision RPUs found in one AU`
  ///     是每个 AU 一条，等它进了 trace 环再压就晚了（1000 条的环 40 秒被冲干净）。
  ///
  /// 不碰 `open` / `setMedia` / 任何播放路径：这里只读日志、只往流里塞。
  @override
  Stream<PlayerLogLine> get logStream {
    _installLog();
    return _logCtrl.stream;
  }

  // ── 内核日志接线（改动三） ──────────────────────────────────

  /// 静态闸：**默认开**。回滚只需把这里改 `false`（不必删代码、不必回退版本）。
  static bool logEnabled = true;

  /// ffmpeg 侧 av_log 门槛。平时 `info`；要抓 DV / 每帧日志那一轮临时
  /// [setFfmpegLogLevel] 成 `debug`（`[FFmpeg:hevc] Output frame with POC`
  /// 在 debug 下是**一帧一条**，噪声按帧算）。
  static String ffmpegLogLevel = 'info';

  /// 环形缓冲上限（条）。与 `infra/trace.dart` 的 1000 条环**分开存**，
  /// 免得 `log=all` 把 `/log` 那批业务打点冲掉。
  static const int logRingMax = 500;

  /// 每秒硬上限（条）。超过直接丢并计数 —— 这是「日志量冲爆环形」的最后一道闸。
  static const int logRatePerSec = 40;

  /// 一批最多几条（`Stream<List<String>>` 的批次大小）。
  static const int logBatchMax = 20;

  /// 同文本去重窗口（与 `PlaybackSession.isDuplicateError` 同构：1 秒）。
  static const Duration logDedupWindow = Duration(seconds: 1);

  /// 单条最长字符数，超出截断（一行日志 4KB 会把 `/mpv` 的 200 条窗口挤爆）。
  static const int logLineMaxChars = 400;

  static final StreamController<PlayerLogLine> _logCtrl =
      StreamController<PlayerLogLine>.broadcast();
  static final StreamController<List<String>> _logBatchCtrl =
      StreamController<List<String>>.broadcast();

  static final List<String> _logRing = <String>[];
  static final List<String> _logBatch = <String>[];

  static Timer? _logFlushTimer;
  static bool _logInstalled = false;
  static String? _lastLogText;
  static DateTime? _lastLogAt;
  static int _logDropped = 0;
  static int _logAccepted = 0;
  static int _logRateCount = 0;
  static int _logRateSecond = -1;

  /// 装一次、全进程共用。必须在 `main()` 之后调用（fvp 的注释
  /// `global.dart:224-228`：`registerWith()` 若在 main 之前收日志，debug 运行会挂住）。
  /// 这里的所有调用点都在 main 之后（会话装配、open），天然安全。
  static void _installLog() {
    if (_logInstalled || !logEnabled) return;
    _logInstalled = true;
    // 官方口径：不开这个，handler 一个字节也收不到。
    mdk.setGlobalOption('log', 'all');
    mdk.setGlobalOption('ffmpeg.loglevel', ffmpegLogLevel);
    mdk.setLogHandler(_onMdkLog);
  }

  /// 运行期改 ffmpeg 门槛（已装过也立刻生效）。
  static void setFfmpegLogLevel(String level) {
    ffmpegLogLevel = level;
    if (_logInstalled) mdk.setGlobalOption('ffmpeg.loglevel', level);
  }

  /// MDK 的 `LogLevel` → 会话侧认识的四个字符串。
  ///
  /// `debug` / `all` 一律并到 `v`：会话侧只放行 `error`/`warn`/`info`/`v`，
  /// 映射成 `debug` 等于自断通道（PLAN §5.1 要点 2 点名的那个坑）。
  static String _mapLevel(mdk.LogLevel level) {
    switch (level) {
      case mdk.LogLevel.error:
        return _lvError;
      case mdk.LogLevel.warning:
        return _lvWarn;
      case mdk.LogLevel.info:
        return _lvInfo;
      default:
        return _lvVerbose;
    }
  }

  /// handler 本体：去重 → 限速 → 落环 → 推流。
  static void _onMdkLog(mdk.LogLevel level, String msg) {
    final String text = msg.trimRight();
    if (text.isEmpty) return;
    final DateTime now = DateTime.now();
    // ① 同文本 1 秒窗（每 AU 一条的 DV RPU 就压在这道）
    if (text == _lastLogText &&
        _lastLogAt != null &&
        now.difference(_lastLogAt!) < logDedupWindow) {
      _logDropped++;
      return;
    }
    // ② 每秒硬上限（防一次播放风暴把 500 条环 + 1000 条 trace 环一起冲掉）
    if (now.second != _logRateSecond) {
      _logRateSecond = now.second;
      _logRateCount = 0;
    }
    if (++_logRateCount > logRatePerSec) {
      _logDropped++;
      return;
    }
    _lastLogText = text;
    _lastLogAt = now;
    _ingestLog(_mapLevel(level), text);
  }

  /// 落一条（去重之后）。`lv` 必须是会话侧认识的四个之一。
  static void _ingestLog(String lv, String text) {
    final String body = text.length > logLineMaxChars
        ? '${text.substring(0, logLineMaxChars)}…'
        : text;
    _logAccepted++;
    // 会话侧的 PlayerLogLine（`/mpv` 的数据源，prefix 与 mpv 那两侧对齐）
    if (!_logCtrl.isClosed) {
      _logCtrl.add(PlayerLogLine(level: lv, prefix: 'mdk', text: body));
    }
    final String line = '$lv/mdk $body';
    _logRing.add(line);
    if (_logRing.length > logRingMax) {
      _logRing.removeRange(0, _logRing.length - logRingMax);
    }
    _logBatch.add(line);
    if (_logBatch.length >= logBatchMax) _flushLogBatch();
    _logFlushTimer ??=
        Timer.periodic(const Duration(milliseconds: 250), (_) => _flushLogBatch());
  }

  static void _flushLogBatch() {
    if (_logBatch.isEmpty) return;
    final List<String> out = List<String>.of(_logBatch);
    _logBatch.clear();
    if (!_logBatchCtrl.isClosed) _logBatchCtrl.add(out);
  }

  /// 原始日志环形缓冲（老的在先，最多 [logRingMax] 条）。
  /// 给调试桥 / 落盘用的「原始行」视图，与 [logStream] 解耦。
  static List<String> get logRing => List<String>.unmodifiable(_logRing);

  /// 成批的原始日志行（满 [logBatchMax] 条或每 250ms 推一批）。
  static Stream<List<String>> get logBatches => _logBatchCtrl.stream;

  /// 计数（`/perf` 或以后的 `/mpv?stats=1` 可以直接读）：
  /// `accepted` 收下几条、`dropped` 被去重/限速丢掉几条、`ring` 当前环里几条。
  static Map<String, int> get logStats => <String, int>{
        'accepted': _logAccepted,
        'dropped': _logDropped,
        'ring': _logRing.length,
      };

  /// 打点出口。playcore 不能反向 import app 的 `infra/trace.dart`（依赖方向
  /// 是 app → playcore），所以由 app 层注入一次 `trace`；没注入时退回 debugPrint。
  static void Function(String tag, String msg)? traceSink;

  static void _mdkTrace(String tag, String msg) {
    final void Function(String, String)? sink = traceSink;
    if (sink != null) {
      sink(tag, msg);
      return;
    }
    debugPrint('[trace] $tag $msg');
  }

  @override
  Stream<bool> get tracksReadyStream => _tracksReadyCtrl.stream;

  @override
  Stream<bool> get completedStream => _completedCtrl.stream;

  // ── 渲染 ───────────────────────────────────────────────────

  /// fvp **没有**面向业务的 `Video` widget（`lib/fvp.dart` 只导出 controller，
  /// 它给 video_player 的适配层也只是 `Texture(textureId:)`）。所以只能自己拼。
  ///
  /// 两条硬约束（龙哥 2026-12-02 定的）：
  /// 1. `textureSize` 拿到之前**不建** `SizedBox(w,h)`
  /// 2. w/h **不缓存在字段里** —— 换集后纹理重建，缓存的就是上一集的尺寸
  ///
  /// 所以尺寸必须在 `ValueListenableBuilder` 里跟着 id 一起取。
  @override
  Widget buildSurface({required BoxFit fit, required Alignment alignment}) {
    // S4：`_viewGen` 一变（= 兜底降级）就整块重建，切到纹理路径。
    return ValueListenableBuilder<int>(
      valueListenable: _viewGen,
      builder: (BuildContext _, int _, Widget? _) {
        // ★ T102 S2：platformView 分支（只加不换，默认值仍是 textureView）。
        if (viewType == MdkViewType.platformView) {
          _buildCalls++;
          return _buildPlatformSurface();
        }
        return _buildTextureSurface(fit: fit, alignment: alignment);
      },
    );
  }

  /// T101 及以前的纹理渲染面（一字未改，只是从 [buildSurface] 里抽出来）。
  Widget _buildTextureSurface({
    required BoxFit fit,
    required Alignment alignment,
  }) {
    // ⚠️ **不要在这里铺不透明黑底。**
    //
    // 首页卡片是「封面在下、视频在上」叠出来的（feed_page 1468/1581）。
    // 2026-12-03 00:10 实测：首页推荐全黑，但 trace 里 `poster.shown` 是正常的 ——
    // 就是这层 `ColoredBox(black)` 把底下的封面盖掉了。
    //
    // 没就绪时返回**透明**占位，让下层封面露出来；播放页自己的背景本来就是黑的，
    // 所以那边观感不变。
    return ValueListenableBuilder<int?>(
      // T89：听**代理** [_texId]，不听 `_p.textureId` —— 后者在 `-8` 重建后
      // 指向已销毁的旧实例，那个 builder 就再也不会重建（画面永久黑）。
      valueListenable: _texId,
      builder: (_, id, _) {
        if (id == null || id < 0) return const SizedBox.expand();
        // 尺寸走 ValueNotifier（见 _surfaceSize 注释），每次解出/换分辨率都会重建，
        // 不依赖 future 的订阅时机。
        return ValueListenableBuilder<Size?>(
          valueListenable: _surfaceSize,
          builder: (_, sz, _) {
            if (sz == null || sz.width <= 0 || sz.height <= 0) {
              return const SizedBox.expand();
            }
            if (const String.fromEnvironment('TRACE') == '1') {
              final binding = '$_mediaTag texture=$id';
              if (_builtTexture != binding) {
                _builtTexture = binding;
                _mdkTrace('mdk.texture.built', '$binding presented=unknown');
              }
            }
            return FittedBox(
              fit: fit,
              alignment: alignment,
              clipBehavior: Clip.hardEdge,
              child: SizedBox(
                width: sz.width,
                height: sz.height,
                child: Texture(textureId: id),
              ),
            );
          },
        );
      },
    );
  }

  /// T102 S2：原生 SurfaceView 渲染面。
  ///
  /// 与纹理路径的三点差别（都是 fvp 自己那条 platformView 分支的同类做法）：
  ///
  /// 1. **不建 Flutter 纹理**：surface 归原生 `FvpVideoView` 持有，按视频分辨率
  ///    `setFixedSize`，合成器在扫出时缩放到视图矩形（`FvpVideoView.java:54-58`）。
  ///    换源时它不销毁 —— 这正是 T102 要的那一条（纹理 id 交接没了）。
  /// 2. **尺寸到手之后才挂平台视图**：fvp 的适配层同样是 prepare + `textureSize`
  ///    都完成才返回 playerId（`video_player_mdk.dart:441-509`），挂早了拿不到
  ///    `setFixedSize` 的宽高。
  /// 3. **不做 `FittedBox` 缩放**：hybrid composition 的平台视图不支持任意几何
  ///    变换/裁剪（fvp 自己也没在 platformView 分支里套 FittedBox），改用
  ///    `Center + AspectRatio` 做 contain。`cover` 的裁剪语义在平台视图下拿不到
  ///    ⇒ 这里一律按 contain 居中，写进回执的偏离清单。
  Widget _buildPlatformSurface() {
    // S4 验收口子：模拟「平台视图建不起来」⇒ 走看门狗降级。
    if (debugBreakPlatformView) return const SizedBox.expand();
    // T114：视图 key 去尺寸 ⇒ 一把走容器路径，**不再**听 `_surfaceSize`
    //（听它就等于把视频分辨率重新接回渲染层，换横竖剧照样整块重建）。
    if (kMdkViewKeyNoSize) return _buildContainerSurface();
    return ValueListenableBuilder<Size?>(
      valueListenable: _surfaceSize,
      builder: (_, Size? sz, _) {
        if (sz == null || sz.width <= 0 || sz.height <= 0) {
          // 尺寸没到手 ⇒ 透明占位（与纹理路径同一条「不铺黑底」纪律）。
          return const SizedBox.expand();
        }
        final int w = sz.width.round();
        final int h = sz.height.round();
        final int handle = _safe ? _p.nativeHandle : 0;
        if (handle == 0) return const SizedBox.expand();
        if (!_platformViewBuilt) {
          // 只打一次：S4 的兜底判据（5s 没挂上 ⇒ 回退纹理）读的就是这个位。
          _platformViewBuilt = true;
          _mdkTrace('mdk.view.built', 'handle=$handle ${w}x$h');
        }
        // key 带 handle + 分辨率：只有换了原生实例（池里换台）或视频分辨率变了
        // 才重建平台视图；同一实例上换源时 key 不变 ⇒ SurfaceView 原地不动。
        return Center(
          child: AspectRatio(
            aspectRatio: w / h,
            child: _MdkSurfaceView(
              key: ValueKey<String>('mdk.sv.$handle.${w}x$h'),
              playerHandle: handle,
              width: w,
              height: h,
              onLease: (lease) => _surfaceLease = lease,
              // T109：平台视图 created 后打回来，驱动 `surfaceAttached`。
              onAttached: _markSurfaceAttached,
            ),
          ),
        );
      },
    );
  }

  /// T114：容器渲染面（`kMdkViewKeyNoSize = true` 时的唯一平台视图路径）。
  ///
  /// 与上面 T102 那条的三点差别：
  ///
  /// 1. **key 只用 handle**：`mdk.sv.$handle`。同一台实例上换源（换集 / 换剧 /
  ///    横↔竖）key 不变 ⇒ SurfaceView 原地不动 ⇒ 没有「拆了再挂」的空窗。
  /// 2. **不套 `AspectRatio(视频比例)`**：外层就是容器的盒子（feed 的竖屏框 /
  ///    播放页的全屏），视频比例由内核 `setAspectRatio(keepAspectRatio)` 负责
  ///    （见 `_openInner`），效果 = contain，超出部分留黑。
  /// 3. **creationParams 跟容器**：逻辑尺寸 × dpr（物理像素）。不用视频分辨率 ——
  ///    那正是 key 会变、surface 会重建的根。`0` 的取舍见 [kMdkSurfaceZeroSize]。
  ///
  /// 已知代价（写进回执）：容器在**运行中**改尺寸（旋转 / 进全屏页）时，
  /// `setFixedSize` 已经钉住缓冲区，`surfaceChanged` 不再上报，画面由合成器
  /// 缩放 —— 清晰度按首次挂载的容器尺寸算，不会重建。
  Widget _buildContainerSurface() {
    return LayoutBuilder(
      builder: (BuildContext ctx, BoxConstraints c) {
        final int handle = _safe ? _p.nativeHandle : 0;
        if (handle == 0) return const SizedBox.expand();
        final double dpr = MediaQuery.maybeOf(ctx)?.devicePixelRatio ?? 1.0;
        int pw = 0;
        int ph = 0;
        if (!kMdkSurfaceZeroSize &&
            c.maxWidth.isFinite &&
            c.maxHeight.isFinite &&
            c.maxWidth > 0 &&
            c.maxHeight > 0) {
          pw = (c.maxWidth * dpr).round();
          ph = (c.maxHeight * dpr).round();
        }
        if (!_platformViewBuilt) {
          // 只打一次：S4 的兜底判据（5s 没挂上 ⇒ 回退纹理）读的就是这个位。
          _platformViewBuilt = true;
          _mdkTrace('mdk.view.built',
              'handle=$handle container=${c.maxWidth.toStringAsFixed(1)}x'
                  '${c.maxHeight.toStringAsFixed(1)} px=${pw}x$ph '
                  'video=${_surfaceSize.value}');
        }
        // 平台视图本身铺满容器（`RenderPlatformView` 是 sizedByParent），
        // 不需要 `Center` / `AspectRatio` 再收一层。
        return _MdkSurfaceView(
          key: ValueKey<String>('mdk.sv.$handle'),
          playerHandle: handle,
          width: pw,
          height: ph,
          onLease: (lease) => _surfaceLease = lease,
          // T109：平台视图 created 后打回来，驱动 `surfaceAttached`。
          onAttached: _markSurfaceAttached,
        );
      },
    );
  }

  /// S4 兜底判据：platformView 是否真的挂上去过（`/perf` 与 `mdk.view.fallback` 都读它）。
  bool _platformViewBuilt = false;

  /// `buildSurface()` 被要求渲染几次（platformView 模式下）。S4 用它区分
  /// 「平台视图建不起来」与「这块 surface 压根没上屏（池里的待机引擎）」。
  int _buildCalls = 0;

  /// S4：渲染面代数。兜底降级（platformView → textureView）后 `+1`，
  /// [buildSurface] 听它重建 —— 否则 `_surfaceSize` 没变、界面不会自己换过去。
  final ValueNotifier<int> _viewGen = ValueNotifier<int>(0);

  /// S4：5 秒兜底看门狗。`_openInner` 末尾按 platformView 模式开表。
  Timer? _viewFallbackTimer;

  /// T105：当前平台视图的释放凭证；`null` = 这台实例从没挂过平台视图。
  _MdkSurfaceLease? _surfaceLease;

  /// T109：渲染面「已就位」的完成信号（见 [surfaceAttached]）。
  final Completer<void> _attachCtrl = Completer<void>();
  bool _surfaceAttached = false;

  /// T109：这台实例的渲染面是否已经可以接帧。
  ///
  /// **为什么要有这一条**：T108 定性 —— 黑窗 = 旧面已 detach、新面未 attach，
  /// 而 `play()` 已经发出去，帧全落在没窗口的地方。起播前等它，就是让
  /// `play()` 落在「新实例的 SurfaceView 已入窗」之后；等不到也只是有界等待
  /// （调用方 300ms 超时照旧往下），不会把起播卡死。
  ///
  /// **完成时机**：`_MdkSurfaceView` 的 `onCreatePlatformView` 回调之后两拍
  /// （32ms）。Android 端 `FvpVideoView.surfaceCreated` 只写 `Log.i`，Dart 侧
  /// 没有回包通道（`fvp-0.40.0:.../FvpVideoView.java:68-74`），入窗 → surfaceCreated
  /// 发生在其后的 vsync，32ms 是能拿到的最贴近的观测点。真正的证明仍然是上机后
  /// `/mpv not rendered` 的增量。
  ///
  /// textureView 模式没有 attach 这回事（纹理在 open 里就绑好）⇒ 立即完成；
  /// `kMdkSwapWaitSurface = false` 时也立即完成（逐字回到旧行为）。
  Future<void> get surfaceAttached {
    if (!kMdkSwapWaitSurface) return Future<void>.value();
    if (_disposed || _nativeReleased) return Future<void>.value();
    if (viewType != MdkViewType.platformView) return Future<void>.value();
    if (_surfaceAttached) return Future<void>.value();
    return _attachCtrl.future;
  }

  /// 平台视图真的入窗了（`_MdkSurfaceView` 的 created 回调打过来）。
  void _markSurfaceAttached() {
    if (_surfaceAttached || _disposed || _nativeReleased) return;
    // 两拍：入窗发生在这一帧，`surfaceCreated` 在下一帧之后。
    Timer(const Duration(milliseconds: 32), () {
      if (_surfaceAttached || _disposed || _nativeReleased) return;
      _surfaceAttached = true;
      if (!_attachCtrl.isCompleted) _attachCtrl.complete();
      _mdkTrace('mdk.surface.attached',
          'handle=${_safe ? _p.nativeHandle : 0} delay=32ms');
    });
  }

  /// S4 验收口子：`--dart-define=MDK_PV_BREAK=1` 时 platformView 分支故意
  /// 返回空占位（模拟「平台视图建不起来」），用来验「自动降级且还能播」。
  /// 正式包不带这个 define ⇒ 恒 false，不影响任何行为。
  static const bool debugBreakPlatformView =
      bool.fromEnvironment('MDK_PV_BREAK');

  /// 开一次 5 秒兜底看门狗（只在 platformView 模式下真的装表）。
  ///
  /// 判据（施工单步骤 4）：**平台视图建不起来**，或**首帧 5s 不出** ⇒ 降级。
  /// 两条都归到同一个「到点还在不在」的检查，避免两个计时器互相打架：
  /// 到点时 `built && firstFrame` 都为真才算成功，否则一律降级。
  void _armViewFallback() {
    _viewFallbackTimer?.cancel();
    _viewFallbackTimer = null;
    if (viewType != MdkViewType.platformView) return;
    _viewFallbackTimer = Timer(const Duration(seconds: 5), () {
      if (_disposed || _nativeReleased) return;
      if (viewType != MdkViewType.platformView) return;
      // 一次都没被要求渲染 ⇒ 这块 surface 根本没上屏（比如池里的待机引擎）：
      // 没有可降级的东西，也不该记成「platformView 建不起来」。
      if (_buildCalls == 0) return;
      final bool built = _platformViewBuilt;
      final bool firstFrame = _firstSizeCleared;
      if (built && firstFrame) return;
      viewType = MdkViewType.textureView; // ← 降级，之后与 T101 完全同路
      _tex.reset();
      _openTexRet = null;
      _mdkTrace(
        'mdk.view.fallback',
        'why=${built ? 'no-first-frame' : 'no-platform-view'} '
            'handle=${_safe ? _p.nativeHandle : 0} '
            'size=${_surfaceSize.value} built=$built firstFrame=$firstFrame',
      );
      _viewGen.value++;
      // 立刻补建一张纹理；补建器本身是有界的（最多 3 次、间隔 300ms），
      // 不成功会自己打 `mdk.texture.giveup`，不会再往这里回灌。
      unawaited(_ensureTexture());
    });
  }
}

/// 平台视图的释放凭证：dispose 回包前引擎已同步执行 FvpVideoView.dispose()。
class _MdkSurfaceLease {
  _MdkSurfaceLease(this.controller);

  final AndroidViewController controller;
  Future<void>? _disposeFuture;

  Future<void> dispose() => _disposeFuture ??= controller.dispose();
}

/// T102：原生 SurfaceView 渲染面。
///
/// 直接复用 **fvp 已经注册好的** `fvp/video-view` 工厂（`FvpPlugin.java:63`），
/// 不另写 Kotlin：`FvpVideoView` 的构造参数就是
/// `{player: 原生 handle, width, height, tunnel}`，`surfaceCreated` 时自己
/// `nativeSetSurface(handle, surfaceId, surface, w, h, tunnel)` ——
/// 也就是说它认的就是我们手里这台 `mdk.Player` 的 native handle，
/// 不需要把 player 交给 fvp 的 `MdkVideoPlayerPlatform` 托管
/// （那条路要 video_player 的 controller 体系，见施工单 §2 步骤 2 的「依赖过深」）。
///
/// 这段 Dart 与 fvp `video_player_mdk.dart:627-671` 的 `buildViewWithOptions`
/// 是同一段逻辑；差别只有两处：creationParams 由我们自己给，以及不做
/// `_platformViewParams` 查表。
class _MdkSurfaceView extends StatefulWidget {
  const _MdkSurfaceView({
    super.key,
    required this.playerHandle,
    required this.width,
    required this.height,
    this.onLease,
    this.onAttached,
  });

  final int playerHandle;
  final int width;
  final int height;
  final ValueChanged<_MdkSurfaceLease>? onLease;

  /// T109：平台视图 created（Android 侧已入窗）时回调一次。
  final VoidCallback? onAttached;

  @override
  State<_MdkSurfaceView> createState() => _MdkSurfaceViewState();
}

class _MdkSurfaceViewState extends State<_MdkSurfaceView> {
  _MdkSurfaceLease? _lease;

  @override
  void deactivate() {
    // 父 State.deactivate 先于子 PlatformViewLink.dispose：先缓存 dispose Future，
    // backend 的释放门才能 await 到真正的平台通道回包。dispose 前必走 deactivate。
    unawaited(_lease?.dispose());
    super.deactivate();
  }

  @override
  Widget build(BuildContext context) {
    final Map<String, Object> params = <String, Object>{
      'player': widget.playerHandle,
      'width': widget.width,
      'height': widget.height,
      // tunnel=false：`true` 会让解码器直出、拿不到 HDR tone mapping 与截图回读，
      // 本项目 `mdk.snapshot`（换集静帧垫片）还靠回读，别开。
      'tunnel': false,
    };
    // SurfaceView 必须走 hybrid composition（`initExpensiveAndroidView`）：
    // TLHC 下 SurfaceView 会画在错误的位置/z 序（fvp 同一处注释）。
    final TextDirection dir =
        Directionality.maybeOf(context) ?? TextDirection.ltr;
    return PlatformViewLink(
      viewType: 'fvp/video-view',
      surfaceFactory: (BuildContext context, PlatformViewController controller) {
        return AndroidViewSurface(
          controller: controller as AndroidViewController,
          gestureRecognizers:
              const <Factory<OneSequenceGestureRecognizer>>{},
          hitTestBehavior: PlatformViewHitTestBehavior.transparent,
        );
      },
      onCreatePlatformView: (PlatformViewCreationParams p) {
        final AndroidViewController controller =
            PlatformViewsService.initExpensiveAndroidView(
          id: p.id,
          viewType: 'fvp/video-view',
          layoutDirection: dir,
          creationParams: params,
          creationParamsCodec: const StandardMessageCodec(),
        );
        final _MdkSurfaceLease lease = _MdkSurfaceLease(controller);
        _lease = lease;
        widget.onLease?.call(lease);
        controller.addOnPlatformViewCreatedListener((int id) {
          p.onPlatformViewCreated(id);
          // T109：平台视图已创建 = Android 侧 SurfaceView 已入窗；
          // 真正的 `surfaceCreated` 在下一帧，见 `_markSurfaceAttached`。
          widget.onAttached?.call();
        });
        controller.create();
        return controller;
      },
    );
  }
}
