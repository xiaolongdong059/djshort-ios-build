import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:fvp/mdk.dart' as mdk;

import 'play_backend.dart';
import 'mdk_offmain.dart';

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
class MdkBackend implements PlayBackend {
  MdkBackend() {
    // 裸建 Player 绕过了 fvp 的 video_player 适配层，
    // 那条 ['AMediaCodec','FFmpeg','dav1d'] 默认清单从未执行
    // （video_player_mdk.dart:397 只在 `_decoders != null` 时才下发），
    // /mpv 里只有 "creating video decoder: auto..." → FFmpeg。
    // 这一行补回清单。DV 场景后续可试 AMediaCodec:dv=1。
    //
    // 语句只能放在构造体里：类体顶层不允许表达式语句。字段初始化先于构造体，
    // 所以这里 `_p` 已构造完成、且 `_bind()` 还没跑（早于任何 setMedia）。
    _p.videoDecoders = const ['AMediaCodec', 'FFmpeg', 'dav1d'];
    _bind();
  }

  final mdk.Player _p = mdk.Player();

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

  final _posCtrl = StreamController<Duration>.broadcast();
  final _durCtrl = StreamController<Duration>.broadcast();
  final _playingCtrl = StreamController<bool>.broadcast();
  final _bufferingCtrl = StreamController<bool>.broadcast();
  final _completedCtrl = StreamController<bool>.broadcast();
  final _errorCtrl = StreamController<String?>.broadcast();
  final _sizeCtrl = StreamController<Size?>.broadcast();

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


