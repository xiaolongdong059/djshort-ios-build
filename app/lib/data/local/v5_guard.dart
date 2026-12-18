// v5 取流熔断的纯状态机（T79，从 `local_source.dart` 的私有静态字段抽出来）。
//
// ## 语义（与原实现逐条一致，不许改）
//
// 旧逻辑是「失败一次就锁 10 分钟」，真机代价很大：随便一部剧抽一下，整个红果源
// 躺 10 分钟，后面所有剧都报「暂不可用」。现在按「连续失败计数」熔断：
//   · 连续 [failLimit] 次失败 → 暂停 [cool] → **到期自动恢复**；
//   · 中间成功一次就把计数清零、并把暂停撤掉。
//
// ## 为什么抽出来
//
// 冷却期命中时调用方拿到的是**抛出去的 ApiException**（见 `local_source.dart`
// 的 `local.play.v5cool`），而「用户点重试要能强制清掉冷却」是 T79 的验收项 2。
// 两件事都要能单测，但 `LocalSource` 全是静态 + 网络，造不出来。
// 抽成纯类之后，`DateTime` 可以注入，30 秒冷却在单测里是 0 毫秒。
//
// 状态迁移：
//
//     fails: 0 ──fail──> 1 ──fail──> 2 ──fail──> 0 + downUntil = now+cool
//              └──success()/reset()──> 0，downUntil = null
//     downUntil 到期后 isDown() 自己变 false（不需要谁来清）

/// 连续失败熔断器。
class V5Guard {
  V5Guard({
    this.failLimit = 3,
    this.cool = const Duration(seconds: 30),
  });

  /// 连续失败多少次进入冷却。
  final int failLimit;

  /// 冷却时长。
  final Duration cool;

  int _fails = 0;
  DateTime? _downUntil;

  /// 当前连续失败次数（进冷却时已清零）。
  int get fails => _fails;

  /// 冷却截止时刻（未冷却时为 null）。
  DateTime? get downUntil => _downUntil;

  /// 记一次失败，返回**本次连续失败序号**（与原 `_v5Fail()` 一致：达到阈值后清零，
  /// 所以调用方要先拿返回值再判断）。
  int fail(DateTime now) {
    _fails++;
    final int n = _fails;
    if (n >= failLimit) {
      _downUntil = now.add(cool);
      _fails = 0;
    }
    return n;
  }

  /// 成功一次：清零 + 撤冷却。
  void success() {
    _fails = 0;
    _downUntil = null;
  }

  /// 用户主动重试：等价 [success]（用户意图 ≠ 自动重试，语义上要放行一次）。
  void reset() => success();

  /// 现在是否处于冷却期。
  bool isDown(DateTime now) {
    final DateTime? d = _downUntil;
    if (d == null) return false;
    return now.isBefore(d);
  }

  /// 冷却剩余秒数（**向上取整**，避免「约 0 秒后重试」这种话）。
  ///
  /// 原实现是 `inSeconds + 1`，在整秒边界会多说一秒（30s 说成 31s）。
  /// 这里改成真上取整：整秒边界给整秒，不足一秒给 1。
  int remainSec(DateTime now) {
    final DateTime? d = _downUntil;
    if (d == null) return 0;
    final int ms = d.difference(now).inMilliseconds;
    if (ms <= 0) return 0;
    return (ms + 999) ~/ 1000;
  }

  /// 冷却期文案（T79 §3：不再说「上游连续失败」，那是内部术语）。
  ///
  /// 剩余不足一秒时按 1 秒说 —— 「0 秒后可重试」等于没说话。
  String cooldownMessage(DateTime now) {
    final int s = remainSec(now);
    return '请求过于频繁，${s < 1 ? 1 : s} 秒后可重试';
  }
}
