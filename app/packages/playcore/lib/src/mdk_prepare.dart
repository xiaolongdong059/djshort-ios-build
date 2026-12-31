/// MDK `prepare()` / `seek()` 返回码与「-8 (EosReached)」判据（T78 / T89）。
///
/// 返回码出处：fvp-0.40.0 `android/mdk-sdk/include/mdk/global.h:147-160`
/// （ABI 稳定，写死在这边比每次去翻头文件便宜）。
///
/// 为什么要单独抽一个文件：`_openInner` 里那段逻辑要跑 FFI（真 `mdk.Player`），
/// 单测没法造；把它抽成纯函数 + 注入 `prepare` 回调之后，各种返回码组合
/// 都能在 `flutter test` 里跑，不用真机。
library;

import 'dart:async';

/// `MDK_SeekError_NoError` 之外的「不算失败」码：已在加载 / 已加载。
const int kMdkSeekFailed = -1;

/// `MDK_SeekError_OutOfRange`：目标位置超出容器**声明**范围 —— 这是真错误
/// （调用方给错了位置），不许和 -8 一起吞掉。
const int kMdkSeekOutOfRange = -4;

/// `MDK_SeekError_EosReached`：seek 过程中撞到 EOS，目标位置**一帧都没有**。
///
/// 触发条件（T77 结论）：容器头声称的 duration > 实际数据末尾，
/// 且恢复点落在「声明范围内、实际数据外」那个窗口。
/// 现场：`dur=58050ms / 实际 36039ms / 恢复点 37321ms`。
///
/// 它不是「打不开」，换档也没用（换档改码率不改 duration，恢复点也不动），
/// 所以正确处理是**退到片头重开**，而不是重试同一个恢复点。
const int kMdkSeekEosReached = -8;

/// T89：`-8` 之后要「整段重开」的请求 —— 由 backend 抛给会话层。
///
/// 为什么是异常而不是回调：这条路径必须先把 `open()` 里那半截流程**退出**
/// （`_openInner` 之后还有建纹理 / 发尺寸 / 首帧判定），再让会话层从头走一遍
/// `_open()`。回调做不到「退出」，只会把新旧两条流程搅在一起。
class MdkEosRestart implements Exception {
  const MdkEosRestart({required this.fromMs, required this.url});

  /// 被放弃的起播毫秒（`-8` 就在这个位置撞的 EOS）。
  final int fromMs;

  /// 要重开的那条流。
  final String url;

  @override
  String toString() => 'MDK eos-restart requested: start=$fromMs';
}

/// `prepare()` 的最终结论。
class MdkPrepareOutcome {
  const MdkPrepareOutcome({
    required this.code,
    required this.startMs,
    this.restartedAtZero = false,
    this.needsRestart = false,
  });

  /// 最终返回码（重开过的话是第二次的码）。
  final int code;

  /// 调用方原本想要的起播毫秒（0 = 本来就从片头开）。
  final int startMs;

  /// 是否已经**原地**退到片头重开过（[prepareWithEosRestart] 的 `inPlaceRestart`）。
  final bool restartedAtZero;

  /// T89：`-8` 已经确定 ⇒ 调用方要**整段重开**（会话层清 `startAt` 后重跑 `_open()`）。
  ///
  /// 这个模式下 [prepareWithEosRestart] **不会**再调 `prepare(0)`：
  /// 同实例上连调两次 prepare 正是 T88 实证的脏状态来源。
  final bool needsRestart;

  /// `0` 成功、`-1` 已在加载/已加载 —— 都算正常，不报错。
  bool get ok => code >= 0 || code == kMdkSeekFailed;

  /// 上报给 `errorStream` 的一行（会话层会把它记进 error 状态）。
  String get errorLine => restartedAtZero
      ? 'mdk.prepare.failed r=$code (restart)'
      : 'mdk.prepare.failed r=$code';

  /// 抛给 `_open()` catch 的异常正文（`Api.friendly` 会拿它兜底成人话）。
  String get errorDetail => restartedAtZero
      ? 'MDK prepare failed after eos-restart: r=$code'
      : 'MDK prepare failed: r=$code';
}

