// T78 · `-8 (MDK_SeekError_EosReached)` 降级判据单测。
//
// 被测对象是 `prepareWithEosRestart()`（playcore/lib/src/mdk_prepare.dart）——
// 它是从 `MdkBackend._openInner` 里抽出来的纯函数：把 `prepare()` 换成注入回调，
// 这样六种返回码组合都能在 `flutter test` 里跑，不用真机、不用 FFI。
//
// 每个用例都复刻 `_openInner` 的收尾逻辑（`if (!outcome.ok) throw`），
// 所以「抛不抛错」验的是真代码会走的同一条分支。
import 'package:flutter_test/flutter_test.dart';
import 'package:playcore/playcore.dart';

import 'package:heihei/app/session/playback_session.dart';

/// 复刻 `_openInner`：注入假 prepare，收集 error/resumeMissed/trace。
class _Harness {
  final List<int> calls = <int>[];
  final List<String> errors = <String>[];
  final List<int> resumeMissed = <int>[];
  final List<String> traces = <String>[];

  /// T89：事件顺序（`prepare:108133` / `prepare:0`），用来钉死「handoff 模式下
  /// **不许**出现第二次 prepare」—— 同实例补一次 `prepare(0)` 正是 T88 实证会留
  /// 17 条 `bad nal_len` 的那条路。
  final List<String> events = <String>[];

  /// 按顺序吐出 [codes]；用完之后一直吐最后一个码（模拟「怎么试都这样」）。
  Future<MdkPrepareOutcome> run(
    List<int> codes, {
    int startMs = 37321,
    bool inPlaceRestart = true,
  }) {
    int i = 0;
    return prepareWithEosRestart(
      prepare: (int ms) async {
        calls.add(ms);
        events.add('prepare:$ms');
        return i < codes.length ? codes[i++] : codes.last;
      },
      startMs: startMs,
      trace: (String t, String m) => traces.add('$t $m'),
      onError: errors.add,
      onResumeMissed: resumeMissed.add,
      inPlaceRestart: inPlaceRestart,
    );
  }
}

/// `_openInner` 的收尾：不 ok 就抛（和真代码同一句）。
void _finishLikeOpenInner(MdkPrepareOutcome o) {
  if (!o.ok) throw StateError(o.errorDetail);
}

