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
    _bind();
  }

  final mdk.Player _p = mdk.Player();

  bool _disposed = false;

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

  /// 被关掉之前的音轨号（重开时按它恢复；关掉后 mediaInfo 查不到）。
  int? _audioTrackIndex;

  @override
  Map<String, int>? get eventStats => Map<String, int>.unmodifiable(_evCats);

  /// 开关音轨：关 = `setActiveTracks(audio, [])`；开 = 选回首条音轨。
  ///
  /// ⚠️ MDK 要求 `setMedia()` 之后再调，所以预热里必须在 open 完成之后调用。
  /// 拿不到音轨列表（还没 loaded）时直接返回，不报错。
  @override
  Future<void> setAudioEnabled(bool on) async {
    if (_disposed) return;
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
      if (_disposed) return;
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

  @override
  Future<void> open(
    String url, {
    Duration? start,
    Map<String, String>? headers,
    bool play = false,
  }) async {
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
    _sizeCtrl.add(null);

    // HTTP 头必须在 `media =` 之前设，否则不作用于本次打开。
    // 属性名 `avio.headers`、格式 `Key: value\r\n` 是 fvp 自己的 video_player
    // 适配层用的写法（`video_player_mdk.dart:412-417`），不是猜的。
    //
    // 为什么不能「先忽略 headers」：会话层的 `_headersFor()` 除了 UA 还会给
    // 黄果（tjyyjk.cn）追加 `x-cdn-auth` —— 那是每集下发的 CDN 鉴权值，
    // 丢了就是 403，不是「能不能播」的问题。
    if (headers != null && headers.isNotEmpty) {
      final sb = StringBuffer();
      headers.forEach((k, v) => sb.write('$k: $v\r\n'));
      _p.setProperty('avio.headers', sb.toString());
    } else {
      _p.setProperty('avio.headers', '');
    }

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
      throw StateError('MDK prepare failed: r=$r');
    }

    // 纹理必须主动建：fvp 注释「Texture will be created when media is loaded
    // and mediaInfo.video is not empty」，光等 textureId 不会自己变。
    await _p.updateTexture();

    _emitSize();
    final d = _infoDuration();
    if (d > Duration.zero) {
      _durMs = d.inMilliseconds;
      _durCtrl.add(d);
    }

    if (play) {
      _p.state = mdk.PlaybackState.playing;
    }
  }

  @override
  Future<void> play() async {
    _selfStop = false;
    _userPaused = false;
    _p.state = mdk.PlaybackState.playing;
  }

  @override
  Future<void> pause() async {
    _userPaused = true;
    _p.state = mdk.PlaybackState.paused;
  }

  @override
  Future<void> seek(Duration position) async {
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
    _p.setNext(url);
  }

  String? _nextUrl;

  @override
  Future<void> next() async {
    final u = _nextUrl;
    if (u == null) return;
    // 回滚场景下就是「重新开一路」——不等价 playlist-next（会重建解码器），
    // 但这是死路径，不做降级也不打点。
    await open(u);
  }

  @override
  Future<void> playOrPause() async {
    if (_p.state == mdk.PlaybackState.playing) {
      await pause();
    } else {
      await play();
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    // ⚠️ 量纲：接口 0..100，fvp 是 0..1。漏了这个除法就是 100 倍音量。
    _p.volume = (volume / 100).clamp(0.0, 1.0);
  }

  @override
  Future<void> setRate(double rate) async {
    _p.playbackRate = rate;
  }

  @override
  Future<void> setProperty(String key, String value) async {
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

  @override
  Future<Uint8List?> screenshot({String format = 'image/jpeg'}) async {
    // fvp `snapshot()` 返回的是 **raw RGBA**（stride = width*4），不是编码图片；
    // 而调用方（`video_player_view.dart:2289 Image.memory`）只吃编码字节。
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
    _disposed = true;
    _selfStop = true;
    _posTimer?.cancel();
    _posTimer = null;
    _surfaceSize.dispose();
    _p.state = mdk.PlaybackState.stopped;
    await _p.disposeAsync();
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
  Duration get position => Duration(milliseconds: _p.position);

  @override
  Duration get duration => _infoDuration();

  @override
  double get volume => _p.volume * 100;

  @override
  bool get playing => _p.state == mdk.PlaybackState.playing;

  @override
  Size? get videoSize => _sizeFromInfo();

  Duration _infoDuration() {
    final int ms = _p.mediaInfo.duration;
    return ms > 0 ? Duration(milliseconds: ms) : Duration.zero;
  }

  Size? _sizeFromInfo() {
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
      if (_lastBuffering) {
        _lastBuffering = false;
        if (!_bufferingCtrl.isClosed) _bufferingCtrl.add(false);
        _evCats['buffering.clear'] = (_evCats['buffering.clear'] ?? 0) + 1;
      }
    }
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

  /// MDK 没有把内核日志吐到 Dart 的通道（`setGlobalOption(LogLevel)` 只控制
  /// 原生侧输出，走 logcat / Xcode console）。这里给空流，不假装有。
  @override
  Stream<PlayerLogLine> get logStream => const Stream<PlayerLogLine>.empty();

  @override
  Stream<bool> get tracksReadyStream => _p.onMediaStatus.map((e) {
        final s = e.newValue;
        if (!s.test(mdk.MediaStatus.loaded) && !s.test(mdk.MediaStatus.prepared)) {
          return false;
        }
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