/// T152：`prepare()` 的「旁证放行」赛跑。
///
/// 病根：fvp-0.40.0 `player.dart:438-456` 的 `prepare()` 返回 `_prepared.future`，
/// 那个 Completer **只**在原生回调 type=3（`player.dart:73-99`）里 `complete`。
/// 回调丢了，这个 Future 就永远不完成 —— 上层 `open()` 卡在 prepare 这一句，
/// 界面无限转圈。T152 真机现场（`artifacts/t152/mx/E2K1_1.trace.txt`）：
/// `player.open.call seq=1` → `firstframe.probe +344ms tracks-ready` →
/// 12 秒内既没有 `mdk.texture.call` 也没有 `player.open.done`。
/// 也就是说**媒体其实已经 loaded/prepared、轨道都出来了**，只是回调没到。
///
/// 所以这里让两条路赛跑：
///   · [native] 先到 ⇒ 用它**真实的返回码**（`-8` EOS 语义原样保留）；
///   · [tracksReady] 的旁证先到 ⇒ 返回 [sidecarCode]（默认 `-1` = 已加载/加载中，
///     不算失败），让上层 `open()` 继续走建纹理 + 首帧判定；
///   · 两条都没有 ⇒ 到 [wdMs] 返回 [sentinel]，由调用方变成 TimeoutException，
///     交给会话层已有的「open 超时 → 静默重开」那条路。
///
/// 抽成纯函数是为了能单测（与 T78 把 `-8` 判据抽出来同一个理由）。
/// [tracksReady] 是**轮询**而不是 `stream.firstWhere`：broadcast 流不重放，
/// 订阅时机差一拍就永远等不到。
///
/// ## T155：为什么要 [graceMs]（真机 b206 实测后加的）
///
/// 第一版把旁证当成「谁先到算谁的」——b206 装真机 4 轮搜索起播，`mdk.prepare.sidecar`
/// **每一次 open 都命中**（124–725ms），也就是说正常路径上原生回调（~150–400ms）
/// 经常比旁证晚一拍 ⇒ `prepare()` 的真实返回码被 -1 顶掉了，`-8`（EOS）那条
/// 「整段重开」的路（T78/T89）跟着形同虚设。
/// 所以给旁证加一个**宽限期**：`elapsed < graceMs` 时就算轨道已就绪也先等原生；
/// 过了宽限期原生还没回，才认定「回调丢了」用旁证放行。
/// 正常 open（原生 ~150–400ms）⇒ 原生先到，语义一个字不变；
/// 真丢回调 ⇒ `graceMs`（默认 900ms）就放行，而不是白等 12 秒。
Future<int> prepareWithSidecar({
  required Future<int> native,
  required bool Function() tracksReady,
  required int wdMs,
  required int pollMs,
  required int sentinel,
  int sidecarCode = kMdkSeekFailed,
  int graceMs = 0,
  void Function(int elapsedMs)? onSidecar,
  void Function(int elapsedMs)? onTimeout,
}) async {
  // T155：输的那条要**静默退出**。b207 真机实测：原生 300ms 就回的 open，
  // 旁证循环还在后台轮询，到 900ms 时照样打一条 `mdk.prepare.sidecar`
  // （24 条里一半是假阳性）⇒ 光看 trace 没法判断旁证到底救了几次。
  bool settled = false;
  final Future<int> side = () async {
    final Stopwatch sw = Stopwatch()..start();
    while (!settled && sw.elapsedMilliseconds < wdMs) {
      await Future<void>.delayed(Duration(milliseconds: pollMs));
      if (settled) return sentinel;
      if (sw.elapsedMilliseconds >= graceMs && tracksReady()) {
        onSidecar?.call(sw.elapsedMilliseconds);
        return sidecarCode;
      }
    }
    if (settled) return sentinel;
    onTimeout?.call(sw.elapsedMilliseconds);
    return sentinel;
  }();
  final Future<int> out = Future.any<int>(<Future<int>>[native, side]);
  unawaited(out.then((int _) {
    settled = true;
  }, onError: (Object e, StackTrace st) {
    settled = true;
  }));
  return out;
}

