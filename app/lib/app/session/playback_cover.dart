import 'package:flutter/foundation.dart';

/// 「视频页（PlayerPage）盖在上面」的全局计数。
///
/// 2026-12-30（龙哥「全屏界面下也会卡」）：
///   首页 feed 只在 `_openPlayer`（从推荐流点进去那条）里把 `_inPlayer` 置 true；
///   从**历史 / 我的 / 继续观看 / 找剧**等其它入口直接 push 的 PlayerPage 不走那条路，
///   首页 feed 以为「我还是当前页」（`_ownsPage` 仍为 true）：
///     · 它的 `_live` 会话继续在后台自动续播（`_autoNext` 每集一循环、冷开 miss）；
///     · 它每次 `_autoNext` 末尾的 `_preloadNext()` 把**全池唯一的 standby 槽**
///       塞给「下一部剧」，正好把视频页/全屏自己预热的「下一集」顶掉
///       → 视频页/全屏到点要切集时 `pool.swap.miss cold`，画面冻 0.6~1.7s。
///   真机 trace：全屏里 8 次自动续播自己全命中（+35~62ms），但首页那条线同时在
///   后台续播另一部剧 10 次（每次冷开 0.56~0.83s）—— 同一会话/同一待机池被两处抢。
///
/// 办法：PlayerPage 每次 `initState` 记 +1、`dispose` 记 -1；首页订阅这个计数，
/// >0 时 `_ownsPage` 直接 false —— 自动续播、预热、同步 live 全停手，
/// 视图的 `onNextEpisode` 也传 null（把会话尾钩让给视频页）。
///
/// 为什么挂在 PlayerPage 生命周期而不是逐个入口改：入口有历史页 / 我的页 /
/// 继续观看 / 抽屉 / 网盘 / 找剧好几条，挂在页上天然全覆盖、也不会漏配对。
class PlaybackCover {
  PlaybackCover._();

  /// 当前压在栈上的 PlayerPage 个数（>0 = 首页被盖住）。
  static final ValueNotifier<int> count = ValueNotifier<int>(0);

  static bool get covered => count.value > 0;

  static void enter() => count.value = count.value + 1;

  static void exit() {
    // 防御：只减不清零，避免任何异常路径把别的页的 +1 吃掉。
    if (count.value > 0) count.value = count.value - 1;
  }
}
