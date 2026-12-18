import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import 'water_drop.dart';

/// 底部导航（2026-12-18 定稿：方案3 水滴 + 底栏方案1 玻璃 + 纯文字）。
///
/// | 顺序 | 文案 |
/// |---|---|
/// | 1 | 首页 |
/// | 2 | 剧场 |
/// | 3 | 我的 |
///
/// 两套材质（结构完全一样，只换配方）：
/// - [overlay] = true（首页，深底）：外沿沿用「方案1」的玻璃条——白 11%→4%→7%
///   渐变 + 背后模糊 26 + 上沿亮白高光（中间亮两边渐隐的 1.5px 光带）+ 下沿
///   反光 + 顶部投影；选中项是 [WaterDrop] 薄水珠（70×32，圆角 16，深色配方）。
/// - [overlay] = false（剧场 / 我的，浅底）：白色 74%→50% 磨砂玻璃 + 模糊 22 +
///   顶部白高光；选中项是白玻璃水珠（70×32）+ 橙红字，未选中蓝灰。
///
/// 交互：在底栏这条上左右滑，切换 首页 ⇄ 剧场 ⇄ 我的。
///
/// 2026-12-18 修「真机手指滑不动 / 卡」：
/// - 改用 [Listener] 直接跟踪原始指针（不参加手势竞技场），任何子控件都抢不走；
/// - 拖动位移放 [ValueNotifier]，每帧只重绘胶囊那一小块，不再 setState 整条底栏；
/// - 手指横向移动 > 10px 且横向大于纵向才算滑底栏；松手：位移过 30px 或
///   速度 > 260px/s 就切页，否则回弹。
class BottomNavBar extends StatefulWidget {
  final int index;
  final ValueChanged<int> onChanged;

  /// 压在视频上（首页推荐流 → 深色配方）
  final bool overlay;

  const BottomNavBar({
    super.key,
    required this.index,
    required this.onChanged,
    this.overlay = false,
  });

  @override
  State<BottomNavBar> createState() => _BottomNavBarState();
}

class _BottomNavBarState extends State<BottomNavBar> {
  static const _items = ['首页', '剧场', '我的'];
  static const _kBarH = 64.0;
  static const _kItemH = 46.0;

  /// 选中水珠胶囊尺寸（效果图 v6：70×32，圆角 16；居中放在格子里）
  static const _kPuckW = 70.0;
  static const _kPuckH = 32.0;

  /// 横滑累计位移（px）：>0 往右拖（切上一页），<0 往左拖（切下一页）
  final ValueNotifier<double> _drag = ValueNotifier<double>(0.0);
  bool _dragging = false;
  Offset? _down;
  double _lastX = 0;
  int _lastMs = 0;
  double _vel = 0;

  @override
  void dispose() {
    _drag.dispose();
    super.dispose();
  }

  void _onDown(PointerDownEvent e) {
    _down = e.position;
    _lastX = e.position.dx;
    _lastMs = DateTime.now().millisecondsSinceEpoch;
    _vel = 0;
  }

  void _onMove(PointerMoveEvent e) {
    final down = _down;
    if (down == null) return;
    final double dxTotal = e.position.dx - down.dx;
    final double dyTotal = e.position.dy - down.dy;
    if (!_dragging) {
      if (dxTotal.abs() < 10) return;
      if (dxTotal.abs() <= dyTotal.abs()) return;
      setState(() => _dragging = true);
    }
    final int now = DateTime.now().millisecondsSinceEpoch;
    final int dt = now - _lastMs;
    if (dt > 0) {
      final double v = (e.position.dx - _lastX) / (dt / 1000.0);
      _vel = _vel * 0.5 + v * 0.5;
    }
    _lastX = e.position.dx;
    _lastMs = now;
    _drag.value = dxTotal;
  }

  void _onUp() {
    final down = _down;
    if (down == null) return;
    _down = null;
    if (!_dragging) return;
    final double dx = _drag.value;
    final double v = _vel;
    _drag.value = 0;
    setState(() => _dragging = false);
    // 方向（2026-12-18 v4 反过来）：手指往右 → 当前页右边那格（下标 +1），
    // 手指往左 → 左边那格（下标 -1）。按拖过的格数落点；轻甩一格。
    final double itemW =
        (MediaQuery.of(context).size.width - 28) / _items.length;
    int next = widget.index;
    if (v >= 260) {
      next = widget.index + 1;
    } else if (v <= -260) {
      next = widget.index - 1;
    } else {
      final double steps = dx / itemW; // 往右拖（dx>0）→ 正数 → 往后翻
      if (steps.abs() >= 0.25) next = widget.index + steps.round();
    }
    next = next.clamp(0, _items.length - 1);
    if (next != widget.index) widget.onChanged(next);
  }

