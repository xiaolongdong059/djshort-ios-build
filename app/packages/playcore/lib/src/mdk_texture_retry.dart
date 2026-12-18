/// MDK 纹理补建（T81）。
///
/// ## 问题
///
/// `updateTexture()` 是「先拆后建」：进入时若已有纹理先 `releaseTexture` 并把
/// `textureId.value` 置 null（fvp-0.40.0 `player.dart:212-215`），然后
/// `await _videoSize.future`（`:221`）：
///
/// - future **还没完成** ⇒ 调用会**挂住**，等尺寸到位后建纹理；
/// - future **已以 null 完成** ⇒ 立刻 `return -1`，`textureId` 停在 null，
///   **这一次媒体就再也不会有纹理**（下一次 `media =` 或下一次 loading
///   转换才会重置那个 completer）。
///
/// 第二条就是「有声音、有剧名、画面区黑」的通路：音频轨与 metadata 都正常，
/// 只有纹理没建。`_openInner` 里那一次 `updateTexture()` 如果撞上 -1，
/// 后面没有任何地方再补。
///
/// ## 修法
///
/// **拿到有效尺寸之后，如果纹理还没建，补建一次**（幂等：纹理已存在时调用方
/// 根本不会进来）。补建有界：初次失败后最多再试 [MdkTextureRetrier.maxRetries]
/// 次，间隔 [MdkTextureRetrier.retryDelay]；超过上限就 `gaveUp`，**不再打原生**
/// —— 这条是防无限循环的硬约束，单测 `t81_texture_retry_test.dart` 第 4 条钉死。
///
/// ## 为什么单独一个文件
///
/// 和 T78 的 `mdk_prepare.dart` 同一个理由：真正要跑的路径在 `MdkBackend` 里，
/// 那里 `_p` 是 `final mdk.Player`（FFI），单测造不出来。把重试状态机抽成
/// 「注入 `update` / `readId` / `isDisposed` 回调」的类之后，
/// 「失败→重试→成功」「连续失败停手」「dispose 后不再动」都能在
/// `flutter test` 里跑，不用真机、不用 FFI。
library;

/// `updateTexture()` 的失败返回码（fvp：拿不到 `_videoSize` 就回 -1）。
const int kMdkTextureFailed = -1;

/// 建纹理的那一步（生产实现是 `Player.updateTexture()`）。
typedef MdkTextureUpdate = Future<int> Function();

/// 读当前纹理 id（生产实现是 `Player.textureId.value`）。
typedef MdkTextureIdReader = int? Function();

/// 打点出口（生产实现是 `MdkBackend._mdkTrace`）。
typedef MdkTraceFn = void Function(String tag, String msg);

/// 补建判据：**open 那次建纹理失败（-1）+ 尺寸有效 + 纹理还没建**。
///
/// 三个条件缺一不可，尤其是 [openTexRet]：
///
/// - `null` = `_openInner` 还没走到 `updateTexture()`。这段时间里
///   `textureId` 本来就是 null（fvp 进 `updateTexture()` 的第一件事就是把它置 null，
///   `player.dart:212-215`），此时补建 = 和 open 抢着建纹理。
///   **T81 首版没这个条件，实测 10/10 轮 cold open 都建出了 3 张纹理
///   （`ensure ret=0` → `ret=1` → `ret=2`），画面一帧都没多。**
/// - `>= 0` = open 自己建成功了，一次都不该再碰。
/// - `< 0` = open 那次真的失败了（本任务要修的那条路），这时才补。
///
/// 尺寸无效（0 / 负数）也不补：那种时候 `updateTexture()` 必回 -1，
/// 调了只是白花一次平台通道往返。
///
/// 抽成顶层纯函数是为了让单测钉的是**生产代码用的同一个判据**，
/// 不是测试里复刻的一份。
bool mdkShouldBuildTexture({
  required int? textureId,
  required int w,
  required int h,
  required int? openTexRet,
}) {
  if (openTexRet == null) return false; // open 还没走到建纹理这一步
  if (openTexRet >= 0) return false; // open 已经建成功，幂等
  if (w <= 0 || h <= 0) return false;
  return textureId == null || textureId < 0;
}

