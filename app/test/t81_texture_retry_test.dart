// T81 · 「尺寸到位但纹理没建」补建的有界重试单测。
//
// 被测对象是 `MdkTextureRetrier` + `mdkShouldBuildTexture()`
// （playcore/lib/src/mdk_texture_retry.dart）——从 `MdkBackend._emitSize` /
// `_ensureTexture` 里抽出来的判据与状态机：把 `updateTexture()` 换成注入回调，
// 这样「失败→重试→成功」「连续失败停手」「dispose 后不再动」都能在
// `flutter test` 里跑，不用真机、不用 FFI。
//
// 第 4 条是**关键断言**：证明补建不会无限循环。
import 'package:flutter_test/flutter_test.dart';
import 'package:playcore/playcore.dart';

/// 假的原生纹理接口：`codes` 依次吐出返回码，用完一直吐最后一个。
class _Fake {
  _Fake(this.codes);

  final List<int> codes;
  int calls = 0;
  int? id; // = Player.textureId.value
  bool disposed = false; // = !_safe
  int ready = 0; // onReady 次数
  final List<String> traces = <String>[];
  final List<Duration> sleeps = <Duration>[];

  Future<int> update() async {
    calls++;
    final int r = codes.length >= calls ? codes[calls - 1] : codes.last;
    // 真实现：成功才把 textureId.value 写成新 id，失败保持原样。
    if (r >= 0) id = r;
    return r;
  }

  MdkTextureRetrier retrier({
    int maxRetries = 3,
    Duration delay = const Duration(milliseconds: 300),
  }) =>
      MdkTextureRetrier(
        update: update,
        readId: () => id,
        isDisposed: () => disposed,
        trace: (String t, String m) => traces.add('$t $m'),
        onReady: () => ready++,
        retryDelay: delay,
        maxRetries: maxRetries,
        sleep: (Duration d) async {
          sleeps.add(d);
        },
      );
}

/// 复刻 `MdkBackend._emitSize()` 里那一段判据（生产代码同一串调用）。
///
/// [openTexRet] = 本次 open 的 `updateTexture()` 返回码（`null` = 还没走到）。
/// 返回 `null` = 判据不成立、没补建；否则是 `updateTexture()` 的返回码。
Future<int?> _emitSizeLike(
  _Fake f,
  int w,
  int h,
  MdkTextureRetrier r, {
  int? openTexRet = -1,
}) async {
  if (mdkShouldBuildTexture(
        textureId: f.id,
        w: w,
        h: h,
        openTexRet: openTexRet,
      ) &&
      !r.gaveUp) {
    return r.ensure();
  }
  return null;
}

