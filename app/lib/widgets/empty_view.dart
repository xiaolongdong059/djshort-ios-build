import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 全 App 统一的「空态」：列表为空 / 没有收藏 / 没有消息 / 搜不到结果。
///
/// 和 `ErrorView` 分清——空态**不给**「重试」按钮（重试也还是空，
/// 用户会以为坏了）；有重试按钮的仍是错误态。
///
/// 参数：
/// · [text] 主文案（必填；各页面原有的空态文案原样传入，不改字）
/// · [hint] 副文案（可选，小一号灰字、居中）
/// · [icon] 图标（可选，默认 inbox）
/// · [action] 动作（可选，例如一个按钮）
/// · [onDark] 深色/纯黑底页面用反色版（搜索页 #3E6D82、红果 feed）
/// · [scrollable] 套在 RefreshIndicator 里时打开，空态也能下拉刷新
class EmptyView extends StatelessWidget {
  final String text;
  final String? hint;
  final IconData icon;
  final Widget? action;
  final bool onDark;
  final bool scrollable;

  const EmptyView({
    super.key,
    required this.text,
    this.hint,
    this.icon = Icons.inbox_outlined,
    this.action,
    this.onDark = false,
    this.scrollable = false,
  });

  @override
  Widget build(BuildContext context) {
    final mainColor = onDark
        ? Colors.white.withValues(alpha: 0.75)
        : AppTheme.textSub;
    final subColor = onDark
        ? Colors.white.withValues(alpha: 0.5)
        : AppTheme.textSub.withValues(alpha: 0.7);

    final content = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 44, color: subColor),
        const SizedBox(height: 12),
        Text(text, style: TextStyle(fontSize: 13.5, color: mainColor)),
        if (hint != null) ...[
          const SizedBox(height: 6),
          Text(
            hint!,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 11.5, color: subColor),
          ),
        ],
        if (action != null) ...[const SizedBox(height: 14), action!],
      ],
    );

    if (!scrollable) return Center(child: content);
    return LayoutBuilder(
      builder: (context, c) => SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: c.maxHeight),
          child: Center(child: content),
        ),
      ),
    );
  }
}
