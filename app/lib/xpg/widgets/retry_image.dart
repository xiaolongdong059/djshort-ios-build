import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../core/api.dart';
import '../core/trace.dart';
import '../theme/app_theme.dart';

/// 带**自动重试**的封面图。
///
/// 为什么需要：首页首屏要并发拉 20+ 张图（Banner 10 + 竖版 8 + 横版 6），
/// 源站偶发限流 / 连接重置，实测约 1% 的图会拿到空响应。
/// `CachedNetworkImage` 拿到空响应当「解码失败」处理，**并且把失败结果记住**，
/// 于是那几张海报永远是黑的 —— 用户看到的就是「海报缺图」，不像 1:1 复刻。
///
/// 两层兜底：
/// 1. 后端 `/api/img` 对远端拉图做了 3 次重试（治本，绝大多数失败在这一层就没了）；
/// 2. 这里再加 2 次客户端重试，每次给 URL 加 `&r=<n>` 打破 Flutter 的
///    `imageCache` / `flutter_cache_manager` 的失败缓存（后端会忽略未知参数）。
class RetryNetworkImage extends StatefulWidget {
  /// 原始地址（未代理），内部经 [Api.img] 包成后端代理地址
  final String url;

  /// 后端裁切模式：`banner` / `wide` / `poster`，空串原图直出
  final String mode;

  final BoxFit fit;
  final Alignment alignment;

  /// 失败后最多重试几次
  final int maxRetry;

  /// 彻底失败时是否画一个占位图标（海报卡要，Banner 不要）
  final bool showIcon;

  /// 解码目标宽（**物理像素**，= 显示宽度 dp × devicePixelRatio）。
  ///
  /// `null`（默认）= 保持老行为：按源图原始像素解码（1080×1920 的封面
  /// 解出来 ≈8.3MB，100MB 的 imageCache 十几张就满、滑回来要重新解码）。
  ///
  /// 只有知道这张图**实际显示多大**的调用点才传；传 `dp` 而不是 `dp×dpr`
  /// 会糊（92dp 的卡给 92，等于先解成 92px 再放大 2.75 倍）。
  final int? cacheWidth;

  const RetryNetworkImage({
    super.key,
    required this.url,
    this.mode = '',
    this.fit = BoxFit.cover,
    this.alignment = Alignment.center,
    this.maxRetry = 2,
    this.showIcon = false,
    this.cacheWidth,
  });

  @override
  State<RetryNetworkImage> createState() => _RetryNetworkImageState();
}

class _RetryNetworkImageState extends State<RetryNetworkImage> {
  int _attempt = 0;
  bool _scheduled = false;
  Timer? _timer;

  @override
  void didUpdateWidget(covariant RetryNetworkImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 换了图（列表复用 / 换集）就重置重试计数
    if (oldWidget.url != widget.url || oldWidget.mode != widget.mode) {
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

  String get _src {
    final base = Api.img(widget.url, mode: widget.mode);
    if (base.isEmpty || _attempt == 0) return base;
    // `cached_network_image` 的缓存键就是完整 URL，加个无害参数即是一张"新图"
    return '$base&r=$_attempt';
  }

  void _scheduleRetry() {
    if (_scheduled || _attempt >= widget.maxRetry) return;
    _scheduled = true;
    // errorWidget 是在 build 里同步调用的，不能当场 setState，抛到下一帧再重试
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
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


  /// 图片自己的 origin（scheme://host/）。解析失败落回老值，不影响发请求。
  static String _refererOf(String url) {
    try {
      final u = Uri.parse(url);
      if (u.host.isEmpty) return 'https://lzizy.com/';
      return '${u.scheme}://${u.host}/';
    } catch (_) {
      return 'https://lzizy.com/';
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.url.trim().isEmpty) return _fallback(withIcon: false);
    return CachedNetworkImage(
      imageUrl: _src,
      // 采集站封面 CDN 会挑 UA：Dart 默认的 `Dart/3.x` 直接被拒（表现为
      // 请求挂起、既不成功也不报错，占位图一直转）。带上浏览器的 UA + Referer
      // 就正常了 —— 与 PC 上 curl 拿到 200 的请求头保持一致。
      // 2026-11-28：Referer 原来写死 `https://lzizy.com/`，只有那一家采集站认。
      // 采集源有 10+ 个站，封面域各不相同，写死的 Referer 会让其它站的图被拒
      // （表现就是白卡）。改成「用图片自己的 origin 当 Referer」，跟
      // `local_hls_server._fetchImage` 里给分片补 Referer 的做法一致。
      httpHeaders: <String, String>{
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
                '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
        'Referer': _refererOf(_src),
        'Accept': 'image/avif,image/webp,image/apng,image/*,*/*;q=0.8',
      },
      fit: widget.fit,
      alignment: widget.alignment,
      // 解码尺寸封顶（`null` = 不封顶，与改前逐字一致）
      memCacheWidth: widget.cacheWidth,
      maxWidthDiskCache: widget.cacheWidth,
      fadeInDuration: const Duration(milliseconds: 150),
      placeholder: (_, _) => ColoredBox(color: AppTheme.surface),
      errorWidget: (_, url, e) {
        // C-08 取证：之前这里把异常全吞了，肉眼只能看到灰胶片占位，
        // 分不清是「服务端 302/空包」还是「客户端解码失败」。
        trace('poster.err', 'a=$_attempt ${e.runtimeType}: $e | $url');
        _scheduleRetry();
        return _fallback(withIcon: widget.showIcon);
      },
    );
  }

  Widget _fallback({required bool withIcon}) {
    return ColoredBox(
      color: AppTheme.surface,
      child: withIcon
          ? Center(
              child: Icon(Icons.movie_outlined, color: AppTheme.textSub, size: 26),
            )
          : const SizedBox.shrink(),
    );
  }
}
