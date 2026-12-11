/// 豆瓣封面直连加载 —— **不走任何后端代理**（2026-12-03 龙哥拍板：没有后端）。
///
/// ## 为什么不能用 Image.network / RetryNetworkImage
///
/// · `Image.network` 不支持自定义请求头；
/// · `RetryNetworkImage` 走 `Api.img` 后端图片代理（采集站封面的既有链路），
///   豆瓣的图不进后端，直连；
/// · 实测（2026-12-03 本机 n=1，img2.doubanio.com m_ratio_poster）：
///   无头 / 只 UA → **418**（豆瓣防盗链），UA + `Referer: https://m.douban.com/`
///   → 200 image/jpeg 69KB。所以必须自己带头的 ImageProvider。
///
/// ## 重试
///
/// 418 是「头不对」的问题，头对了基本就 200；重试只兜偶发网络错
/// （连接重置之类），最多 2 次，间隔 500ms/1s，加 `?r=<n>` 破缓存。
library;

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 豆瓣图的请求头（**唯一一处**）：只带 UA 会 418（防盗链），必须带 `Referer`。
///
/// 2026-12-08：从 [DoubanImage.build] 内联的一份提出来，给
/// [fetchDoubanBytes] 共用 —— 两处各写一份迟早会漂。值一个字没改。
const Map<String, String> _doubanHeaders = <String, String>{
  'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
      'Mobile/15E148 Safari/604.1',
  'Referer': 'https://m.douban.com/',
};

/// 取豆瓣图的**原始字节**（2026-12-08：网盘换集垫片用）。
///
/// 为什么需要：换集垫片要的是 `Uint8List`（`PlaybackSession.transitionFrame`），
/// 而豆瓣图的 provider（[_HeaderNetworkImage]）是私有的、只往 `Image` 里喂。
/// 这里走同一套请求头直连一次，拿原始 JPEG 字节。
///
/// 纪律：**只求一次、不重试、不抛** —— 任何失败返回 `null`，调用方按
/// 「没有垫片」处理（换集绝不能因为一张图变慢或失败）。调用点必须
/// `unawaited` 且不在关键路径上（`pan_detail_page._prefetchPadImage`）。
Future<Uint8List?> fetchDoubanBytes(String url) async {
  final u = url.trim();
  if (u.isEmpty) return null;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    final req = await client.getUrl(Uri.parse(u)).timeout(
          const Duration(seconds: 6),
        );
    _doubanHeaders.forEach(req.headers.set);
    final res = await req.close().timeout(const Duration(seconds: 6));
    if (res.statusCode < 200 || res.statusCode >= 300) return null;
    final bytes = await consolidateHttpClientResponseBytes(res)
        .timeout(const Duration(seconds: 8));
    return bytes.isEmpty ? null : bytes;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// 带自定义请求头的网络图（豆瓣直连专用，通用但仅此处用）。
class _HeaderNetworkImage extends ImageProvider<_HeaderNetworkImage> {
  const _HeaderNetworkImage(this.url, this.headers);

  final String url;
  final Map<String, String> headers;

  @override
  Future<_HeaderNetworkImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<_HeaderNetworkImage>(this);

  @override
  ImageStreamCompleter loadImage(
      _HeaderNetworkImage key, ImageDecoderCallback decode) {
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode),
      scale: 1,
    );
  }

  Future<ui.Codec> _loadAsync(
      _HeaderNetworkImage key, ImageDecoderCallback decode) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    try {
      final req = await client.getUrl(Uri.parse(key.url)).timeout(
            const Duration(seconds: 8),
          );
      key.headers.forEach(req.headers.set);
      final res = await req.close().timeout(const Duration(seconds: 8));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw HttpException('douban img ${res.statusCode}', uri: Uri.parse(url));
      }
      final bytes = await consolidateHttpClientResponseBytes(res);
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      return await decode(buffer);
    } finally {
      client.close(force: true);
    }
  }

  @override
  bool operator ==(Object other) =>
      other is _HeaderNetworkImage && other.url == url;

  @override
  int get hashCode => url.hashCode;

  @override
  String toString() => '_HeaderNetworkImage("$url")';
}

/// 豆瓣封面组件：16:9 横图 / 2:3 竖图都由外层 `AspectRatio` 定，这里只管加载。
class DoubanImage extends StatefulWidget {
  const DoubanImage({super.key, required this.url, this.maxRetry = 2});

  final String url;

  /// 彻底失败时返回 false，调用方画占位。
  final int maxRetry;

  @override
  State<DoubanImage> createState() => _DoubanImageState();
}

class _DoubanImageState extends State<DoubanImage> {
  int _attempt = 0;
  Timer? _timer;
  bool _scheduled = false;

  @override
  void didUpdateWidget(covariant DoubanImage old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url) {
      _attempt = 0;
      _scheduled = false;
      _timer?.cancel();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _scheduleRetry() {
    if (_scheduled || _attempt >= widget.maxRetry) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _timer?.cancel();
      _timer = Timer(Duration(milliseconds: 500 + _attempt * 500), () {
        if (!mounted) return;
        setState(() {
          _attempt++;
          _scheduled = false;
        });
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.url.trim().isEmpty) return _placeholder();
    final url = _attempt == 0 ? widget.url : '${widget.url}?r=$_attempt';
    return Image(
      image: _HeaderNetworkImage(url, _doubanHeaders),
      fit: BoxFit.cover,
      gaplessPlayback: true,
      frameBuilder: (_, child, frame, sync) {
        if (sync || frame != null) {
          return AnimatedOpacity(
            opacity: 1,
            duration: const Duration(milliseconds: 150),
            child: child,
          );
        }
        return ColoredBox(color: AppTheme.surface);
      },
      errorBuilder: (context, error, stackTrace) {
        _scheduleRetry();
        return _placeholder();
      },
    );
  }

  Widget _placeholder() => ColoredBox(
        color: AppTheme.surface,
        child: Center(
          child: Icon(Icons.movie_outlined, color: AppTheme.textSub, size: 26),
        ),
      );
}
