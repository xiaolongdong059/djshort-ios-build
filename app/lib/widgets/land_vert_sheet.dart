// 红果横屏「竖排小面板」：底栏 1.0x → 倍速面板、底栏清晰度 → 清晰度面板。
//
// 2026-12-29 龙哥：「只做现有界面点开的抽屉 1:1，重点是抽屉大小、交互要一致」。
// 实测底图（红果官方 APP，904×406.7dp，dpr 3.0）：
//   after/hongguo/05_红果_倍速竖排面板.png
//   after/hongguo/04_红果_清晰度竖排面板.png
//   after/hongguo/尺寸_倍速面板_刻度.jpg / 尺寸_清晰度面板_刻度.jpg
//
// 外壳（两块共用）：
//   贴右边，宽 232（左缘 672），通高 0~406.7，左侧圆角 16，黑 72%
// 行：
//   高 54、文字 17sp 白、水平居中；选中行灰底块 200×42、左右缩进 16、圆角 12
// 倍速面板：
//   6 行 3.0倍速 / 2.0倍速 / 1.5倍速 / 1.25倍速 / 1.0倍速 / 0.75倍速（降序）
//   首行中心 50.7、行距 54；y=348 一条分割线；下面「默认倍速设置」左缩进 16、中心 y≈376
// 清晰度面板：
//   档位竖列、整组垂直居中（5 档时首行中心 95.7、行距 54）；底部无文字
//
// 交互（龙哥 2026-12-29 定）：点某档 → 立即生效并关面板；× / 点面板外 / 返回 都关。
// 「默认倍速设置」红果点开什么**未测**，先只显示文字、不可点。
import 'package:flutter/material.dart';

class LandVertSheet extends StatelessWidget {
  const LandVertSheet({super.key, required this.onClose, required this.child});

  final VoidCallback onClose;
  final Widget child;

  @override
  Widget build(BuildContext context) => Positioned.fill(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onClose,
          child: ColoredBox(
            color: Colors.black.withValues(alpha: 0.20),
            child: Align(
              alignment: Alignment.centerRight,
              child: GestureDetector(
                onTap: () {},
                child: Container(
                  width: 232,
                  height: double.infinity,
                  decoration: const BoxDecoration(
                    color: Color(0xB8000000),
                    borderRadius:
                        BorderRadius.horizontal(left: Radius.circular(16)),
                  ),
                  child: child,
                ),
              ),
            ),
          ),
        ),
      );
}

/// 一行：高 54、17sp 居中；选中时底下垫一块 200×42 圆角 12 的半透明灰。
class _VertRow extends StatelessWidget {
  const _VertRow({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: SizedBox(
          height: 54,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Center(
              child: Container(
                height: 42,
                alignment: Alignment.center,
                decoration: selected
                    ? BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.28),
                        borderRadius: BorderRadius.circular(12),
                      )
                    : null,
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: selected ? Colors.white : const Color(0xFFCCCCCC),
                    fontSize: 17,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    height: 1.0,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
}

/// 倍速竖排面板（红果 6 档、降序，文案写「3.0倍速」）。
class LandRatePanel extends StatelessWidget {
  const LandRatePanel({
    super.key,
    required this.value,
    required this.onPick,
    required this.onClose,
  });

  final double value;
  final ValueChanged<double> onPick;
  final VoidCallback onClose;

  /// 与 `Settings.ratePickerOptions` 同一组（红果没有 0.5x、多了 3.0x）。
  static const List<double> _opts = [3.0, 2.0, 1.5, 1.25, 1.0, 0.75];

  /// 红果竖排面板写法：1 位小数为主（3.0 / 2.0 / 1.5 / 1.0 / 0.75），1.25 这种进位档写两位。
  static String _label(double v) {
    final s = (v * 10 == (v * 10).roundToDouble())
        ? v.toStringAsFixed(1)
        : v.toStringAsFixed(2);
    return '$s倍速';
  }

  @override
  Widget build(BuildContext context) {
    var idx = 0;
    var best = double.infinity;
    for (var i = 0; i < _opts.length; i++) {
      final d = (_opts[i] - value).abs();
      if (d < best) {
        best = d;
        idx = i;
      }
    }
    return LandVertSheet(
      onClose: onClose,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 实测首行中心 50.7：24 + 27 = 51。
          const SizedBox(height: 24),
          for (var i = 0; i < _opts.length; i++)
            _VertRow(
              label: _label(_opts[i]),
              selected: i == idx,
              onTap: () => onPick(_opts[i]),
            ),
          // 6 行占 24+324=348 → 分割线正好落在实测 y=348。
          const Divider(height: 1, thickness: 1, color: Color(0x1FFFFFFF)),
          const SizedBox(
            height: 58,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Text(
                    '默认倍速设置',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  Spacer(),
                  Icon(Icons.chevron_right, size: 18, color: Color(0x66FFFFFF)),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 清晰度竖排面板：档位竖列居中（我们按源数据出档，红果 5 档 / 我们常见 3 档）。
class LandQualityPanel extends StatelessWidget {
  const LandQualityPanel({
    super.key,
    required this.qualities,
    required this.current,
    required this.onPick,
    required this.onClose,
  });

  /// 原始顺序是「高→低」（1080P / 720P / 480P），红果面板按**升序**竖列（360P→1080P）。
  final List<String> qualities;
  final String current;
  final ValueChanged<String> onPick;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    // 2026-12-29 晚修正：同一档位重名的线路只列一行 —— 否则两行同时高亮
    //（`q == current` 对两行都成立），点第二行 `indexOf` 又会落回第一行。
    final list = <String>[];
    for (final q in qualities.reversed) {
      if (!list.contains(q)) list.add(q);
    }
    return LandVertSheet(
      onClose: onClose,
      child: list.isEmpty
          ? const SizedBox.shrink()
          : Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (final q in list)
                  _VertRow(
                    label: q,
                    selected: q == current,
                    onTap: () => onPick(q),
                  ),
              ],
            ),
    );
  }
}
