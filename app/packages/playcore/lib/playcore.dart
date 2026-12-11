/// 播放内核抽象层。
///
/// 阶段 1（2026-12-02）：只有 [PlayBackend] 接口和 media_kit 实现 [MpvBackend]。
/// 阶段 2 追加 MdkBackend（fvp/MDK），阶段 3 才在渲染层接 [PlayBackend.buildSurface]。
library;

export 'src/play_backend.dart';
export 'src/mpv_backend.dart';
export 'src/mdk_backend.dart';
