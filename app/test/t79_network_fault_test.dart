// T79 · 断网 + 取流冷却 ⇒ 静默冻屏
//
// 对应真机现场（2026-12-11，T76 §6.3 / T78 §7.3 / T79 §1）：
//   /player ⇒ playing=false buffering=false pos=0 dur=164954 errOut=false firstFrame=true
// 断网滑卡后 36 秒无错误、无文案、无重试按钮，用户只能自己滑走。
//
// 本文件测两个纯状态机（真机路径由验收 1/2/3 覆盖）：
//   · StallPolicy（lib/app/session/stall_policy.dart）—— 起播零进展几拍判死
//   · V5Guard（lib/data/local/v5_guard.dart）—— 取流熔断 + 用户重试放行
import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/app/session/stall_policy.dart';
import 'package:heihei/data/local/v5_guard.dart';

void main() {
  group('StallPolicy · 起播零进展', () {
    StallPolicy fresh() => StallPolicy();

    /// 现场那一帧的状态：首帧已出、pos=0、不播、不缓冲。
    StallAction stuck(StallPolicy p) => p.tick(
          firstFrame: true,
          playing: false,
          buffering: false,
          userPaused: false,
          inQuiet: false,
          position: Duration.zero,
        );

    test('1. 冻住 3 拍（6 秒）⇒ 判失败，不是静默返回', () {
      final p = fresh();
      // 第 1 拍：只是计数
      expect(stuck(p), StallAction.none);
      // 第 2 拍：先推一把
      expect(stuck(p), StallAction.poke);
      // 第 3 拍：推不起来 ⇒ 判死
      expect(stuck(p), StallAction.fail);
      // 判死之后计数清零（下一轮重新开始，不会连环报错）
      expect(p.ticks, 0);
    });

    test('2. 判死后的文案：有网说片源、没网说网络，且不是「出了点问题」', () {
      // 完全没网
      expect(stallErrorText(online: false), '网络未连接，请检查网络后重试');
      expect(stallErrorCode(online: false), 'offline');
      // 有网但取不到数据
      expect(stallErrorText(online: true), '片源加载失败，请重试或换源');
      expect(stallErrorCode(online: true), 'stream');
      // 拿不到网络状态时走中间档（不能冤枉用户没连网）
      expect(stallErrorText(online: null), '片源加载失败，请重试或换源');
      // 红线：不许再落回通用兜底
      for (final String t in <String>[
        stallErrorText(online: false),
        stallErrorText(online: true),
      ]) {
        expect(t.contains('出了点问题'), isFalse, reason: '文案必须可区分：$t');
        expect(t.contains('重试'), isTrue, reason: '文案必须指导用户：$t');
      }
    });

    test('3. 正常播放一拍都不许判（红线：不误报）', () {
      final p = fresh();
      // 在播 + 位置在走
      for (int i = 0; i < 20; i++) {
        expect(
          p.tick(
            firstFrame: true,
            playing: true,
            buffering: false,
            userPaused: false,
            inQuiet: false,
            position: Duration(seconds: i * 2 + 1),
          ),
          StallAction.none,
        );
      }
      // 刚开始播（pos 还是 0，但已经在播了）—— 起播那一瞬间是常态
      for (int i = 0; i < 20; i++) {
        expect(
          p.tick(
            firstFrame: true,
            playing: true,
            buffering: false,
            userPaused: false,
            inQuiet: false,
            position: Duration.zero,
          ),
          StallAction.none,
        );
      }
      expect(p.ticks, 0);
    });

    test('4. 缓冲中 / 用户自己暂停 / 静默窗 / 还没首帧 ⇒ 都不许判', () {
      final p = fresh();
      StallAction once({
        bool firstFrame = true,
        bool playing = false,
        bool buffering = false,
        bool userPaused = false,
        bool inQuiet = false,
        Duration position = Duration.zero,
      }) =>
          p.tick(
            firstFrame: firstFrame,
            playing: playing,
            buffering: buffering,
            userPaused: userPaused,
            inQuiet: inQuiet,
            position: position,
          );

      // 慢网在缓冲（buf 要几十秒）—— 判死会把正在读的流掐断
      for (int i = 0; i < 10; i++) {
        expect(once(buffering: true), StallAction.none);
      }
      // 用户自己按的暂停
      for (int i = 0; i < 10; i++) {
        expect(once(userPaused: true), StallAction.none);
      }
      // 刚挂载的静默窗
      for (int i = 0; i < 10; i++) {
        expect(once(inQuiet: true), StallAction.none);
      }
      // 还没出首帧 ⇒ 那是 _ffWatchdog 的地盘
      for (int i = 0; i < 10; i++) {
        expect(once(firstFrame: false), StallAction.none);
      }
      expect(p.ticks, 0);
    });

    test('5. 中间恢复一拍 ⇒ 计数清零，重新从 0 数', () {
      final p = fresh();
      expect(stuck(p), StallAction.none); // 1
      expect(stuck(p), StallAction.poke); // 2
      // 位置动了（救回来了）
      expect(
        p.tick(
          firstFrame: true,
          playing: true,
          buffering: false,
          userPaused: false,
          inQuiet: false,
          position: const Duration(milliseconds: 400),
        ),
        StallAction.none,
      );
      expect(p.ticks, 0);
      // 再冻住要重新数满 3 拍
      expect(stuck(p), StallAction.none);
      expect(stuck(p), StallAction.poke);
      expect(stuck(p), StallAction.fail);
    });
  });

  group('V5Guard · 取流熔断', () {
    final DateTime t0 = DateTime(2026, 12, 11, 15, 0, 0);

    test('6. 连续失败 3 次进冷却，第 4 次直接短路', () {
      final g = V5Guard();
      expect(g.fail(t0), 1);
      expect(g.isDown(t0), isFalse);
      expect(g.fail(t0), 2);
      expect(g.isDown(t0), isFalse);
      expect(g.fail(t0), 3);
      expect(g.isDown(t0), isTrue, reason: '第 3 次失败应进冷却');
      expect(g.fails, 0, reason: '进冷却时计数清零（与原 _v5Fail 一致）');
    });

    test('7. 用户主动重试能清掉冷却（否则重试按钮是假的）', () {
      final g = V5Guard();
      g.fail(t0);
      g.fail(t0);
      g.fail(t0);
      expect(g.isDown(t0), isTrue);
      // 模拟 playback_session.retry() → LocalSource.resetV5Cooldown()
      g.reset();
      expect(g.isDown(t0), isFalse);
      expect(g.fails, 0);
      expect(g.remainSec(t0), 0);
    });

    test('8. 冷却 30 秒到期自己恢复，不需要谁来清', () {
      final g = V5Guard();
      g.fail(t0);
      g.fail(t0);
      g.fail(t0);
      expect(g.isDown(t0.add(const Duration(seconds: 29))), isTrue);
      expect(g.isDown(t0.add(const Duration(seconds: 31))), isFalse);
      expect(g.remainSec(t0), 30);
      expect(g.remainSec(t0.add(const Duration(seconds: 20))), 10);
      // 到期后能重新失败计数（不会永久死）
      expect(g.fail(t0.add(const Duration(seconds: 31))), 1);
    });

    test('9. 成功一次就把计数和冷却都清掉', () {
      final g = V5Guard();
      g.fail(t0);
      g.fail(t0);
      g.success();
      expect(g.fails, 0);
      expect(g.fail(t0), 1, reason: '成功之后重新从 1 数');
    });

    test('10. 冷却期文案：请求过于频繁 + 剩余秒数', () {
      final g = V5Guard();
      g.fail(t0);
      g.fail(t0);
      g.fail(t0);
      final String msg = g.cooldownMessage(t0);
      expect(msg, contains('请求过于频繁'));
      expect(msg, contains('30 秒后可重试'));
      expect(msg.contains('上游连续失败'), isFalse, reason: '内部术语不许上屏');
      // 剩余秒数不会说出「0 秒后可重试」
      expect(g.cooldownMessage(t0.add(const Duration(seconds: 30))),
          isNot(contains('0 秒')));
    });
  });
}
