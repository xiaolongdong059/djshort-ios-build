// D11（2026-12-06）：链路容量 → 选档。
//
// ## 为什么要有这个文件
//
// `search_aggregator.dart` 的卡片排序原来是**写死**的（1080P 排第一），
// 依据是「夸克单连接 3.87MB/s ≈ 31Mbps < 4K 的 30~60Mbps」——
// 这个判断在**慢链路**上是对的，但它把「链路其实很快」这种情况也一起否掉了：
// 用户在家用千兆、或看的是本地/局域网源时，4K 本来播得动，却永远排在最后。
//
// ## 怎么做
//
// 播放期间 `mpv.stats` 每 3 秒会给一条 `speed=`（B/s）。这里只做一件事：
// 记住**最近一次播放观测到的下行速率**，供选档时参考。
// 不引入定时器、不引入网络探测——用的就是已经在跑的那条 trace。
//
// ## 判据
//
// 4K 常见码率 30~60Mbps，留 20% 余量 ⇒ 需要 ≥ 36Mbps ≈ **4.5MB/s** 才敢排 4K 在前。
// 低于这个值就维持「1080P 优先」的保守顺序。
//
// 注意：这是**排序偏好**，不是硬门槛。4K 卡片永远还在列表里，用户随时能点。
class LinkCapacity {
  LinkCapacity._();

  /// 最近一次播放观测到的下行速率（B/s）。0 = 还没测过。
  static int bytesPerSec = 0;

  /// 最近 10 次采样（环形，用来取**峰值**）。
  ///
  /// 为什么不用「最后一次」：`cache-speed` 在缓冲满时会掉到 0 或几十 KB/s，
  /// 拿瞬时值判容量会把「已经缓存完、链路其实很快」误判成慢链路。
  /// 峰值才是链路能力的下界。
  static final List<int> _recent = <int>[];

  /// 记录一次采样（只认播放中的真实速度，0 与负值忽略）。
  static void record(int bps) {
    if (bps <= 0) return;
    bytesPerSec = bps;
    _recent.add(bps);
    if (_recent.length > 10) _recent.removeAt(0);
  }

  /// 峰值（B/s）：没采样过就是 0。
  static int get peak {
    var m = 0;
    for (final v in _recent) {
      if (v > m) m = v;
    }
    return m;
  }

  /// 换算成 Mbps。
  static double get mbps => peak * 8 / 1000000;

  /// 是否敢把 4K 排前面：≥ 36Mbps（≈4.5MB/s）。
  static bool get allows4k => peak >= 4500000;

  /// 测试用：手工设置（`/cap?mbps=`）。0 = 清空，回到保守顺序。
  static void setMbps(double v) {
    _recent.clear();
    bytesPerSec = v <= 0 ? 0 : (v * 1000000 / 8).round();
    if (v > 0) _recent.add(bytesPerSec);
  }
}
