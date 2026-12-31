/// 播放内核抽象层。
///
/// 阶段 1（2026-12-02）：只有 [PlayBackend] 接口和 media_kit 实现 [MpvBackend]。
/// 阶段 2 追加 MdkBackend（fvp/MDK），阶段 3 才在渲染层接 [PlayBackend.buildSurface]。
/// T154（2026-12-16）：media_kit 实现（`mpv_backend.dart`）已删除，只剩 MDK。
library;

export 'src/play_backend.dart';
export 'src/mdk_backend.dart';
// T78：-8（EosReached）降级判据 + 返回码常量，单测直接引。
export 'src/mdk_prepare.dart';
// T81：纹理补建判据 + 有界重试器，单测直接引。
export 'src/mdk_texture_retry.dart';
