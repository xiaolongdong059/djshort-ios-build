import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 强转竖屏（2026-12-31 · iOS 冷启残留横屏）。
///
/// 背景（真机实测 12-31）：横屏全屏时被系统回收 → 重开 App，首页停在 874x402
/// 横屏布局；`FeedPage.initState` 的 postFrame /+500ms 两次
/// `SystemChrome.setPreferredOrientations(portrait)` 都**没转回来**，
/// `/rotate?o=portrait` 也无效，只能杀进程重启。
///
/// `setPreferredOrientations` 在 iOS 上只是「改允许的方向」，不一定把界面转过来；
/// `UIWindowScene.requestGeometryUpdate`（iOS 16+）才是系统给的真·强转入口。
/// 原生通道见 `AppDelegate.registerOrientation`。Android 无此问题（空转）。
class OrientationLock {
  OrientationLock._();

  static const MethodChannel _ch =
      MethodChannel('com.heihei.djshort/orientation');

  static Future<void> forcePortrait() async {
    if (defaultTargetPlatform != TargetPlatform.iOS) return;
    try {
      await _ch.invokeMethod<void>('forcePortrait');
    } catch (_) {
      // 通道没注册（旧包 / iOS 15）→ 退回 setPreferredOrientations 的既有行为。
    }
  }
}
