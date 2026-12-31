// T76 · EOF 判据单测：nearEnd 容差（min(60s, 15%)）+ 换集瞬间假 completed。
//
// 只测纯判据（`PlaybackSession.eofTolerance / isNearEnd / isStaleCompleted /
// mayJudgePremature`），不拉起 `MdkBackend`（它一构造就 new mdk.Player）。
// 监听器里怎么用这三个判据，靠 `test('组合', ...)` 那条把顺序钉住。
import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/app/session/playback_session.dart';

Duration ms(int v) => Duration(milliseconds: v);

void main() {
  group('T76-① nearEnd 容差', () {
    test('1 · dur=58.05s pos=36.039s ⇒ 不是片尾（原来恒真，实测踩过）', () {
      final dur = ms(58050);
      expect(PlaybackSession.eofTolerance(dur), ms(8707));
      expect(PlaybackSession.isNearEnd(pos: ms(36039), dur: dur), isFalse);
    });

    test('2 · dur=58.05s pos=50s ⇒ 是片尾', () {
      expect(
        PlaybackSession.isNearEnd(pos: ms(50000), dur: ms(58050)),
        isTrue,
      );
    });

    test('2b · dur=58.05s 边界：49.342s 不是、49.344s 是', () {
      final dur = ms(58050);
      final edge = dur - PlaybackSession.eofTolerance(dur); // 49343ms
      expect(edge, ms(49343));
      expect(PlaybackSession.isNearEnd(pos: edge - ms(1), dur: dur), isFalse);
      expect(PlaybackSession.isNearEnd(pos: edge, dur: dur), isTrue);
    });

    test('3 · dur=1042s pos=985s ⇒ 是片尾（容差封顶 60s，与改前一致）', () {
      final dur = ms(1042000);
      expect(PlaybackSession.eofTolerance(dur), ms(60000));
      expect(PlaybackSession.isNearEnd(pos: ms(985000), dur: dur), isTrue);
    });

    test('3b · 同一部片 pos=980s ⇒ 不是片尾（距尾 62s > 60s 容差）', () {
      // 任务书里写「980s ⇒ true」，但按它自己给的公式
      // `pos >= dur - min(60s, 15%)` = 982s，980s 差 2 秒不成立。
      // 这里按公式钉，别把测试改成迎合预期值。
      expect(
        PlaybackSession.isNearEnd(pos: ms(980000), dur: ms(1042000)),
        isFalse,
      );
    });

    test('4 · dur=1042s pos=500s ⇒ 不是片尾', () {
      expect(
        PlaybackSession.isNearEnd(pos: ms(500000), dur: ms(1042000)),
        isFalse,
      );
    });

    test('5 · dur=0 ⇒ 一律不是片尾（除零/无基准保护）', () {
      expect(PlaybackSession.eofTolerance(Duration.zero), Duration.zero);
      expect(PlaybackSession.isNearEnd(pos: Duration.zero, dur: Duration.zero),
          isFalse);
      expect(PlaybackSession.isNearEnd(pos: ms(5000), dur: Duration.zero),
          isFalse);
    });

    test('6 · dur=10s pos=9s ⇒ 是片尾（容差 1.5s）', () {
      expect(PlaybackSession.eofTolerance(ms(10000)), ms(1500));
      expect(PlaybackSession.isNearEnd(pos: ms(9000), dur: ms(10000)), isTrue);
      expect(PlaybackSession.isNearEnd(pos: ms(8000), dur: ms(10000)), isFalse);
    });
  });

  group('T76-② 换集瞬间的假 completed', () {
    test('7 · open 在飞 + pos=0 ⇒ 判定为陈旧事件，不落错误', () {
      // 现场原文（13:2x 真机）：193388ms completed pos=206.771s dur=0
      expect(PlaybackSession.isStaleCompleted(openInFlight: true), isTrue);
    });

    test('7b · open 结束 + 首帧没落地 ⇒ 仍不许判 premature', () {
      expect(PlaybackSession.isStaleCompleted(openInFlight: false), isFalse);
      expect(PlaybackSession.mayJudgePremature(firstFrame: false), isFalse);
    });

    test('8 · 中途 pos=30s / dur=600s + 首帧在 ⇒ 仍然落错误（真断流不许吞）', () {
      final stale = PlaybackSession.isStaleCompleted(openInFlight: false);
      final canJudge = PlaybackSession.mayJudgePremature(firstFrame: true);
      final nearEnd =
          PlaybackSession.isNearEnd(pos: ms(30000), dur: ms(600000));
      expect(stale, isFalse);
      expect(canJudge, isTrue);
      expect(nearEnd, isFalse);
      // 三个判据都放行 ⇒ 监听器会走到 `error = 'premature end of stream'`
      expect(stale || !canJudge || nearEnd, isFalse);
    });

    test('9 · 片尾的真 completed 不被新判据误伤（dur=211s pos=206.5s）', () {
      expect(PlaybackSession.isStaleCompleted(openInFlight: false), isFalse);
      expect(PlaybackSession.mayJudgePremature(firstFrame: true), isTrue);
      expect(
        PlaybackSession.isNearEnd(pos: ms(206511), dur: ms(211000)),
        isTrue,
      );
    });

    test('10 · 短剧片尾：dur=58s pos=50s + 首帧在 ⇒ 真播完，走换集', () {
      expect(PlaybackSession.isStaleCompleted(openInFlight: false), isFalse);
      expect(PlaybackSession.mayJudgePremature(firstFrame: true), isTrue);
      expect(
        PlaybackSession.isNearEnd(pos: ms(50000), dur: ms(58000)),
        isTrue,
      );
    });

    test('11 · 片尾交接已触发后忽略旧媒体迟到的 completed', () {
      expect(PlaybackSession.isCompletedAfterTail(tailFired: true), isTrue);
      expect(PlaybackSession.isCompletedAfterTail(tailFired: false), isFalse);
    });
  });
}
