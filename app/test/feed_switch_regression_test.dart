import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/app/session/media_ready.dart';
import 'package:heihei/app/session/playback_transition_queue.dart';
import 'package:heihei/app/session/prepared_playback.dart';
import 'package:heihei/app/session/retained_playback_cache.dart';
import 'package:heihei/domain/models/danmu_emoji.dart';

void main() {
  test('feed resumes after prepare using the new stream duration', () {
    const saved = Duration(seconds: 15);
    expect(feedResumeTarget(saved, Duration.zero), saved);
    expect(feedResumeTarget(saved, const Duration(seconds: 60)), saved);
    expect(feedResumeTarget(saved, const Duration(seconds: 18)), Duration.zero);
    expect(feedResumeTarget(saved, const Duration(seconds: 12)), Duration.zero);
  });

  test('recent players are reused in either direction and stay bounded', () {
    final cache = RetainedPlaybackCache<Object>(capacity: 2);
    final first = Object();
    final second = Object();
    final third = Object();
    expect(cache.put('first', first), isEmpty);
    expect(cache.put('second', second), isEmpty);
    expect(cache.take('first'), same(first));
    expect(cache.put('first', first), isEmpty);
    expect(cache.put('third', third), [second]);
    expect(cache.contains('second'), isFalse);
    expect(cache.drain(), [first, third]);
    expect(cache.values, isEmpty);
  });

  test('replacing a retained URL releases its previous player once', () {
    final cache = RetainedPlaybackCache<Object>(capacity: 2);
    final previous = Object();
    final replacement = Object();
    cache.put('same', previous);
    expect(cache.put('same', previous), isEmpty);
    expect(cache.put('same', replacement), [previous]);
    expect(cache.take('same'), same(replacement));
    expect(cache.take('same'), isNull);
  });

  test('resume prepared at the target does not seek the paused pipeline again', () async {
    final calls = <String>[];
    await startPreparedPlayback(
      play: () async => calls.add('play'),
      seek: (_) async => calls.add('seek'),
      position: () => const Duration(seconds: 10),
      target: const Duration(seconds: 12),
      preparedAt: const Duration(seconds: 12),
    );
    expect(calls, ['play']);
  });

  test('a changed resume target still seeks after starting playback', () async {
    final calls = <String>[];
    await startPreparedPlayback(
      play: () async => calls.add('play'),
      seek: (_) async => calls.add('seek'),
      position: () => const Duration(seconds: 10),
      target: const Duration(seconds: 20),
      preparedAt: const Duration(seconds: 10),
    );
    expect(calls, ['play', 'seek']);
  });

  test('prepared playback starts before restoring a saved position', () async {
    final calls = <String>[];
    await startPreparedPlayback(
      play: () async => calls.add('play'),
      seek: (target) async => calls.add('seek:${target.inSeconds}'),
      position: () => Duration.zero,
      target: const Duration(seconds: 12),
    );
    expect(calls, ['play', 'seek:12']);
  });

  test('prepared first frame does not need a redundant seek to zero', () async {
    var seeks = 0;
    await startPreparedPlayback(
      play: () async {},
      seek: (_) async { seeks++; },
      position: () => const Duration(milliseconds: 40),
      target: Duration.zero,
    );
    expect(seeks, 0);
  });

  test('rapid direction changes wait for the active transition and keep the latest target', () async {
    final queue = PlaybackTransitionQueue();
    final started = Completer<void>();
    final release = Completer<void>();
    final targets = <String>[];
    final first = queue.run(() async {
      targets.add('first-start');
      started.complete();
      await release.future;
      targets.add('first-end');
    });
    await started.future;
    final obsolete = queue.run(() async => targets.add('obsolete'));
    final latest = queue.run(() async => targets.add('latest'));
    await Future<void>.delayed(Duration.zero);
    expect(targets, ['first-start']);
    release.complete();
    await Future.wait([first, obsolete, latest]);
    expect(targets, ['first-start', 'first-end', 'latest']);
  });

  test('failed transition releases the queue for the next request', () async {
    final queue = PlaybackTransitionQueue();
    await expectLater(queue.run(() async => throw StateError('open failed')), throwsStateError);
    var opened = false;
    await queue.run(() async { opened = true; });
    expect(opened, isTrue);
  });

  test('failed in-flight transition still drops superseded pending targets', () async {
    final queue = PlaybackTransitionQueue();
    final entered = Completer<void>();
    final release = Completer<void>();
    final targets = <String>[];
    final failed = queue.run(() async {
      entered.complete();
      await release.future;
      throw StateError('resume failed');
    });
    final observed = expectLater(failed, throwsStateError);
    await entered.future;
    final obsolete = queue.run(() async => targets.add('obsolete'));
    final latest = queue.run(() async => targets.add('latest'));
    release.complete();
    await Future.wait([observed, obsolete, latest]);
    expect(targets, ['latest']);
  });

  test('closed size stream is handled before its consumer awaits', () async {
    final errors = <Object>[];
    await runZonedGuarded(() async {
      final sizes = StreamController<int?>();
      final ready = waitForMediaValue(sizes.stream);
      await sizes.close();
      await Future<void>.delayed(Duration.zero);
      expect(await ready, isNull);
    }, (error, stack) => errors.add(error));
    expect(errors, isEmpty);
  });

  test('size readiness ignores null and preserves real media size', () async {
    final sizes = StreamController<int?>();
    final ready = waitForMediaValue(sizes.stream);
    sizes.add(null);
    sizes.add(1080);
    expect(await ready, 1080);
    await sizes.close();
  });

  test('timeout before open completes does not escape the future', () async {
    final sizes = StreamController<int?>();
    final ready = waitForMediaValue(
      sizes.stream,
      timeout: Duration.zero,
    );
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(await ready, isNull);
    await sizes.close();
  });

  test('emoji labels render without changing literal or Unicode text', () {
    expect(renderDanmuEmoji('哈哈[笑哭][送花][捂脸]'), '哈哈😂🌹🤦');
    expect(renderDanmuEmoji('❤️👨‍👩‍👧 [未知表情] [第1集]'), '❤️👨‍👩‍👧 [未知表情] [第1集]');
    expect(renderDanmuEmoji('[笑哭][笑哭]'), '😂😂');
  });
}
