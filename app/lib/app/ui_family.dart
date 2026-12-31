/// 源 → 界面族 的**唯一判定点**（S0，2026-11-28）。
///
/// ## 为什么要有这个文件
///
/// 上一轮把痞帅兔（包1）的页面搬进来时，判定散在三个文件里：
/// `main.dart` 四处、`feed_page.dart` 六处、`rank_page.dart` 一处，全是
/// `SourceStore.isCms`。结果是想加一个页面就得再补一处，漏一处就白屏或皮不一致。
///
/// 这里把「当前源要不要用痞帅兔那套界面」收敛成一个布尔，其余文件只准问
/// `UiFamily.isXpg`，不许直接比较源 id。下一步（S1）会把根组件的组装也搬进来，
/// 页面内部则彻底不许出现源判断。
///
/// ## 术语（2026-12-08 从两族扩为三族）
///
/// · **痞帅兔族 / xpg 族** —— 包1 那套界面（首页海报网格 + 河豚式详情播放页）。
///   对应源 `cms`，展示名「影视」。
/// · **短剧族** —— 包2 自己的界面（红果竖屏流 + 短剧式详情页）。对应 `hg` / `hy`。
/// · **网盘族** —— 第四源 `pan`（展示名「网盘」）。首页是网盘搜索页（阶段 1
///   暂复用现成 `PanPage`，阶段 2 换沃TV 精选页）。网盘**没有**短剧那条竖屏流，
///   也没有 xpg 那套海报网格 —— 所以必须单开一族，不能再落回上面两族。
///
/// ## 为什么 `isShortDrama` 没跟着改成「hg||hy」
///
/// `isShortDrama` 目前只有播放器在问（`widgets/video_player_view.dart:4429`、
/// `:5778`，都是「短剧族没有片头片尾」那两处开关）。**网盘播放器现在还住在
/// 短剧那套播放器里**（搬家到 xpg 那套是后续任务，「按既定方向」），所以网盘在
/// 播放器菜单上仍是短剧形态。本轮改它的含义会**连带改掉网盘播放器菜单**，
/// 那是播放链路的事，不在此轮范围。→ 保留「非影视族」语义，`isShortDrama` 不改；
/// 首页/外壳布局另用 `isShortDramaShell`，那个才是真三族的判据。
library;

import '../data/net/source_store.dart';

class UiFamily {
  UiFamily._();

  /// 当前源是否使用痞帅兔（包1）界面族。
  ///
  /// 影视源（`cms`，展示名「影视」）启用；红果 / 黄果 / 网盘不启用。
  static bool get isXpg => SourceStore.current == SourceStore.cms;

  /// 当前源是不是第四源网盘（`pan`，展示名「网盘」）。
  ///
  /// 阶段 1 用它把首页换到现成的网盘入口页（`PanPage`）；
  /// 阶段 2 把沃TV 精选首页与网盘剧场接上。
  static bool get isPan => SourceStore.current == SourceStore.pan;

  /// 当前源是不是第五源「找剧」（`zj`，展示名「找剧」）。
  ///
  /// 2026-12-27：原找剧 APP（juzhou）整屏网页壳，`RootShell` 遇到它直接整屏
  /// 交给 `ZjShellPage`（不套三条底栏），见 `lib/zj/zj_shell_page.dart`。
  static bool get isZj => SourceStore.current == SourceStore.zj;

  /// 反向判断，给「短剧族」的代码读，语义比 `!isXpg` 清楚。
  ///
  /// **注意**：这条的语义是「不是影视族」（历史上就这么写的），网盘现在也算
  /// true —— 因为网盘播放器还住在短剧那套播放器里。判断「首页是不是短剧那条
  /// 竖屏流」请用 [isShortDramaShell]，不要用这条。
  static bool get isShortDrama => !isXpg;

  /// 首页外壳（根组件/底栏/安全区）用的三族判据：**只有红果 / 黄果**
  /// 是短剧族那条「视频铺满整屏 + 底栏压在视频上」的形态。
  ///
  /// 影视（xpg 海报网格）与网盘（搜索页）都不是，它们要正常收安全区、底栏常驻。
  static bool get isShortDramaShell =>
      SourceStore.current == SourceStore.hg || SourceStore.current == SourceStore.hy;
}
