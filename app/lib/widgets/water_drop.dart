import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

/// 液态玻璃「水珠」胶囊（方案3 · 2026-12-18 定稿）。
///
/// 按效果图 `artifacts/home-ui/home-liquid-glass-v6.html` 的 CSS 逐项搬过来：
/// - [dark] = true、默认（顶部 Tab 选中项）：厚水珠——顶部亮白高光 + 中间暗折射环
///   + 底部蓝色焦散光，背后小半径模糊 1.5，外投影大一点；
/// - [dark] = true、[thin] = true（底栏选中胶囊）：薄水珠——中间几乎全透
///   （白 16%→2%），只留上下沿高光，背后模糊 0.5；
/// - [dark] = false（剧场 / 我的底栏选中项）：白玻璃水珠——白 86%→50%
///   + 底部淡蓝光晕（不再模糊）。
class WaterDrop extends StatelessWidget {
  const WaterDrop({
    super.key,
    this.radius = 23,
    this.dark = true,
    this.thin = false,
  });

  final double radius;
  final bool dark;
  final bool thin;

  @override
  Widget build(BuildContext context) {
    final BorderRadius br = BorderRadius.circular(radius);

    // 外投影（对应 CSS box-shadow 最外层那颗）
    final List<BoxShadow> outer = dark
        ? [
            BoxShadow(
              color: thin ? const Color(0x52000000) : const Color(0x75000000),
              blurRadius: thin ? 12 : 16,
              offset: Offset(0, thin ? 4 : 6),
            ),
          ]
        : const [
            BoxShadow(
              color: Color(0x1F242E4A),
              blurRadius: 10,
              offset: Offset(0, 4),
            ),
          ];

    // 主体渐变：上→下
    final LinearGradient mainGrad;
    if (!dark) {
      mainGrad = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xDBFFFFFF), Color(0x80F0F7FF)],
      );
    } else if (thin) {
      mainGrad = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        stops: [0.0, 0.34, 0.74, 1.0],
        colors: [
          Color(0x29FFFFFF), // 白 16%
          Color(0x0596C3FF), // 蓝 2%
          Color(0x0D081226), // 深 5%
          Color(0x24BEE1FF), // 冰蓝 14%
        ],
      );
    } else {
      mainGrad = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        stops: [0.0, 0.30, 0.72, 1.0],
        colors: [
          Color(0x4DFFFFFF), // 白 30%
          Color(0x0F96C3FF), // 蓝 6%
          Color(0x33081226), // 深 20%
          Color(0x3DBEE1FF), // 冰蓝 24%
        ],
      );
    }

    // 底部焦散光（radial 62% 42% at 50% 102%）
    final RadialGradient caustic = RadialGradient(
      center: const Alignment(0, 1.02),
      radius: 0.9,
      stops: const [0.0, 0.7],
      colors: !dark
          ? const [Color(0x3396C3F0), Color(0x0096C3F0)]
          : [
              thin ? const Color(0x38BEE1FF) : const Color(0x57BEE1FF),
              const Color(0x00BEE1FF),
            ],
    );

    // 内描边 + 上下沿高光
    final Color ringColor = !dark
        ? const Color(0x66FFFFFF)
        : (thin ? const Color(0x1AFFFFFF) : const Color(0x2EFFFFFF));
    final Color glossColor = !dark
        ? const Color(0xF2FFFFFF)
        : (thin ? const Color(0xD1FFFFFF) : const Color(0xD9FFFFFF));
    final Color bottomGloss = !dark
        ? const Color(0x4778A0DC)
        : (thin ? const Color(0x57FFFFFF) : const Color(0x73FFFFFF));

    final Widget glass = Stack(
      fit: StackFit.expand,
      children: [
        // 主体渐变
        DecoratedBox(
          decoration: BoxDecoration(gradient: mainGrad),
        ),
        // 底部焦散光
        DecoratedBox(
          decoration: BoxDecoration(gradient: caustic),
        ),
        // 内圈 1px 亮边（inset 0 0 0 1px）
        DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: br,
            border: Border.all(color: ringColor, width: 1),
          ),
        ),
        // 上沿高光（顶部一道中间亮两边渐隐的白线）
        Positioned(
          top: dark ? (thin ? 1.0 : 1.5) : 1.0,
          left: 12,
          right: 12,
          height: 2,
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(2),
              gradient: LinearGradient(
                colors: [
                  glossColor.withAlpha(0),
                  glossColor,
                  glossColor.withAlpha(0),
                ],
              ),
            ),
          ),
        ),
        // 下沿反光 / 底部内阴影
        Positioned(
          bottom: 1.5,
          left: 14,
          right: 14,
          height: 1.5,
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(2),
              gradient: LinearGradient(
                colors: [
                  bottomGloss.withAlpha(0),
                  bottomGloss,
                  bottomGloss.withAlpha(0),
                ],
              ),
            ),
          ),
        ),
      ],
    );

    return Container(
      decoration: BoxDecoration(borderRadius: br, boxShadow: outer),
      child: ClipRRect(
        borderRadius: br,
        child: dark
            ? BackdropFilter(
                filter: ImageFilter.blur(
                  sigmaX: thin ? 0.5 : 1.5,
                  sigmaY: thin ? 0.5 : 1.5,
                ),
                child: glass,
              )
            : glass,
      ),
    );
  }
}
