// T153 · `prepare()` 永不返回的「旁证放行」单测。
//
// 被测对象是 `prepareWithSidecar()`（playcore/lib/src/mdk_prepare.dart）。
// 真机病根（`artifacts/t152/mx/E2K1_1.trace.txt`）：`_p.prepare()` 返回的 Future
// 只在 fvp 的原生 `prepared` 回调里 complete，回调丢了就永远不完成；
// 而 mediaStatus 那条旁证（`firstframe.probe … tracks-ready`）是照到的。
//
// 四个用例把三条出路钉死：原生先到用真实码 / 旁证先到按 -1 放行 / 都没有到点哨兵。
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:playcore/playcore.dart';

void main() {
  // 这些用例要等真实时钟（pollMs 用 20ms 压到可接受），所以用 async + 真 Timer。
  test('T153-1 原生回调正常返回 ⇒ 用它的真实码，旁证不抢跑', () async {
    final List<int> sidecarAt = <int>[];
    final int r = await prepareWithSidecar(
      native: Future<int>.delayed(const Duration(milliseconds: 5), () => 0),
      tracksReady: () => true, // 旁证也是 true，但原生先到
      wdMs: 400,
      pollMs: 20,
      sentinel: -99,
      onSidecar: sidecarAt.add,
    );
    expect(r, 0, reason: '原生回调的码必须原样透出（0 = 成功）');
    expect(sidecarAt, isEmpty, reason: '原生先到就不该走旁证');
  });

  test('T153-2 原生回调丢了、轨道已就绪 ⇒ 旁证放行 r=-1', () async {
    final List<int> sidecarAt = <int>[];
    final int r = await prepareWithSidecar(
      // 永不完成：模拟 fvp 的 `_prepared` 没有 complete
      native: Completer<int>().future,
      tracksReady: () => true,
      wdMs: 400,
      pollMs: 20,
      sentinel: -99,
      onSidecar: sidecarAt.add,
    );
    expect(r, kMdkSeekFailed, reason: '-1 = 已加载/加载中，不算失败');
    expect(sidecarAt.length, 1);
    expect(sidecarAt.single, lessThan(400), reason: '必须早于看门狗就放行');
  });

  test('T153-3 原生回调丢了、轨道也没就绪 ⇒ 到点哨兵（上层转 TimeoutException）', () async {
    final List<int> timedOutAt = <int>[];
    final int r = await prepareWithSidecar(
      native: Completer<int>().future,
      tracksReady: () => false,
      wdMs: 120,
      pollMs: 20,
      sentinel: -99,
      onTimeout: timedOutAt.add,
    );
    expect(r, -99);
    expect(timedOutAt.length, 1);
  });

  test('T153-4 旁证先到、原生 -8 后到 ⇒ 用 -1（-8 语义被放弃，已知代价）', () async {
    // 这条是**行为钉死**而不是「希望」：旁证先到时我们拿不到 -8，
    // 也就不会走「整段重开」那条路；换来的是 open 不再白等 12 秒。
    final int r = await prepareWithSidecar(
      native: Future<int>.delayed(const Duration(milliseconds: 300), () => -8),
      tracksReady: () => true,
      wdMs: 600,
      pollMs: 20,
      sentinel: -99,
    );
    expect(r, kMdkSeekFailed);
  });

  test('T153-5 旁证晚到（第 3 次轮询才 true）也能放行', () async {
    int polls = 0;
    final int r = await prepareWithSidecar(
      native: Completer<int>().future,
      tracksReady: () => ++polls >= 3,
      wdMs: 400,
      pollMs: 20,
      sentinel: -99,
    );
    expect(r, kMdkSeekFailed);
    expect(polls, 3);
  });

  // ── T155：宽限期（b206 真机实测之后加的）────────────────────────────────
  test('T155-1 宽限期内原生到 ⇒ 用原生码，旁证不抢跑', () async {
    final List<int> sidecarAt = <int>[];
    final int r = await prepareWithSidecar(
      native: Future<int>.delayed(const Duration(milliseconds: 60), () => 0),
      tracksReady: () => true, // 旁证从一开始就 true
      wdMs: 800,
      pollMs: 20,
      sentinel: -99,
      graceMs: 300,
      onSidecar: sidecarAt.add,
    );
    expect(r, 0, reason: '宽限期内原生先到，必须用真实返回码');
    expect(sidecarAt, isEmpty);
  });

  test('T155-2 宽限期内原生给 -8 ⇒ 保住 EOS 语义', () async {
    final int r = await prepareWithSidecar(
      native: Future<int>.delayed(const Duration(milliseconds: 60), () => -8),
      tracksReady: () => true,
      wdMs: 800,
      pollMs: 20,
      sentinel: -99,
      graceMs: 300,
    );
    expect(r, kMdkSeekEosReached, reason: '-8 必须原样透出，交给整段重开那条路');
  });

  test('T155-3 过了宽限期原生还没回 ⇒ 旁证放行（不是等到看门狗）', () async {
    final List<int> sidecarAt = <int>[];
    final int r = await prepareWithSidecar(
      native: Completer<int>().future,
      tracksReady: () => true,
      wdMs: 2000,
      pollMs: 20,
      sentinel: -99,
      graceMs: 200,
      onSidecar: sidecarAt.add,
    );
    expect(r, kMdkSeekFailed);
    expect(sidecarAt.single, greaterThanOrEqualTo(200));
    expect(sidecarAt.single, lessThan(600), reason: '只等宽限期，不等 wdMs');
  });

  test('T155-4 宽限期过了但轨道没就绪 ⇒ 继续等到 wdMs 的哨兵', () async {
    final int r = await prepareWithSidecar(
      native: Completer<int>().future,
      tracksReady: () => false,
      wdMs: 200,
      pollMs: 20,
      sentinel: -99,
      graceMs: 100,
    );
    expect(r, -99);
  });

  test('T155-5 原生先到时旁证必须静默退出（b207 那种假阳性日志）', () async {
    final List<int> sidecarAt = <int>[];
    final int r = await prepareWithSidecar(
      native: Future<int>.delayed(const Duration(milliseconds: 20), () => 0),
      tracksReady: () => true,
      wdMs: 800,
      pollMs: 20,
      sentinel: -99,
      graceMs: 100,
      onSidecar: sidecarAt.add,
    );
    expect(r, 0);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(sidecarAt, isEmpty,
        reason: '原生赢了之后旁证循环还在轮询 = trace 里全是假阳性');
  });
}