  void _bind() {
    _p.onStateChanged.listen((e) {
      if (_disposed) return;
      _lastPlaying = e.newValue == mdk.PlaybackState.playing;
      _playingCtrl.add(_lastPlaying);
      // `prepare()` 的注释：出错时 state 会落到 stopped。
      // 主动 dispose 不算，别把正常收尾报成错误。
      if (e.newValue == mdk.PlaybackState.stopped && !_selfStop) {
        _errorCtrl.add('mdk.state.stopped');
      }
    });

    _p.onMediaStatus.listen((e) {
      if (_disposed) return;
      final s = e.newValue;
      _lastBuffering = s.test(mdk.MediaStatus.buffering) ||
          s.test(mdk.MediaStatus.stalled);
      _bufferingCtrl.add(_lastBuffering);
      if (s.test(mdk.MediaStatus.end)) {
        _eofFired = true;
        _completedCtrl.add(true);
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
    });

    _p.onEvent.listen((e) {
      if (_disposed) return;
      // 诊断：按 category 计数（见 eventStats 注释）
      _evCats[e.category] = (_evCats[e.category] ?? 0) + 1;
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
    });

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
      final p = Duration(milliseconds: _p.position);
      if (p != _lastPos) {
        _resyncIfAdvancing(p);
        _lastPos = p;
        if (!_posCtrl.isClosed) _posCtrl.add(p);
      }
      _checkEofFallback(p);
    });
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
  void _checkEofFallback(Duration p) {
    // 护栏（改动五）：`_p.mediaInfo` 是原生调用，实例已释放时直接返回。
    if (!_safe) return;
    // ⚠️ 不能只信 `_p.mediaInfo.duration`：1.0.36 真机复测（12:24）片尾仍卡，
    // 同一时刻上层打点是 `dur=0` —— 内核在 EOF 之后会把 mediaInfo 清掉。
    // 所以用「最后一次有效时长」兜住（`_durMs` 由 open/状态回调写入）。
    final int live = _p.mediaInfo.duration;
    final int durMs = live > 1000 ? live : _durMs;
    if (durMs <= 1000 || _eofFired) {
      _stalledTicks = 0;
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
    _completedCtrl.add(true);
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
      if (!ok) await _releaseNative();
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
    if (!_disposed) {
      try {
        _p.state = mdk.PlaybackState.stopped;
      } catch (_) {}
    }
    try {
      await _p.disposeAsync();
    } catch (_) {}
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
    _lastPos = Duration.zero;
    _lastSize = null;
    _eofFired = false;
    _stalledTicks = 0;
    _lastBuffering = false;
    _userPaused = false;
    _lastPlaying = false;
    _durMs = 0;
    _audioTrackIndex = null;
    _firstSizeCleared = false;
    _dvTraced = false;
    _decoderName = null;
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
    try {
      await setMediaOffMain(_p.nativeHandle, url);
    } catch (e) {
      offMain = false;
      _p.media = url;
    }
    debugPrint('[mdk] setMedia offMain=$offMain '
        '${swSet.elapsedMilliseconds}ms');
    // 注意：走 offMain 时 fvp 自己的 `_media` 字段没被更新（`Player.media` getter
    // 会返回空串）。本类不读它；fvp 内部只在 `setMedia(url, type)` 里比较，
    // 那条路本项目不用。副作用可接受，换来的主线程不阻塞。

    // prepare：加载 + 解出首帧后停在 paused。
    // 返回值：0 成功；-1 已在加载/已加载（**不算失败**）；-4 位置越界；-10 内部错误。
    final int r = await _p.prepare(position: start?.inMilliseconds ?? 0);
    if (r < 0 && r != -1) {
      _errorCtrl.add('mdk.prepare.failed r=$r');
      // 这里**不**手写 dispose：交给 [open] 的 finally（`_releaseNative`）。
      // 手写只会覆盖这一条路径，其余失败路径照样漏。
      throw StateError('MDK prepare failed: r=$r');
    }

    // 纹理必须主动建：fvp 注释「Texture will be created when media is loaded
    // and mediaInfo.video is not empty」，光等 textureId 不会自己变。
    await _p.updateTexture();

    _emitSize();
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
      _p.state = mdk.PlaybackState.playing;
    }
    // ⚠️ 接口是 Duration，MDK 要毫秒 int。写成 `.inSeconds` 会静默差 1000 倍。
    await _p.seek(position: position.inMilliseconds);
    _lastPos = position;
    if (!_posCtrl.isClosed) _posCtrl.add(position);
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
  /// **两条一起设**，这是 POC（`lib/poc/mdk_poc_page.dart`）在真机上验过的写法：
  ///   ① `Player.setProperty('avformat.decryption_key', …)`
  ///   ② `setGlobalOption('avformat', 'decryption_key=…')`
  /// 只设 ① 在 POC 里没验过，别自己简化成一条。
  ///
  /// 必须在 `media =` 之前调用（与 `avio.headers` 同理）：设在之后不报错，
  /// 只是这次打开用的是旧 key（或没有 key），症状是花屏 / `codec ''`。
  @override
  Future<void> setDecryptionKey(String? keyHex) async {
    if (!_guard('setDecryptionKey')) return;
    final key = (keyHex ?? '').trim();
    final String v = key.isEmpty ? '' : key;
    _p.setProperty('avformat.decryption_key', v);
    mdk.setGlobalOption('avformat', 'decryption_key=$v');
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
    _surfaceSize.dispose();
    // 一次失败的 [open] 可能已经释放过原生实例（fvp #400 的兜底），
    // 重复 `disposeAsync()` 在 fvp 侧会撞已销毁的 presenter。
    if (nativeAlive) {
      _nativeReleased = true;
      _p.state = mdk.PlaybackState.stopped;
      await _p.disposeAsync();
    }
    await _posCtrl.close();
    await _durCtrl.close();
    await _playingCtrl.close();
    await _bufferingCtrl.close();
    await _completedCtrl.close();
    await _errorCtrl.close();
    await _sizeCtrl.close();
  }

  // ── 状态 ───────────────────────────────────────────────────

  @override
  Duration get position =>
      // 护栏（改动五）：`_p.position` 是原生调用。原生没了给最后一次采样值
      // （`_lastPos` 由 100ms 轮询写），而不是 0 —— 0 会让会话层判成「回到开头」。
      _safe ? Duration(milliseconds: _p.position) : _lastPos;

  @override
  Duration get duration => _infoDuration();

  @override
  double get volume {
    if (!_safe) return _volCache * 100; // 护栏（改动五）：别把音量读成 0
    _volCache = _p.volume;
    return _volCache * 100;
  }

  @override
  bool get playing => _p.state == mdk.PlaybackState.playing;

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
    if (s == _lastSize) return;
    _lastSize = s;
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
  Stream<bool> get tracksReadyStream => _p.onMediaStatus.map((e) {
        final s = e.newValue;
        if (!s.test(mdk.MediaStatus.loaded) && !s.test(mdk.MediaStatus.prepared)) {
          return false;
        }
        // 护栏（改动五）：`mediaInfo` 是原生调用，实例已释放时别再碰。
        if (!_safe) return false;
        final info = _p.mediaInfo;
        return (info.video?.isNotEmpty ?? false) ||
            (info.audio?.isNotEmpty ?? false);
      });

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
    // ⚠️ **不要在这里铺不透明黑底。**
    //
    // 首页卡片是「封面在下、视频在上」叠出来的（feed_page 1468/1581）。
    // 2026-12-03 00:10 实测：首页推荐全黑，但 trace 里 `poster.shown` 是正常的 ——
    // 就是这层 `ColoredBox(black)` 把底下的封面盖掉了。
    //
    // 没就绪时返回**透明**占位，让下层封面露出来；播放页自己的背景本来就是黑的，
    // 所以那边观感不变。
    return ValueListenableBuilder<int?>(
      valueListenable: _p.textureId,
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
}
