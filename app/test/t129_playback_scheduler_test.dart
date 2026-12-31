import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/app/session/playback_scheduler.dart';

void main() {
  group('T129 playback scheduler', () {
    test('only the newest submitted playback intent remains current', () {
      final scheduler = PlaybackScheduler();
      final first = scheduler.submit(
        const PlaybackIntent(
          identity: 'series-a:0:hg',
          url: 'hg://a/1',
          kind: PlaybackIntentKind.feedSwitch,
        ),
      );
      final last = scheduler.submit(
        const PlaybackIntent(
          identity: 'series-c:0:hg',
          url: 'hg://c/1',
          kind: PlaybackIntentKind.feedSwitch,
        ),
      );

      expect(scheduler.isCurrent(first), isFalse);
      expect(scheduler.isCurrent(last), isTrue);
      expect(scheduler.current?.identity, 'series-c:0:hg');
    });

    test('feed and episode transitions retain distinct intent policies', () {
      final scheduler = PlaybackScheduler();
      final feed = const PlaybackIntent(
        identity: 'series-b:1:hg',
        url: 'hg://b/2',
        kind: PlaybackIntentKind.feedSwitch,
        resumeAt: Duration(seconds: 36),
      );
      scheduler.submit(feed);
      expect(scheduler.current?.kind, PlaybackIntentKind.feedSwitch);
      expect(scheduler.current?.resumeAt, const Duration(seconds: 36));

      final episode = const PlaybackIntent(
        identity: 'series-b:2:hg',
        url: 'hg://b/3',
        kind: PlaybackIntentKind.episodeAdvance,
      );
      scheduler.submit(episode);
      expect(scheduler.current?.kind, PlaybackIntentKind.episodeAdvance);
      expect(scheduler.current?.identity, 'series-b:2:hg');
    });

    test(
      'progress is media-specific, bounded, and excludes near-complete media',
      () {
        final scheduler = PlaybackScheduler(maxProgressEntries: 2);
        scheduler.rememberProgress(
          identity: 'a:0:hg',
          position: const Duration(seconds: 32),
          duration: const Duration(minutes: 2),
        );
        scheduler.rememberProgress(
          identity: 'b:0:hg',
          position: const Duration(seconds: 18),
          duration: const Duration(minutes: 1),
        );
        scheduler.rememberProgress(
          identity: 'c:0:hg',
          position: const Duration(seconds: 8),
          duration: const Duration(seconds: 30),
        );

        expect(scheduler.progressFor('a:0:hg'), isNull);
        expect(scheduler.progressFor('b:0:hg'), const Duration(seconds: 18));
        expect(scheduler.progressFor('c:0:hg'), const Duration(seconds: 8));

        scheduler.rememberProgress(
          identity: 'b:0:hg',
          position: const Duration(seconds: 58),
          duration: const Duration(minutes: 1),
        );
        expect(scheduler.progressFor('b:0:hg'), isNull);
      },
    );
  });
}
