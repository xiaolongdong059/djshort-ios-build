import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 锁屏信号（2026-12-29 · iOS 锁屏停声）。
///
/// 现场（iPhone 真机，红果源 P0 尾段 11:16–11:24）：播到一半手机自动锁屏，
/// 屏幕全黑但声音一路在放、还自动连播了 4 集（`/player` pos 每 2 秒前进 2 秒）。
/// 原因：iOS 侧 `UIBackgroundModes=audio` + 原生把 AVAudioSession 设成
/// `.playback`，锁屏时 Flutter 的 `didChangeAppLifecycleState` 只收到
/// `inactive`（不是 `paused`/`hidden`），于是 `VideoPlayerView` 里
/// 「退后台就暂停」那一刀没砍着。
///
/// 补救：原生盯设备锁屏信号，经本通道推给 Dart：
///   · `protectedDataWillBecomeUnavailable` / `DidBecomeAvailable` — 带密码设备的锁/解锁
///   · `didEnterBackground` / `willEnterForeground` — 退后台 / 回前台的兜底
///   · `willResignActive` / `didBecomeActive` — 2026-12-31 补：无密码设备锁屏时上面
///     两套都不发（无密码 → 没有 protectedData 通知；有 UIBackgroundModes=audio 时
///     锁屏又不进后台），`willResignActive` 一定会到，靠它才能停声。
/// Dart 侧只跟 [locked] 这个 ValueNotifier 打交道，PlaybackSession 监听它。
/// Android 不走这条（锁屏 = onPause → Flutter paused，现有 lifecycle 已覆盖）。
class ScreenLock {
  ScreenLock._();

  static const MethodChannel _ch =
      MethodChannel('com.heihei.djshort/screenlock');

  /// true = 设备已锁屏（或已退到后台）；false = 回到前台可播状态。
  static final ValueNotifier<bool> locked = ValueNotifier<bool>(false);

  static bool _inited = false;

  /// 幂等。接上原生事件并查询一次当前锁屏状态（`isLocked`）。
  static void init() {
    if (_inited) return;
    _inited = true;
    if (defaultTargetPlatform != TargetPlatform.iOS) return;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'lock') {
        locked.value = call.arguments == true;
      }
      return null;
    });
    _ch.invokeMethod<bool>('isLocked').then((v) {
      if (v != null) locked.value = v;
    }).catchError((Object _) {});
  }
}
