import 'package:flutter/material.dart';

import 'hg_detail_page.dart';
import 'player_page.dart';

/// T142 · 红果源 B 路线入口：搜索结果 / 剧场榜单点卡片 → **直接开播**。
///
/// 复用首页 `feed_page._openPlayer` 的调用形态（push `PlayerPage`，
/// 不造第二套播放链）：`PlayerPage` 在没有 `session` 时自己走
/// `/api/j/play` 取流 + `VideoPlayerView` 自建会话。
///
/// 红果详情页降为播放页内的二级页：播放页底部「剧名」与选集抽屉顶部
/// 「剧名行」通过 `onOpenDetail` 打开 [HgDetailPage]。
Future<void> openHgPlayerPage(
  BuildContext context, {
  required int id,
  String name = '',
  String cover = '',
  int epIndex = 0,
}) {
  if (id <= 0) return Future<void>.value();
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (routeCtx) => PlayerPage(
        vodId: id,
        title: name,
        cover: cover,
        epIndex: epIndex,
        windowed: true,
        honguoBar: true,
        onOpenDetail: () => Navigator.of(routeCtx).push<void>(
          MaterialPageRoute<void>(
            builder: (_) => HgDetailPage(id: id, name: name, cover: cover),
          ),
        ),
      ),
    ),
  );
}
