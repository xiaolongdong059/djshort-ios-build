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
/// ## 术语
///
/// · **痞帅兔族 / xpg 族** —— 包1 那套界面（首页海报网格 + 河豚式详情播放页）。
///   对应源 `cms`，展示名「影视」。
/// · **短剧族** —— 包2 自己的界面（红果竖屏流 + 短剧式详情页）。对应 `hg` / `hy`。
library;

import '../data/net/source_store.dart';

class UiFamily {
  UiFamily._();

  /// 当前源是否使用痞帅兔（包1）界面族。
  ///
  /// 影视源（`cms`，展示名「影视」）启用；红果 / 黄果不启用。
  static bool get isXpg => SourceStore.current == SourceStore.cms;

  /// 反向判断，给「短剧族」的代码读，语义比 `!isXpg` 清楚。
  static bool get isShortDrama => !isXpg;
}
