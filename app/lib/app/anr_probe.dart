import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path_provider/path_provider.dart';

import '../infra/trace.dart';

/// ANR / 主线程冻结探针（2026-12-27）。
///
/// ## 背景
///
/// 2026-12-27 两次真机冻结（16:37:50 b237、16:49:53 b238）：点屏幕没反应，
/// 系统弹 ANR（`Input dispatching timed out ... Waited 5001ms for MotionEvent`）。
/// 现场只剩 logcat 的最后几行（都停在 `mdk.setMedia` 附近），**调试桥也一起死**
/// （HTTP 服务和主线程同一个 isolate）—— `/trace` 根本读不到，系统 ANR 堆栈
/// 又要 root 才看得到。
///
/// ## 做法（两层，都不依赖 root / 调试桥）
///
/// 1. [trace] 每条同时同步追加到 `trace_tail.log`（见 `infra/trace.dart`），
///    卡死前最后几条自然留在盘上。
/// 2. 独立 isolate 当看门狗：主 isolate 每 [hbMs] 给它发一次心跳；
///    超过 [stallMs] 没心跳 ⇒ 认定主 isolate 卡死，把 `trace_tail.log` 末尾
///    200 行 + 卡了多久写进 `anr_probe_latest.txt`；之后每 0.5s 追加
///    `still blocked ...`，心跳恢复时追一条 `resumed after ...`。
///
/// ## 文件在哪、怎么拿
///
/// 落在**外部私有目录** `getExternalStorageDirectory()`（`/sdcard/Android/data/
/// <包名>/files/`）—— release 包的内部私有目录 adb 读不到（没 root），外部
/// 这个 `adb pull` 能直接拿：
///
/// ```
/// adb shell ls /sdcard/Android/data/app.coral8757.pisces1195/files/
/// adb pull /sdcard/Android/data/app.coral8757.pisces1195/files/anr_probe_latest.txt
/// adb pull /sdcard/Android/data/app.coral8757.pisces1195/files/trace_tail.log
/// ```
///
/// 没卡的时候 `anr_probe_latest.txt` 不存在（或只保留上次的），看 `trace_tail.log`
/// 的 mtime 就能知道主线程最后活跃到哪一刻。
class AnrProbe {
  AnrProbe._();

  /// 心跳间隔。
  static const int hbMs = 300;

  /// 多久没心跳算「卡死」。
  static const int stallMs = 3500;

  /// 快照里带多少行 trace。
  static const int tailLines = 200;

  static SendPort? _hbPort;
  static Timer? _hbTimer;
  static String? _dir;

  static Future<void> start() async {
    if (_hbTimer != null) return;
    String dir;
    try {
      final ext = await getExternalStorageDirectory();
      dir = (ext != null && ext.path.isNotEmpty)
          ? ext.path
          : (await getApplicationSupportDirectory()).path;
      Directory(dir).createSync(recursive: true);
    } catch (_) {
      return;
    }
    _dir = dir;
    final tracePath = '$dir/trace_tail.log';
    try {
      attachTraceMirror(tracePath);
    } catch (_) {}
    try {
      final rp = ReceivePort();
      await Isolate.spawn(
        _probeEntry,
        <Object>[rp.sendPort, dir, tracePath],
      );
      final Object? first =
          await rp.first.timeout(const Duration(seconds: 2));
      if (first is SendPort) _hbPort = first;
      rp.close();
    } catch (_) {}
    _hbTimer = Timer.periodic(const Duration(milliseconds: hbMs), (_) {
      try {
        _hbPort?.send(DateTime.now().millisecondsSinceEpoch);
      } catch (_) {}
    });
    trace('anrprobe.on', 'dir=$_dir hb=${hbMs}ms stall=${stallMs}ms');
  }

  /// 探针目录（调试桥展示用；没启用时为 null）。
  static String? get dir => _dir;
}

