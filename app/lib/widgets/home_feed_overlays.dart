import 'package:flutter/material.dart';

import '../domain/models/danmu.dart';
import 'danmu_layer.dart';

abstract final class HomeFeedMetrics {
  static const double danmuTop = 96;
  static const double danmuHeight = 82;
  static const double danmuFontSize = 16;
  static const int danmuTracks = 2;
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
  });

  final ValueNotifier<Duration> position;
  final List<Danmaku> items;
  final bool enabled;
  final double opacity;
  final double speed;

  /// 透传给内部 [DanmakuLayer] 的 key（播放页发弹幕要拿 State）。
  final Key? layerKey;

  @override
  Widget build(BuildContext context) => Positioned(
    left: 0,
    right: 0,
    top: HomeFeedMetrics.danmuTop,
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
