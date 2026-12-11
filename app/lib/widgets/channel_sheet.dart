/// 「全部频道」弹层（U2，2026-12-07）。
///
/// 几何全部来自**沃TV 真机截图逐像素测量**（`screencap` → numpy 找按钮块），
/// 不是目测：
///
/// ```text
/// sheet 顶 / 底          = 459.0 / 903.7 dp   （高 444.7）
/// Dismiss（×）            = 48×48，水平居中，贴 sheet 顶（x 179.3..227.3）
/// 标题「全部频道」        = x 21，y 511..540（高 29），字号约 20 w700
/// 按钮                    = 115 × 48，圆角 ≈8dp，底色 #DAE0E6（实测 RGB 218,224,230）
/// 列 x                    = 21 / 146 / 271      （列间距 10）
/// 行 y                    = 560 / 620 / 680 / 740（行距 60，行间隙 12）
/// 标题 → 网格             = 20
/// 网格 → 「调整频道顺序与显示」= 20（该行 y 808..856，x 21..385.7，高 48）
/// sheet 底色               = #F3F5F7（实测 RGB 243,245,247）
/// 底部留白                 = 903.7 − 856 ≈ 47.7
/// ```
///
/// 文字尺寸也是量的：按钮里「精选」两字墨迹 26.3×12.7dp ⇒ 14sp。
library;

import 'package:flutter/material.dart';

import '../data/store/channel_order_store.dart';

class ChannelSheet extends StatelessWidget {
  const ChannelSheet({
    super.key,
    required this.labels,
    required this.current,
    this.onPick,
    this.onAdjust,
  });

  final List<String> labels;
  final int current;
  final ValueChanged<int>? onPick;
  final VoidCallback? onAdjust;

  // ── 实测常量 ────────────────────────────────────────────────
  static const Color kSheetBg = Color(0xFFF3F5F7);
  static const Color kBtnBg = Color(0xFFDAE0E6);
  static const double kPadH = 21;
  static const double kColW = 115;
  static const double kRowH = 48;
  static const double kGapX = 10;
  static const double kGapY = 12;
  static const double kRadius = 8;
  static const double kTitleH = 29;

  static Future<int?> show(
    BuildContext context, {
    required List<String> labels,
    int current = 0,
  }) {
    return showModalBottomSheet<int>(
      context: context,
      backgroundColor: kSheetBg,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => ChannelSheet(
        labels: labels,
        current: current,
        onPick: (i) => Navigator.of(ctx).pop(i),
        // -1 = 用户点了「调整频道顺序与显示」，由调用方接着开二级弹层
        onAdjust: () => Navigator.of(ctx).pop(-1),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 0),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // Dismiss：48×48 水平居中，贴 sheet 顶
            SizedBox(
              height: 48,
              child: Center(
                child: SizedBox(
                  width: 48,
                  height: 48,
                  child: IconButton(
                    padding: EdgeInsets.zero,
                    iconSize: 18,
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close, color: Color(0xFF3A3F45)),
                    tooltip: 'Dismiss',
                  ),
                ),
              ),
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: kPadH),
              child: SizedBox(
                height: kTitleH,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '全部频道',
                    style: TextStyle(
                      fontSize: 20,
                      height: kTitleH / 20,
                      fontWeight: FontWeight.w700,
                      color: const Color(0xFF1F2329),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 20),
            _grid(),
            const SizedBox(height: 20),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: kPadH),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onAdjust,
                child: SizedBox(
                  height: 48,
                  child: Center(
                    child: Text(
                      '调整频道顺序与显示',
                      style: TextStyle(
                        fontSize: 14,
                        height: 20 / 14,
                        color: const Color(0xFF6B7075),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 48),
          ],
        ),
      ),
    );
  }

  Widget _grid() {
    final rows = <Widget>[];
    for (var i = 0; i < labels.length; i += 3) {
      if (rows.isNotEmpty) rows.add(const SizedBox(height: kGapY));
      final cells = <Widget>[];
      for (var c = 0; c < 3; c++) {
        if (c > 0) cells.add(const SizedBox(width: kGapX));
        final idx = i + c;
        cells.add(idx < labels.length
            ? _cell(idx)
            : const SizedBox(width: kColW, height: kRowH));
      }
      rows.add(Row(children: cells));
    }
    return Padding(
      padding: const EdgeInsets.only(left: kPadH, right: kPadH),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: rows),
    );
  }

  Widget _cell(int i) {
    // 沃TV 实测：**当前频道不做任何强调**（「精选」和别的按钮长得一样），
    // 所以这里不加粗、不变色，只留点击。想加回去先问龙哥。
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => onPick?.call(i),
      child: Container(
        width: kColW,
        height: kRowH,
        decoration: BoxDecoration(
          color: kBtnBg,
          borderRadius: BorderRadius.circular(kRadius),
        ),
        alignment: Alignment.center,
        child: Text(
          labels[i],
          maxLines: 1,
          style: TextStyle(
            fontSize: 14,
            height: 1.2,
            fontWeight: FontWeight.w400,
            color: const Color(0xFF1F2329),
          ),
        ),
      ),
    );
  }
}

