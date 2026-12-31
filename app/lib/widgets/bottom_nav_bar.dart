import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 底部导航（2026-11-19 定版样式：**只有文字，没有图标**）。
///
/// | 顺序 | 文案 |
/// |---|---|
/// | 1 | 首页 |
/// | 2 | 剧场 |
/// | 3 | 我的 |
///
/// 两套配色（旧版）：
/// - [overlay] = true（首页推荐流）：整条压在视频上，底透明 + 上缘一条黑→透明的
///   渐变保证白字可读，选中纯白加粗、未选白 0.6；
/// - [overlay] = false（剧场 / 我的）：白底 + 顶部 0.5dp 分隔线，选中红、未选灰。
///
/// 2026-12-27：去掉 12-18 的玻璃胶囊/薄水珠外观，恢复旧版文字栏（高 46）；
/// 保留 12-18 加的「底栏上左右滑切页」手势（纯手势，不改外观）：
/// - 用 [Listener] 直接跟踪原始指针（不参加手势竞技场），任何子控件都抢不走；
/// - 手指横向移动 > 10px 且横向大于纵向才算滑底栏；松手：位移过 30px 或
///   速度 > 260px/s 就切页，否则什么都不做。
class BottomNavBar extends StatefulWidget {
  final int index;
  final ValueChanged<int> onChanged;

  /// 压在视频上（首页推荐流）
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
    // 方向（2026-12-18 v4）：手指往右 → 当前页右边那格（下标 +1），
    // 手指往左 → 左边那格（下标 -1）。按拖过的格数落点；轻甩一格。
    final double itemW = MediaQuery.of(context).size.width / _items.length;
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
    final on = widget.overlay ? Colors.white : AppTheme.navSelected;
    final off = widget.overlay
        ? const Color(0x99FFFFFF)
        : AppTheme.navUnselected;
    final body = SizedBox(
      height: 46,
      child: Row(
        children: [
          for (var i = 0; i < _items.length; i++)
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => widget.onChanged(i),
                child: Center(
                  child: Text(
                    _items[i],
                    style: TextStyle(
                      fontSize: 15,
                      height: 1.1,
                      color: i == widget.index ? on : off,
                      fontWeight: i == widget.index
                          ? FontWeight.w700
                          : FontWeight.w400,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _onDown,
      onPointerMove: _onMove,
      onPointerUp: (_) => _onUp(),
      onPointerCancel: (_) => _onUp(),
      child: Container(
        decoration: BoxDecoration(
          color: widget.overlay ? Colors.transparent : AppTheme.navBarFill,
          gradient: widget.overlay
              ? const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0x00000000), Color(0x66000000)],
                )
              : null,
          border: widget.overlay
              ? null
              : Border(top: BorderSide(color: AppTheme.navBarLine, width: 0.5)),
        ),
        child: SafeArea(top: false, child: body),
      ),
    );
  }
}
