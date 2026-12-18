import 'dart:async';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../app/bootstrap.dart';
import '../infra/trace.dart';

/// 启动页（2026-12-18 改）：全屏播放本地开机动画 `assets/brand/launch.mp4`。
///
/// 原来用 fvp/MDK 播，但 MDK SDK 到期后会在片尾往画面上贴一帧
/// 「MDK SDK is outdated」二维码（录屏抽帧确认），所以这一条本地视频改用
/// `video_player`（Android ExoPlayer / iOS AVPlayer），和播放主链路解耦。
///
/// 预加载（[BootstrapService.prepare]）和视频并行跑：
///   · 视频播完 + 预加载完成 → 切到主界面；
///   · 视频打不开（缺 asset / 解码失败）→ 退回「图标 + 痞帅兔 + 加载中」静态页，
///     不卡启动；
///   · 兜底超时 12 秒：视频异常卡住也会放行。
class LaunchPage extends StatefulWidget {
  const LaunchPage({super.key, required this.onReady});

  final VoidCallback onReady;

  @override
  State<LaunchPage> createState() => _LaunchPageState();
}

class _LaunchPageState extends State<LaunchPage> {
  final _svc = BootstrapService.instance;
  final Stopwatch _sw = Stopwatch();
  bool _handed = false;
  bool _prepared = false;
  bool _videoDone = false;
  bool _videoFailed = false;
  VideoPlayerController? _vc;
  bool _videoReady = false;

  @override
  void initState() {
    super.initState();
    _svc.addListener(_onBootstrap);
    _sw.start();
    unawaited(_startBootstrap());
    unawaited(_startVideo());
  }

  Future<void> _startBootstrap() async {
    await _svc.prepare();
    _prepared = true;
    if (mounted) setState(() {});
    _maybeHandoff();
  }

  void _onBootstrap() {
    if (mounted) setState(() {});
  }

  Future<void> _startVideo() async {
    try {
      final ctrl = VideoPlayerController.asset('assets/brand/launch.mp4');
      _vc = ctrl;
      await ctrl.initialize();
      if (!mounted) return;
      await ctrl.setVolume(0);
      await ctrl.setLooping(false);
      ctrl.addListener(_onVideoTick);
      setState(() => _videoReady = true);
      await ctrl.play();
      // 兜底：视频 12 秒还没播完也放行，别卡死在开机页
      Future<void>.delayed(const Duration(seconds: 12), () {
        if (!_videoDone) _finishVideo();
      });
    } catch (e) {
      trace('launch.video.err', '$e');
      _finishVideo(failed: true);
    }
  }

  void _onVideoTick() {
    final c = _vc;
    if (c == null || _videoDone) return;
    final v = c.value;
    if (v.hasError) {
      trace('launch.video.err', '${v.errorDescription}');
      _finishVideo(failed: true);
      return;
    }
    if (!v.isInitialized) return;
    final int dur = v.duration.inMilliseconds;
    if (dur > 0 && v.position.inMilliseconds >= dur - 80) {
      try {
        c.pause();
      } catch (_) {}
      _finishVideo();
    }
  }

  void _finishVideo({bool failed = false}) {
    _videoDone = true;
    _videoFailed = failed;
    if (mounted) setState(() {});
    _maybeHandoff();
  }

  void _maybeHandoff() {
    if (_handed || !_prepared || !_videoDone) return;
    _handoff();
  }

  void _handoff() {
    if (_handed) return;
    _handed = true;
    trace('launch.ready', '${_sw.elapsedMilliseconds}ms');
    if (mounted) setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onReady();
    });
  }

  @override
  void dispose() {
    _svc.removeListener(_onBootstrap);
    final c = _vc;
    _vc = null;
    if (c != null) {
      try {
        c.removeListener(_onVideoTick);
      } catch (_) {}
      unawaited(c.dispose());
    }
    super.dispose();
  }

  Widget _fallback() {
    return Container(
      color: const Color(0xFF0B1220),
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Image.asset(
            'assets/brand/heihei_logo.png',
            width: 140,
            height: 140,
            fit: BoxFit.contain,
          ),
          const SizedBox(height: 18),
          const Text(
            '痞帅兔',
            style: TextStyle(
              fontSize: 26,
              fontWeight: FontWeight.w600,
              letterSpacing: 2,
              color: Color(0xFFF3EFE7),
            ),
          ),
          const SizedBox(height: 14),
          const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: Colors.white54,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = _vc;
    final bool ready = _videoReady && c != null && c.value.isInitialized;
    return Scaffold(
      backgroundColor: const Color(0xFF070B12),
      body: _videoFailed
          ? _fallback()
          : Stack(
              fit: StackFit.expand,
              children: [
                if (ready)
                  ClipRect(
                    child: FittedBox(
                      fit: BoxFit.cover,
                      clipBehavior: Clip.hardEdge,
                      child: SizedBox(
                        width: c.value.size.width,
                        height: c.value.size.height,
                        child: VideoPlayer(c),
                      ),
                    ),
                  )
                else
                  const Center(
                    child: SizedBox(
                      width: 26,
                      height: 26,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white54,
                      ),
                    ),
                  ),
              ],
            ),
    );
  }
}
