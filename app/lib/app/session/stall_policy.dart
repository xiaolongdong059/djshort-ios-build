// 「起播后一步都没走」的判定策略（T79，纯函数，单测在
// `app/test/t79_network_fault_test.dart`）。
//
// ## 为什么需要
//
// 2026-12-11 真机三次复现（T76 §6.3 / T78 §7.3 / T79 §1）：断网后滑到下一张卡，
// `/player` 停在
//
//     playing=false buffering=false pos=0 dur=164954 errOut=false firstFrame=true
//
// 即 **open 成功了**（`player.open.done seq=2` + `player.firstframe +225ms`），
// 但一帧数据都没进来：`mpv.stats ... pos=0s buf=0 play=0`。
//
// `_checkStall()` 的三条既有分支一条都不命中：
//
// | 分支 | 判据 | 为什么落空 |
// |---|---|---|
// | A 起播卡死 | `position == 0 && buffering` | 实测 `buffering=false` |
// | B 播到一半卡住 | `position != last` + `playing` | `playing=false` |
// | ① 被系统暂停 | `!playing && !buffering && position > 0` | `position == 0` |
//
// 所以「pos 恒为 0、不播、不缓冲、但已经出过首帧」这个状态没有任何人管 ——
// 用户只能自己滑走。本类就是这个状态的四则运算。
//
// ## 为什么不直接在 session 里加 if
//
// 节拍是 `Timer.periodic(2s)`，要验证「第几拍做什么」只能靠等真实时间。
// 抽成纯状态机后，单测可以一秒内跑完 20 拍。

/// 一拍（2 秒）该做什么。
enum StallAction {
  /// 什么都不做。
  none,

  /// 先推一把：`forceResume()`（pause→play）。有些机型只是「以为自己在播」，
  /// 推一下就好，不该直接报错。
  poke,

  /// 推过也没用 ⇒ 落错误态（`error` + `errorText`），用户拿到重试按钮。
  fail,
}

/// 起播零进展的判定器。
///
/// 只回答一个问题：「现在这一拍，该不该把它判成失败」。
/// 副作用（forceResume / 置错误态 / 记 trace）全部留给调用方。
class StallPolicy {
  StallPolicy({
    this.pokeAtTick = 2,
    this.failAtTick = 3,
  })  : assert(pokeAtTick > 0),
        assert(failAtTick > pokeAtTick);

  /// 第几拍推一把（默认 2 拍 = 4 秒）。
  final int pokeAtTick;

  /// 第几拍判失败（默认 3 拍 = 6 秒；加上一拍抖动，真机实测 ≤8 秒落错误态）。
  final int failAtTick;

  int _ticks = 0;

  /// 当前连续「零进展」拍数（单测/日志用）。
  int get ticks => _ticks;

  void reset() => _ticks = 0;

  /// 打一拍。
  ///
  /// 命中条件（全部成立才算「零进展」）：
  ///   · 已经出过首帧（`firstFrame`）—— 没出首帧是 `_ffWatchdog` 的地盘
  ///   · 位置还是 0（`position == Duration.zero`）
  ///   · 既没在播也没在缓冲（`!playing && !buffering`）—— 真缓冲时别插手，
  ///     慢网下 buf 要几十秒，误判会把正在读的流掐断
  ///   · 不是用户自己暂停（`!userPaused`）
  ///   · 不在静默窗内（`!inQuiet`）—— 刚挂载那一两拍 mpv 报 false 是常态
  StallAction tick({
    required bool firstFrame,
    required bool playing,
    required bool buffering,
    required bool userPaused,
    required bool inQuiet,
    required Duration position,
  }) {
    final bool stuck = firstFrame &&
        !userPaused &&
        !playing &&
        !buffering &&
        position == Duration.zero;
    if (!stuck || inQuiet) {
      _ticks = 0;
      return StallAction.none;
    }
    _ticks++;
    if (_ticks >= failAtTick) {
      _ticks = 0;
      return StallAction.fail;
    }
    if (_ticks == pokeAtTick) return StallAction.poke;
    return StallAction.none;
  }
}

/// 零进展落错误态时的文案（T79 §3 分档）。
///
/// 拿不到网络状态时（`online == null`）走中间那档：既能解释「没数据」，
/// 又不会在其实有网的情况下瞎说「网络未连接」。
String stallErrorText({required bool? online}) {
  if (online == false) return '网络未连接，请检查网络后重试';
  return '片源加载失败，请重试或换源';
}

/// 错误码（UI 按 code 分支，见 `playback_session.errorCode` 的说明）。
String stallErrorCode({required bool? online}) =>
    online == false ? 'offline' : 'stream';
