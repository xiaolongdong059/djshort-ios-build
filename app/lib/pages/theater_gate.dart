/// 剧场入口的**按源分派点** —— 2026-12-08 四源阶段 2 首批。
///
/// ## 为什么需要一个 Gate（而不是直接在 main.dart 里写 if）
///
/// 四源口径（用户 2026-12-08 定死，不许改含义）：
///
/// | 源 | 剧场里装什么 | 落到哪个页面 |
/// |---|---|---|
/// | 红果 `hg` | 红果自己的 9 榜（推荐/热播/臻果/预约/新剧/热搜/追更/必看/收藏） | `pages/rank_page.dart` `_hgRankTabs` |
/// | 黄果 `hy` | 黄果自己的 7 榜（短剧/漫剧/新剧/精选/口碑/宝藏/飙升） | 同一文件的 `_hyRankTabs`（按 `SourceStore.isHy` 切） |
/// | 影视 `cms` | 影视自己的 4 榜（剧集/电影/综艺/动漫热榜） | `pages/rank_page.dart:203` 转 `xpg/pages/rank_page.dart` |
/// | 网盘 `pan` | 现有 5 频道网格（剧集/电影/动漫/综艺/短剧） | `pages/theater_page.dart`（**一行不改**） |
///
/// 三家排行榜的代码**本来就完整存在**（965 + 491 行），12-03 只是把入口摘了；
/// 本轮是**接线不是重写**：排行榜行代码一行不动，只补挂载与分派。
///
/// 分派集中在这一个文件，好处是挂载点（`main.dart`）只认 `TheaterGate`，
/// 以后再加源只改这里一处；`kTheaterRankPerSource = false` 一键回到 12-03 形态。
///
/// ## 本轮为什么只到「能挂载」，不在 main.dart 里换
///
/// 另一条任务正在改 `main.dart`（字号下限），同文件会被覆盖 —— 按任务红线，
/// `main.dart` 的切源渲染分支留到下一批，只差把现在那行
/// `TheaterPage(onBack: …, onOpenMine: …)` 换成 `TheaterGate(…同名参数)`。
/// 参数名与语义**完全一致**（`onBack` / `onOpenMine`），换的时候不用改别处。
///
/// ## `onBack` 的归属
///
/// 三家排行榜：`RankPage(onBack:)` —— 它自己的返回键用它；右滑返回仍由外层
/// `_SwipeBackToHome` 接管（`xpg` 那份不收 `onBack`，靠外层手势兜，零改动）。
/// 网盘：`TheaterPage(onBack:, onOpenMine:)`，语义原样。
library;

import 'package:flutter/material.dart';

import '../app/ui_family.dart';
import '../app/ui_switches.dart';
import '../data/net/source_store.dart';
import '../theme/app_theme.dart';
import 'cms_theater_page.dart';
import 'hg_theater_light.dart';
import 'rank_page.dart';
import 'theater_page.dart';

class TheaterGate extends StatelessWidget {
  const TheaterGate({super.key, this.onBack, this.onOpenMine});

  /// 右滑/返回键回首页（语义同 `TheaterPage.onBack` / `RankPage.onBack`）。
  final VoidCallback? onBack;

  /// 右上角账号图标 → 切到「我的」（排行榜页没有这颗图标，传了也不用）。
  final VoidCallback? onOpenMine;

  @override
  Widget build(BuildContext context) {
    // 网盘 = 现有 5 频道网格（直接复用，一行不改）；
    // 开关关掉 = 四源都回到 12-03 形态（5 频道容器）。
    if (!kTheaterRankPerSource || UiFamily.isPan) {
      return TheaterPage(onBack: onBack, onOpenMine: onOpenMine);
    }

    // 红果 / 黄果 + 浅色模式 → 2026-12-17 改版的「日间流媒体」剧场页；
    // 黄果共用同一套壳，榜单单换成自己 7 榜（2026-12-18 龙哥要求）。
    if ((SourceStore.current == SourceStore.hg || SourceStore.isHy) &&
        !AppTheme.spec.isDark) {
      return KeyedSubtree(
        key: ValueKey<String>('theater-light-${SourceStore.current}'),
        child: HgTheaterLightPage(onBack: onBack),
      );
    }

    // 影视源 → 方案 B「影院热榜」（2026-12-18 龙哥选定）：主推大图 + 带简介的榜单卡片。
    if (SourceStore.current == SourceStore.cms) {
      return const CmsTheaterPage();
    }

    // 红果 / 黄果 / 影视 → 同一个 RankPage（内部按 `UiFamily.isXpg` 再转 xpg 那份）。
    //
    // key 按源换名：切源时整棵榜单页重建一次 —— 榜单数 9↔7↔4 会变，
    // `_rankIndex` / 榜单缓存都该跟着归零（`rank_page.dart` 自己也有
    // `SourceStore.changes` 监听与 `_safeRank` 越界兜底，这里是第二道保险）。
    return KeyedSubtree(
      key: ValueKey<String>('theater-rank-${SourceStore.current}'),
      child: RankPage(onBack: onBack),
    );
  }
}
