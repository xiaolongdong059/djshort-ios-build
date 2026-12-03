import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'play_backend.dart';

/// media_kit（libmpv）实现。
///
/// **这个类只做转发。** 任何 mpv 参数都不许在这里改 —— 现有 12 个
/// `setProperty` 的 key/value 全部由 [PlaybackSession] 决定，本类只负责落到
/// 原生 platform 上，落点与阶段 1 之前逐字一致（`platform` 是 `NativePlayer`
/// 才落，否则跳过）。
///
/// ## hwdec 的坑（务必保留）
/// `hwdec` 只能在 [VideoController] 创建时落下去：media_kit 在 controller
/// 构造里 `setProperty('hwdec', configuration.hwdec)`，之后再在 Player 上设会被
/// 覆盖回 `auto-safe`。所以 `enableHardwareAcceleration` / `hwdec` 两个参数
/// 由构造方传进来，**构造路径不许绕过**。
class MpvBackend implements PlayBackend {
  MpvBackend({
    bool verboseLog = false,
    required bool enableHardwareAcceleration,
    String? hwdec,
  }) : _player = Player(
          configuration: PlayerConfiguration(
            // 默认 warn：只留 error 会把「缓冲不足」「分片加载慢」滤掉。
            logLevel: verboseLog ? MPVLogLevel.v : MPVLogLevel.warn,
          ),
        ) {
    _controller = VideoController(
      _player,
      configuration: VideoControllerConfiguration(
        enableHardwareAcceleration: enableHardwareAcceleration,
        hwdec: hwdec,
      ),
    );
  }

  final Player _player;
  late final VideoController _controller;

  /// 渲染层专用：阶段 1 的 `video_player_view.dart` 还在直接吃 `VideoController`
  /// （`Video(controller:)` / `controller.player.screenshot()`）。阶段 3 接
  /// [buildSurface] 之后这个 getter 就该消失。
  VideoController get controller => _controller;

  /// mpv 专用逃生口：`getProperty` / `handle` 这类**诊断**能力不上接口
  /// （MDK 没有对应物），会话层自己 `is NativePlayer` 判一下再用。
  /// 阶段 3 待清理。
  Object? get nativePlatform => _player.platform;

  // ── 播放控制 ────────────────────────────────────────────────

