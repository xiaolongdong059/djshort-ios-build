// D6（2026-12-07）：跨分享集号合并。
//
// ## 问题
//
// 一条搜索结果里往往有十几个夸克分享，每个分享只有一部分集：
// 实测《兰香如故》A 分享 10 集、B 分享 47 集 —— 现在只能二选一，
// 选了 A 就只有 10 集，用户得自己回去换源。
//
// ## 做法
//
// 把多个分享探到的文件表按**集号**并成一份：
//   1. 从文件名里抠集号（`第12集` / `EP12` / `E12` / `S01E12` / `12.mp4`）；
//   2. 同一集号只留一条：先比文件大小（大的一般码率高），再比来源顺序；
//   3. 按集号升序输出，并给出缺口列表。
//
// 播放链路不变：合并只改「第 N 集对应哪个 fid」，播放仍是 `pan://<fid>?q=`。
//
// ## 风险
//
// 集号解析错位会把第 3 集播成第 30 集（PLAN 标「中」）。所以：
//   · 解析不出来的一律**不参与合并**（宁可少集，不可错集）；
//   · 缺口（gaps）必须能打出来，供 UI 决定要不要提示「缺第 25 集」。
library;

import 'quark_client.dart';

/// 合并后的一集。
class MergedEp {
  const MergedEp({
    required this.no,
    required this.entry,
    required this.shareId,
    required this.sourceIndex,
  });

  /// 集号（从 1 开始）。
  final int no;
  final QuarkEntry entry;

  /// 这一集来自哪个分享。
  final String shareId;

  /// 输入列表里的下标（0 = 主源），冲突时用来说明「这集是第几个分享给的」。
  final int sourceIndex;

  int get size => entry.size;

  @override
  String toString() => 'ep$no(fid=${entry.fid}, share=$shareId, src=$sourceIndex)';
}

/// 一个分享探到的文件表。
class ShareFiles {
  const ShareFiles({required this.shareId, required this.files});
  final String shareId;
  final List<QuarkEntry> files;
}

/// 从文件名里抠集号。解析不出来返回 0。
///
/// 顺序有讲究：`第N集` 最可信，其次 `EPN`/`EN`，最后才是「纯数字」。
/// 纯数字要求**整段就是数字**（`12.mp4` / `12 1080p.mp4`），
/// 否则 `1920x1080` 这种会被当成第 1920 集。
int episodeNoOf(String name) {
  final n = name.trim();
  if (n.isEmpty) return 0;

  final patterns = <RegExp>[
    RegExp(r'第\s*(\d{1,4})\s*[集话話]'),
    RegExp(r'[Ss]\d{1,2}\s*[Ee]\s*(\d{1,4})'),
    RegExp(r'[Ee][Pp]?\s*(\d{1,4})'),
    RegExp(r'(?:^|[^0-9])(\d{1,4})\s*[集话話]'),
  ];
  for (final p in patterns) {
    final m = p.firstMatch(n);
    if (m == null) continue;
    final v = int.tryParse(m.group(1)!) ?? 0;
    if (v > 0 && v <= 2000) return v;
  }

  // 兜底：文件名开头就是数字（`12.mp4`、`12 1080P.mp4`），且后面不接字母
  final m2 = RegExp(r'^(\d{1,4})(?![0-9A-Za-z])').firstMatch(n);
  if (m2 != null) {
    final v = int.tryParse(m2.group(1)!) ?? 0;
    if (v > 0 && v <= 2000) return v;
  }
  return 0;
}

/// 合并多个分享的文件表。
///
/// 同一集号出现多次时：**文件大的赢**（码率高），一样大则**靠前的赢**
/// （`sources[0]` 是用户点的那条，优先尊重它）。
List<MergedEp> mergeEpisodes(List<ShareFiles> sources) {
  final best = <int, MergedEp>{};
  for (var i = 0; i < sources.length; i++) {
    final s = sources[i];
    for (final f in s.files) {
      if (f.isDir) continue;
      final no = episodeNoOf(f.name);
      if (no == 0) continue;
      final cand = MergedEp(
        no: no,
        entry: f,
        shareId: s.shareId,
        sourceIndex: i,
      );
      final prev = best[no];
      if (prev == null ||
          cand.size > prev.size ||
          (cand.size == prev.size && cand.sourceIndex < prev.sourceIndex)) {
        best[no] = cand;
      }
    }
  }
  final out = best.values.toList()..sort((a, b) => a.no.compareTo(b.no));
  return out;
}

/// 从 1 到 [expectedEps] 之间缺哪些集号（[expectedEps] ≤ 0 时按最大值推）。
List<int> missingEpisodes(List<MergedEp> eps, {int expectedEps = 0}) {
  if (eps.isEmpty) return const <int>[];
  final have = <int>{for (final e in eps) e.no};
  final top = expectedEps > 0 ? expectedEps : eps.last.no;
  final out = <int>[];
  for (var i = 1; i <= top; i++) {
    if (!have.contains(i)) out.add(i);
  }
  return out;
}

/// 供 trace 用的一行摘要。
String mergeSummary(List<MergedEp> eps, {int expectedEps = 0}) {
  if (eps.isEmpty) return 'total=0';
  final gaps = missingEpisodes(eps, expectedEps: expectedEps);
  final g = gaps.length <= 8
      ? gaps.join(',')
      : '${gaps.take(8).join(',')}…(+${gaps.length - 8})';
  return 'total=${eps.length} first=${eps.first.no} last=${eps.last.no} '
      'gaps=${gaps.length}${gaps.isEmpty ? '' : '[$g]'}';
}
