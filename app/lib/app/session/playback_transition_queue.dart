import 'dart:async';

class PlaybackTransitionQueue {
  Future<void> _tail = Future<void>.value();
  int _generation = 0;

  /// 等上一笔的最长时间（2026-12-27）。
  ///
  /// 真机：一次 MDK eos-restart 后 `_openUrlSerial` 里卡在死实例的 await 上
  /// 永不返回 ⇒ `done` 不 complete ⇒ 后面每一次换剧都停在 `await previous`，
  /// 首页再滑全部只剩海报（16 次上滑零 pool.swap）。给「等上一笔」封顶后，
  /// 就算真有笔卡住，后面的换剧最迟 20 秒也能继续（旧那笔自己结束仍会 complete）。
  static const Duration _waitCap = Duration(seconds: 20);

  Future<void> run(Future<void> Function() transition) async {
    final generation = ++_generation;
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    try {
      try {
        await previous.timeout(_waitCap);
      } catch (_) {}
      if (generation != _generation) return;
      await transition();
    } finally {
      done.complete();
    }
  }
}
