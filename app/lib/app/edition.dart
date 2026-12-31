/// 版别开关（2026-12-29 龙哥定「以后构建分为三种」）。
///
/// 同一套代码出三种包，构建期用 `--dart-define=EDITION=<值>` 选：
///   · `hg`   单红果源（安卓）—— 只有红果源；授权走**免费版**流程（3 步领码弹层 + 免费版码）
///   · `hgzj` 红果源 + 痞帅兔vip（安卓 + iOS 双端）—— 红果 + 找剧(zj)；授权走**会员版**
///   · `hy`   单黄果（安卓）—— 只有黄果源；授权走**会员版**
///
/// 影视源(cms) 不再进任何版；网盘(pan) 早已隐藏。
/// 旧值兼容：`free` 当 `hg`、`vip` 当 `hgzj`（老脚本 / 老 CI 命令不炸）。
///
/// 用 String.fromEnvironment（不是 bool.fromEnvironment，后者只认 "true"，
/// 传 "1" 会静默变 false，见 `infra/trace.dart` 的同款坑）。
const String _kEditionRaw = String.fromEnvironment('EDITION', defaultValue: 'hgzj');

/// 归一后的版别：`hg` / `hgzj` / `hy`（旧值 free/vip 已折叠进来）。
const String kEdition = _kEditionRaw == 'free'
    ? 'hg'
    : (_kEditionRaw == 'vip' ? 'hgzj' : _kEditionRaw);

/// 是否走「免费版」授权流程（3 步领码弹层 + 免费版激活码）—— 只有单红果版。
const bool kFreeEdition = kEdition == 'hg';
