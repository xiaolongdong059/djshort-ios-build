import 'dart:collection';

import 'playback_session.dart';

enum PlaybackIntentKind { feedSwitch, episodeAdvance }

class PlaybackIntent {
  const PlaybackIntent({
    required this.identity,
    required this.url,
    required this.kind,
    this.resumeAt,
    this.epIndex,
  });

  final String identity;
  final String url;
  final PlaybackIntentKind kind;
  final Duration? resumeAt;

  /// T133：目标集号（0-based）。激活门禁在 `PlaybackSession.openUrl` 里判定。
  final int? epIndex;
}

class PlaybackScheduler {
  PlaybackScheduler({this.maxProgressEntries = 20});

  final int maxProgressEntries;
  final LinkedHashMap<String, Duration> _progress =
      LinkedHashMap<String, Duration>();
  int _generation = 0;
  PlaybackIntent? _current;

  int submit(PlaybackIntent intent) {
    _current = intent;
    return ++_generation;
  }

  bool isCurrent(int generation) => generation == _generation;

  PlaybackIntent? get current => _current;

  Future<void> dispatch(
    PlaybackSession session,
    PlaybackIntent intent, {
    int? generation,
    bool feedHandoff = false,
  }) async {
    final token = generation ?? submit(intent);
    if (!isCurrent(token) || session.disposed || intent.url.isEmpty) return;
    await session.openUrl(
      intent.url,
      startAt: intent.resumeAt,
      feedHandoff: feedHandoff,
      epIndex: intent.epIndex,
    );
  }

  Duration? progressFor(String identity) {
    final value = _progress.remove(identity);
    if (value != null) _progress[identity] = value;
    return value;
  }

  void rememberProgress({
    required String identity,
    required Duration position,
    required Duration duration,
  }) {
    final totalMs = duration.inMilliseconds;
    final positionMs = position.inMilliseconds;
    if (totalMs <= 0) return;
    if (positionMs >= totalMs * 0.95 || position < const Duration(seconds: 3)) {
      _progress.remove(identity);
      return;
    }
    final safeMs = positionMs > totalMs - 5000
        ? (totalMs - 5000).clamp(0, totalMs)
        : positionMs;
    _progress.remove(identity);
    _progress[identity] = Duration(milliseconds: safeMs);
    while (_progress.length > maxProgressEntries) {
      _progress.remove(_progress.keys.first);
    }
  }
}
