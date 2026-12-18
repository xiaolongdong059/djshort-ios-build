// 分享目录展开（D7 重构 2026-12-07）：从 `pan_detail_page.dart` 抽出来，
// 一是让 `debug_bridge` 能用**假 transport** 直接验「stopAt=24 截断 / stopAt=0 收全」，
// 二是这段逻辑本来就与 UI 无关（纯递归 + 预算）。
library;

import 'quark_client.dart';
const int _kMaxShareDepth = 4;

/// 单条分享最多发几次 `shareDetail` 请求（防打爆夸克）。
const int _kMaxShareCalls = 48;

/// 请求预算（递归里递减）。
class CallBudget {
  CallBudget(this.left);
  int left;
}

/// 递归收集一个分享里的全部视频，**合并所有分支**。
///
/// 关键点（都是踩出来的）：
/// 1. **不能"找到第一个非空分支就停"** —— 同一部剧按清晰度拆了 4 个目录，
///    只取一个会缺集（8 / 24 / 7 / 2 分散在四个目录里）。
/// 2. **深度要到 4** —— 剧名/清晰度/集 三层文件夹是常态。
/// 3. **请求数封顶** —— 24 个集目录就是 24 次请求，不封顶会撞限流。
/// 4. 不收非视频（`.md` `.txt` 引流文件天然被 `isVideo` 挡掉）。
Future<List<QuarkEntry>> collectShareVideos(
  QuarkClient c,
  String pwdId,
  String stoken,
  String pdirFid, {
  int depth = 0,
  List<QuarkEntry>? out,
  CallBudget? budget,
  int stopAt = 0,
}) async {
  final acc = out ?? <QuarkEntry>[];
  final b = budget ?? CallBudget(_kMaxShareCalls);
  if (b.left <= 0) return acc;
  if (stopAt > 0 && acc.length >= stopAt) return acc;
  b.left--;
  final list = await c.shareDetail(pwdId, stoken, pdirFid: pdirFid);
  for (final e in list) {
    if (e.isVideo) acc.add(e);
  }
  if (stopAt > 0 && acc.length >= stopAt) return acc;
  if (depth >= _kMaxShareDepth) return acc;
  final dirs = list.where((e) => e.isDir).toList();
  if (dirs.isEmpty) return acc;

  // 2026-12-05 提速（B）：顶层多个子目录 → **并发展开**。
  //
  // 原来是一个个 `await` 串起来的：10 个集目录 = 10 个 RTT 叠在一起，
  // 实测深层分享首屏要 2~5 秒，全耗在这串行等待上。
  // 并发后同样 10 个目录只需 2~3 个 RTT（每批 4 个）。
  //
  // 两条纪律：
  // 1. **每个子目录的结果单独收（`sub`），最后按原顺序拼接** ——
  //    集数按钮 01/02 的编号是按 `acc` 顺序来的，并发直接往一个 list 里
  //    add 会乱序（01 变 07 那种）。
  // 2. 只在 depth==0 并发；更深层保持串行，避免几十个请求同时打出去撞限流。
  if (depth == 0 && dirs.length > 1) {
    // 2026-12-05 实测：并发 4 路 → 第一次 3.0s、紧接着第二次 10.4s，
    // 波动 3 倍。原因是我们把夸克**限流**踩出来了（连续 4 个 shareDetail
    // 同时打出去）。降到 2 路：还是比串行的 10 个 RTT 快，
    // 又不至于把限流惩罚提前触发。
    const batch = 2;
    for (var i = 0; i < dirs.length; i += batch) {
      if (b.left <= 0) break;
      final slice = dirs.skip(i).take(batch).toList(growable: false);
      final chunks = await Future.wait(slice.map((d) async {
        final sub = <QuarkEntry>[];
        try {
          await collectShareVideos(c, pwdId, stoken, d.fid,
              depth: 1, out: sub, budget: b, stopAt: 0);
        } catch (_) {
          // 单个目录炸了不影响其它目录
        }
        return sub;
      }));
      for (final ch in chunks) {
        acc.addAll(ch);
        if (stopAt > 0 && acc.length >= stopAt) return acc;
      }
    }
    return acc;
  }

  for (final d in dirs) {
    if (b.left <= 0) break;
    await collectShareVideos(c, pwdId, stoken, d.fid,
        depth: depth + 1, out: acc, budget: b, stopAt: stopAt);
  }
  return acc;
}
