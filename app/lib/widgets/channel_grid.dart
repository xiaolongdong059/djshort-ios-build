/// 剧场频道网格 —— 2 列**横图**卡（16:9 缩略图 + 标题 + 副标题）。
///
/// 沃TV 实测形态（任务书 §4.4）：剧集/电影/动漫/综艺四个频道共用这个网格，
/// 数据源是豆瓣 rexxar（`DoubanItem`）。
///
/// ## 分页与渲染策略
///
/// · **先到先渲染**：豆瓣 10 个集合走 `DoubanClient` 串行队列，
///   冷启动全到齐要 3~5 秒（步骤 1 实测），网格拿到一批就画一批，不等齐；
/// · 上拉加载更多：滚动到还剩 6 个 item 时回调 [onLoadMore]（一次飞行
///   [loading] 为 true 时不重复触发）；
/// · 图片复用 [RetryNetworkImage]（后端代理带 Referer 过豆瓣防盗链，
///   客户端 2 次重试，2026-11-19 实测同 URL 能完整解码）。
library;

import 'package:flutter/material.dart';

import '../data/douban/douban_client.dart';
import '../theme/app_theme.dart';
import 'douban_image.dart';

/// 单张横图卡：16:9 图 + 1 行标题 + 1 行副标题（card_subtitle 原文）。
class ChannelCard extends StatelessWidget {
  const ChannelCard({
    super.key,
    required this.item,
    this.onTap,
  });

  final DoubanItem item;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          AspectRatio(
            aspectRatio: 16 / 9,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(AppTheme.posterRadius),
              child: item.poster.isEmpty
                  ? ColoredBox(
                      color: AppTheme.surface,
                      child: Center(
                        child: Icon(Icons.movie_outlined,
                            color: AppTheme.textSub, size: 26),
                      ),
                    )
                  // 豆瓣图客户端直连（带 Referer 过 418 防盗链），不走后端。
                  : DoubanImage(url: item.poster),
            ),
          ),
          const SizedBox(height: 12),
          // 沃TV 频道卡片**只有片名一行**（`w199_movie.png` 实测：图下 12dp、
          // 15sp 单行、没有年份/类型那行副标题）。
          Text(
            item.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 15,
              height: 1.4,
              fontWeight: FontWeight.w500,
              color: AppTheme.textMain,
            ),
          ),
        ],
      ),
    );
  }
}

/// 2 列横图网格（Sliver 版，嵌在 CustomScrollView 里）。
class ChannelGridSliver extends StatelessWidget {
  const ChannelGridSliver({
    super.key,
    required this.items,
    required this.onTap,
    this.onLoadMore,
    this.loading = false,
    this.hasMore = true,
  });

  final List<DoubanItem> items;
  final void Function(DoubanItem item) onTap;

  /// 滚到还剩 6 个时触发（loading=true 时不重入）。
  final VoidCallback? onLoadMore;
  final bool loading;
  final bool hasMore;

  @override
  Widget build(BuildContext context) {
    // 沃TV 实测：列间距 12dp、行间距 10dp（行距 142.3 = 图 99.3 + 12 + 21 + 10）。
    const hGap = 12.0;
    const vGap = 10.0;
    return SliverLayoutBuilder(
      builder: (context, constraints) {
        // 2 列（沃TV 实测）。列宽 = (可用宽 - 1 gap) / 2。
        final cross = 2;
        final width =
            (constraints.crossAxisExtent - hGap * (cross - 1)) / cross;
        // 卡片总高 = 16:9 图高 + 12 gap + 片名 1 行（15sp×1.4=21）。
        final cellH = width * 9 / 16 + 12 + 21;
        final total = items.length + (loading || hasMore ? 1 : 0);
        return SliverGrid.builder(
          itemCount: total,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cross,
            mainAxisSpacing: vGap,
            crossAxisSpacing: hGap,
            // 用固定行高而不是 childAspectRatio：文本行数固定但比例随列宽变，
            // aspectRatio 会在宽屏上算出负余量。
            mainAxisExtent: cellH,
          ),
          itemBuilder: (context, i) {
            // 末格：加载指示 / 没有更多；滚到倒数第 6 个时预取下一页。
            final remain = items.length - i;
            if (onLoadMore != null && !loading && hasMore && remain <= 6) {
              // 在 build 里同步回调下游会 setState —— 抛到下一帧，防止
              // "build 期间改状态" 的断言（红果 feed 同款坑）。
              WidgetsBinding.instance.addPostFrameCallback((_) => onLoadMore!());
            }
            if (i >= items.length) {
              return Center(
                child: SizedBox(
                  width: 22,
                  height: 22,
                  child: loading
                      ? CircularProgressIndicator(
                          strokeWidth: 2,
                          color: AppTheme.textSub,
                        )
                      : const SizedBox.shrink(),
                ),
              );
            }
            return ChannelCard(item: items[i], onTap: () => onTap(items[i]));
          },
        );
      },
    );
  }
}

/// 非滚动手版的完整网格（widget 测试 / 阶段 1 占位页用）。
class ChannelGrid extends StatelessWidget {
  const ChannelGrid({
    super.key,
    required this.items,
    required this.onTap,
    this.padding,
  });

  final List<DoubanItem> items;
  final void Function(DoubanItem item) onTap;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, c) {
        final cross = 2;
        final width = (c.maxWidth - 12 * (cross - 1)) / cross;
        final cellH = width * 9 / 16 + 12 + 21;
        return GridView.builder(
          padding: padding,
          itemCount: items.length,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cross,
            mainAxisSpacing: 10,
            crossAxisSpacing: 12,
            mainAxisExtent: cellH,
          ),
          itemBuilder: (context, i) =>
              ChannelCard(item: items[i], onTap: () => onTap(items[i])),
        );
      },
    );
  }
}
