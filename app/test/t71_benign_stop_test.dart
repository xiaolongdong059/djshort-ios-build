import 'package:flutter_test/flutter_test.dart';

import 'package:heihei/app/session/playback_session.dart';
import 'package:playcore/playcore.dart';

/// T71 回归：`mdk.state.stopped` 的良性/恶性分流。
///
/// 背景（T73 根因链）：MDK 自然播完同样把 state 推到 `stopped`，原判据只有
/// `_selfStop` 一个豁免 ⇒ 每播完一集就报一次错 ⇒ 满屏 86% 黑遮罩 +
/// 「播放失败」，直到下一集首帧。修法两层：
///   ① 内核 `MdkBackend.isSpuriousStateStop()` 加 `_eofFired` 豁免；
///   ② 会话层 `PlaybackSession.isBenignStop()` 兜「stopped 早于 end」的竞态。
///
/// 本文件的第三组是**反向红线**：证明我们没把真错误一起吞掉。
void main() {
  test('MDK replacement stop is benign only while switching media', () {
    for (final replacing in [true, false]) {
      expect(
        MdkBackend.isSpuriousStateStop(
          stopped: true,
          selfStop: false,
          eofFired: false,
          replacing: replacing,
        ),
        replacing,
      );
    }
  });

  Duration s(int v) => Duration(seconds: v);

  group('T71-① 内核判据：eofFired 豁免', () {
    test('eofFired=true（已确认播到尾）⇒ stopped 不抛错', () {
      expect(
        MdkBackend.isSpuriousStateStop(
          stopped: true,
          selfStop: false,
          eofFired: true,
        ),
        isTrue,
      );
    });

    test('selfStop=true（我们自己释放原生）⇒ 不抛错（原有豁免不能丢）', () {
      expect(
        MdkBackend.isSpuriousStateStop(
          stopped: true,
          selfStop: true,
          eofFired: false,
        ),
        isTrue,
      );
    });

    test('eofFired=false + 非自停 ⇒ **仍然**抛错（真故障路径）', () {
      expect(
        MdkBackend.isSpuriousStateStop(
          stopped: true,
          selfStop: false,
          eofFired: false,
        ),
        isFalse,
      );
    });

    test('非 stopped 状态（playing/paused）⇒ 永不抛错', () {
      expect(
        MdkBackend.isSpuriousStateStop(
          stopped: false,
          selfStop: false,
          eofFired: false,
        ),
        isTrue,
      );
    });
  });

  group('T71-② 会话层判据：片尾 60 秒内判良性', () {
    test('pos 在片尾 60s 内 ⇒ 良性，吞掉', () {
      // 真机形态：整集 6:22，播到 6:21.9 落 stopped。
      expect(
        PlaybackSession.isBenignStop(
          e: 'mdk.state.stopped',
          pos: const Duration(minutes: 6, seconds: 21, milliseconds: 900),
          dur: const Duration(minutes: 6, seconds: 22),
          errPending: false,
        ),
        isTrue,
      );
    });

    test('pos 正好 = dur - 60s ⇒ 良性（边界含等号）', () {
      expect(
        PlaybackSession.isBenignStop(
          e: 'mdk.state.stopped',
          pos: s(300),
          dur: s(360),
          errPending: false,
        ),
        isTrue,
      );
    });

    test('pos 比 dur-60s 早 1ms ⇒ 不判良性（边界严格）', () {
      expect(
        PlaybackSession.isBenignStop(
          e: 'mdk.state.stopped',
          pos: s(300) - const Duration(milliseconds: 1),
          dur: s(360),
          errPending: false,
        ),
        isFalse,
      );
    });

    test('已有伪 EOF 记账（errPending）⇒ 良性，不覆盖原文案', () {
      expect(
        PlaybackSession.isBenignStop(
          e: 'mdk.state.stopped',
          pos: s(12),
          dur: s(360),
          errPending: true,
        ),
        isTrue,
      );
    });

    test('duration 未就绪（0）⇒ 不走片尾判据，只看 errPending', () {
      expect(
        PlaybackSession.isBenignStop(
          e: 'mdk.state.stopped',
          pos: Duration.zero,
          dur: Duration.zero,
          errPending: false,
        ),
        isFalse,
      );
    });

    test('不是 mdk.state.stopped 的串 ⇒ 一律不判良性（别的错误不归本判据管）', () {
      expect(
        PlaybackSession.isBenignStop(
          e: 'mdk.prepare.failed r=-10',
          pos: const Duration(minutes: 6, seconds: 21),
          dur: const Duration(minutes: 6, seconds: 22),
          errPending: false,
        ),
        isFalse,
      );
    });
  });

  group('T71-③ 反向红线：片头的 stopped 不许被吞', () {
    test('eofFired=false + pos 在片头（0:00.5 / 6:22）⇒ 仍然报错', () {
      expect(
        PlaybackSession.isBenignStop(
          e: 'mdk.state.stopped',
          pos: const Duration(milliseconds: 500),
          dur: const Duration(minutes: 6, seconds: 22),
          errPending: false,
        ),
        isFalse,
      );
    });

    test('eofFired=false + pos 在中段（3:00 / 6:22）⇒ 仍然报错', () {
      expect(
        PlaybackSession.isBenignStop(
          e: 'mdk.state.stopped',
          pos: s(180),
          dur: s(382),
          errPending: false,
        ),
        isFalse,
      );
    });

    test('内核侧同样不许全吞：无 eof 无自停 ⇒ 报错', () {
      expect(
        MdkBackend.isSpuriousStateStop(
          stopped: true,
          selfStop: false,
          eofFired: false,
        ),
        isFalse,
      );
    });
  });
}
