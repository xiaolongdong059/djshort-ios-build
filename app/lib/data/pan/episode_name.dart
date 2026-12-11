// 剧集文件名 → 集号（2026-12-03）。
//
// 为什么单独一个文件：这段逻辑要能单测，而 `PanPage` 是私有 State。
// 复用判断写错的代价很具体 —— 第 10 集点下去，目录里只有第 3 集，
// 却因为「有视频」被判成已转存，然后播个不存在的文件。
//
// 支持的命名（真机上见过的）：
//   01.mp4 / 01 - 剧名.mp4 / 第01集.mp4 / 第1话.mp4 / E01.mp4 / EP01.mp4
//
// 明确排除的：分辨率（1080p）、年份（2026-01-01），这类四位数字不当集号。
library;

import 'quark_client.dart';

/// 集号上限。短剧最长见过 500 多集，四位数字基本是分辨率/年份。
const int _kMaxEpisode = 999;

/// 从文件名（可带路径）解析集号。解析不出返回 null。
int? episodeOfFile(String path) {
  final name = path.split('/').last;
  final lower = name.toLowerCase();

  // E01 / EP01 / e.01（前面不能粘着字母，避免 "the01" 这类误判）
  var m = RegExp(r'(?:^|[^a-z])e[p]?[ ._-]?0*(\d{1,4})(?!\d)').firstMatch(lower);
  if (m != null) {
    final v = int.tryParse(m.group(1)!);
    if (v != null && v > 0 && v <= _kMaxEpisode) return v;
  }

  // 第01集 / 第1话 / 第 3 期
  m = RegExp(r'第\s*0*(\d{1,4})\s*[集话期回]').firstMatch(name);
  if (m != null) {
    final v = int.tryParse(m.group(1)!);
    if (v != null && v > 0 && v <= _kMaxEpisode) return v;
  }

  // 开头就是数字：01.mp4 / 01_xxx.mp4 / 01 - xxx.mp4
  m = RegExp(r'^0*(\d{1,4})(?=[ ._\-]|$)').firstMatch(name);
  if (m != null) {
    final v = int.tryParse(m.group(1)!);
    if (v != null && v > 0 && v <= _kMaxEpisode) return v;
  }
  return null;
}

/// 在 [files] 里挑集号等于 [ep] 的那个。
///
/// 找不到返回 null —— **不要**退化成「随便给一个」，那就是这个函数存在的意义。
QuarkEntry? pickEpisode(List<QuarkEntry> files, int ep) {
  for (final f in files) {
    if (episodeOfFile(f.name) == ep) return f;
  }
  return null;
}
