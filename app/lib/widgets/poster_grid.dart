/// 剧场频道网格 —— 2 列**竖版海报**卡（短剧频道）。
///
/// 沃TV 短剧页形态（任务书 §4.4）：2 列竖版海报，海报下「标题 + 热度值
/// （『6359万热度』）」。数据来自红果（步骤 4 接 rank_page / cms_home 的
/// 数据层），这里字段故意做成**通用三件套**（title / cover / heatText），
/// 不 import 红果模型，两边解耦。
library;

import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import 'retry_image.dart';

/// 卡片数据（红果条目 → 这个视图模型由调用方在步骤 4 转）。
class PosterEntry {
  const PosterEntry({
    required this.title,
    required this.cover,
    this.heatText = '',
    this.onTap,
  });

  final String title;
  final String cover;

  /// 热度文案，调用方给成品（「6359万热度」）；空串不渲染热度行。
  final String heatText;
  final VoidCallback? onTap;
}

/// 单张竖版海报卡：2:3 图 + 1 行标题 + 1 行热度（橙字，右不齐左对齐）。
class PosterTile extends StatelessWidget {
  const PosterTile({super.key, required this.entry});

  final PosterEntry entry;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: entry.onTap,
      behavior: HitTestBehavior.opaque,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          AspectRatio(
            aspectRatio: 2 / 3,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(AppTheme.posterRadius),
              child: entry.cover.isEmpty
                  ? ColoredBox(
                      color: AppTheme.surface,
                      child: Center(
                        child: Icon(Icons.movie_outlined,
                            color: AppTheme.textSub, size: 26),
                      ),
                    )
                  : RetryNetworkImage(url: entry.cover, showIcon: true),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            entry.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              height: 1.2,
              fontWeight: FontWeight.w500,
              color: AppTheme.textMain,
            ),
          ),
          if (entry.heatText.isNotEmpty) ...[
            const SizedBox(height: 1),
            Text(
              entry.heatText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11.5,
                height: 1.2,
                fontWeight: FontWeight.w500,
                // 红果热度橙（rank_page _RankItem 同款色值）。
                color: Color(0xFFE97E31),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 2 列竖版海报网格（Sliver 版，嵌 CustomScrollView）。
class PosterGridSliver extends StatelessWidget {
  const PosterGridSliver({
    super.key,
    required this.entries,
    this.onLoadMore,
    this.loading = false,
    this.hasMore = true,
  });

  final List<PosterEntry> entries;
  final VoidCallback? onLoadMore;
  final bool loading;
  final bool hasMore;

  @override
  Widget build(BuildContext context) {
    final gap = AppTheme.posterGap;
    return SliverLayoutBuilder(
      builder: (context, constraints) {
        final cross = 2;
        final width = (constraints.crossAxisExtent - gap) / cross;
        // 卡片总高 = 2:3 图高 + 4 gap + 标题 1 行 + (可选热度 1 行 + 1 gap)。
        // 文本行盒：13*1.2=15.6 + 11.5*1.2=13.8。按含热度行算，没热度的
        // 卡片留白在底部（MainAxisAlignment 不顶满，视觉可接受）。
        final cellH = width * 3 / 2 + 4 + 15.6 + 1 + 13.8 + 2;
        final total = entries.length + (loading || hasMore ? 1 : 0);
        return SliverGrid.builder(
          itemCount: total,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cross,
            mainAxisSpacing: gap,
            crossAxisSpacing: gap,
            mainAxisExtent: cellH,
          ),
          itemBuilder: (context, i) {
            final remain = entries.length - i;
            if (onLoadMore != null && !loading && hasMore && remain <= 6) {
              WidgetsBinding.instance.addPostFrameCallback((_) => onLoadMore!());
            }
            if (i >= entries.length) {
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
            return PosterTile(entry: entries[i]);
          },
        );
      },
    );
  }
}

/// 非滚动手版（widget 测试用）。
class PosterGrid extends StatelessWidget {
  const PosterGrid({super.key, required this.entries, this.padding});

  final List<PosterEntry> entries;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final gap = AppTheme.posterGap;
    return LayoutBuilder(
      builder: (context, c) {
        final cross = 2;
        final width = (c.maxWidth - gap) / cross;
        final cellH = width * 3 / 2 + 4 + 15.6 + 1 + 13.8 + 2;
        return GridView.builder(
          padding: padding,
          itemCount: entries.length,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cross,
            mainAxisSpacing: gap,
            crossAxisSpacing: gap,
            mainAxisExtent: cellH,
          ),
          itemBuilder: (context, i) => PosterTile(entry: entries[i]),
        );
      },
    );
  }
}
