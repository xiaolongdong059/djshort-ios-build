/// 带宽不足时「换哪一档」的**纯函数**（2026-12-07 抽出，O5b 收口）。
///
/// 为什么单独抽出来：这条规则在真机上踩过一次坑 —— 18:53《流浪地球2》降档时，
/// 因为「按集号在所有分享里找」，结果换到了同一批分享里**另一部片**的文件
/// （`4K高码.mp4`，1128×1490 竖屏），画面上直接变成别的片。
/// 规则改成「只在同一条分享内换档」之后，它需要能被反复验证，
/// 所以抽成不依赖 UI 的纯函数：页面调用它，调试桥也能用合成数据跑它。
library;

/// 一个可播条目（页面侧由 `_Pick` 映射过来）。
class PickItem {
  const PickItem({
    required this.fid,
    required this.name,
    required this.size,
    required this.share,
    required this.ep,
  });

  final String fid;
  final String name;
  final int size;

  /// 所属分享 id。**换档只在同一个 share 内进行**。
  final String share;

  /// 集号；电影/版本列表为 0。
  final int ep;

  @override
  String toString() => '$name(${size ~/ 1048576}MB)@$share ep=$ep';
}

/// 换档判据：小于当前文件的 80% 才算「换档」，否则是同档重传。
const double kDowngradeRatio = 0.8;

/// 选出「同一条分享里、明显更小、且尽可能大」的那一份（= 只降一档）。
///
/// 返回 null 表示这一条分享里没有更小的档位 —— 调用方应改走「换直链重开」。
///
/// [isTv] 为 true 时按「同集号」匹配（剧集）；false 时按「同一条分享里的其它版本」
/// 匹配（电影/版本列表）。两种情况下都**只认同一条分享**。
PickItem? pickDowngrade({
  required List<PickItem> all,
  required PickItem cur,
  required bool isTv,
}) {
  // 电影/版本列表：**不自动换档**。
  //
  // 原因（真机两次证据）：版本列表来自「这条分享里的所有视频」，而小强盘那类
  // 分享常常是几十部片混装 —— 19.5G 的《流浪地球2》换档时挑中了同一批分享里
  // 另一部片的 `4K高码.mp4`（10833MB，1126×1490 竖屏），画面上直接变成别的片。
  // 集号也救不了：版本名以数字开头（`4K高码60帧.mkv` → `_epOf` 给 4）。
  // 电影卡住时走「换直链重开」（`pan.starve.relink`），不动文件。
  if (!isTv) return null;
  if (cur.size <= 0) return null;
  final limit = cur.size * kDowngradeRatio;
  PickItem? best;
  for (final e in all) {
    if (e.share != cur.share) continue; // 跨分享一律不换
    if (e.fid == cur.fid) continue;
    if (e.size <= 0) continue;
    if (e.size >= limit) continue;
    if (e.ep != cur.ep) continue;
    if (best == null || e.size > best.size) best = e;
  }
  return best;
}