/// 看门狗 isolate 入口。
///
/// 不 import Flutter（isolate 里没有 binding）；只用 dart:io / dart:isolate。
void _probeEntry(List<Object> args) {
  final SendPort ready = args[0] as SendPort;
  final String dir = args[1] as String;
  final String tracePath = args[2] as String;

  final rp = ReceivePort();
  ready.send(rp.sendPort);

  int lastHb = DateTime.now().millisecondsSinceEpoch;
  int? blockedSince;
  String? file;

  rp.listen((_) {
    lastHb = DateTime.now().millisecondsSinceEpoch;
  });

  Timer.periodic(const Duration(milliseconds: 500), (_) {
    final int now = DateTime.now().millisecondsSinceEpoch;
    final int gap = now - lastHb;
    if (gap < AnrProbe.stallMs) {
      final String? cur = file;
      if (blockedSince != null && cur != null) {
        final int since = blockedSince!;
        try {
          File(cur).writeAsStringSync(
            'resumed after ${now - since}ms (${_iso(now)})\n',
            mode: FileMode.append,
          );
        } catch (_) {}
        blockedSince = null;
        file = null;
      }
      return;
    }
    if (blockedSince == null) {
      blockedSince = lastHb;
      try {
        file = _writeSnapshot(dir, tracePath, lastHb, now - lastHb);
      } catch (_) {}
    } else {
      final String? cur = file;
      if (cur != null) {
        final int since = blockedSince!;
        try {
          File(cur).writeAsStringSync(
            'still blocked ${now - since}ms '
            '(gap ${gap}ms lastHb=${_iso(lastHb)})\n',
            mode: FileMode.append,
          );
        } catch (_) {}
      }
    }
  });
}

String _iso(int ms) => DateTime.fromMillisecondsSinceEpoch(ms).toIso8601String();

String _writeSnapshot(String dir, String tracePath, int lastHb, int gapMs) {
  final now = DateTime.now();
  final String stamp = '${now.year}${_two(now.month)}${_two(now.day)}-'
      '${_two(now.hour)}${_two(now.minute)}${_two(now.second)}';
  final String tail = _tail(tracePath, AnrProbe.tailLines);
  final StringBuffer sb = StringBuffer()
    ..writeln('==== ANR probe: main isolate stalled ====')
    ..writeln('detected_at: ${now.toIso8601String()}')
    ..writeln('last_heartbeat: ${_iso(lastHb)}  (gap ${gapMs}ms)')
    ..writeln('threshold: ${AnrProbe.stallMs}ms  hb_interval: ${AnrProbe.hbMs}ms')
    ..writeln('trace_file: $tracePath')
    ..writeln('---- trace tail (last ${AnrProbe.tailLines} lines) ----')
    ..writeln(tail)
    ..writeln('---- end trace tail ----');

  // latest + 时间戳副本（最多留 5 个）
  final latest = File('$dir/anr_probe_latest.txt');
  latest.writeAsStringSync(sb.toString(), flush: true);
  final copyPath = '$dir/anr_probe_$stamp.txt';
  File(copyPath).writeAsStringSync(sb.toString(), flush: true);
  try {
    final olds = Directory(dir)
        .listSync()
        .whereType<File>()
        .where((f) => f.path.contains('anr_probe_') && !f.path.endsWith('_latest.txt'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    while (olds.length > 5) {
      try {
        olds.removeAt(0).deleteSync();
      } catch (_) {
        break;
      }
    }
  } catch (_) {}
  return copyPath;
}

/// 读文件末尾 [maxLines] 行（只读最后 512KB，避免整读大文件）。
String _tail(String path, int maxLines) {
  try {
    final f = File(path);
    if (!f.existsSync()) return '(no trace file: $path)';
    final int len = f.lengthSync();
    if (len == 0) return '(empty trace file)';
    final int start = len > 512 * 1024 ? len - 512 * 1024 : 0;
    final raf = f.openSync();
    List<int> bytes;
    try {
      raf.setPositionSync(start);
      bytes = raf.readSync(len - start);
    } finally {
      raf.closeSync();
    }
    final txt = utf8.decode(bytes, allowMalformed: true);
    final lines = txt.split('\n');
    if (lines.length > maxLines) {
      return lines.sublist(lines.length - maxLines).join('\n');
    }
    return txt;
  } catch (e) {
    return '(read trace failed: $e)';
  }
}

String _two(int v) => v < 10 ? '0$v' : '$v';