void main() {
  group('T81-① 判据：纹理没建才补', () {
    test('1. textureId=null + 尺寸有效 ⇒ 判据成立，补建被调一次', () async {
      final f = _Fake(<int>[0]);
      final r = f.retrier();
      expect(mdkShouldBuildTexture(textureId: null, w: 1080, h: 1920, openTexRet: -1), isTrue);

      final ret = await _emitSizeLike(f, 1080, 1920, r);
      expect(ret, 0, reason: '补建成功返回新纹理 id');
      expect(f.calls, 1, reason: '调一次 updateTexture()');
      expect(f.id, 0, reason: 'textureId 从 null 变成 0');
      expect(f.ready, 1, reason: '成功后必须通知 UI（onReady 一次）');
      expect(f.traces.any((String t) => t.contains('mdk.texture.ensure')),
          isTrue);
    });

    test('2. textureId 已存在 ⇒ 判据不成立，一次原生都不调（幂等）', () async {
      final f = _Fake(<int>[0])..id = 5;
      final r = f.retrier();
      expect(mdkShouldBuildTexture(textureId: 5, w: 1080, h: 1920, openTexRet: -1), isFalse);

      final ret = await _emitSizeLike(f, 1080, 1920, r);
      expect(ret, isNull, reason: '没补建');
      expect(f.calls, 0, reason: '这是幂等的硬断言：已有纹理不许再 updateTexture');
      expect(f.ready, 0);
      expect(f.traces, isEmpty);
    });

    test('3. textureId 是负数（建失败留下的坑位）⇒ 仍然要补', () {
      expect(mdkShouldBuildTexture(textureId: -1, w: 1080, h: 1920, openTexRet: -1), isTrue);
    });

    test('4. 尺寸无效（0 / 负）⇒ 不补，省掉一次必失败的平台往返', () {
      expect(mdkShouldBuildTexture(textureId: null, w: 0, h: 1920, openTexRet: -1), isFalse);
      expect(mdkShouldBuildTexture(textureId: null, w: 1080, h: 0, openTexRet: -1), isFalse);
      expect(mdkShouldBuildTexture(textureId: -1, w: -1, h: -1, openTexRet: -1), isFalse);
    });
  });

  group('T81-①b 闸门：open 自己没失败就不许补（真机 10/10 轮踩过的坑）', () {
    test('4b. open 还没走到 updateTexture（openTexRet=null）+ 尺寸已到 ⇒ 不补', () async {
      // 真机形态：`mdk.size.emit w=1920 h=1080 texId=null` 出现在 open 的
      // `mdk.texture.call` **之前** —— 那时 textureId 是 null 属于正常中间态
      // （fvp 进 updateTexture 第一件事就是把它置 null），补建就是和 open 抢着建。
      expect(
        mdkShouldBuildTexture(
          textureId: null,
          w: 1080,
          h: 1920,
          openTexRet: null,
        ),
        isFalse,
      );
      final f = _Fake(<int>[0]);
      final r = f.retrier();
      expect(await _emitSizeLike(f, 1080, 1920, r, openTexRet: null), isNull);
      expect(f.calls, 0, reason: 'open 还没走到建纹理，补建一次都不许发');
    });

    test('4c. open 建成功（openTexRet>=0）+ textureId 恰好 null ⇒ 仍然不补（幂等）',
        () async {
      expect(
        mdkShouldBuildTexture(
          textureId: null,
          w: 1080,
          h: 1920,
          openTexRet: 3,
        ),
        isFalse,
      );
      expect(
        mdkShouldBuildTexture(
          textureId: null,
          w: 1080,
          h: 1920,
          openTexRet: 0,
        ),
        isFalse,
      );
      final f = _Fake(<int>[0]);
      final r = f.retrier();
      expect(await _emitSizeLike(f, 1080, 1920, r, openTexRet: 3), isNull);
      expect(f.calls, 0);
    });
  });

  group('T81-② 重试：失败要试，试到成功就归零', () {
    test('5. 第一次 -1、第二次 0 ⇒ 重试成功，计数归零，间隔 300ms', () async {
      final f = _Fake(<int>[-1, 0]);
      final r = f.retrier();

      final ret = await _emitSizeLike(f, 1080, 1920, r);
      expect(ret, 0);
      expect(f.calls, 2, reason: '第一次失败 + 重试一次成功');
      expect(f.id, 0, reason: '成功后 textureId 必须有值');
      expect(r.retries, 0, reason: '成功即归零 —— 下一次尺寸变化还能再试');
      expect(r.gaveUp, isFalse);
      expect(f.ready, 1, reason: '只通知一次（成功那一次）');
      expect(f.sleeps, <Duration>[const Duration(milliseconds: 300)]);
    });
  });

  group('T81-③ 上限：不许无限循环（本轮关键）', () {
    test('6. 连续 -1 ⇒ 初次 + 3 次重试 = 4 次调用后停手，之后再调不再打原生', () async {
      final f = _Fake(<int>[-1]); // 怎么调都 -1
      final r = f.retrier();

      final ret = await _emitSizeLike(f, 1080, 1920, r);
      expect(ret, -1);
      expect(f.calls, 4,
          reason: '1 次初次 + maxRetries(3) 次重试 —— 多一次都不许有');
      expect(r.retries, 4, reason: '4 > maxRetries ⇒ gaveUp');
      expect(r.gaveUp, isTrue);
      expect(f.ready, 0, reason: '从没成功，不许通知 UI');
      expect(f.traces.any((String t) => t.contains('mdk.texture.giveup')), isTrue,
          reason: '放弃要留痕，真机上能从 /log 看出来');

      // 关键：后续再来多少次尺寸事件，都不许再打原生（这是防无限的那道闸）。
      for (int i = 0; i < 5; i++) {
        await _emitSizeLike(f, 1080, 1920, r);
      }
      expect(f.calls, 4, reason: 'gaveUp 之后一次都不许再调 updateTexture()');
    });

    test('7. 新一次媒体 reset() 之后重新获得 4 次机会（不把上一集的账带到下一集）',
        () async {
      final f = _Fake(<int>[-1]);
      final r = f.retrier();
      await _emitSizeLike(f, 1080, 1920, r);
      expect(f.calls, 4);
      expect(r.gaveUp, isTrue);

      r.reset();
      expect(r.gaveUp, isFalse);
      f.codes
        ..clear()
        ..add(0); // 下一次媒体纹理建得出来
      await _emitSizeLike(f, 1080, 1920, r);
      expect(f.calls, 5, reason: 'reset 后允许再试一次并成功');
      expect(f.id, 0);
      expect(r.retries, 0);
    });
  });

  group('T81-④ dispose：一次都不许再动原生', () {
    test('8. 已 dispose ⇒ ensure 直接返回，updateTexture() 调用 0 次', () async {
      final f = _Fake(<int>[0])..disposed = true;
      final r = f.retrier();

      final ret = await r.ensure();
      expect(ret, -1);
      expect(f.calls, 0);
      expect(f.ready, 0);
      expect(f.sleeps, isEmpty);
    });

    test('9. 重试等待中 dispose ⇒ 立刻收手，不再发第二次调用', () async {
      final f = _Fake(<int>[-1, 0]);
      final r = MdkTextureRetrier(
        update: f.update,
        readId: () => f.id,
        isDisposed: () => f.disposed,
        retryDelay: const Duration(milliseconds: 300),
        sleep: (Duration d) async {
          // 模拟「等这 300ms 的工夫实例被 dispose 了」
          f.disposed = true;
        },
      );

      final ret = await r.ensure();
      expect(ret, -1);
      expect(f.calls, 1, reason: 'dispose 之后那次重试不许发生');
      expect(r.retries, 1);
      expect(r.gaveUp, isFalse, reason: '是 dispose 收的手，不是撞上限');
    });
  });

  group('T81-⑤ 并发与异常：不叠等待、不泄异常', () {
    test('10. 同时三次 ensure ⇒ 只开一轮，updateTexture() 只调 1 次', () async {
      int calls = 0;
      int? id;
      final r = MdkTextureRetrier(
        update: () async {
          calls++;
          // 故意慢一拍：模拟 updateTexture() await _videoSize 的那段等待，
          // 期间 `_emitSize` 又因为 decoder.video 被调了一次。
          await Future<void>.delayed(const Duration(milliseconds: 40));
          id = 7;
          return 7;
        },
        readId: () => id,
        isDisposed: () => false,
      );

      final results = await Future.wait<int>(<Future<int>>[
        r.ensure(),
        r.ensure(),
        r.ensure(),
      ]);
      expect(results, <int>[7, 7, 7]);
      expect(calls, 1, reason: '并发去重：同一时刻只有一轮在打原生');
      expect(id, 7);
    });

    test('11. update() 抛异常 ⇒ 按 -1 处理，且照样受 4 次上限约束', () async {
      final f = _Fake(<int>[-1]);
      int calls = 0;
      final r = MdkTextureRetrier(
        update: () async {
          calls++;
          throw StateError('presenter 已销毁');
        },
        readId: () => f.id,
        isDisposed: () => false,
        sleep: (Duration d) async {},
      );

      final ret = await r.ensure();
      expect(ret, -1, reason: 'throw 不许冒到调用方（_emitSize 是 unawaited）');
      expect(calls, 4, reason: '1 次初次 + 3 次重试，异常也要有界');
      expect(r.gaveUp, isTrue);
    });
  });
}
