// 系统音量回传的**唯一持有者**（2026-11-29）。
//
// ## 为什么要有这个类
//
// 真机 1.0.19 探针实测（iPhone18,3 / iOS 26.6.1）：
//
// ```
// 32854ms pp.mount / player.init / fs.mount ...
// 32862ms fs.page.firstframe / local.req /api/j/like /api/j/fav
//        ←—— 555ms 主线程空洞，原生采样全停在这一段
// 33417ms player.volume.sync system 20%      ← 空洞在这里结束
// ```
//
// 空洞的收尾正是 `_attachSystemVolumeListener()` 里那句
// `FlutterVolumeController.addListener(..., emitOnStart: true)` 的首次回调。
// 翻插件 iOS 源码（flutter_volume_controller 2.0.2）：
//
// ```
// onListen: try volumeController.setAudioSessionCategory(category)   // setCategory + setActive(true)
// onCancel: try? volumeController.deactivateAudioSession()           // setActive(false)
// getVolume: try audioSession.setActive(true); return outputVolume
// addListener（Dart 侧）: 若已有 listener 先 removeListener() → 触发 onCancel
// ```
//
// 也就是说 `addListener()` 一次 = **setActive(false) + setCategory + setActive(true)**
// 三轮主线程 ↔ mediaserverd 的同步 IPC。这三步都跑在平台线程（iOS 上就是
// 主线程），主线程被挂在 `mach_msg2_trap` 上等回包 —— 与原生栈采样完全一致
// （冻结期间 116/120 个样本是 `mach_msg2_trap`，没有一帧在 Dart 代码里）。
//
// 实测同一句 `getVolume()`（内部也是 setActive）在空闲时 21~52ms，
// 而新片装载那一下 310ms；`addListener` 更贵（多一次 deactivate + setCategory），
// 555~608ms 正好就是「每部新片第一次路由切换冻结 344~605ms」。
//
// 结论：不是图片转码，也不是 mpv 起播，是**每次挂视频视图都重新接管音频会话**。
//
// ## 怎么改
//
// 把「挂监听」从每个 `VideoPlayerView` 的生命周期里搬出来，整个进程只 attach
// 一次、**永不摘除**（摘除会 `setActive(false)`，下次挂回来又要重付一遍）。
// 视图层只订阅这个 [pct]，不再碰平台通道。
//
// 首次 attach 放在首帧之后（[ensureAttached] 由 App 启动时调用），那一下
// 音频会话还是冷的、代价只有几十毫秒，且发生在用户还没进播放页的时候。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_volume_controller/flutter_volume_controller.dart';

import '../telemetry/probe.dart';
import '../../infra/trace.dart';

/// 系统音量回传（0~100）。进程内单例。
class VolumeSync {
  VolumeSync._();

  static final VolumeSync instance = VolumeSync._();

  /// 当前系统音量百分比。初值 100 只是占位，attach 成功后立刻被真值覆盖。
  final ValueNotifier<double> pct = ValueNotifier<double>(100);

  double get value => pct.value;

  StreamSubscription<double>? _sub;
  bool _attaching = false;
  bool _failed = false;

  bool get attached => _sub != null;

  /// 挂上系统音量回传。**重复调用是空操作**，整个进程只真正挂一次。
  ///
  /// 失败（平台通道没注册 / 单元测试环境）只记一条 trace，不影响播放。
  Future<void> ensureAttached() async {
    if (_sub != null || _attaching) return;
    _attaching = true;
    try {
      // 关键：这里每次调用都会重配音频会话，所以**只允许调用一次**。
      // 想再读音量就订阅 [pct]，不要直接调 FlutterVolumeController。
      //
      // 2026-12-29（龙哥报「手机开静音模式视频没声音」根因）：
      // 插件 `addListener` 的 `category` 默认是 `AudioSessionCategory.ambient`，
      // 原生 onListen 会 `setCategory(.ambient)` —— 把 AppDelegate 启动时设好的
      // `.playback` 顶掉了。ambient 听静音拨片 ⇒ 一开静音就全静；而且这个
      // attach 在启动后 800ms 才跑，所以是「启动那一下有声、稍后静音就哑」。
      // 必须显式传 playback（忽略静音拨片 + 支持后台音频）。
      _sub = FlutterVolumeController.addListener((v) {
        final p = (v * 100).clamp(0.0, 100.0);
        if ((p - pct.value).abs() >= 0.5) pct.value = p;
        trace('volume.sync', 'system ${p.toStringAsFixed(0)}%');
      }, category: AudioSessionCategory.playback, emitOnStart: true);
      _failed = false;
      trace('volume.attach', 'ok');
      // 顺带把真值同步进环形缓冲，冷启动方便对照。
      Probe.mark('volume.attach', 'system=${value.toStringAsFixed(0)}%');
    } catch (e) {
      _failed = true;
      trace('volume.attach.err', '$e');
    } finally {
      _attaching = false;
    }
  }

  /// 只在极端情况下用：attach 失败后重试一次（仍失败就放弃，不循环重试）。
  bool get failed => _failed;

  /// 给调试桥 `/volume` 用：读到真值后刷进缓存。
  ///
  /// 注意：这会走平台通道（含 setActive），只给调试端点用，
  /// 播放链路上**不许**调。
  Future<void> refreshFromPlatform() async {
    if (!Platform.isIOS && !Platform.isAndroid) return;
    try {
      final v = await FlutterVolumeController.getVolume();
      if (v == null) return;
      pct.value = (v * 100).clamp(0.0, 100.0);
    } catch (_) {
      // 读不到就用缓存值，不抛
    }
  }
}

/// 供 App 启动时调用：首帧之后延迟 attach，代价落在用户进播放页之前。
///
/// 之所以还要延迟：`setCategory` 会重配整个音频会话，冷启动时如果和
/// 首屏图片/接口挤在一起，会平白多一次 30~60ms 的抖动。
void scheduleVolumeAttach() {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    Future<void>.delayed(const Duration(milliseconds: 800), () {
      unawaited(VolumeSync.instance.ensureAttached());
    });
  });
}