void main() {
  group('T78 ① -8 退到片头重开', () {
    test('1. prepare 返回 -8 ⇒ 再调一次 prepare(position: 0)', () async {
      final h = _Harness();
      final o = await h.run(<int>[-8, 0]);
      expect(h.calls, <int>[37321, 0], reason: '第一次按恢复点，第二次必须退到 0');
      expect(o.restartedAtZero, isTrue);
      expect(o.startMs, 37321);
      expect(o.code, 0);
      // 留痕：命中 -8 与重开成功各一条
      expect(h.traces.any((String t) => t.contains('mdk.prepare.eos')), isTrue);
      expect(
          h.traces.any((String t) => t.contains('mdk.prepare.eos.restart')), isTrue);
    });

    test('2. 第二次返回 0 ⇒ 不抛错、不发 errorCtrl', () async {
      final h = _Harness();
      final o = await h.run(<int>[-8, 0]);
      expect(o.ok, isTrue);
      expect(() => _finishLikeOpenInner(o), returnsNormally);
      expect(h.errors, isEmpty, reason: '降级成功不许惊动错误屏');
    });

    test('3. 第二次还是 -8 ⇒ 仍然抛错，且只重开一次（不会无限）', () async {
      final h = _Harness();
      final o = await h.run(<int>[-8, -8, -8, -8]);
      expect(o.ok, isFalse);
      expect(o.restartedAtZero, isTrue);
      expect(o.code, -8);
      expect(h.calls.length, 2, reason: '最多一次重开 —— 这是防无限重开的关键断言');
      expect(h.calls, <int>[37321, 0]);
      expect(h.errors, <String>['mdk.prepare.failed r=-8 (restart)']);
      expect(h.resumeMissed, isEmpty, reason: '重开也失败就不该通知「恢复点没兑现」');
      expect(() => _finishLikeOpenInner(o), throwsA(isA<StateError>()));
    });
  });

  group('T78 ② 其它返回码不许吞、也不许乱重开', () {
    test('4. prepare 返回 -4 ⇒ 仍然抛错，且不重开（真的超出声明范围）', () async {
      final h = _Harness();
      final o = await h.run(<int>[-4]);
      expect(o.ok, isFalse);
      expect(o.restartedAtZero, isFalse);
      expect(h.calls, <int>[37321], reason: '-4 是真错误，不许退到 0 掩盖');
      expect(h.errors, <String>['mdk.prepare.failed r=-4']);
      expect(() => _finishLikeOpenInner(o), throwsA(isA<StateError>()));
    });

    test('5. prepare 返回 -1 ⇒ 不抛错（原有豁免不丢）', () async {
      final h = _Harness();
      final o = await h.run(<int>[-1]);
      expect(o.ok, isTrue);
      expect(h.errors, isEmpty);
      expect(h.resumeMissed, isEmpty);
      expect(() => _finishLikeOpenInner(o), returnsNormally);
    });

    test('6. prepare 返回 -8 且重开成功 ⇒ resumeMissed 恰好发一次', () async {
      final h = _Harness();
      await h.run(<int>[-8, 0]);
      expect(h.resumeMissed, <int>[37321], reason: '带上被放弃的起播毫秒，恰好一次');
    });
  });

  group('T89 ④ -8 交回会话层（handoff）：内核不许再自己 prepare(0)', () {
    test('11. handoff：只调一次 prepare(-8)，回 needsRestart，不吞成失败', () async {
      final h = _Harness();
      final o = await h.run(<int>[-8], startMs: 108133, inPlaceRestart: false);
      expect(h.events, <String>['prepare:108133'],
          reason: 'T88 实证：同实例第二次 prepare 返回 0 也会留 17 条 bad nal_len');
      expect(h.calls, <int>[108133]);
      expect(o.needsRestart, isTrue);
      expect(o.restartedAtZero, isFalse);
      expect(o.code, -8);
      expect(o.ok, isFalse, reason: '-8 本身不是「打开成功」，是「要整段重开」');
      expect(h.errors, isEmpty, reason: '还没到最终失败，不许惊动错误屏');
      expect(h.resumeMissed, isEmpty, reason: '恢复点没兑现由会话层自己清 startAt');
      expect(h.traces.any((String t) => t.contains('mdk.prepare.eos ')), isTrue);
      expect(h.traces.any((String t) => t.contains('mdk.prepare.eos.handoff')),
          isTrue);
    });

    test('12. handoff：-4 照旧是真错误，不 handoff、不重开', () async {
      final h = _Harness();
      final o = await h.run(<int>[-4], startMs: 108133, inPlaceRestart: false);
      expect(o.needsRestart, isFalse);
      expect(o.ok, isFalse);
      expect(h.calls, <int>[108133]);
      expect(h.errors, <String>['mdk.prepare.failed r=-4']);
    });

    test('13. handoff：startMs==0 撞 -8 ⇒ 无路可退，直接失败', () async {
      final h = _Harness();
      final o = await h.run(<int>[-8], startMs: 0, inPlaceRestart: false);
      expect(o.needsRestart, isFalse, reason: '本来就在片头，再重开只是耗时间');
      expect(o.ok, isFalse);
      expect(h.calls, <int>[0]);
      expect(h.errors, <String>['mdk.prepare.failed r=-8']);
    });

    test('14. 缺省 inPlaceRestart=true ⇒ 仍是 T78 的老行为（不 handoff）', () async {
      final h = _Harness();
      final o = await h.run(<int>[-8, 0], startMs: 3721);
      expect(h.events, <String>['prepare:3721', 'prepare:0']);
      expect(o.needsRestart, isFalse);
      expect(o.restartedAtZero, isTrue);
      expect(o.ok, isTrue);
    });

    test('15. MdkEosRestart 带出被放弃的毫秒与 url，且可读', () {
      const e = MdkEosRestart(fromMs: 108133, url: 'https://x/y.mp4');
      expect(e.fromMs, 108133);
      expect(e.url, 'https://x/y.mp4');
      expect(e.toString(), contains('108133'));
    });
  });

  group('T78 ③ 边界与文案', () {
    test('7. startMs == 0 还撞 -8 ⇒ 不重开、直接失败（无路可退）', () async {
      final h = _Harness();
      final o = await h.run(<int>[-8], startMs: 0);
      expect(h.calls, <int>[0], reason: '本来就在片头，再 prepare(0) 是白花一次建连');
      expect(o.ok, isFalse);
      expect(o.restartedAtZero, isFalse);
      expect(h.errors, <String>['mdk.prepare.failed r=-8']);
    });

    test('8. 文案：普通 prepare 失败带出 r 值', () {
      expect(
        PlaybackSession.prepareErrorTextOf('mdk.prepare.failed r=-4'),
        '播放器初始化失败（r=-4），请重试',
      );
      expect(
        PlaybackSession.prepareErrorTextOf('MDK prepare failed: r=-10'),
        '播放器初始化失败（r=-10），请重试',
      );
    });

    test('9. 文案：降级也失败时说明「已尝试从片头重播」', () {
      expect(
        PlaybackSession.prepareErrorTextOf('mdk.prepare.failed r=-8 (restart)'),
        '播放器初始化失败（r=-8），已尝试从片头重播',
      );
    });

    test('10. 文案：与 prepare 无关的错误串不接管（继续走原映射）', () {
      expect(PlaybackSession.prepareErrorTextOf('Failed to open file'), isNull);
      expect(PlaybackSession.prepareErrorTextOf('mdk.prepare.ok'), isNull);
      expect(PlaybackSession.prepareErrorTextOf(null), isNull);
    });
  });
}