/// 带「-8 降级」的 prepare。
///
/// 语义：
/// 1. 先按调用方要的位置 `prepare(startMs)`；
/// 2. 返回 -8 且 `startMs > 0` ⇒ 两种收尾方式，由 [inPlaceRestart] 选：
///    - `true`（默认，T78 行为）＝ 原地 `prepare(0)` 再试一次；
///    - `false`（T89 生产路径）＝**不动这个实例**，回一个 `needsRestart` 结论，
///      由会话层清 `startAt` 后整段重开（`prepare(0)` 不由这里发）。
/// 3. 重开成功 ⇒ 通过 [onResumeMissed] 通知会话层「恢复点没兑现」；
/// 4. 只重开一次，不会无限；
/// 5. 第一次就是 -4 或别的负码 ⇒ 原样按失败返回，不重开、不吞。
///
/// ## 为什么生产路径走 `inPlaceRestart: false`（T89 真机实证）
///
/// T88 把 `-8` 的现场钉死成：`prepare(108133)` → `-8`（解码器 setup 失败）→ 同一
/// 实例上 `prepare(0)` 返回 0 → `/mpv` 17 条 `bad nal_len`、`/player` 落
/// `premature end of stream`。
///
/// T89 先按「换新实例」的思路改（销毁旧 `mdk.Player`、新建、再 `prepare(0)`），
/// 真机（b141）上发现路还是不通：
///   · `mdk.prepare.eos.restart ok r=0 rebuilt=1` 确实打出来了，
///   · 但随后 `player.firstframe.lost ... reason=vo-lost` —— 解码出来的帧
///     **没有一帧被渲染**（`/mpv`：`VideoFrame… to be destroyed is not rendered`），
///   · 会话侧 26 秒等不到 `player.firstframe`，自己判死重开一次（seq=2），
///     那一次才干净地出画（`+705ms`）。
/// 也就是说：**问题不在实例，在「open 流程走到一半就换流」**。会话层完整重跑
/// 一次 `_open()`（`setMedia → prepare(0) → updateTexture → 尺寸/首帧判定 → 会话记账`）
/// 才是那条已经被真机证明能出画的路径 —— 同一次 run 里 15.5s 的 reopen 就是这么
/// 好的。所以生产路径把 -8 交回会话层，见 `MdkEosRestart`。
///
/// [onError] 只在**最终失败**时被调一次（保证顺序：先 errorStream 再 throw）。
Future<MdkPrepareOutcome> prepareWithEosRestart({
  required Future<int> Function(int positionMs) prepare,
  required int startMs,
  void Function(String tag, String msg)? trace,
  void Function(String line)? onError,
  void Function(int fromMs)? onResumeMissed,

  /// `false` = -8 不再原地 `prepare(0)`，回 `needsRestart` 交调用方整段重开。
  bool inPlaceRestart = true,
}) async {
  int r = await prepare(startMs);
  if (r != kMdkSeekEosReached) {
    if (r < 0 && r != kMdkSeekFailed) {
      onError?.call('mdk.prepare.failed r=$r');
      return MdkPrepareOutcome(code: r, startMs: startMs);
    }
    return MdkPrepareOutcome(code: r, startMs: startMs);
  }

  // -8：恢复点越过真实片尾（容器 duration 撒谎）⇒ 退到片头重开一次。
  //
  // `startMs == 0` 时无路可退（本来就在片头还撞 EOS ⇒ 这条流根本没有可播数据），
  // 再调一次 `prepare(0)` 只是白花一次建连时间，直接按失败处理。
  if (startMs == 0) {
    trace?.call('mdk.prepare.eos.at0', 'r=$r start=0 → no restart');
    onError?.call('mdk.prepare.failed r=$r');
    return MdkPrepareOutcome(code: r, startMs: startMs);
  }
  trace?.call('mdk.prepare.eos', 'r=$r start=$startMs');

  if (!inPlaceRestart) {
    // T89：不碰实例，交回会话层整段重开。
    trace?.call('mdk.prepare.eos.handoff', 'start=$startMs');
    return MdkPrepareOutcome(
      code: r,
      startMs: startMs,
      needsRestart: true,
    );
  }

  r = await prepare(0);
  final MdkPrepareOutcome out = MdkPrepareOutcome(
    code: r,
    startMs: startMs,
    restartedAtZero: true,
  );
  if (!out.ok) {
    // 连从片头开都失败（含第二次 -8）：这才是真错误，且不再重开。
    onError?.call(out.errorLine);
    return out;
  }
  trace?.call('mdk.prepare.eos.restart', 'ok r=$r start=$startMs');
  onResumeMissed?.call(startMs);
  return out;
}