  @override
  Widget build(BuildContext context) {
    final bool dark = widget.overlay;
    final Color onColor = dark ? Colors.white : const Color(0xFFFF4D2E);
    final Color offColor = dark
        ? const Color(0x99FFFFFF)
        : const Color(0xFF8A8F9C);

    final Widget bar = LayoutBuilder(
      builder: (context, constraints) {
        final double w = constraints.maxWidth;
        final double itemW = w / _items.length;

        final List<Widget> children = [];
        // 选中水珠胶囊：跟手靠 ValueNotifier，不动整条底栏
        children.add(
          AnimatedBuilder(
            animation: _drag,
            builder: (_, child) {
              double d = _dragging ? _drag.value : 0.0;
              // 2026-12-18 v4：方向反过来后，胶囊与手指同向（手指往右 → 胶囊
              // 往右走向右边那格），不再反着走。
              // 到头阻尼：已在最右还往右拖 / 已在最左还往左拖，只给 25% 位移。
              if ((widget.index == _items.length - 1 && d > 0) ||
                  (widget.index == 0 && d < 0)) {
                d *= 0.25;
              }
              final double pos = (widget.index * itemW + d).clamp(
                0.0,
                (_items.length - 1) * itemW,
              );
              return AnimatedPositioned(
                duration: _dragging
                    ? Duration.zero
                    : const Duration(milliseconds: 280),
                curve: Curves.easeOutCubic,
                left: pos + (itemW - _kPuckW) / 2,
                top: (_kItemH - _kPuckH) / 2,
                width: _kPuckW,
                height: _kPuckH,
                child: child!,
              );
            },
            // 2026-12-18 方案3：底栏选中胶囊 = 薄水珠（比顶部 Tab 那颗更透）
            child: WaterDrop(radius: 16, dark: dark, thin: true),
          ),
        );
        // 纯文字（2026-12-18：去掉图标），点击照旧
        for (var i = 0; i < _items.length; i++) {
          final bool sel = i == widget.index;
          children.add(
            Positioned(
              left: i * itemW,
              top: 0,
              width: itemW,
              height: _kItemH,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => widget.onChanged(i),
                child: Center(
                  child: Text(
                    _items[i],
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.1,
                      color: sel ? onColor : offColor,
                      fontWeight: sel ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),
          );
        }

        return SizedBox(
          height: _kItemH,
          child: Stack(children: children),
        );
      },
    );

    // 2026-12-18 方案3：底栏整条用「方案1」的玻璃配方
    // - 深色（首页）：白 11%→4%→7% 渐变 + blur 26 + 上沿亮白高光（1.5px 中间亮
    //   两边渐隐）+ 下沿反光 + 顶部投影；
    // - 浅色（剧场 / 我的）：白 74%→50% 磨砂 + blur 22 + 顶部白高光 + 顶部轻投影。
    //
    // 注意：投影必须放在 ClipRect 外面，否则向上的阴影（offset 0,-10）会被裁掉。
    final LinearGradient dockGrad = dark
        ? const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: [0.0, 0.45, 1.0],
            colors: [Color(0x1CFFFFFF), Color(0x0AFFFFFF), Color(0x12FFFFFF)],
          )
        : const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xBDFFFFFF), Color(0x80FFFFFF)],
          );
    final List<BoxShadow> dockShadow = dark
        ? const [
            BoxShadow(
              color: Color(0x47000000),
              blurRadius: 26,
              offset: Offset(0, -10),
            ),
          ]
        : const [
            BoxShadow(
              color: Color(0x14242E4A),
              blurRadius: 16,
              offset: Offset(0, -4),
            ),
          ];

    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _onDown,
      onPointerMove: _onMove,
      onPointerUp: (_) => _onUp(),
      onPointerCancel: (_) => _onUp(),
      child: Container(
        decoration: BoxDecoration(boxShadow: dockShadow),
        child: ClipRect(
          child: BackdropFilter(
            filter: ImageFilter.blur(
              sigmaX: dark ? 26 : 22,
              sigmaY: dark ? 26 : 22,
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(gradient: dockGrad),
              child: Stack(
                children: [
                  // 2026-12-18 龙哥：去掉底栏上沿的白色线条（首页进度条不再被它压住）。
                  // 深色只剩最下面那条 1px 反光，浅色不再画顶部白线。
                  if (dark)
                    const Positioned(
                      bottom: 0,
                      left: 0,
                      right: 0,
                      height: 1,
                      child: ColoredBox(color: Color(0x33FFFFFF)),
                    ),
                  SafeArea(
                    top: false,
                    child: Container(
                      height: _kBarH,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 8,
                      ),
                      alignment: Alignment.topCenter,
                      child: bar,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
