// MDK 播放页（2026-12-02）
//
// ## 为什么要有这个页面
//
// libmpv 那条路对红果的一部分剧**打不开**：`vd: Failed to initialize a decoder
// for codec ''`。同一部剧、同一条 360p 地址，MDK 能 `prepare=0` 并出画面
// （见 `lib/poc/mdk_poc_page.dart` 的真机结果），差别在 CENC 密钥的注入方式。
//
// 不把 MDK 塞进 `PlaybackSession`（7000+ 行、和 media_kit 的 API 深度耦合），
// 而是做成**独立播放页**：只在 media_kit 失败时进来，能播的剧仍然走老内核。
// 这样零回归风险，删文件就能退。
//
// ## 能力（够用即止）
//   · 取流（复用 `LocalSource.hgPlayLocal`，含 CENC key）
//   · 播放 / 暂停 / 拖动进度 / 上一下一集 / 自动连播
//   · 竖屏短剧铺满，横屏片 contain 居中
//
// ## 不做（留给后续）
//   · 弹幕、倍速、投屏、画中画、续播进度落盘
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:fvp/mdk.dart' as mdk;

import '../data/local/local_source.dart';
import '../app/license.dart';
import '../app/play_gate.dart';
import '../widgets/activate_dialog.dart';
import '../infra/trace.dart';

class MdkPlayerPage extends StatefulWidget {
  const MdkPlayerPage({
    super.key,
    required this.sid,
    required this.title,
    this.epIndex = 0,
    this.totalEps = 0,
    this.remark = '',
  });

  /// 红果剧 id（19 位数字）。
  final String sid;
  final String title;

  /// 0 基集号。
  final int epIndex;
  final int totalEps;
  final String remark;

  @override
  State<MdkPlayerPage> createState() => _MdkPlayerPageState();
}

class _MdkPlayerPageState extends State<MdkPlayerPage> {
  mdk.Player? _p;
  Size? _size;
  int _ep = 0;
  bool _loading = true;
  bool _uiOn = true;
  String? _err;
  String _def = '';

  int _posMs = 0;
  int _durMs = 0;
  bool _advancing = false;
  Timer? _tick;
  Timer? _hide;

  @override
  void initState() {
    super.initState();
    _ep = widget.epIndex;
    // T133：MDK 独立播放页是取流旁路，同样要过激活门；挪到首帧后弹窗。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_open(_ep));
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    _hide?.cancel();
    _p?.dispose();
    super.dispose();
  }

  Future<void> _stop() async {
    _tick?.cancel();
    _tick = null;
    final p = _p;
    _p = null;
    try {
      await p?.disposeAsync();
    } catch (_) {}
  }