/// 「尺寸到位了但纹理没建」的有界补建器。
///
/// 语义（与 `MdkBackend._ensureTexture` 的旧草案一一对应）：
///
/// 1. 已 dispose / 原生已释放 ⇒ 一次都不调，直接返回；
/// 2. 调 `update()`，`r >= 0` ⇒ 成功：重试计数归零 + 回调 [onReady]；
/// 3. `r < 0` ⇒ 计数 +1，没超过 [maxRetries] 就等 [retryDelay] 再试；
/// 4. 超过上限 ⇒ 打一条 `mdk.texture.giveup` 并停手，**之后每次 [ensure]
///    都直接返回，不再打原生**；
/// 5. 任何一次等待/调用之间被 dispose ⇒ 立刻收手。
class MdkTextureRetrier {
  MdkTextureRetrier({
    required this.update,
    required this.readId,
    required this.isDisposed,
    this.trace,
    this.onReady,
    this.retryDelay = const Duration(milliseconds: 300),
    this.maxRetries = 3,
    Future<void> Function(Duration)? sleep,
  }) : _sleep = sleep ?? Future<void>.delayed;

  /// 建纹理（生产：`_p.updateTexture()`）。
  final MdkTextureUpdate update;

  /// 读纹理 id（生产：`_p.textureId.value`）。
  final MdkTextureIdReader readId;

  /// 「还能不能动原生」（生产：`!_safe`，即 disposed 或 nativeReleased）。
  final bool Function() isDisposed;

  /// 打点出口。
  final MdkTraceFn? trace;

  /// 补建成功后的通知（生产：`_notifySizeChanged`）。
  final void Function()? onReady;

  /// 重试间隔。300ms 是给 `_videoSize` 留的时间（一次 loading→loaded 转换
  /// 在这台机器上是百毫秒级）。
  final Duration retryDelay;

  /// 最多重试几次（不含第一次调用）。3 ⇒ 一次 [ensure] 最多打 4 次原生。
  final int maxRetries;

  final Future<void> Function(Duration) _sleep;

  int _retries = 0;
  int _calls = 0;
  int? _lastRet;

  /// 正在跑的那一轮（并发去重）。
  ///
  /// 为什么要这道闸：`updateTexture()` 内部 `await _videoSize.future`
  /// （fvp `player.dart:221`），这个 future 在极端情况下会一直不完成。
  /// `_emitSize()` 是事件驱动的（prepared/loaded/decoder.video 都会调），
  /// 没有这道闸就可能在同一个 future 上挂出很多条等待，`calls` 也不再是有界数。
  /// 有了它：**同时只有一轮**，重复调用拿回同一份 Future。
  Future<int>? _inFlight;

  /// 当前这一轮已经花掉的重试次数（成功会归零）。
  int get retries => _retries;

  /// 本轮一共调了几次 `update()`（诊断 / 单测用）。
  int get calls => _calls;

  /// 最近一次 `update()` 的返回值。
  int? get lastRet => _lastRet;

  /// 是否已经放弃（连续失败超过 [maxRetries]）。放弃后 [ensure] 不再打原生。
  bool get gaveUp => _retries > maxRetries;

  /// 新一轮媒体开始时清零（`_openInner` 复位块里调）。
  void reset() {
    _retries = 0;
    _calls = 0;
    _lastRet = null;
  }

  /// 补建一次（必要时重试）。返回最后一次 `update()` 的码。
  Future<int> ensure() async {
    final Future<int>? running = _inFlight;
    if (running != null) return running; // 已有一轮在跑，不再并发开新的一轮
    final Future<int> run = _run();
    _inFlight = run;
    try {
      return await run;
    } finally {
      if (identical(_inFlight, run)) _inFlight = null;
    }
  }

  Future<int> _run() async {
    if (isDisposed()) return _lastRet ?? kMdkTextureFailed;
    if (gaveUp) {
      trace?.call('mdk.texture.giveup',
          'retries=$_retries last=$_lastRet (already given up)');
      return _lastRet ?? kMdkTextureFailed;
    }
    int r = await _call();
    while (r < 0 && !isDisposed()) {
      _retries++;
      if (_retries > maxRetries) {
        trace?.call('mdk.texture.giveup', 'retries=$_retries last=$r');
        break;
      }
      await _sleep(retryDelay);
      if (isDisposed()) break;
      r = await _call();
    }
    if (r >= 0) {
      _retries = 0;
      onReady?.call();
    }
    return r;
  }

  Future<int> _call() async {
    _calls++;
    int r;
    try {
      r = await update();
    } catch (_) {
      // 平台通道抛异常（原生已销毁 / presenter 异常）按失败算 —— 照样受上限约束，
      // 不让一条 throw 把调用方（`_emitSize` 的 unawaited）变成未捕获异步错误。
      r = kMdkTextureFailed;
    }
    _lastRet = r;
    trace?.call('mdk.texture.ensure', 'ret=$r id=${readId()}');
    return r;
  }
}