/// 「调整频道顺序与显示」—— 沃TV 那行点进去的二级弹层。
///
/// 沃TV 里这层是长按拖动；我们没做拖动（触感不一致、也不好测），
/// 改成 ↑ / ↓ 两个 32dp 按钮 + 右侧开关：**功能等价、每步可验证**。
/// 改完点「完成」才落盘（中途取消不影响）。
class ChannelAdjustSheet extends StatefulWidget {
  const ChannelAdjustSheet({super.key, required this.entries});

  final List<ChannelOrderEntry> entries;

  static Future<List<ChannelOrderEntry>?> show(
    BuildContext context, {
    required List<ChannelOrderEntry> entries,
  }) {
    return showModalBottomSheet<List<ChannelOrderEntry>>(
      context: context,
      backgroundColor: ChannelSheet.kSheetBg,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => ChannelAdjustSheet(entries: entries),
    );
  }

  @override
  State<ChannelAdjustSheet> createState() => _ChannelAdjustSheetState();
}

class _ChannelAdjustSheetState extends State<ChannelAdjustSheet> {
  late List<ChannelOrderEntry> _list;

  @override
  void initState() {
    super.initState();
    _list = List<ChannelOrderEntry>.from(widget.entries);
  }

  void _move(int i, int d) {
    final j = i + d;
    if (j < 0 || j >= _list.length) return;
    setState(() {
      final e = _list.removeAt(i);
      _list.insert(j, e);
    });
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            height: 48,
            child: Center(
              child: SizedBox(
                width: 48,
                height: 48,
                child: IconButton(
                  padding: EdgeInsets.zero,
                  iconSize: 18,
                  tooltip: 'Dismiss',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close, color: Color(0xFF3A3F45)),
                ),
              ),
            ),
          ),
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: ChannelSheet.kPadH),
            child: SizedBox(
              height: ChannelSheet.kTitleH,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('频道顺序与显示',
                    style: TextStyle(
                      fontSize: 20,
                      height: ChannelSheet.kTitleH / 20,
                      fontWeight: FontWeight.w700,
                      color: const Color(0xFF1F2329),
                    )),
              ),
            ),
          ),
          const SizedBox(height: 12),
          for (var i = 0; i < _list.length; i++) _row(i),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: ChannelSheet.kPadH),
            child: Row(
              children: <Widget>[
                TextButton(
                  onPressed: () async {
                    await ChannelOrderStore.instance.reset();
                    if (!mounted) return;
                    Navigator.of(context).pop(<ChannelOrderEntry>[]);
                  },
                  child: const Text('恢复默认',
                      style: TextStyle(fontSize: 14, color: Color(0xFF6B7075))),
                ),
                const Spacer(),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF1F2329),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8)),
                  ),
                  onPressed: () => Navigator.of(context).pop(_list),
                  child: const Text('完成', style: TextStyle(fontSize: 14)),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
      ),
    );
  }

  Widget _row(int i) {
    final e = _list[i];
    return Padding(
      padding: const EdgeInsets.only(
          left: ChannelSheet.kPadH, right: ChannelSheet.kPadH, bottom: 8),
      child: Container(
        height: 48,
        padding: const EdgeInsets.only(left: 12, right: 6),
        decoration: BoxDecoration(
          color: ChannelSheet.kBtnBg,
          borderRadius: BorderRadius.circular(ChannelSheet.kRadius),
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Text(e.label,
                  style: TextStyle(
                      fontSize: 14,
                      color: e.visible
                          ? const Color(0xFF1F2329)
                          : const Color(0xFF9AA0A6))),
            ),
            _arrow(Icons.keyboard_arrow_up, i > 0, () => _move(i, -1)),
            _arrow(Icons.keyboard_arrow_down, i < _list.length - 1,
                () => _move(i, 1)),
            Switch(
              value: e.visible,
              onChanged: (v) => setState(() => _list[i] = e.copyWith(visible: v)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _arrow(IconData ic, bool on, VoidCallback tap) {
    return SizedBox(
      width: 32,
      height: 48,
      child: IconButton(
        padding: EdgeInsets.zero,
        iconSize: 20,
        onPressed: on ? tap : null,
        icon: Icon(ic, color: on ? const Color(0xFF3A3F45) : const Color(0xFFC6CBD1)),
      ),
    );
  }
}
