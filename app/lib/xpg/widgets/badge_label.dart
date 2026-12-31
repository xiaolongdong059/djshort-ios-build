import 'package:flutter/material.dart';

/// 海报左上角小角标：黑底半透明、白字、圆角 3dp、9.5sp。
///
/// 内容是后端 `remark` 原样（河豚实测有 10 种文案：`HD` / `1080P` /
/// `更新至第16集` / `更新至12集/共40集` / `完结` / `已完结` / `全剧集` /
/// `2026年08月19日上映` / `敬请期待` / 数字评分）。
///
/// 提到独立文件是因为**两个卡片都要用**：首页竖版网格（[PosterCard]）和
/// 分类页网格（`category_page.dart` 的 `_GridTile`）。后者原先注释写着
/// 「无角标」，于是同一个 App 里首页有角标、分类页没有 —— 用户反馈的
/// 「剧集页面展示的海报封面也要展示更新到 xx 集」就是这个。
class BadgeLabel extends StatelessWidget {
  final String text;

  /// 字号。默认 9.5sp 是首页 4 列（卡宽 ~92dp）的实测值；
  /// 分类页 3 列卡宽 ~110dp，可以给到 10sp。
  final double fontSize;

  const BadgeLabel({super.key, required this.text, this.fontSize = 8.6});

  @override
  Widget build(BuildContext context) {
    return Container(
      // 2026-11-28：原来 9.5sp / 横向 4.5dp，卡片 92dp 宽下「更新至第07集」
      // 六七个字就顶满，尾巴被省略成「更新至第0…」。缩到 8.6sp / 3.6dp 后同宽度
      // 能放下 7 个汉字，与包1 首页角标观感一致（包1 实测 9.5sp，但它的卡片
      // 内容区比我们宽 6dp）。
      padding: const EdgeInsets.symmetric(horizontal: 3.6, vertical: 1),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(3),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        softWrap: false,
        style: TextStyle(
          fontSize: fontSize,
          height: 1.15,
          color: Colors.white,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}
