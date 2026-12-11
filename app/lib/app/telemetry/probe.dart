// 一次性探针（2026-11-29 第十轮）。
//
// ## 为什么要有这个文件
//
// 真机已经能量出「每部新装载视频的第一次路由切换，主线程冻结 344~605ms」，
// 但量不出「谁占的」：`/trace` 只记我们预先埋点的地方，`/perf` 只记
// `FrameTiming.totalSpan` 一个总数，冻结恰好落在没有埋点的那一段。
//
// 这一版把可能占主线程的东西**一次全埋上**，装一次就能归因：
//
//   1. 心跳：50ms 一次，记「间隔 > 130ms」的缺口 —— 应用自己证明主线程被占，
//      不依赖任何外部探针。
//   2. 分段计时：`seg()` / `segSync()` 包住所有嫌疑点（mpv 调用、图片转码、
//      AES 解密、JSON、文件 IO、方向/音量通道、页面 mount/pop），
//      超过阈值就进环形，带名字和毫秒。
//   3. 帧耗时拆项：`buildDuration / rasterDuration / vsyncOverhead / totalSpan`
//      分别统计，慢帧（>28ms）带当时的 route 标记。
//   4. 图片管线专用环：本地服务每张图的 请求→下载→转码→返回 全链路，
//      含缓存命中/未命中、并发深度。**去掉原来 `_imgReq <= 6` 的截断**。
//   5. 原生侧：主线程 run loop 停顿探测 + 武装窗口内的主线程栈采样
//      （实现见 `ios/Runner/AppDelegate.swift` 末尾 `MainProbe`），
//      Dart 通过 `arm()` 在切换前后开窗。
//
// 全部是只读观测，不改任何播放行为；一个常量 `Probe.enabled` 可整体关掉。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

/// 定长环形。满了丢最旧，永远不会 OOM。
class _Ring {
  _Ring(this.cap);
  final int cap;
  final List<String> _items = <String>[];

  void add(String s) {
    _items.add(s);
    if (_items.length > cap) _items.removeRange(0, _items.length - cap);
  }

  List<String> get items => List<String>.unmodifiable(_items);
  int get length => _items.length;
  void clear() => _items.clear();

  /// 最后 [n] 条（默认全部）。
  List<String> tail([int? n]) {
    if (n == null || n >= _items.length) return List<String>.from(_items);
    return _items.sublist(_items.length - n);
  }
}

class Probe {
  Probe._();

  /// 总开关。release 里也开着（这些探针只在被请求时才输出）。
  static bool enabled = true;

  /// 单调时钟（不随系统时间跳变）。
  static final Stopwatch _clock = Stopwatch()..start();
  static int nowMs() => _clock.elapsedMilliseconds;

  static final _Ring _hb = _Ring(400); // 心跳缺口
  static final _Ring _seg = _Ring(1500); // 分段计时（超阈值的）
  static final _Ring _segAll = _Ring(400); // 分段计时（全部，最近 400 条）
  static final _Ring _img = _Ring(500); // 图片管线
  static final _Ring _slow = _Ring(200); // 慢帧
  static final _Ring _marks = _Ring(800); // 事件标记

  /// 帧耗时统计（µs）。
  static int frames = 0;
  static final List<int> _buildUs = <int>[];
  static final List<int> _rasterUs = <int>[];
  static final List<int> _vsyncUs = <int>[];
  static final List<int> _totalUs = <int>[];
  static int slow16 = 0, slow32 = 0, slow50 = 0;

  /// 当前路由标记（首页 / 视频页 / 其它），由页面自己写入。
  static String route = '-';

  static Timer? _hbTimer;
  static Timer? _memTimer;
  /// 持有定时器引用，避免被 GC 收走；同时也消掉 `unused_field` 告警。
  static final List<Timer> _timers = <Timer>[];
  static int _lastHb = 0;
  static int _hbCount = 0;

  /// 本地图片服务的实时状态（由 `LocalHlsServer` 写）。
  static int imgInflight = 0;
  static int imgServed = 0;
  static int imgCacheHit = 0;
  static int imgCacheMiss = 0;
  static int imgConvert = 0;
  static int imgPassthru = 0;
  static int imgFail = 0;

  /// 慢帧阈值：超过这个总耗时进 `_slow`。
  static const int slowFrameMs = 28;

  static final MethodChannel _native =
      const MethodChannel('com.heihei.djshort/probe');

  static bool _inited = false;

