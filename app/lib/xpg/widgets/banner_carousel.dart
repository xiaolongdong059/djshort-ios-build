import 'dart:async';

import 'package:flutter/material.dart';

import '../models/vod.dart';
import '../theme/app_theme.dart';
import 'retry_image.dart';

/// 首页 Banner 轮播。
///
/// ## 2026-11-01 改版：横版单卡 → 竖版三列
///
/// 改竖版不是为了"排版好看"，是为了**图源质量**。
///
/// 横版那版只能从豆瓣「剧照」里挑（`photos?type=S`），那批里混着工作照、
/// 会议合影、带台标的截图 —— 实测 5 张里 2 张不合格
/// （《一个部门的诞生》是会议照还压着大字、《杯雪·一战成名》右下角 iQIYI 台标）。
/// 而豆瓣 photos 接口 `type`/`subtype` 全是 `'photo'`、`description` 大多为空，
/// **没有任何分类字段**，只能靠人脸数、分辨率这些代理指标硬猜，猜不准。
///
/// 竖版海报是**官方主视觉**（豆瓣 `cover_url` / 源站 `vod_pic`）：
/// 一定带片名、一定是设计的、一定不是花絮。实测豆瓣 `l_ratio_poster`
/// = **1080×1544**，比源站 `vod_pic`（270×405）清晰 4 倍。
///
/// ## 尺寸怎么定的
///
/// 屏宽 1080px = **392.7dp**，每页 3 张：
/// ```
/// (392.7 − 2×8 边距 − 2×8 间隙) / 3 = 120.2dp  卡宽
/// ```
/// 高度取 **190dp**（不是原横版的 202dp）：
///
/// | 卡高 | 卡宽 | 卡比例 | 对 2:3 海报的左右裁切 |
/// |---|---|---|---|
/// | 202dp | 120.2 | 0.595 | **10.9%**（裁太多，容易切到人物） |
/// | **190dp** | 120.2 | 0.633 | **5.3%**（几乎看不出） |
///
/// 只矮 6%，视觉上高度没变化，但海报少裁一半 —— 这个交换划算。
class BannerCarousel extends StatefulWidget {
  final List<HomeCarousel> items;
  final void Function(HomeCarousel item)? onTap;

  const BannerCarousel({super.key, required this.items, this.onTap});

  @override
  State<BannerCarousel> createState() => _BannerCarouselState();
}

class _BannerCarouselState extends State<BannerCarousel> {
  /// 每页卡片数。3 张 = 120dp 卡宽，是 392.7dp 屏宽下的最优解
  /// （4 张只有 90dp 宽，海报糊；2 张又太浪费横向空间）。
  static const int perPage = 3;

  /// 卡片高度（dp）。见类注释里的裁剪率对照表。
  static const double cardHeight = 190;

  /// 同页卡片间距
  static const double gap = 8;

  /// 页左右边距
  static const double sideInset = 8;

  /// 卡片圆角
  static const double radius = 8;

  final PageController _pc = PageController();
  Timer? _timer;
  int _cur = 0;

  int get _pageCount => (widget.items.length + perPage - 1) ~/ perPage;

  @override
  void initState() {
    super.initState();
    _startAutoPlay();
  }

  @override
  void didUpdateWidget(covariant BannerCarousel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 内容变了也要重置轮播（只比长度会漏掉"换了一批但条数相同"的情况）
    if (oldWidget.items.length != widget.items.length) {
      _cur = 0;
      _startAutoPlay();
    }
  }

