import 'package:flutter/services.dart';

/// 播放期防熄屏（2026-12-29 · iOS 红果源 P0 问题⑤）。
///
/// 现场（iPhone 真机）：看剧看到一半屏幕自己熄灭变黑（DVT 截屏全黑、mean 0.0），
/// 但 App 仍在后台放：`/player` pos 一直前进、自动连播了 4 集。全工程搜不到
/// `isIdleTimerDisabled` / `FLAG_KEEP_SCREEN_ON`，而 iOS Info.plist 又带
/// `UIBackgroundModes=audio` —— 熄屏后音频照样走，屏幕上就是「黑屏有声」。
///
/// 修法：补一条原生通道，播放会话在「播放中 + 前台 + 非用户暂停」时打开：
///   · iOS  `UIApplication.shared.isIdleTimerDisabled = on`
///   · 安卓 `FLAG_KEEP_SCREEN_ON`（window flags）
/// 暂停 / 退后台 / 会话销毁时关掉（由 PlaybackSession 调）。
class ScreenWake {
  ScreenWake._();

  static const MethodChannel _ch =
      MethodChannel('com.heihei.djshort/wakelock');

  static bool _on = false;

  /// 幂等：值没变就不发通道。原生缺失（单测/无实现环境）时静默，不影响播放。
  static Future<void> set(bool on) async {
    if (on == _on) return;
    _on = on;
    try {
      await _ch.invokeMethod<void>('setKeepScreenOn', {'on': on});
    } catch (_) {
      // 通道不可用：回滚状态，下次还能再试
      _on = !on;
    }
  }
}
