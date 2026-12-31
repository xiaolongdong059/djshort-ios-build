/// 网盘首页「每日推荐」轮播 —— 16:9 单页翻页 + 白色胶囊指示器。
///
/// ## 为什么新写一个（不混用现有两份 `banner_carousel.dart`）
///
/// 现存的 `widgets/banner_carousel.dart` 与 `xpg/widgets/home_top_bar.dart` 旁边
/// 那套首页 Banner 都是**「三列竖版整页翻」**（竖版海报拼一屏、整页翻过去），
/// 与沃TV 精选页的轮播不是同一个东西：
///
/// | 项 | 沃TV 精选页（本文件） | 现有首页 Banner |
/// |---|---|---|
/// | 单页 | **1 张 16:9 横图** | 三列竖版海报 |
/// | 比例 | 364.7 × 205dp = 16:9 | 竖版拼图 |
/// | 指示器 | 白色胶囊 15.3 × 2.7dp | 圆点 |
///
/// ## 实测参数（`docs/PLAN-四源界面架构改造-20261208.md` 附录 B）
///
/// 素材：沃TV 精选页 dump `.tmp_audit/w0.xml` + 截图 `wotv_01.png`（1220×2712，
/// density 480 → px÷3 = dp）。
///
/// · 轮播：y 670–1284 / x 63–1156 → **364.7 × 205dp**，16:9（1094/615）；
/// · 圆角拟合 ≈32px = **10.7dp**；
/// · **7 页**（7 个「切换推荐」按钮，节距 58px = 19.3dp）；
/// · 指示器：选中 **白胶囊 46×8px = 15.3×2.7dp**，未选小圆点；整行居中，
///   距轮播底 50px = **16.7dp**。
///
/// ## 数据（替身，不是沃TV 的原编排）
///
/// 沃TV 这一位是**人工/规则编排位**，我们拿不到，也不能编：
/// 数据由 `PanHomeFeed` 用豆瓣「近期热门」顶上（原因与取舍见该文件头注释）。
///
/// 数据只有**竖版海报**（豆瓣 `pic.large`，约 400×600），没有 16:9 剧照，
/// 所以这里 `BoxFit.cover` 居中裁切 + 底部压一层黑渐变、左下角压片名 ——
/// 沃TV 的 Banner 图上没有可见片名（dump 里没有对应 text 节点），
/// 这一行是**数据形态逼出来的偏差**，不是刻意加的装饰。
library;

import 'package:flutter/material.dart';

import '../data/douban/douban_client.dart';
import 'douban_image.dart';

class HeroBannerCarousel extends StatefulWidget {
  const HeroBannerCarousel({
    super.key,
    required this.items,
    this.onTap,
  });

  final List<DoubanItem> items;

  /// 点某一页（页面侧只做跳转，不在这里碰播放逻辑）。
  final ValueChanged<DoubanItem>? onTap;

  /// 16:9 之外的圆角（沃TV 实测 ≈32px = 10.7dp）。
  static const double kRadius = 10.7;

  /// 指示器距轮播底的间距（实测 50px = 16.7dp）。
  static const double kIndicatorBottom = 16.7;

  @override
  State<HeroBannerCarousel> createState() => _HeroBannerCarouselState();
}

class _HeroBannerCarouselState extends State<HeroBannerCarousel> {
  final PageController _pc = PageController();
  int _page = 0;

  @override
  void dispose() {
    _pc.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.items;
    // 空数据由页面侧决定「隐藏模块 / 显示错误态」，这里不画空壳。
    if (items.isEmpty) return const SizedBox.shrink();

    return LayoutBuilder(
      builder: (context, c) {
        // 16:9（实测 364.7 × 205dp，1094 / 615 = 1.779）。
        final h = c.maxWidth * 9 / 16;
        return SizedBox(
          height: h,
          child: Stack(
            children: [
              PageView.builder(
                controller: _pc,
                itemCount: items.length,
                onPageChanged: (i) => setState(() => _page = i),
                itemBuilder: (context, i) => _pageOf(items[i]),
              ),
              if (items.length > 1)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: HeroBannerCarousel.kIndicatorBottom,
                  child: IgnorePointer(
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        for (var i = 0; i < items.length; i++)
                          _dot(active: i == _page),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _pageOf(DoubanItem item) {
    return GestureDetector(
      onTap: widget.onTap == null ? null : () => widget.onTap!(item),
      behavior: HitTestBehavior.opaque,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(HeroBannerCarousel.kRadius),
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (item.poster.isEmpty)
              const ColoredBox(
                color: Color(0xFFE6EAEE),
                child: Center(
                  child: Icon(Icons.movie_outlined,
                      color: Color(0xFF9AA4AE), size: 28),
                ),
              )
            else
              DoubanImage(url: item.poster),
            // 片名可读性：竖版海报裁成 16:9 后主体常被裁断，压一层底部渐变 + 片名。
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.center,
                  end: Alignment.bottomCenter,
                  colors: [Color(0x00000000), Color(0x99000000)],
                ),
              ),
            ),
            Positioned(
              left: 14,
              right: 14,
              // 给指示器留位（实测指示器距底 16.7dp）。
              bottom: 26,
              child: Text(
                item.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  height: 1.2,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 指示器单点：选中 = 白胶囊 15.3 × 2.7dp；未选 = 2.7dp 小圆点。
  Widget _dot({required bool active}) {
    return Container(
      width: active ? 15.3 : 2.7,
      height: 2.7,
      margin: const EdgeInsets.symmetric(horizontal: 2),
      decoration: BoxDecoration(
        color: active ? Colors.white : const Color(0x8C000000),
        borderRadius: BorderRadius.circular(1.35),
      ),
    );
  }
}
