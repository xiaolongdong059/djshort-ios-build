import 'dart:io';

import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 底部导航（河豚实测）：
///
/// | 顺序 | 文案 | 图标 |
/// |---|---|---|
/// | 1 | 首页 | 实心 house |
/// | 2 | 排行榜 | 柱状图 |
/// | 3 | 我的 | 人形 |
///
/// - **没有「搜索」项**（搜索入口在顶部搜索框）
/// - 选中 `#FF1C1C` 红、未选 `#666666` 灰（白皮实测）
/// - 背景纯白 `#FFFFFF`，与页面同底、不额外加深，顶部只有一条极淡分隔线
///
/// 图标来源有两档：皮肤包带了 `icons` 就用它自己的位图（白色字形，这里按
/// `navOn`/`navOff` 两个颜色 `srcIn` 染色），没带就回退内置 Material 图标。
/// 所以换肤只换色也能用、愿意连字形一起换也行。
class BottomNavBar extends StatelessWidget {
  final int index;
  final ValueChanged<int> onChanged;

  const BottomNavBar({super.key, required this.index, required this.onChanged});

  /// `onKey` / `offKey` 对应 `skin.json` 的 `icons` 字段名
  static const _items = [
    (
      label: '首页',
      icon: Icons.home,
      outline: Icons.home_outlined,
      onKey: 'tabHomeOn',
      offKey: 'tabHomeOff',
    ),
    (
      // 2026-12-08（四源阶段 2）：口径 1「入口名统一叫剧场，不改名」。
      // 影视源剧场里装的是自己那 4 个榜（xpg/pages/rank_page.dart）。
      label: '剧场',
      icon: Icons.bar_chart,
      outline: Icons.bar_chart,
      onKey: 'tabRankOn',
      offKey: 'tabRankOff',
    ),
    (
      label: '我的',
      icon: Icons.person,
      outline: Icons.person_outline,
      onKey: 'tabMineOn',
      offKey: 'tabMineOff',
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final icons = AppTheme.spec.tabIcons;
    return Container(
      decoration: BoxDecoration(
        color: AppTheme.navBarFill,
        border: Border(
            top: BorderSide(color: AppTheme.navBarLine, width: 0.5)),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 54,
          child: Row(
            children: [
              for (var i = 0; i < _items.length; i++)
                Expanded(
                  child: _NavItem(
                    label: _items[i].label,
                    icon: _items[i].icon,
                    outline: _items[i].outline,
                    iconPath: icons[
                        i == index ? _items[i].onKey : _items[i].offKey],
                    selected: i == index,
                    onTap: () => onChanged(i),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  final String label;
  final IconData icon;
  final IconData outline;

  /// 皮肤自带的图标文件；null 或读失败时退回 [icon]/[outline]
  final String? iconPath;

  final bool selected;
  final VoidCallback onTap;

  const _NavItem({
    required this.label,
    required this.icon,
    required this.outline,
    required this.iconPath,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final color = selected ? AppTheme.navSelected : AppTheme.navUnselected;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          _glyph(color),
          const SizedBox(height: 2),
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              height: 1.1,
              color: color,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ],
      ),
    );
  }

  /// 优先用皮肤位图。位图是白色透明字形，`srcIn` 把 RGB 换成 [color]、
  /// 保留 alpha —— 等于免费拿到一套「任意色 + 任意字形」的图标。
  Widget _glyph(Color color) {
    final Icon fallback =
        Icon(selected ? icon : outline, size: 24, color: color);
    final path = iconPath;
    if (path == null || path.isEmpty) return fallback;
    return ColorFiltered(
      colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
      child: Image.file(
        File(path),
        width: 24,
        height: 24,
        fit: BoxFit.contain,
        gaplessPlayback: true,
        // 文件被删/坏掉不能把整个导航栏搞崩，直接回退内置图标
        errorBuilder: (_, _, _) => fallback,
      ),
    );
  }
}
