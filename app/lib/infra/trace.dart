import 'dart:io';

import 'package:flutter/foundation.dart';

/// 起播全链路打点时钟（`ROADMAP.md` #33）。
///
/// 为什么需要它：`#33 起播慢` 横跨 **四段完全不同的管线** ——
/// 详情接口 → 取流 → media_kit 建 surface → mpv 解首帧，
/// 每段由不同层的代码驱动，各自的 Stopwatch 互相不可比。
/// 统一用**进程启动即开始**的这一个时钟，日志里所有 `[trace]` 行
/// 直接相减就是真实耗时，不用再靠 `surface ready in 704ms` 这种
/// 相对值去猜绝对位置。
final Stopwatch bootWatch = Stopwatch()..start();

/// 最近 [trace] 记录（环形，最多 1000 条）。
///
/// **release 也记**。原先 `trace` 在非 debug 下直接 return，装到手机上
/// 出问题（播放卡住、全屏切换卡顿）时一行都拿不到，只能靠猜。现在无论
/// 什么构建都往这个环里塞，桌面端用调试桥 `/log` 取出来 —— 真机上
/// 唯一的现场证据就是它。
///
/// 2026-12-04：400 → 1000。播放页的 `mpv.stats` 每 3 秒一条，400 条
/// 只要 20 分钟就被冲满，`pan.*` 那批关键打点会被整段挤掉 ——
/// 当天就因此得出过「pan.open 之后一条日志都没有」的错误结论。
final List<String> _recentTrace = <String>[];

/// 取最近的打点（老的在前）。调试桥 `/log` 用。
List<String> get recentTrace => List<String>.unmodifiable(_recentTrace);

/// 编译期开关：`--dart-define=TRACE=1` 或 `TRACE=true` 都算开。
///
/// **坑（2026-11-28 真机取证）**：原写法是 `const bool.fromEnvironment('TRACE')`，
/// 它对 `-DTRACE=1` 返回 **false** —— `bool.fromEnvironment` 只认字面量
/// `"true"` / `"false"`，`1` 属于非法值，静默按 false 处理。于是
/// `build.ps1` 里明明带着 `--dart-define=TRACE=1`，release 包却一条
/// `[trace]` 都打不出来（logcat 里只有 `[perf]` / `[detail]`），
/// 查分片 404 时完全瞎猜。这里改成按字符串读，两种写法都吃。
const String _kTraceFlag = String.fromEnvironment('TRACE');
final bool _kTraceOn = _kTraceFlag == '1' ||
    _kTraceFlag == 'true' ||
    _kTraceFlag == 'TRUE' ||
    _kTraceFlag == 'yes';

/// 打一条起播链路打点。
///
/// 输出形如 `[trace] 3412ms player.open.done seq=1`，
/// 前面的数字是「进程启动至今」的毫秒数。
void trace(String tag, [Object? extra]) {
  final ms = bootWatch.elapsedMilliseconds;
  final s = extra == null ? '' : ' $extra';
  final line = '${ms}ms $tag$s';
  _recentTrace.add(line);
  if (_recentTrace.length > 1000) _recentTrace.removeAt(0);
  _mirrorLine(line);
  // 2026-11-28：编译期开关 `--dart-define=TRACE=1`，让 release 包也能打日志。
  // `kDebugMode || _kTraceOn` —— 见上面 `_kTraceFlag` 的坑。
  if (!kDebugMode && !_kTraceOn) return;
  debugPrint('[trace] $line');
}

// ---------------------------------------------------------------------------
// 2026-12-27：trace 同步镜像到磁盘（ANR / 主线程冻结探针的一部分）
//
// 为什么：主 isolate 被卡死时调试桥（同 isolate）也一起死，`/trace` 读不到；
// 卡死前最后几条打点只能提前落到盘上。落盘用同步写（每条几十字节，量级
// 10 条/秒左右），写失败一律吞掉，绝不能让日志把业务搞挂。
// 见 `lib/app/anr_probe.dart`（看门狗 isolate 读这个文件写快照）。
// ---------------------------------------------------------------------------
RandomAccessFile? _mirrorRaf;
String? _mirrorPath;
int _mirrorBytes = 0;
const int _kMirrorMax = 3 * 1024 * 1024; // 3MB 滚一代

/// 把后续每一条 [trace] 同步追加到 [path]。
void attachTraceMirror(String path) {
  try {
    _mirrorRaf?.closeSync();
  } catch (_) {}
  _mirrorRaf = null;
  _mirrorPath = path;
  try {
    final f = File(path);
    f.parent.createSync(recursive: true);
    _mirrorRaf = f.openSync(mode: FileMode.append);
    _mirrorBytes = f.lengthSync();
  } catch (_) {
    _mirrorRaf = null;
  }
}

void _mirrorLine(String line) {
  final raf = _mirrorRaf;
  if (raf == null) return;
  try {
    raf.writeStringSync('$line\n');
    _mirrorBytes += line.length + 1;
    if (_mirrorBytes > _kMirrorMax) _rotateMirror();
  } catch (_) {}
}

void _rotateMirror() {
  final p = _mirrorPath;
  try {
    _mirrorRaf?.closeSync();
  } catch (_) {}
  _mirrorRaf = null;
  if (p == null) return;
  try {
    final f = File(p);
    final bak = File('$p.1');
    if (bak.existsSync()) bak.deleteSync();
    if (f.existsSync()) f.renameSync(bak.path);
    _mirrorRaf = File(p).openSync(mode: FileMode.append);
    _mirrorBytes = 0;
  } catch (_) {
    _mirrorRaf = null;
  }
}