  @override
  Future<void> open(
    String url, {
    Duration? start,
    Map<String, String>? headers,
    bool play = false,
  }) {
    return _player.open(
      Media(url, start: start, httpHeaders: headers),
      play: play,
    );
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  @override
  Future<void> add(String url, {Map<String, String>? headers}) =>
      _player.add(Media(url, httpHeaders: headers));

  @override
  Future<void> next() => _player.next();

  @override
  Future<void> playOrPause() => _player.playOrPause();

  @override
  Future<Uint8List?> screenshot({String format = 'image/jpeg'}) =>
      _player.screenshot(format: format);

  @override
  Future<void> setVolume(double volume) => _player.setVolume(volume);

  @override
  Future<void> setRate(double rate) => _player.setRate(rate);

  @override
  Future<void> setProperty(String key, String value) async {
    final p = _player.platform;
    if (p is! NativePlayer) return;
    await p.setProperty(key, value);
  }

  /// 等价于改造前 `_openWhenSurfaceReady` 里那句
  /// `await controller.platform.future.timeout(5s)`。
  ///
  /// **异常打印留在本类内部**：原来那行
  /// `[player] controller platform timeout: $e` 是安卓排查超时的唯一线索，
  /// 改成 bool 之后千万别把 `$e` 丢了。外层只判真假。
  @override
  Future<bool> waitSurfaceReady({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    try {
      await _controller.platform.future.timeout(timeout);
      return true;
    } catch (e) {
      debugPrint('[player] controller platform timeout: $e');
      return false;
    }
  }

  /// libmpv 的 CENC 通道：`demuxer-lavf-o`（`k=v,k2=v2` 形式）。
  ///
  /// 与阶段 1 之前 `_applyHgKey` 里那条**逐字一致**（两个 key 名都设，
  /// 多传一个没有副作用，少传一个就可能正好漏掉生效的那个）。
  /// `null` / 空串 = 清除。
  @override
  Future<void> setDecryptionKey(String? keyHex) async {
    final key = (keyHex ?? '').trim();
    await setProperty(
      'demuxer-lavf-o',
      key.isEmpty ? '' : 'decryption_key=$key,cenc_decryption_key=$key',
    );
  }

  @override
  bool get hasNativeProperties => _player.platform is NativePlayer;

  @override
  String get platformName => '${_player.platform.runtimeType}';

  @override
  Future<void> dispose() => _player.dispose();

  // ── 状态 ───────────────────────────────────────────────────

  @override
  Duration get position => _player.state.position;

  @override
  Duration get duration => _player.state.duration;

  @override
  double get volume => _player.state.volume;

  @override
  bool get playing => _player.state.playing;

  @override
  Size? get videoSize {
    final w = _player.state.width;
    final h = _player.state.height;
    // media_kit 的 width/height 是 int?，0（和 null）都表示「还不知道」。
    // 必须变 null，不许变 Size(0,0)。
    if (w == null || h == null || w <= 0 || h <= 0) return null;
    return Size(w.toDouble(), h.toDouble());
  }

  // ── 流 ─────────────────────────────────────────────────────

  @override
  Stream<Size?> get videoSizeStream => _player.stream.videoParams.map((v) {
        final dw = v.dw ?? 0;
        final dh = v.dh ?? 0;
        if (dw <= 0 || dh <= 0) return null;
        return Size(dw.toDouble(), dh.toDouble());
      });

  @override
  Stream<Duration> get positionStream => _player.stream.position;

  @override
  Stream<Duration> get durationStream => _player.stream.duration;

  @override
  Stream<bool> get playingStream => _player.stream.playing;

  @override
  Stream<bool> get bufferingStream => _player.stream.buffering;

  @override
  Stream<String?> get errorStream => _player.stream.error;

  @override
  Stream<PlayerLogLine> get logStream => _player.stream.log.map(
        (e) => PlayerLogLine(
          level: e.level,
          prefix: e.prefix,
          text: e.text,
        ),
      );

  @override
  Stream<bool> get tracksReadyStream => _player.stream.tracks.map(
        (t) => t.video.isNotEmpty || t.audio.isNotEmpty,
      );

  @override
  Stream<bool> get completedStream => _player.stream.completed;

  /// media_kit 没有事件分类流，这条诊断对它无意义。
  @override
  Map<String, int>? get eventStats => null;

  /// mpv 的 aid：`auto` 选第一条，`no` 关掉音频。
  @override
  Future<void> setAudioEnabled(bool on) async {
    await setProperty('aid', on ? 'auto' : 'no');
  }

  // ── 渲染 ───────────────────────────────────────────────────

  /// **安卓唯一的渲染实现**（2026-12-02 阶段 3 统一，全仓只剩这一处 `Video(...)`）。
  ///
  /// `video_player_view` 的 3 处（含双纹理叠放）和 `feed_page` 的相邻页待机纹理
  /// 全部调本方法 —— 只留一份实现，杜绝「一边改了另一边忘了」的漂移
  /// （那种 bug 的表现是：feed 的待机纹理切后台被暂停、播放页的不会，只在安卓）。
  ///
  /// ⚠️ 改这里的参数必须对照 git 历史里 `video_player_view.dart`
  /// 改造前的三处 `Video(...)`（原 2227 / 2238 / 2249）原样对齐，尤其
  /// `pauseUponEnteringBackgroundMode: false` —— 漏了就是 C21 那个坑。
  @override
  Widget buildSurface({required BoxFit fit, required Alignment alignment}) {
    return Video(
      controller: _controller,
      controls: NoVideoControls,
      fit: fit,
      alignment: alignment,
      fill: const Color(0xFF000000),
      pauseUponEnteringBackgroundMode: false,
      resumeUponEnteringForegroundMode: false,
    );
  }
}