  static void init() {
    if (_inited || !enabled) return;
    _inited = true;

    // ① 心跳
    _lastHb = nowMs();
    _hbTimer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      final now = nowMs();
      final gap = now - _lastHb;
      _lastHb = now;
      _hbCount++;
      // 50ms 的定时器被迟到 130ms 以上 ⇒ 主线程被占（或进了后台）
      if (gap >= 130) {
        _hb.add('${now}ms gap=${gap}ms route=$route');
      }
    });
    _timers.add(_hbTimer!);

    // ② 帧耗时拆项
    try {
      SchedulerBinding.instance.addTimingsCallback((List<FrameTiming> ts) {
        for (final t in ts) {
          final b = t.buildDuration.inMicroseconds;
          final r = t.rasterDuration.inMicroseconds;
          final v = t.vsyncOverhead.inMicroseconds;
          final tot = t.totalSpan.inMicroseconds;
          frames++;
          _push(_buildUs, b);
          _push(_rasterUs, r);
          _push(_vsyncUs, v);
          _push(_totalUs, tot);
          final ms = tot ~/ 1000;
          if (ms >= 16) slow16++;
          if (ms >= 32) slow32++;
          if (ms >= 50) slow50++;
          if (ms >= slowFrameMs || v ~/ 1000 >= slowFrameMs) {
            _slow.add('${nowMs()}ms route=$route total=${ms}ms '
                'build=${b ~/ 1000}ms raster=${r ~/ 1000}ms '
                'vsync=${v ~/ 1000}ms');
          }
        }
      });
    } catch (_) {}

    // ③ 图片缓存水位（每 2s）
    _memTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      try {
        final c = PaintingBinding.instance.imageCache;
        _img.add('${nowMs()}ms cache size=${c.currentSize} '
            'bytes=${c.currentSizeBytes} '
            'live=${c.liveImageCount} pending=${c.pendingImageCount}');
      } catch (_) {}
    });
    _timers.add(_memTimer!);
  }

  static void _push(List<int> list, int v) {
    list.add(v);
    if (list.length > 600) list.removeRange(0, list.length - 600);
  }

  /// 事件标记（与 `trace()` 并行，进环形供 `/timing` 一次性取）。
  static void mark(String tag, [String info = '']) {
    if (!enabled) return;
    _marks.add('${nowMs()}ms $tag${info.isEmpty ? '' : ' $info'}');
  }

  /// 异步分段计时。超过 [slowMs] 才进「慢」环，全部进「最近」环。
  static Future<T> seg<T>(
    String name,
    Future<T> Function() fn, {
    int slowMs = 8,
  }) async {
    if (!enabled) return fn();
    final t0 = _clock.elapsedMicroseconds;
    try {
      return await fn();
    } finally {
      _recordSeg(name, t0, slowMs);
    }
  }

  /// 同步分段计时。
  static T segSync<T>(
    String name,
    T Function() fn, {
    int slowMs = 4,
  }) {
    if (!enabled) return fn();
    final t0 = _clock.elapsedMicroseconds;
    try {
      return fn();
    } finally {
      _recordSeg(name, t0, slowMs);
    }
  }

  static void _recordSeg(String name, int t0Us, int slowMs) {
    final us = _clock.elapsedMicroseconds - t0Us;
    final ms = us ~/ 1000;
    final line = '${nowMs()}ms $name ${ms}ms';
    _segAll.add(line);
    if (ms >= slowMs) _seg.add(line);
  }

  /// 图片管线一条记录。
  static void img(String tag, String info) {
    if (!enabled) return;
    _img.add('${nowMs()}ms $tag $info');
  }

  /// 在切换前后开原生采样窗（毫秒）。
  static Future<void> arm(String why, {int ms = 4000}) async {
    if (!enabled) return;
    mark('arm', why);
    try {
      await _native.invokeMethod<void>('arm', <String, Object?>{
        'ms': ms,
        'why': why,
        'route': route,
      });
    } catch (_) {}
  }

  /// 取原生侧记录（主线程停顿 + 武装窗内的栈采样）。
  static Future<String> nativeBlocks() async {
    try {
      final s = await _native.invokeMethod<String>('dump');
      return s ?? '(native: empty)';
    } catch (e) {
      return 'native probe unavailable: $e';
    }
  }

  static Future<void> clear() async {
    _hb.clear();
    _seg.clear();
    _segAll.clear();
    _img.clear();
    _slow.clear();
    _marks.clear();
    _buildUs.clear();
    _rasterUs.clear();
    _vsyncUs.clear();
    _totalUs.clear();
    frames = 0;
    slow16 = slow32 = slow50 = 0;
    imgServed = imgCacheHit = imgCacheMiss = 0;
    imgConvert = imgPassthru = imgFail = 0;
    try {
      await _native.invokeMethod<void>('clear');
    } catch (_) {}
  }

  static int _pct(List<int> v, double p) {
    if (v.isEmpty) return 0;
    final s = List<int>.from(v)..sort();
    final i = ((s.length - 1) * p).round().clamp(0, s.length - 1);
    return s[i] ~/ 1000; // ms
  }

  /// `/timing` 的正文：一眼能读，不用解析 JSON。
  static String dump() {
    final b = StringBuffer();
    b.writeln('== probe ==  now=${nowMs()}ms route=$route frames=$frames '
        'hb=${_hbCount}');
    b.writeln('hbGaps(${_hb.length}):');
    for (final s in _hb.tail(20)) {
      b.writeln('  $s');
    }
    b.writeln('frames: p50=${_pct(_totalUs, 0.5)}ms p95=${_pct(_totalUs, 0.95)}ms '
        'max=${_totalUs.isEmpty ? 0 : (_totalUs.reduce((a, c) => a > c ? a : c) ~/ 1000)}ms '
        '| build p95=${_pct(_buildUs, 0.95)}ms raster p95=${_pct(_rasterUs, 0.95)}ms '
        'vsync p95=${_pct(_vsyncUs, 0.95)}ms | >16ms=$slow16 >32ms=$slow32 >50ms=$slow50');
    b.writeln('slowFrames(${_slow.length}):');
    for (final s in _slow.tail(12)) {
      b.writeln('  $s');
    }
    b.writeln('segSlow(${_seg.length}):');
    for (final s in _seg.tail(40)) {
      b.writeln('  $s');
    }
    b.writeln('segLast(${_segAll.length}):');
    for (final s in _segAll.tail(25)) {
      b.writeln('  $s');
    }
    b.writeln('img: inflight=$imgInflight served=$imgServed hit=$imgCacheHit '
        'miss=$imgCacheMiss conv=$imgConvert passthru=$imgPassthru fail=$imgFail');
    b.writeln('imgLog(${_img.length}):');
    for (final s in _img.tail(60)) {
      b.writeln('  $s');
    }
    b.writeln('marks(${_marks.length}):');
    for (final s in _marks.tail(60)) {
      b.writeln('  $s');
    }
    return b.toString();
  }

  /// 给 `/perf` 用的一行摘要。
  static String perfLine() {
    return 'frames=$frames p50=${_pct(_totalUs, 0.5)}ms '
        'p95=${_pct(_totalUs, 0.95)}ms '
        'max=${_totalUs.isEmpty ? 0 : (_totalUs.reduce((a, c) => a > c ? a : c) ~/ 1000)}ms '
        'build95=${_pct(_buildUs, 0.95)}ms raster95=${_pct(_rasterUs, 0.95)}ms '
        'vsync95=${_pct(_vsyncUs, 0.95)}ms '
        'slow16=$slow16 slow32=$slow32 slow50=$slow50 '
        'hbGaps=${_hb.length} route=$route';
  }
}

/// 便捷：给同步代码里测一段（不返回值）。
void probeMark(String tag, [String info = '']) => Probe.mark(tag, info);

/// 便捷：包一个 HTTP / IO 调用。
Future<T> probeSeg<T>(String name, Future<T> Function() fn, {int slowMs = 8}) =>
    Probe.seg<T>(name, fn, slowMs: slowMs);

/// 给调试桥的 `/timing` 用：把 Dart 报告和原生报告拼一起。
Future<String> probeReport() async {
  final dart = Probe.dump();
  final native = await Probe.nativeBlocks();
  return '$dart\n== native ==\n$native\n';
}

/// 只在 debug 桥接里用到，避免未使用告警。
const String kProbeChannel = 'com.heihei.djshort/probe';

/// 供 `LocalHlsServer` 判断是否要打印每张图的明细。
bool get probeEnabled => Probe.enabled;

/// 供外部读取（例如日志落盘）。
String get probeRoute => Probe.route;

/// 平台：Android/iOS 判定，供探针里区分线程模型。
bool get probeIsIOS => Platform.isIOS;