  Future<void> _open(int ep) async {
    trace('mdk.open', 'sid=${widget.sid} ep=$ep');
    // T133：MDK 页直接调 LocalSource 取流（不走 PlaybackSession），单独补门。
    if (!await ensurePlayAllowed(context, ep)) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _err = '第 ${ep + 1} 集需要激活后观看';
      });
      return;
    }
    setState(() {
      _loading = true;
      _err = null;
      _posMs = 0;
      _durMs = 0;
    });
    await _stop();

    try {
      // **集号要转 1 基**：`LocalSource.hgPlayLocal(sid, ep)` 的 ep 是 1 基
      //（POC 页输入框默认就是 1）。本页内部用 0 基（显示「第N集」/判断还有没有下一集），
      // 直接传 0 会 RangeError：`Not in inclusive range 0..80: -1`。
      final r = await LocalSource.hgPlayLocal(widget.sid, ep + 1);
      if (!mounted) return;
      if (r == null || !r.ok) {
        setState(() {
          _loading = false;
          _err =
              '取流失败：${r?.errCode ?? "null"} ${r?.error ?? ""}（看 trace 断在哪）';
        });
        return;
      }
      final streams =
          r.streams.where((e) => e.url.trim().startsWith('http')).toList();
      if (streams.isEmpty) {
        setState(() {
          _loading = false;
          _err = '没有可播地址';
        });
        return;
      }
      final pick =
          streams.firstWhere((e) => e.playable, orElse: () => streams.first);

      final p = mdk.Player();
      _p = p;
      // 解码器：安卓不设，MDK 默认 AMediaCodec 优先（POC 实测可出画面）。
      if (r.key.isNotEmpty) {
        // CENC 两个属性名都给（POC 实证：真正生效的是新版名）。
        p.setProperty('avformat.decryption_key', r.key);
        p.setProperty('avformat.cenc_decryption_key', r.key);
      }
      p.setProperty('avformat.timeout', '10000');
      p.media = pick.url;
      final pr = await p.prepare();
      if (!mounted) return;
      if (pr < 0) {
        setState(() {
          _loading = false;
          _err = 'MDK prepare 失败 r=$pr';
        });
        return;
      }
      // **顺序很关键**（POC 页实测）：prepare → state=playing → textureSize
      // → updateTexture。反过来（先建纹理再起播）会拿到一个空纹理，界面全黑，
      // 日志却一切正常（`mdk.playing ... 640x360`）—— 这一版就踩了这个坑。
      p.state = mdk.PlaybackState.playing;
      final size = await p.textureSize;
      final tid = await p.updateTexture();
      if (!mounted) return;
      if (tid < 0 || size == null) {
        setState(() {
          _loading = false;
          _err = '建纹理失败 tid=$tid size=$size';
        });
        return;
      }
      p.state = mdk.PlaybackState.playing;
      p.volume = 1.0;
      setState(() {
        _size = size;
        _ep = ep;
        _def = pick.definition;
        _loading = false;
      });      trace('mdk.playing',
          'ep=$ep def=${pick.definition} ${size.width.toInt()}x${size.height.toInt()}');
      _startTick();
      _scheduleHide();
    } catch (e) {
      trace('mdk.open.err', '$e');
      if (!mounted) return;
      setState(() {
        _loading = false;
        _err = '打开失败：$e';
      });
    }
  }

  void _startTick() {
    _tick?.cancel();
    _tick = Timer.periodic(const Duration(milliseconds: 300), (_) {
      final p = _p;
      if (p == null || !mounted) return;
      final pos = p.position;
      var dur = 0;
      try {
        dur = p.mediaInfo.duration;
      } catch (_) {}
      if (pos != _posMs || dur != _durMs) {
        setState(() {
          _posMs = pos;
          if (dur > 0) _durMs = dur;
        });
      }
      // 播完自动下一集：留 400ms 余量，避免最后一帧被切掉（这次改的就是这个毛病）
      if (!_advancing && _durMs > 0 && pos >= _durMs - 400) {
        _advancing = true;
        unawaited(_next());
      }
    });
  }

  bool get _hasNext => widget.totalEps <= 0 || _ep + 1 < widget.totalEps;

  Future<void> _next() async {
    if (!_hasNext) {
      _advancing = false;
      return;
    }
    await _open(_ep + 1);
    _advancing = false;
  }

  Future<void> _prev() async {
    if (_ep <= 0) return;
    await _open(_ep - 1);
  }

  void _togglePlay() {
    final p = _p;
    if (p == null) return;
    final playing = p.state == mdk.PlaybackState.playing;
    p.state = playing ? mdk.PlaybackState.paused : mdk.PlaybackState.playing;
    setState(() {});
    _scheduleHide();
  }

  void _scheduleHide() {
    _hide?.cancel();
    _hide = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _uiOn = false);
    });
  }

  void _toggleUi() {
    setState(() => _uiOn = !_uiOn);
    if (_uiOn) _scheduleHide();
  }

  String _fmt(int ms) {
    final s = (ms / 1000).round();
    final m = s ~/ 60;
    final r = s % 60;
    return '${m.toString().padLeft(2, '0')}:${r.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final size = _size;
    final playing = _p?.state == mdk.PlaybackState.playing;
    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _toggleUi,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // 用 `textureId` 这个 ValueNotifier 渲染，而不是自己缓存 id：
            // MDK 在起播后会重建纹理（例如换集），缓存值会停在旧 id 上变黑。
            if (_p != null && size != null)
              Center(
                child: AspectRatio(
                  aspectRatio: size.width / size.height,
                  child: ValueListenableBuilder<int?>(
                    valueListenable: _p!.textureId,
                    builder: (_, id, __) => id == null || id < 0
                        ? const SizedBox.shrink()
                        : Texture(textureId: id),
                  ),
                ),
              ),
            if (_loading)
              const Center(
                child: SizedBox(
                  width: 28,
                  height: 28,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white70,
                  ),
                ),
              ),
            if (_err != null) _buildError(),
            if (_uiOn) _buildChrome(playing),
          ],
        ),
      ),
    );
  }

  Widget _buildError() {
    return ColoredBox(
      color: Colors.black87,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, color: Colors.white54, size: 40),
              const SizedBox(height: 12),
              Text(
                _err ?? '',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70, fontSize: 13),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  TextButton(
                    onPressed: () => unawaited(_open(_ep)),
                    child: const Text('重试'),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('返回'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildChrome(bool playing) {
    return Column(
      children: [
        // 顶部：返回 + 剧名 + 集号
        SafeArea(
          bottom: false,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(
              children: [
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.arrow_back_ios_new,
                      color: Colors.white, size: 20),
                ),
                Expanded(
                  child: Text(
                    '${widget.title}  第${_ep + 1}集',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 15),
                  ),
                ),
                if (_def.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: Text(
                      'MDK $_def',
                      style: const TextStyle(
                          color: Colors.white54, fontSize: 11),
                    ),
                  ),
              ],
            ),
          ),
        ),
        const Spacer(),
        // 底部：进度 + 选集
        Container(
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.bottomCenter,
              end: Alignment.topCenter,
              colors: [Colors.black54, Colors.transparent],
            ),
          ),
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    IconButton(
                      onPressed: playing ? _togglePlay : _togglePlay,
                      icon: Icon(
                        playing ? Icons.pause : Icons.play_arrow,
                        color: Colors.white,
                        size: 30,
                      ),
                    ),
                    Text(_fmt(_posMs),
                        style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 12,
                            fontFeatures: [FontFeature.tabularFigures()])),
                    Expanded(
                      child: SliderTheme(
                        data: SliderThemeData(
                          trackHeight: 2,
                          thumbShape:
                              const RoundSliderThumbShape(enabledThumbRadius: 5),
                          overlayShape:
                              const RoundSliderOverlayShape(overlayRadius: 12),
                        ),
                        child: Slider(
                          min: 0,
                          max: _durMs > 0 ? _durMs.toDouble() : 1,
                          value: _posMs.toDouble().clamp(
                              0, _durMs > 0 ? _durMs.toDouble() : 1),
                          onChanged: (v) {
                            setState(() => _posMs = v.round());
                          },
                          onChangeEnd: (v) {
                            unawaited(_p?.seek(position: v.round()));
                            _scheduleHide();
                          },
                        ),
                      ),
                    ),
                    Text(_fmt(_durMs),
                        style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 12,
                            fontFeatures: [FontFeature.tabularFigures()])),
                  ],
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: _ep > 0 ? () => unawaited(_prev()) : null,
                      child: const Text('上一集',
                          style: TextStyle(color: Colors.white, fontSize: 13)),
                    ),
                    TextButton(
                      onPressed: _hasNext ? () => unawaited(_next()) : null,
                      child: const Text('下一集',
                          style: TextStyle(color: Colors.white, fontSize: 13)),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
