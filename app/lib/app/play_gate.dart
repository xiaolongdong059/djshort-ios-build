/// 激活门禁的纯判定层（T133）。
///
/// 只做「该不该拦」的计算，不依赖 Flutter、设备或全局状态：
/// 调用方把 `activated` 与 `epIndex` 注入进来，方便单测与静态走查。
///
/// 口径（与 `License.canPlay` 一致）：
/// - 每部剧第 1~5 集（0-based 0..4）免费；
/// - 第 6 集起（0-based >= 5）需要激活；
/// - 没有集号（电影 / 网盘单文件 / 调试桥 `/panplay`）无法判定分集 → 不拦；
/// - 已激活 → 永不拦。
library;

/// 每部剧免费集数（第 1~5 集免费）。
const int kFreeEpisodes = 5;

/// 这一集该不该拦。`epIndex` 为 0-based；null = 无集号。
bool shouldBlockPlay({required bool activated, required int? epIndex}) {
  if (activated) return false;
  if (epIndex == null || epIndex < 0) return false;
  return epIndex >= kFreeEpisodes;
}

/// 首页连播：当前集 [currentEpIndex] 播完，自动进入下一集时该不该拦。
bool shouldBlockAutoNext({
  required bool activated,
  required int currentEpIndex,
}) =>
    shouldBlockPlay(activated: activated, epIndex: currentEpIndex + 1);

/// 预取 / 预热：目标集 [epIndex]（0-based）该不该拦。
///
/// 与播放同一口径：被拦的集不预热、不进待机池，杜绝「预热绕过」。
bool shouldBlockPrefetch({
  required bool activated,
  required int? epIndex,
}) =>
    shouldBlockPlay(activated: activated, epIndex: epIndex);

/// 从分集伪协议 URL 解析 0-based 集号：
///   `hg://<sid>/<ep>` 与 `hy://<vid>/<ep>` 的 ep 都是 1-based；
///   其他 URL（http(s) / pan:// / 本地文件）返回 null（无集号）。
int? episodeIndexOfPlayUrl(String url) {
  final u = url.trim();
  String? rest;
  if (u.startsWith('hg://')) {
    rest = u.substring(5);
  } else if (u.startsWith('hy://')) {
    rest = u.substring(5);
  }
  if (rest == null) return null;
  final path = rest.split('?').first;
  final parts = path.split('/');
  if (parts.length < 2) return null;
  final ep1 = int.tryParse(parts[1]);
  if (ep1 == null || ep1 < 1) return null;
  return ep1 - 1;
}