  void _startAutoPlay() {
    _timer?.cancel();
    if (_pageCount < 2) return;
    _timer = Timer.periodic(const Duration(seconds: 6), (_) {
      if (!_pc.hasClients) return;
      final next = (_cur + 1) % _pageCount;
      _pc.animateToPage(
        next,
        duration: const Duration(milliseconds: 420),
        curve: Curves.easeOutCubic,
      );
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _pc.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.items.isEmpty) return const SizedBox.shrink();
    final pages = _pageCount;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          height: cardHeight,
          child: PageView.builder(
            controller: _pc,
            itemCount: pages,
            onPageChanged: (i) => setState(() => _cur = i),
            itemBuilder: (_, p) {
              final start = p * perPage;
              final slice = widget.items.skip(start).take(perPage).toList();
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: sideInset),
                child: Row(
                  // 必须 stretch：Row 默认 crossAxisAlignment=center，
                  // 子项按自身尺寸撑高 —— 2:3 海报在 120dp 宽下自然高 180dp，
                  // 比 SizedBox 的 190dp 矮，三张卡会高低不齐（真机实测过）。
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // ⚠️ 间隙必须用独立 SizedBox，**不能**塞进每个卡的 Padding：
                    // 那样两端卡片只减一侧 4dp、中间卡片减两侧 8dp，
                    // 三张卡宽度变成 334/323/334px（真机量出来的），不齐。
                    for (var k = 0; k < perPage; k++) ...[
                      if (k > 0) const SizedBox(width: gap),
                      Expanded(
                        child: k < slice.length
                            ? _PosterItem(
                                item: slice[k],
                                onTap: () => widget.onTap?.call(slice[k]),
                              )
                            // 最后一页不足 3 张时占位，避免卡片被拉伸变形
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ],
                ),
              );
            },
          ),
        ),
        if (pages > 1) ...[
          const SizedBox(height: 8),
          _Dots(count: pages, current: _cur),
        ],
      ],
    );
  }
}

/// 一页里的单张竖版海报卡。
///
/// 不在图上叠片名：竖版海报本身就有片名（官方设计的一部分），
/// 再压一行文字只会盖住标题。
class _PosterItem extends StatelessWidget {
  final HomeCarousel item;
  final VoidCallback onTap;

  const _PosterItem({required this.item, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final url = item.displayCover;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(_BannerCarouselState.radius),
        child: ColoredBox(
          color: AppTheme.surface,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (url.isNotEmpty)
                RetryNetworkImage(
                  url: url,
                  mode: 'poster',
                  // **fill：拉伸填满，允许轻度变形**（2026-11-01 用户第二次改口：
                  // 「目前 banner 多张海报上部有白边，这样吧，自适应填充吧，
                  //   稍微变型，我看看效果」）。
                  //
                  // 演进过程，别再往回改：
                  // 1) 原先 cover —— 裁左右 5.2%，把「尚公主」压在下边界的片名
                  //    又切掉一截（用户第 18 条反馈）；
                  // 2) 改 contain —— 片名保住了，但卡片 120.2×190dp（比例 0.633）
                  //    比海报 1080×1544（0.699）更"瘦"，contain 只能按宽度铺满，
                  //    上下各留一条 **底色带**，多张卡上部一条白边，很难看；
                  // 3) 现在 fill —— 不裁不切，横向/纵向各自拉满，形变量 =
                  //    0.699/0.633 − 1 ≈ **10.4%（纵向压扁）**，肉眼是"稍微变型"，
                  //    比白边和切字都好。⚠️ 如果后面在 4 列布局（卡更窄）复用，
                  //    形变量还会涨，届时要么改回 contain 要么调卡高。
                  fit: BoxFit.fill,
                  maxRetry: 2,
                ),

              // 片名兜底：海报自带片名**不可靠**（见上，有的本身就被原图截断），
              // 所以自己再压一行。渐变只占底部 38%，不挡主体。
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(8, 18, 8, 7),
                  decoration: const BoxDecoration(
                    // 渐变压到 88% 黑：海报底部自己也可能印着「10月21日起」
                    // 这类小字，不压深会和我们的片名叠成「小城良方1日起」
                    //（真机截图里出现过）。
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0x00000000), Color(0x00000000),
                               Color(0xE0000000)],
                      stops: [0.0, 0.35, 1.0],
                    ),
                  ),
                  // 片名挂一个实底小标签。
                  //
                  // 只靠渐变压不住：海报底部常印着「10月21日起」这类上映日期，
                  // 和我们的片名同一行，会叠成「小城良方1日起」（真机截图出现过）。
                  // 实底标签把两者在视觉上彻底分开，片名一定读得清。
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Container(
                      padding:
                          const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.62),
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Text(
                        item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12.5,
                          height: 1.2,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 页码圆点。
class _Dots extends StatelessWidget {
  final int count;
  final int current;

  const _Dots({required this.count, required this.current});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var i = 0; i < count; i++)
          AnimatedContainer(
            duration: const Duration(milliseconds: 220),
            margin: const EdgeInsets.symmetric(horizontal: 3),
            width: i == current ? 14 : 5,
            height: 5,
            decoration: BoxDecoration(
              color: i == current
                  ? AppTheme.accent
                  : Colors.white.withValues(alpha: 0.28),
              borderRadius: BorderRadius.circular(3),
            ),
          ),
      ],
    );
  }
}
