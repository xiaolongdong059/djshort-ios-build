// QuarkGate 的语义回归（2026-12-03）：**补差** + **读写分闸**。
//
// 三件事必须成立，否则真机上就是「点播放没反应，几秒后才动」：
//   1. 连发请求会被限速（写 200ms / 读 150ms）
//   2. 间隔本来就够时不额外等待（补差，不是硬等）
//   3. **写闸在忙时，读请求不排队**（转存的同时点播放，取直链要立刻走）
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/pan/quark_client.dart';

void main() {
  test('写闸连发 8 次 → 7 个缺口各补到 ~200ms（n=5 轮取中位数）', () async {
    final totals = <int>[];
    for (var round = 0; round < 5; round++) {
      final sw = Stopwatch()..start();
      for (var i = 0; i < 8; i++) {
        await QuarkGate.run(QuarkGateKind.write, () async {});
      }
      sw.stop();
      totals.add(sw.elapsedMilliseconds);
    }
    totals.sort();
    final median = totals[2];
    debugPrint('[gate/write] 8 连发 n=5 rounds=$totals 中位=${median}ms');
    expect(median, greaterThanOrEqualTo(1250), reason: '连发必须被限速');
    expect(median, lessThanOrEqualTo(1900), reason: '不能变成每次硬等');
  });

  test('读闸连发 8 次 → 3 条窗口链并行，比串行快一个档', () async {
    final sw = Stopwatch()..start();
    for (var i = 0; i < 8; i++) {
      await QuarkGate.run(QuarkGateKind.read, () async {});
    }
    sw.stop();
    debugPrint('[gate/read] 8 连发 耗时=${sw.elapsedMilliseconds}ms');
    // A37（2026-12-09）：read 闸在 D2 改成了**窗口多链**（`QuarkGate.readWindow = 3`，
    // 见 `quark_client.dart` 的「read 闸从全局单链改成窗口多链」注释），
    // 8 连发的下限从 7×150=1050ms 变成 ⌈8/3⌉×150≈450ms。
    // 老断言 `>= 900` 实跑必挂：`Expected: a value greater than or equal to <900> / Actual: <305>`。
    // 新口径钉两件事：仍然限速（≥ 一个间隔档），但不再是全局串行（< 900）。
    expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(250),
        reason: '窗口链内部仍守 150ms 间隔，不能变成不限速');
    expect(sw.elapsedMilliseconds, lessThan(900),
        reason: '3 条链并行，不该退化成 7×150 的全局串行');
  });

  test('写闸在忙时，读请求（取直链）不排队', () async {
    // 先让读闸空闲（上一个测试刚连发完）
    await Future<void>.delayed(const Duration(milliseconds: 220));

    // 模拟「正在转存」：写闸占住 600ms
    final writeF = QuarkGate.run(QuarkGateKind.write, () async {
      await Future<void>.delayed(const Duration(milliseconds: 600));
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // 这时点播放取直链：应该立刻走，不受写闸影响
    final sw = Stopwatch()..start();
    await QuarkGate.run(QuarkGateKind.read, () async {});
    sw.stop();

    expect(sw.elapsedMilliseconds, lessThan(120),
        reason: '读请求排在写请求后面 = 用户点播放没反应');
    await writeF;
  });

  test('间隔本来就 >200ms 时，写闸不额外等待', () async {
    final sw = Stopwatch()..start();
    final waits = <int>[];
    for (var i = 0; i < 4; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final before = sw.elapsedMilliseconds;
      await QuarkGate.run(QuarkGateKind.write, () async {});
      waits.add(sw.elapsedMilliseconds - before);
    }
    for (final w in waits) {
      expect(w, lessThan(80), reason: '间隔已够，不该再补 200ms');
    }
  });
}
