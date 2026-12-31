import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

/// 内核日志的一行（阶段 1 只给 libmpv 用，阶段 2 的 MDK 也照这个结构吐）。
///
/// 刻意用纯字符串而不是 media_kit 的 `PlayerLogRecord`：接口层不许漏
/// media_kit 类型出去，否则阶段 2 接 MDK 时渲染层/会话层还得改。
class PlayerLogLine {
  const PlayerLogLine({
    required this.level,
    required this.prefix,
    required this.text,
  });

  final String level;
  final String prefix;
  final String text;

  @override
  String toString() => '[$level] $prefix: $text';
}

/// 一路播放内核的统一接口。
///
/// **语义约定（与 media_kit 对齐，别改）**
/// - [volume] 量纲 0..100，不是 0..1。
/// - [videoSize] / [videoSizeStream] 里 **0 一律变 null**：
///   media_kit 的 `state.width/height` 是 int 且用 0 表示「未知」，
///   直接 `Size(w, h)` 会造出 `Size(0,0)`，而调用方大量用 `> 0` 判空。
///   两种语义混用会出现「宽度为 0 却判成有画面」的诡异 bug。
/// - [videoSizeStream] 每次 `videoParams` 回报都会推一次，**不做 distinct**：
///   「尺寸掉回 null = VO 正在被拆」这一段是首帧判据的一部分，去重会吞掉它。
abstract class PlayBackend {
  /// 打开一路流。
  ///
  /// [start] 起播位置；[headers] 透传给 http 层；[play] false 时只加载不播。
  Future<void> open(
    String url, {
    Duration? start,
    Map<String, String>? headers,
    bool play = false,
  });

  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration position);

  /// 往播放列表里排一条（下一集预排用），不会立刻切过去。
  Future<void> add(String url, {Map<String, String>? headers});

  /// 跳过当前条目，播播放列表里的下一条。
  Future<void> next();

  /// 播放 / 暂停互切。内核原子完成，避免「读 playing 再取反」的竞态。
  Future<void> playOrPause();

  /// 0..100，与 media_kit 同量纲。
  Future<void> setVolume(double volume);
  Future<void> setRate(double rate);

  /// 抓当前这一帧（jpeg/png 字节）。
  ///
  /// 会话层只在「片尾自动续播」时用它抓最后一张有效帧当垫片。
  Future<Uint8List?> screenshot({String format = 'image/jpeg'});

  /// 落一条**内核调参**属性。
  ///
  /// 注意这是「调参」通道，不是万能口：媒体播放器内核认的属性名各不相同
  /// （libmpv 是 `hwdec` / `cache-secs` 那套，MDK 是 `avformat.*`），
  /// 所以本方法只在 [hasNativeProperties] 为 true 时才有意义。
  ///
  /// 平台不支持时**静默跳过**，不抛异常 —— 与阶段 1 之前的 `is NativePlayer` 判断一致。
  Future<void> setProperty(String key, String value);

  /// 设置 / 清除 CENC 解密密钥。
  ///
  /// **和 [setProperty] 分开是故意的**：调参失败是「画质差一点」，
  /// 密钥失败是「整条流解不开」，两者不能共用一道闸（阶段 2 就是这么踩的）。
  ///
  /// - `keyHex` 非空 → 设置；**必须在本路 `open()` 之前调用**，设在之后不报错、只是解不开。
  /// - `keyHex` 为 null 或空串 → **清除**。换集 / 换源时必须清：上一集的 key 留在
  ///   引擎里，新片会解密失败，而且症状（花屏 / 空 codec）极难定位。
  ///
  /// 实现方自己决定落到哪：libmpv 走 `demuxer-lavf-o`，MDK 走 `avformat.decryption_key`。
  Future<void> setDecryptionKey(String? keyHex);

  /// 等渲染面就绪（VideoOutput / 纹理可以开始送帧）。
  ///
  /// **语义切分（别混）**：这里问的是「渲染面建好了吗」，不是「首帧出来了吗」。
  /// 首帧判据仍然是 [videoSizeStream] / 会话层的 `firstFrame`。
  ///
  /// **不阻塞起播**：超时返回 false，调用方照旧往下走（与改造前
  /// `await controller.platform.future.timeout(5s)` 后 catch 吞掉的行为对齐）。
  Future<bool> waitSurfaceReady({
    Duration timeout = const Duration(seconds: 5),
  });

  /// 这个实现能不能吃 **mpv 那套参数**（`hwdec` / `vid` / `cache-secs`…）。
  ///
  /// 语义只有这一条：决定 [PlaybackSession] 要不要把「mpv 调参」批量灌进来。
  /// **它管不了 [setProperty] 通路本身**，更管不了 [setDecryptionKey] ——
  /// 曾经被当成万能闸用，结果把 CENC 钥匙一起挡掉了（2026-12-02）。
  ///
  /// media_kit 只有在原生 platform（`NativePlayer`）下才接得住；其余情况
  /// 老代码只打一行 `skip cache-dir` 就过去了，行为要一模一样。
  bool get hasNativeProperties;

  /// 给日志用，例如 `NativePlayer` / `WebPlayer`。
  String get platformName;

  Future<void> dispose();

  Duration get position;
  Duration get duration;
  double get volume;
  /// 已缓冲时长（毫秒）。不支持查询的实现返回 0。
  /// 2026-12-31：预热就绪门槛用（照沃TV `TvboxShortDramaBufferReady targetMs=3000`）。
  int get bufferedMs => 0;
  bool get playing;

  /// null = 还没有尺寸 / 尺寸未知（0 已归一成 null）。
  Size? get videoSize;

  /// 首帧判据：非 null（宽高都 > 0）即已解出一帧。
  Stream<Size?> get videoSizeStream;
  Stream<Duration> get positionStream;
  Stream<Duration> get durationStream;
  Stream<bool> get playingStream;
  Stream<bool> get bufferingStream;
  Stream<String?> get errorStream;
  Stream<PlayerLogLine> get logStream;

  /// 轨道信息就绪：true = 解析出了至少一条视频轨或音频轨。
  ///
  /// 故意是 bool 不是 Tracks —— 会话层只拿它当「能不能继续 open」的探针。
  Stream<bool> get tracksReadyStream;

  /// 播放结束（EOF）。断流也会被内核报成 completed，调用方自己分辨。
  Stream<bool> get completedStream;

  /// 「恢复点没兑现」（T78）：内核因为起播位置撞 EOS 而退到片头重开时发一次，
  /// 值是被放弃的起播毫秒。
  ///
  /// 只有 MDK 会有（`-8 = MDK_SeekError_EosReached`）；mpv 实现是空流。
  /// 会话层收到后只做两件事：trace 一条 + 清掉 `startAt`，不改历史、不跳集、不弹 UI。
  Stream<int> get resumeMissedStream;

  /// 开关音轨（2026-12-03）。
  ///
  /// 预热播放器只 `setVolume(0)` **不够**：它仍然占着音频输出，
  /// 实测同一进程两路播放器几乎同时 open 时，主路会被判成 `stopped`
  /// 然后弹「播放失败」（16:10 复现，`decoder.video:3 thread.audio:2`）。
  /// 所以预热阶段直接把音轨关掉，切正时再打开。
  Future<void> setAudioEnabled(bool on) async {}

  /// 诊断：内核事件分类计数（2026-12-03）。
  ///
  /// 用途只有一个 —— **测「掉帧」到底掉在哪一层**：Flutter 侧帧耗时已经能测
  /// （`/perf` 的 p50/p95），但视频解码这一层没有现成指标。MDK 的 `onEvent`
  /// 里带 category，按类计数就能看出 `decoder.video` 到底是一帧一次（≈帧率）
  /// 还是每次初始化解码器一次。
  ///
  /// mpv 实现返回 null（media_kit 没这条流）。
  Map<String, int>? get eventStats => null;

  /// 渲染层。安卓返回 media_kit 的 `Video`，iOS 阶段 2 返回 fvp 的 Surface。
  ///
  /// 内部固定 `NoVideoControls` / 黑底 / 两个「后台暂停开关」false，
  /// 与 `video_player_view.dart` 现在这两个 `Video(...)` 的 5 个参数逐字一致。
  /// **阶段 1 没有调用方**（渲染层留到阶段 3），但接口先定死。
  Widget buildSurface({required BoxFit fit, required Alignment alignment});
}
