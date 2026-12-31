import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
// 必须直接拿生成的 FFI 结构体（mdkPlayerAPI 的函数表）。
// fvp 的公开入口 `package:fvp/mdk.dart` 没 export 它，包内也没有别的出口。
// ignore: implementation_imports
import 'package:fvp/src/generated_bindings.dart' as bind;

/// 把 MDK 的**同步** `setMedia()` 挪到后台 isolate 执行。
///
/// ## 为什么需要这一层
///
/// `fvp` 的 `Player.media=` setter 最后是一句同步 FFI：
///
/// ```dart
/// _player.ref.setMedia.asFunction<void Function(...)>()(object, url);
/// ```
///
/// MDK 的 `setMedia` 是**阻塞调用**（建连 + 读容器头，直到 mediaInfo 出来才返回）。
/// iOS 上 Dart 跑在 main thread，于是「拉流」这段时间整条主线程是停的。
/// 2026-12-03 真机崩溃报告实证：
///
/// ```
/// com.apple.main-thread
///   semaphore_wait_trap
///   _dispatch_semaphore_wait_slow
///   mdk +520340 / +757088 / ...
/// ```
///
/// 结果是被 iOS 看门狗判死：后台 `scene-update` 满 10 秒 → SIGKILL。
///
/// ## 为什么可以跨 isolate 调
///
/// mdk 的函数表是 `mdkPlayerAPI` 结构体（一堆函数指针），
/// 拿到地址就能在新 isolate 里重建指针，不需要重新 `DynamicLibrary.open`，
/// 也不依赖任何 isolates 不通的对象。MDK 的 Player 本身是线程安全的。
///
/// 回调用的是 fvp 在主 isolate 建好的 `ReceivePort`，事件照常回到主 isolate。
///
/// 注意：**只挪 setMedia 这一段**。`prepare()` 是回调式（非阻塞），
/// `updateTexture()` 要碰 Flutter 的纹理注册，必须留在主线程。
Future<void> setMediaOffMain(int handle, String url) {
  return Isolate.run(() {
    final Pointer<bind.mdkPlayerAPI> api =
        Pointer<bind.mdkPlayerAPI>.fromAddress(handle);
    final Pointer<Utf8> cs = url.toNativeUtf8();
    try {
      api.ref.setMedia
          .asFunction<
              void Function(Pointer<bind.mdkPlayer>, Pointer<Char>)>()(
          api.ref.object, cs.cast());
    } finally {
      malloc.free(cs);
    }
  });
}
