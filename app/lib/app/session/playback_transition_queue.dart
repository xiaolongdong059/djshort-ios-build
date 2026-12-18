import 'dart:async';

class PlaybackTransitionQueue {
  Future<void> _tail = Future<void>.value();
  int _generation = 0;

  Future<void> run(Future<void> Function() transition) async {
    final generation = ++_generation;
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    try {
      await previous;
      if (generation != _generation) return;
      await transition();
    } finally {
      done.complete();
    }
  }
}
