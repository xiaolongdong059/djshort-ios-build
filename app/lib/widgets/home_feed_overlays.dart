import 'package:flutter/material.dart';

import '../domain/models/danmu.dart';
import 'danmu_layer.dart';

abstract final class HomeFeedMetrics {
  static const double danmuTop = 96;
  static const double danmuHeight = 82;
  static const double danmuFontSize = 16;
  static const int danmuTracks = 2;
  /// 2026-12-27：横屏全屏（红果横屏剧）时弹幕带的上边距。
  /// 原来沿用竖屏首页的 96dp，在 406dp 高的横屏里太低（离顶部四分之一屏）；
  /// 横屏顶栏（‹ 剧名 第N集）大约在 y 0..42 收尾，这里取 56 —— 离顶约一行，
  /// 压在剧名下方又不贴着脸（首轨文字实际落在 ~70dp 处）。
  static const double danmuLandTop = 56;
  /// 横屏全屏的弹幕速度系数（乘在用户速度倍率上，越小越慢）。
  /// 横屏画布宽 ~2.3 倍，同样 8.5 秒横穿换算成像素速度比竖屏快一倍多，
  /// 看着发冲；默认降到 0.6 倍速（8500ms → ≈14.2s 横穿）。
  static const double danmuLandSlow = 0.6;
  static const double sheetFraction = 1646 / 2712;

  static double sheetHeight(double screenHeight) =>
      screenHeight * sheetFraction;

  static double previewTop({
    required double screenHeight,
    required double videoHeight,
    required double statusBarHeight,
  }) =>
      ((screenHeight -
                  sheetHeight(screenHeight) +
                  statusBarHeight -
                  videoHeight) /
              2)
          .clamp(0.0, screenHeight);
}

class HomeDanmakuOverlay extends StatelessWidget {
  const HomeDanmakuOverlay({
    super.key,
    required this.position,
    required this.items,
    required this.enabled,
    this.opacity = 1,
    this.speed = 1,
    this.layerKey,
    this.top = HomeFeedMetrics.danmuTop,
    this.horizontalInset = 0,
  });

  final ValueNotifier<Duration> position;
  final List<Danmaku> items;
  final bool enabled;
  final double opacity;
  final double speed;

  /// 透传给内部 [DanmakuLayer] 的 key（播放页发弹幕要拿 State）。
  final Key? layerKey;

  /// 弹幕带顶边（默认竖屏首页的 96；横屏全屏传 [HomeFeedMetrics.danmuLandTop]）。
  final double top;

  /// 左右缩进（2026-12-29：横屏全屏「适应」态传画面两侧黑边宽，
  /// 弹幕只裁在画面框内；首页与铺满/拉伸态不传 = 0）。
  final double horizontalInset;

  @override
  Widget build(BuildContext context) => Positioned(
    left: horizontalInset,
    right: horizontalInset,
    top: top,
    height: HomeFeedMetrics.danmuHeight,
    child: ClipRect(
      child: DanmakuLayer(
        key: layerKey,
        position: position,
        items: items,
        enabled: enabled,
        tracks: HomeFeedMetrics.danmuTracks,
        fontSize: HomeFeedMetrics.danmuFontSize,
        opacity: opacity,
        flyTime: Duration(
          milliseconds:
              (DanmakuLayer.defaultFlyTime.inMilliseconds /
                      (speed <= 0 ? 1 : speed))
                  .round(),
        ),
      ),
    ),
  );
}

class HomeDanmuChip extends StatelessWidget {
  const HomeDanmuChip({super.key, required this.enabled, required this.onTap});

  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    toggled: enabled,
    label: '弹幕',
    child: GestureDetector(
      onTap: onTap,
      child: Container(
        width: 32,
        height: 32,
        decoration: BoxDecoration(
          color: const Color(0x26FFFFFF),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Opacity(
          opacity: enabled ? 1 : 0.5,
          child: Image.asset(
            'assets/icons/home_danmu.png',
            excludeFromSemantics: true,
          ),
        ),
      ),
    ),
  );
}

/// 收藏胶囊（2026-12-30 龙哥定稿 v4）：**纯文字**，不要星。
///
/// 与 [HomeDanmuChip] 同一套形状：高 32、圆角 8，跟它并排时中间隔 8dp。
///   竖屏（首页 / 视频页 / 竖屏全屏）：底永远是白 15%，未收藏 = 白字「收藏」，
///     已收藏 = 黄 #FFB334 字「已收藏」（**底色不变**，2026-12-30 22:05 龙哥定）。
///   [bar] = 横屏全屏底栏用：底与「弹」胶囊一致 = 白 15%（2026-12-30 22:22 龙哥定，
///     收藏/选集/弹 三颗同底同圆角，不再用黑 50%+描边）；已收藏只把字变黄 #FFB334。
/// 同一时刻只画一颗：按 [faved] 显示「收藏」或「已收藏」。
class HomeFavChip extends StatelessWidget {
  const HomeFavChip({
    super.key,
    required this.faved,
    required this.onTap,
    this.bar = false,
  });

  final bool faved;
  final VoidCallback onTap;
  final bool bar;

  @override
  Widget build(BuildContext context) {
    final Color bg;
    final Color? border;
    final Color fg;
    if (bar) {
      bg = const Color(0x26FFFFFF);
      border = null;
      fg = faved ? const Color(0xFFFFB334) : Colors.white;
    } else {
      bg = const Color(0x26FFFFFF);
      border = null;
      fg = faved ? const Color(0xFFFFB334) : Colors.white;
    }
    return Semantics(
      button: true,
      toggled: faved,
      label: faved ? '已收藏' : '收藏',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(8),
            border: border == null ? null : Border.all(color: border),
          ),
          alignment: Alignment.center,
          child: Text(
            faved ? '已收藏' : '收藏',
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              color: fg,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              height: 1.0,
            ),
          ),
        ),
      ),
    );
  }
}

class HomeSeriesCapsule extends StatelessWidget {
  const HomeSeriesCapsule({
    super.key,
    required this.seasonCount,
    required this.onTap,
  });

  final int seasonCount;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    if (seasonCount < 2) return const SizedBox.shrink();
    return Semantics(
      button: true,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: const Color(0x26FFFFFF),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Image.asset(
                'assets/icons/home_series.png',
                width: 37 / 3,
                height: 35 / 3,
                excludeFromSemantics: true,
              ),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  '系列剧·已上线$seasonCount季',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 12),
                ),
              ),
              const SizedBox(width: 4),
              const Icon(Icons.chevron_right, color: Colors.white70, size: 14),
            ],
          ),
        ),
      ),
    );
  }
}
