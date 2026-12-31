import 'package:flutter/material.dart';

import '../data/local/local_source.dart';
import '../data/net/source_store.dart';
import '../data/store/orient_store.dart';
import '../domain/models/history.dart';
import 'player_page.dart';

/// 历史记录（播放历史页 / 我的·历史 / 首页·继续观看）点一条的统一落点。
///
/// 2026-12-30 龙哥定：
///   1. 先落「视频页」（竖屏窗口 + 16:9 画面），点全屏才进全屏；
///      全屏返回回视频页，再返回一次才回历史列表；
///   2. 区分竖屏 / 横屏片源：画幅优先取内置目录 `catalog_meta` 的 `v` 字段
///      （经 [LocalSource.cardOf] 的 `vertical`），其次首页缓存过的 [OrientStore]，
///      都拿不到就留 null，由播放页按首帧实测尺寸判定；
///   3. 竖滑一律换集（短剧手势），不再有的片被当成音量/亮度。
///
/// 旧实现各缺一半参数：
///   · `HistoryPage` 旧行为 → `DetailPage(autoPlayEp)`，落的是详情页不是视频页；
///   · `mine_page` 历史 tab / 首页继续观看 → 非 windowed 的 `PlayerPage`，
///     没传 `vodVertical` / `shortDrama`，于是无脑锁横屏、竖滑变音量、返回直接回历史。
Future<void> openHistoryVideoPage(BuildContext context, HistoryItem item) {
  final Map<String, dynamic>? card = LocalSource.cardOf('${item.id}');
  final dynamic cv = card?['vertical'];
  final bool? vertical = cv is bool ? cv : OrientStore.of(item.id);

  // 网盘：每集 url 是空串、换集要走宿主转存，竖滑不能当换集
  // （与 pan 全屏页口径一致：sideSwipe 覆盖回亮度/音量）。
  final bool pan = item.src == SourceStore.pan ||
      (item.src == null && SourceStore.current == SourceStore.pan);

  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => PlayerPage(
        vodId: item.id,
        title: item.name,
        cover: item.cover,
        epIndex: item.epIndex,
        epTitle: item.epTitle,
        source: item.source,
        vodVertical: vertical,
        // 视频页形态：竖屏窗口；点全屏是页内转，返回先回本页（PlayerPage 的 PopScope）。
        windowed: true,
        honguoBar: true,
        shortDrama: !pan,
        sideSwipe: pan,
        // 写回记录自己的源桶；老记录没有 src → 走当前源（与 HistoryStore 口径一致）。
        histSrc: item.src,
      ),
    ),
  );
}
