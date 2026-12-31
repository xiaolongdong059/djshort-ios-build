// 播放器界面的显隐开关（2026-11-25；2026-11-27 回退为编译期常量）。
//
// 为什么单独放一个文件：这两个开关同时被 `widgets/video_player_view.dart`
//（全屏播放器）和 `pages/feed_page.dart`（首页信息区）用，放在任一方都会让
// 另一边多一条跨层 import。
//
// 龙哥的原话：「去掉弹幕、及右侧的收藏、评论、点赞、分享图标」。
// 实现方式：**只关渲染，代码一行没删** —— 开关打开就完整恢复。
//
// ── 2026-11-27 回退记录（重要，别再往回改）──────────────────────────
//
// 11-27 上午曾把这两个开关接到远程 manifest（`Manifest.instance.flag(...)`），
// 当天下午按决定整体回退：**不做远程配置、不做热更新**。
// 回退原因不是「远程配置坏了」——它实测是好的（v2→v3 切换生效）——
// 而是它的实际收益撑不起这套复杂度：
//   · 只接了两个 UI 开关就上线，参数/端点/kill/sign/catalog 全是有字段没代码；
//   · 红果失效的六类原因里，它一类都修不了（见 docs/PLAN-remote-manifest.md §12）；
//   · 却给人「改参数不用发版」的错觉，改完静默不生效，比没有更危险。
//
// 如果将来还要做远程开关，先回答一个问题：**它能修哪一类失效？**
// 答不上来就别做。
library;

/// 右侧社交簇（收藏 / 评论 / 点赞 / 分享）。
/// 关掉范围：竖屏全屏右列 + 横屏底栏那一排。
const bool kShowPlayerSocialRail = false;

/// 弹幕相关 UI（**全屏播放页专用**）：飘字层 / 「弹」开关 / 发弹幕输入 /
/// 弹幕设置入口。
///
/// 2026-12-11（T91）：这颗开关原来还兼职首页「弹｜发弹幕」胶囊（`feed_page`
/// 那位是第 5 个消费者），于是「首页要弹幕」和「全屏要弹幕」被焊死在一起 ——
/// 首页一开，全屏那 4 处也跟着冒出来，而全屏的数据源还是
/// `player_page.dart` 的 `/api/j/danmu` 空桩 ⇒ 一个能点能输入、什么都不飘的空壳。
/// 现在拆成两颗：
///   · 本颗只认全屏播放页 4 个消费点（`video_player_view.dart` 3613/4444/5146/
///     5689/5745 + :2588 的飘字层门），**保持 false**；
///   · 首页那颗走 [kShowFeedDanmuUi]。
const bool kShowPlayerDanmuUi = false;

/// 弹幕相关 UI（**首页专用**）：左下角「弹｜发弹幕」胶囊 + 首页飘字层。
///
/// 2026-12-11（T91）新增。首页的弹幕链路是独立通的一条：数据层
/// `HgDanmakuClient.fetch(sid, ep0, totalMs)`（T72 已核实首页三个参数全都有），
/// 渲染层在 `feed_page` 自己的 Stack 里挂 `DanmakuLayer` —— 不经过
/// `video_player_view`，所以开这颗**不会**让全屏播放页冒出任何弹幕 UI。
///
/// 关掉 = 回到「首页无弹幕」形态（胶囊与飘字层一起消失，版式随之回退 48dp，
/// 见 `docs/RESULTS/djshort-T90.md`）。
const bool kShowFeedDanmuUi = true;

/// S1 本机视频代理（2026-11-30）：红果直链是否走 127.0.0.1 代理。
///
/// 打开 = 沃TV 形态（固定入口，为 S2 解密 / S4 段缓存铺路）；
/// 关掉 = 旧路径直连 CDN，出问题一键回滚。
/// 只影响红果 http(s) 直链；黄果 HLS、采集源 m3u8 走原路不受影响。
///
/// ── 2026-12-01 晚 · 龙哥定版：关掉 ────────────────────────────────
///
/// 真机对照（Redmi 24069RA21C，各 8 次滑动，`artifacts/ab-*`）：
///
/// | 场景 | 关代理（本值 false） | 开代理（修复后） |
/// |---|---|---|
/// | 冷开 total | **507 / 698 / 809ms** | 1305ms |
/// | 冷开 fetch | **96~343ms** | 769ms |
/// | 池命中首帧 | 55~160ms | 92~298ms |
///
/// 也就是说：代理这一层（拉流 + 自解密 + 写缓存）本身就是冷开慢的主因，
/// 关掉它比修它更快。**代价：没有磁盘段缓存**（回看不省流量），
/// 解密回到 mpv 的 `demuxer-lavf-o=decryption_key` 老路。
///
/// 代理代码一行没删（`hg_proxy_server.dart` / `cenc.dart` 都在），
/// 将来若要「回看才挂代理」，把这里打开并按 sid 判命中即可。
const bool kHgLocalProxyEnabled = false;

/// S3 双播放器池（2026-11-30）：切集是否走「预热实例接力」。
///
/// 打开 = 沃TV 形态（standby 后台把下一集解到首帧，切集 = 换实例）；
/// 关掉 = 老 playlist-next 路径（含 800ms 兜底全量重开），一键回滚。
///
/// **2026-12-08 00:29–00:40 曾临时置 false 出过「C1 双关纯对照包」**：
/// 上一轮只关 `kPanPoolWarmEnabled`（网盘页），feed 走这条开关仍在暖 standby，对照不纯
///（§14.4）；两条一起关后 standby 全场景归零（§15.2）。A4/A1 代码一行没删，只靠开关变死代码。
/// 跑完已**翻回 true**（源码恢复 A 阶段状态）。
const bool kPlayerPoolEnabled = !bool.fromEnvironment('ANDROID_SINGLE_OWNER');
/// ── 2026-12-12 21:30 翻回（b174）：b173 证伪，单实例在 MDK 上不能直接用 ──
///
/// b173（本开关 false）真机 3 分钟就出结论：**首页第一张卡起播报「播放失败」**，
/// 点「重试」才出来；且关池后仍留一台僵尸实例（`mpv.stats bitrate=1174406
/// wh=1080x1920 pos=0s play=0` 从 61s 到 91s 一直不动）。
///
/// 失败链路（trace 原文）：
///   player.completed.inopen pos=1:19.335 dur=2:39.233 seq=1
///   mdk.prepare.eos r=-8 start=79335
///   player.eos.reopen from=79335ms try=1 startAt=clear
///   player.completed.inopen pos=0 dur=0 seq=2      ← 重开后又是 0/0
/// 即「续播位置落进 EOS 附近 → reopen 出来的那一路被判失败」，属 M3-5/M3-6
///（`-8 EosReached` 退片头重开）那条老账，池在的时候被 standby 兜住了，池一关就露头。
///
/// 结论：**恢复 11-20 的单实例这条路要先补 `-8 reopen` 的兜底，不能只翻开关。**
/// 本开关翻回 true，行为逐字回到 b172（已验证：三轮 leak=0、两路同播消失、切集 916ms）。
///
/// 依据 `docs/PROGRESS.md` 2026-11-20 第 26 批「停用双实例」：
/// 当年那三条症状（尺寸错位 / 音量焦点落错一路 / 两路解码同时跑）= 12-12 报的三条
///（黑屏 / 音画不同集 / 两个播放器）。当年就是本开关置 false，随 1.1.24 发布，稳定。
/// 量化门槛见 `djshort-android-fvp-mdk-迁移方案.md` §6：切集 ≤121ms，
/// 而 b171/b172 实测 277~3038ms 全线超。
///
/// **所以「回单实例」方向是对的，但缺一步**：`-8 EosReached` 的 reopen 兜底（M3-5/M3-6）
/// 必须先补上，否则一关池首页就播不出来。这单留作下一步，不在这里硬推。

/// C1（2026-12-08 方案 A）：**Dart 侧 surface 竞态闸**。
///
/// 开（默认）= 三处 dispose 在释放前先看「这台实例自己的 `open()` 是否还在飞」
///（在飞则有界等 300ms），warm 侧再加单例闸 + `settle()` 串行闸；
/// 关 = 上述全部变死代码，行为逐字回到 2026-12-07 的形态（一键回退）。
///
/// **只管序，不改任何业务判据、不改打点事件名、不碰依赖层与 native。**
/// 详见 `playback_session.dart` 的 `_gatedDispose` / `_warmStandby` 注释。
const bool kC1DisposeGateEnabled = true;

/// 阶段 3（2026-12-02）：iOS 是否切到 MDK（fvp）内核。
///
/// ⚠️ T154（2026-12-16）：**这个开关已经没人读了**。旧内核（media_kit / libmpv）
/// 连同 `mpv_backend.dart` 一起删掉，两端一律 MDK；原来消费它的
/// `_mdkModeApplies()` 也一并删除。常量留着只为历史/文档，翻它没有任何效果。
///
/// **双闸**：`kMdkBackendEnabled && Platform.isIOS` 才用 `MdkBackend`。
/// - 默认 `false` ⇒ 两端都跑 media_kit，行为与改造前完全一致
/// - 翻 `true` ⇒ 只有 iOS 换内核，**安卓仍然走 `MpvBackend`**
/// - 出问题直接翻回 `false` 重打包，就是回滚开关
const bool kMdkBackendEnabled = true;

/// 2026-12-10：内核灰度的**平台选择**（四态字符串）。
///
/// ⚠️ T154（2026-12-16）：同 `kMdkBackendEnabled` —— **已经没人读了**。
/// 两端一律 MDK，没有「平台→内核」判据；常量留着只为历史/文档。
///
/// `kMdkBackendEnabled` 是总闸（上一个常量），本常量决定「总闸打开后哪些
/// 平台走 MDK」；两者是 `&&` 关系，任一方为「不走」都不会走 MDK。
///
/// | 值 | 行为 |
/// |---|---|
/// | `'ios'` | 只有 iOS 走 MDK，安卓走 `MpvBackend`（iOS 恢复期的过渡值） |
/// | `'android'` | 只有安卓走 MDK（切安卓迁移/诊断时的临时值，验完必须改回） |
/// | `'both'` | 两端都走 MDK —— **正式包默认值** |
/// | `'off'` | 都不走（等价于 `kMdkBackendEnabled = false`，但不动总闸） |
///
/// **正式包默认值 = `'both'`**（安卓、iOS 都跑 MDK）。只有需要「安卓走、iOS 留在
/// media_kit 做对照」时才临时置 `'android'`，那一轮验完必须改回 `'both'`，
/// 否则 iOS 又被踢回 mpv（T51 的回归就是这么来的：上一轮切安卓留下 `'android'`）。
///
/// 为什么不用 bool：迁移期要能「安卓走、iOS 保持」「两端都走」「都不走」三向
/// 对比，一个 bool 表达不了；也不想去改 `kMdkBackendEnabled` 这个已经用在
/// 回滚脚本里的总闸。
///
/// 判据只有一处：`playback_session.dart` 的私有函数 `_mdkModeApplies(isIOS)`。
/// 非法值（空串 / 拼错）→ `false`（**不放行 MDK**）+ 一行
/// `trace('mdk.mode.unknown', 'kMdkMode=…')` 留痕，不静默失效。
// T114（2026-12-12 20:4x）：T111 的 A/B 对照（b167 MDK / b168 libmpv）已收档，
// 恢复正式默认值。本轮走「切法 C：全程单实例 + 画面 contain」，见下面两个 T114 开关。
const String kMdkMode = 'both';

// ── T114（2026-12-12）：MDK 全程单实例 + 视图 key 去尺寸 ─────────────

/// T114：MDK **全程单实例**。
///
/// 开 = 一个会话只建一台 MDK 实例；换集 / 换剧（下滑换剧 / 自动下一集 / 选集）
/// 都在同一台上重新 `open()`。原生 handle 不变 ⇒ 平台视图不重建 ⇒ 不再出现
/// 「旧面已拆、新面未挂」的空窗（T108 定性）。同时**不建 standby**
/// （`pool.warm.skip why=single-instance`），进程内 live 引擎按 1 台算。
///
/// 关 = 逐字回到 T101/T109 的双实例池：`_swapToStandby` / `_recycleViaPool`
/// 一条不少，`_warmStandby` 照旧预热下一集。false 是**一键回滚**。
///
/// **必须与 [kMdkViewKeyNoSize] 一起看**：光单实例不够 —— 视图 key 里若还带
/// 视频分辨率（竖 1080x1920 / 横 1920x1080），换横竖剧时 key 就变 ⇒ 平台视图
/// 照样重建 ⇒ 空窗照旧。
///
/// **T115（2026-12-12）置 `false` —— 单实例方案作废，代码保留。**
/// 作废判据（T114 实测 + T112 对账）：Flutter external texture **一个 id 绑死
/// 一个尺寸**，改尺寸必须 `updateTexture()` 先 release 再 create ⇒ 单实例在
/// 横竖切换时必然重建纹理 ⇒ T99-P0 那种「解码器绑新 id、页面还显示旧 id」的
/// 黑屏原样回来。而且 b169 在 platformView 上两次 SIGSEGV
///（`libfvp.so nativeSetSurface+1512` ← `surfaceDestroyed`）⇒ 平台视图不能做默认。
/// 翻回 `true` = 回到 T114 形态（需要同时把 `playback_session` 的渲染面改回
/// `MdkViewType.platformView`，两条是一套）。
const bool kMdkSingleInstance = false;

// ── T115（2026-12-12）：双面常驻 + 切层（照红果实测结构）─────────────

/// T115：**两块渲染面都常驻**，换剧只改层序。
///
/// 依据（管理员 adb 实测，红果 18/18 换剧有画面）：同时存在 1~3 块画面窗口，
/// 新的先就位、旧的延后收。我们的黑窗（T108 定性）= 旧面已拆、新面未挂。
/// 常驻两块 ⇒ 换主那一步只是 `Stack` 里两个孩子的**顺序**互换，没有拆/挂。
///
/// 开（默认）= 活跃面 + 待机/退位面同时挂在树里，活跃永远在最上层；
/// 判据只有一条：`identical(待机backend, 会话的当前活跃实例)`。
/// 关 = 逐字回到 T109 之前的形态（待机面只在活跃没出首帧时临时垫一下）。
///
/// **代价**（写进 `docs/RESULTS/djshort-T115.md`）：待机实例在预热期间
/// 一直在解码 + 一直占一张 Flutter 纹理 ⇒ 稳态内存多一路解码器/纹理，
/// 进程内同时活着的引擎仍是 2 台（活跃 1 + 待机 1），不加槽位。
const bool kMdkDualSurface = true;

/// T115：**起播屏障** —— 新实例 `open(play:false)` 之后等首帧确认再 `play`。
///
/// 目的：修「切剧卡 1-3 秒」。`play()` 早于首帧发出时，解码器已经在跑但渲染面
/// 还没出帧，`/mpv not rendered` 会涨；先等首帧再起播，起播那一刻就有画面。
///
/// 上限 300ms（与 `kC1OpenWaitBeforeDispose` 同量级：稳态首帧 55~160ms），
/// 超时**照旧起播**，只打一行 `mdk.start.barrier first=timeout`。
/// 关 = 立即 `play()`（逐字回到改前）。
const bool kMdkStartBarrier = true;

/// T172（2026-12-17）：**续播不再把起点交给 `prepare`** —— 起播一律从 0，
/// 等「真有一帧渲染出来」之后再由 `_resumeTo` 发一次 `seek(续播点-1s)`。
///
/// 依据（`docs/RESULTS/T172-续播点-8的因果链与根治形状.md` §8）：
///   · 带起点的 `prepare(X)` 那一次，安卓硬解实例 `c2.qti.hevc.decoder` **收帧不出帧**
///     （5 s 里 `Qin 1396~3550` / `Render 0` / `DQout 0`，零报错），引擎等首帧等到
///     2.6~24 s 才放弃：`1st video frame to render @-1.000000s` → 自己发 EOS →
///     `MediaStatus.end` → `prepare` 回调 `-8`。
///   · 同机同集同一点，`prepare(0)` → 首帧 → `seek(X)` 能落：T162（46120→50200）、
///     T165 档 B 2/2、probeE/G 3 轮 logcat（首帧后那次 seek 触发 `flush: flushing 4/5 works`，
///     之后 `Render≈150/5s`）。
/// 关 = 逐字回到 T172 之前「把 X 交给 `prepare`」的行为，一键回滚。
const bool kResumeFromZero = true;

// ── T118（2026-12-13）：换集不许现暖 ─────────────────────────────────

/// T118：池 miss 时**不再现暖一台**，直接在同一台上冷开。
///
/// 现场（T117 定性）：feed 的待机槽**永远装下一部剧**（`feed_page._preloadNext`
/// 的分工是死的），所以换集那一刻目标 url 与待机 `warmUrl` 必然不等 ⇒
/// `pool.swap.miss` ⇒ `_recycleViaPool` 先拆待机、再**现暖一整台**
///（`pool.warm.ready` 实测 1.5~1.9s）才换主。换集本来只要「同一台实例原地
/// `open()`」就够 —— 这一趟现暖是白付的，就是「换集比换剧慢、偶尔卡」。
///
/// 开（默认）= `openUrl` 里池 miss 且 `warmUrl != url` 时**跳过** `_recycleViaPool`，
/// 落回下面的冷开 `_open()`（`grabTransitionFrame` 垫片照旧，不黑屏）；
/// 关 = 逐字回到 T101 的「miss 就换引擎」行为，一键回滚。
///
/// **只改换集/换片的这一步判决，不动 T115 的双面常驻/切层，不动渲染面，
/// 不动解码/取流/CENC，不动 T94 集号判定与 T98 进度落盘。**
/// ── 2026-12-12 翻闸（b172）：真机抓到「两路同播」 ────────────────────
///
/// 快速连切（0.4s 间隔 × 6）时 trace 里同时出现：
/// ```text
/// pool.swap.miss.nowarm standby=none  → cold open
/// pool.swap.miss.nowarm standby=other → cold open   ← 待机槽里是别人，仍直接建新的
/// engine.born who=standby live=3
/// player.engine.leak live=3 pend=0 cap=2            ← pend=0：没人拆，不是回执没到
/// ```
/// 以及两路 `mpv.stats` 同时 `play=1` 持续 80s：
/// `wh=1080x1920 bitrate=468168 pos=116s→196s` / `wh=1920x1080 bitrate=938142 pos=7~11s 循环`。
/// 画幅都不同 ⇒ 是两部剧，不是同一路重连 ⇒ 待机那台没被销毁。
///
/// 根因就在本开关：它跳过的 `_recycleViaPool` 里，第一步就是**先拆待机**。
/// 省了 1.5s 现暖，也把拆除一起省掉了。
///
/// 现场三条现象由此解释：转圈（新实例等首帧、旧实例占 surface）、
/// 黑屏有声（音频一路/纹理另一路）、音画不同集（声音走旧那路）。
///
/// 故置 `false` 逐字回 T101。**「既拆干净又不慢」的第二步另开单，不在这里加码。**
const bool kMdkNoAdhocWarm = false;

/// T130-B：**只预取数据**（地址 + 字节），不建第二台解码资源。
///
/// 开 = `_warmStandbyRun` 解出直链就收工（`pool.warm.dataonly`），待机槽不建
/// 播放器 ⇒ 进程里恒为 1 台引擎（活跃那台）。字节预取仍由首页那条
/// `hgpf.warm`（`HgPrefetcher`）照常做，地址解析 `durl.*` 也照常做。
/// 关 = 现网形态：待机位是 `play:true + volume=0` 的**静音在播**（见
/// `_warmStandby` 注释），切过去 `pool.swap.done` 只需接管 surface。
///
/// 为什么要有这个开关：T130 的 A/B 对照要同一份代码基线、只换这一维，
/// 才可能把「预热命中带来的秒切」与「多一台解码器的内存/故障代价」分开。
/// **不是默认形态**：现网仍是静音解码预热（`false`）。
const bool kMdkDataPrefetchOnly = false;

/// T131 实验探针：预热实例用 `open(play:false)` —— **只解到首帧、不进播放态**，
/// 转正时再由 `_swapToStandby` 的 `await player.play()` 起播。
///
/// 目的：复查 2026-11-30 那条写死在 `_warmStandbyRun` 里的结论 ——
/// 「play:false 停放 88 秒后 play() 恢复时 mpv 卡死（position 冻在 40ms、
/// buf=1 黑屏转圈，数据明明已全缓存）」。**那条出自 libmpv 时代**：
/// 当时 `kMdkBackendEnabled=false`、`kMdkMode` 尚不存在，注释原话是
/// 「只有 iOS 换内核，安卓仍然走 MpvBackend」。安卓迁 MDK 后从未复验。
///
/// 旁证（2026-12-13 真机实测沃TV `com.example.tvbox_flutter`）：它的
/// `_NextEpisodePlayer` 就是**解到首帧即冻结** —— 预备位解码器入队 3 个
/// buffer、渲染首帧后，10 秒内入队次数 3→3（0 次追加）；而它的
/// `TvboxNextPlayerHit player=2` 切过去照样秒开。
///
/// 开 = 预热 `play:false`，打点 `pool.warm.openmode paused=true`，
///      且不建 `_warmLoop` 的 seek(0) 保活循环（冻结态不需要保活）。
/// 关 = 现网形态（`play:true` 静音在播），逐字不变。
///
/// **默认已开（2026-12-14）**：T131 实验（停放 86.8s 后扶正 118ms 出画、pos 正常推进）
/// 证明那条老结论对 MDK 不成立；随后 20 次真机切剧里 19 次命中待机、0 泄漏 0 崩溃，
/// `pool.swap.done` 中位 184ms（最好 75ms）。
/// 回退方式：`--dart-define=WARM_PLAYFALSE=0` 一键回旧形态（play:true 静音在播）。
const bool kWarmOpenPaused = _kWarmPlayFalseRaw != '0' &&
    _kWarmPlayFalseRaw != 'false' &&
    _kWarmPlayFalseRaw != 'FALSE';

/// 原始串单独留一份，便于打点里直接看「传进来的是什么」。
/// （教训：`bool.fromEnvironment` 只认字面量 `true`，传 `=1` 会被静默判 false，
/// 2026-12-13 b189 首包就这么白跑了一趟。所以这里自己解析字符串。）
const String _kWarmPlayFalseRaw =
    String.fromEnvironment('WARM_PLAYFALSE');

/// 预热「就绪」的缓冲门槛（毫秒）—— 2026-12-31 龙哥定，照沃TV 短剧：
/// 沃TV logcat `TvboxShortDramaBufferReady targetMs=3000` → `TvboxNextPlayerReady`
/// → 切集 `TvboxNextPlayerHit` 拿现成的 player，≤113ms 出画面。
/// 我们原来「首帧即 warmReady」，换主后 play() 还要 0.3~0.4s 才动。
/// 现在 `warmReady` 等 `backend.bufferedMs >= kWarmBufferReadyMs`（上限同值，超时照旧 ready）。
const int kWarmBufferReadyMs = 3000;

/// 路线1（2026-12-31 龙哥拍板）：预热「静音在播 + 片头 0~0.4s 小回环」，切主不 seek。
///
/// 根因（实测 03:40/04:36，见 docs/ANALYSIS-切集停顿-MDK内核-20261231.md）：
/// MDK 内核「非播放态 → 播放态」每次都要重启一轮管线（唤醒读线程/重填解码器/
/// 音频时钟起振），期间 0.2~0.5s 没有新帧 ⇒ 画面钉在预热解出的 3 帧上。
/// 普通「暂停→播放」也停 228ms；沃TV 切集也一样停 539ms（它靠 0.5~0.7s
/// 整页滑动动画盖住）。
///
/// 开（`--dart-define=WARM_LOOP=1`）：待机实例 `open(play:true)` 全程静音在播，
/// 位置过 400ms 就 seek(0) 回环 ⇒ 待机永远是 playing，切过去零重启；
/// 换主时不 seek（位置≤0.4s，直接续播）。
/// 关（默认）：保持 `kWarmOpenPaused` 的暂停预热形态，一字不改。
const String _kWarmLoopRaw = String.fromEnvironment('WARM_LOOP');
const bool kWarmLoopHead = _kWarmLoopRaw == '1' ||
    _kWarmLoopRaw == 'true' ||
    _kWarmLoopRaw == 'TRUE';

/// T114：平台视图的 key **不带视频尺寸**，尺寸跟容器。
///
/// 开 = key 只用 handle（`mdk.sv.$handle`），平台视图挂在**容器**尺寸上，
/// 视频比例交给内核（`setAspectRatio(keepAspectRatio)`）⇒ contain。
/// **横屏剧放进竖屏框会上下留黑，这是设计如此，不是 bug。**
///
/// 关 = key 回到 `mdk.sv.$handle.${w}x$h` + `Center + AspectRatio(视频比例)`，
/// 逐字回到 T102 形态（视频分辨率一变就重建平台视图）。
///
/// 与 playcore 里同名的 [kMdkViewKeyNoSize] 是镜像（playcore 不能反向 import
/// 本文件），**两个必须同值**。
const bool kMdkViewKeyNoSize = true;

// ── 网盘详情页（2026-12-08，只管展示层）──────────────────────────

/// 网盘详情页：已转存条目短路（关掉 = 每次点击都重走 6 步转存，回到 12-07 行为）。
///
/// 开 = 转存成功的条目记在页面里，再点同一格直接拼 `pan://` 起播，
/// 省掉 `pan.step 1..6` 里复用也要付的 5 次前置 RTT。
const bool kPanFastResumeEnabled = true;

/// 网盘详情页：下一集预取后让播放器池预热（关掉 = 只预取转存 + 4MB 首片）。
///
/// 开 = `_scheduleNextPrefetch` 成功后调 `enqueueNext(pan://…)`，
/// 由 session 既有的 `_warmStandby` 把下一集解到首帧；
/// 关 = 不碰播放器池，保留原来的 4MB 首片预热（与 12-07 行为一致）。
///
/// **2026-12-08 00:16–00:24 曾临时置 false 出过「C1 关池对照包」**
///（`builds/android/djshort-v1.0.81-trace-1208c-offpool.apk`，sha256 `ea467aed…`）；
/// 对照结论见 `docs/MEASURE-剧场网盘第二阶段A实测-20261208.md` §14。
///
/// **2026-12-08 00:29–00:40 再次置 false 出过「C1 双关纯对照包」**
///（`builds/android/djshort-v1.0.81-trace-1208d-dualoff.apk`，sha256 `a3a82af9…`；结论见 §15）。
/// 跑完**首页侧已恢复**（`kPlayerPoolEnabled = true`），本条按 2026-12-08 00:38 的决定
/// **继续维持 `false`**：网盘页不产生 standby，等另行决定是否打开（会直接影响网盘切集命中率）。
/// 恢复成 `true` 即回到 A 阶段形态（网盘页会 `enqueueNext` → standby）。
///
/// **2026-12-09 20:12 打开（= true）**，依据 `docs/MEASURE-A05分因修正-顺换集与回跳-20261209.md`：
/// 同一个包（1.0.95/102）只切 `/testsw?panpool=` 复测，顺序换集（01→02→…→06）：
///   · 池开：5/5 命中热池，`pool.swap.enter ready=true`，点击到换主 **0~1ms**，无重新解码；
///   · 池关：5/5 `src=open`，点击到首帧 **735 / 897 / 941 / 4127 / 5631ms**（中位 941ms）。
/// 前一份「池开无效」的结论是量法错（命中池不打 `firstframe.spans`），已在同一份文档里作废。
/// 已知盲区：只预热 index+1，回跳/跨集仍冷开（0.7~5.6s）。
///
/// 【T56 2026-12-10 实测确认，旧注释写错了】`/testsw?panpool=0` **只能关掉
/// 运行期那半边**（`debugForcePanPoolWarm`）。常量 `kPanPoolWarmEnabled` 已是
/// `true`，而 `panPoolWarm => kPanPoolWarmEnabled || debugForcePanPoolWarm`
/// 是**或**语义 ⇒ 常量 true 时运行期设 false 也没用，`panPoolWarm` 仍为真。
/// 要真关必须把下面的常量改成 `false` 并**重新出包**。
const bool kPanPoolWarmEnabled = true;

/// 网盘详情页：首屏出集后静默预转存第 1 集（**默认关**）。
///
/// 开 = 首次点击也能走快速路径（省 1.8~4s），代价是占网盘配额；
/// 关 = 与 12-07 行为完全一致，等热池命中稳定 ≥ 3/4 再讨论打开。
const bool kPanPreTransferEnabled = false;

// ── 网盘全屏手势（2026-12-08）────────────────────────────────────

/// 网盘播放器**全屏**时，竖滑按「左半屏亮度 / 右半屏音量」解释（**默认开**）。
///
/// 背景：网盘全屏推的是 `PlayerPage(shortDrama: true)` + 非空 `episodeGroups`，
/// 于是 `episodeSwipe` 必然为真 ⇒ 竖滑被短剧那套「上下滑切集」吃掉，
/// 而网盘这条「切集」实际是「pop 回详情页 + 重新转存」。
///
/// 只由网盘两处调用点（`pan_detail_page._openFullscreen`、
/// `pan_transfer_service._play`）打开；短剧/首页/剧场三处调用点**不传**，
/// 走 `VideoPlayerView.sideSwipeOverride` 的默认 false ⇒ 行为逐字节不变。
///
/// 关 = 两处调用点传 false ⇒ 立刻回到今天（竖滑=切集），一行回退。
const bool kPanFsSideSwipe = true;

/// 网盘播放器**全屏**时，选集抽屉里点某集 = **在全屏内换集**（**默认开**）。
///
/// 背景（用户 2026-12-08 真机复现）：全屏页是一层路由，老的
/// `onEpisodeRequest` 回调体是 `Navigator.pop()` + 回详情页 `_pickTile(i)`，
/// 于是「点某一集」的实际表现是**先退出全屏**，再在详情页转存那一集。
///
/// 开 = 宿主（详情页）原地转存，转完用**同一个 `PlaybackSession`** 的
/// `openUrl` 换流，全屏页只同步集号/标题 ⇒ 不退出全屏、不新建会话、不重播。
/// 关 = 回调体逐字回到今天（`pop()` + `_pickTile`），一行回退。
///
/// 只由 `pan_detail_page._openFullscreen` **一处**消费。短剧（首页/剧场）、
/// 离线、播放历史四类调用点从不传 `onEpisodeRequest`，
/// `PlayerPage._playEpisode` 里这条分支对它们是**死代码**（判空即跳过）。
const bool kPanFsEpisodeInline = true;

// ── 安卓音频与影视首屏（2026-12-08 用户实测三问题）──────────────────

/// 进入**网盘搜索页 / 网盘页**时，让正在出声的会话暂停 + 放弃音频焦点（**默认开**）。
///
/// 背景（用户 2026-12-08）：「从首页直接切到网盘搜索界面，后台还有声音」。
/// 这两个页面自己不播任何东西，用户已经把首页那一路看不着了，声音必须停；
/// 退出这两个页面时把音频还给进页前那个 owner（本来是暂停的就不抢着起播）。
///
/// 关 = 一行回退到 12-08 之前（进这两页不管音频）。
/// 实现：`infra/audio_route.dart` 的 `yieldForPage/endPageYield`。
const bool kAudioYieldOnPanOpen = true;

/// 影视源（`cms`）首页首屏减负（**默认开**）。
///
/// 背景（用户 2026-12-08）：「影视源首页第一次进入慢，来回切几次就正常」。
/// 冷缓存下 `_cmsCateList` 要付：13 个子类「多站抢首」（39 并发）+ 4 段
/// **串行**「豆瓣补图 + 采集站封面回填」（每段 3.5s 预算）。其中「综艺」这一档
/// 推荐页根本不展示、分类 tab 又由 `CategoryPage` 自己按 typeId 拉 ——
/// 那 4 个子类抢首 + 一段补图是纯白工。
///
/// 开 = ① 综艺不做抢首/补图（tab 入口保留，点进去照旧）；② 剩下的补图段并行；
///      ③ `cate/list` 结果进程内复用 10 分钟（第二次进不再重拉同一批子类/补图）。
/// 关 = 回到 12-08 之前（4 段串行、13 个子类全抢、每次进都要重拉）。
const bool kCmsLeanFirstPaint = true;

/// 网盘转存：**只存当前要看的这一集**（**默认开**；用户 2026-12-08 裁决「只存当前 1 集」）。
///
/// 背景：`PanTransferService.transferAndPlay` 原来有几处「整包兜底」——
/// 定位不到这一集、单文件转存被拒、403 重取 token 后仍被拒（≤12 个条目时）——
/// 都会把**整个分享**一次转进来。历史上真有 66 / 78 个条目的分享，一次就把
/// 网盘塞满，这是最吃容量的单点。
///
/// 开 = ① 只转「当前这一集」（`preferEntry` → 按 fid/文件名 → 按集号，含子目录一层
///      → 整条分享只有一个视频时就是它）；② 定位不到就按原有错误路径上报失败
///      （详情页自动换源 F2 照旧），**不退化整包**；③ 上述三处整包兜底全部不走。
/// 关 = 逐字回到 12-08 之前（定位不到 / 被拒时整包兜底）。
///
/// 只影响 `pan_transfer_service.dart` 这一条链；红果/黄果/短剧不经过它。
const bool kPanSingleEpisodeOnly = true;

/// 网盘 / 影视源播放器**横屏全屏**左上角显示「剧名 + 第N集」（**默认开**，用户 2026-12-08 要求）。
///
/// 背景：横屏顶栏 `VideoPlayerView._buildTopBar` 原来只有**一个**文字槽
/// （`subtitle` 有就画集数、没有就画剧名）——「剧名 第N集」二选一，切一集
/// 连剧名都被挤掉，用户不知道在播什么。
///
/// 开 = 剧名（可截断，省略号）+ **集数（独立一段，永不截断）**。
/// 关 = 逐字回到单槽形态。
///
/// 只由三处调用点传 `topTitleWithEp` 打开：网盘两处（`pan_detail_page._openFullscreen`、
/// `pan_transfer_service._play`，仅回退分支）+ 影视源一处（`xpg/pages/player_page.dart` 的
/// `VideoPlayerView` 调用）—— **同一个开关，一处定义一处改**，不为影视源新开布尔位。
/// 2026-12-08 搬家后网盘新分支走 xpg 页，顶栏开关由该页页内固定传，
/// 所以网盘两处只剩回退分支在消费它。
/// 短剧 / 离线 / 播放历史不传 ⇒ `VideoPlayerView.topTitleWithEp` 默认 false。
/// 竖屏不重复：竖屏全屏底栏第二行已经是「第12集 · 共46集」。
const bool kPanFsTopTitleWithEp = true;

// ── 网盘播放页换家（2026-12-08）──────────────────────────────────

/// 网盘播放页走**哪一套播放器**（**默认 true = 走影视那套新家**）。
///
/// 背景：三条硬规矩（用户 2026-12-08 定）——① 红果 + 黄果共用 `pages/player_page.dart`；
/// ② 网盘与影视共用另一套；③ 短剧那套与影视/网盘那套必须隔离、互不影响。
/// 网盘原来借住短剧那套（`shortDrama: true`），只能靠 `sideSwipeOverride`
/// 反向让路；现在搬到 `xpg/pages/player_page.dart`（影视那套）。
///
/// 开（true）= 两处 push 点都走 `xpg.PlayerPage`，与影视共用一套；
/// 短剧三处调用点（`feed_page` / `detail_page` / `mine_page` 等）**一行不动**。
/// 关（false）= 两处 push 点逐字回到 12-08 之前那套 `PlayerPage(shortDrama: true, …)`，
/// **一行回退**，连 `kPanFsSideSwipe` / `kPanFsTopTitleWithEp` / 全屏内切集都照旧可用。
///
/// 注意：回退时也要保留 xpg 页里新增的 `onEpisodeRequest` / `fetchRemoteMeta` 字段
/// （影视不传 ⇒ 死代码），它们本身不会影响短剧那套。
///
/// 消费点只有两个：`pages/pan_detail_page.dart` 的 `_openFullscreen`、
/// `data/pan/pan_transfer_service.dart` 的 `_play`。
const bool kPanPlayerViaXpg = true;

// ── 网盘换集：垫片改海报 + 即时反馈（2026-12-08）────────────────────

/// 网盘换集垫片改用**剧照/海报**，不再 `await` 一张 4K 全帧 JPEG（**默认开**）。
///
/// 背景（2026-12-08 用户实测，21 个 4K 切集样本）：点选集 → `_resetPlaybackState`
/// 置 `firstFrame=false` 之前，有一句 `await grabTransitionFrame()` 在抓 4K 全帧，
/// 中位 **3196ms**，占整段换集等待 78%（证据：`player.pad.frame` 与 `durl.enter`
/// 间隔 0~1ms，21/21）。抓帧期间还把 mpv 挤到 `Audio device underrun`。
///
/// 开 = 换集前把**已经在手上**的剧照/海报字节写进会话的 `transitionFrame`
///      （`pan_detail_page._primeTransitionPad`），会话侧那条
///      `transitionFrame != null` 的既有闸门会直接早退 ⇒ 一个字节都不截、0ms；
///      拿不到图就写一张 2×2 全透明 PNG（视觉上=没有垫片，用户接受的黑场），
///      **绝不回退到抓帧**。
/// 关 = 逐字回到改前（换集前 `await grabTransitionFrame()` 抓 4K 全帧）。
///
/// 只由 `pages/pan_detail_page.dart` 消费；短剧（红果/黄果）、影视、离线、
/// 播放历史从不写这个字段，也读不到这个开关。
const bool kPanPosterPadEnabled = true;

/// 网盘点选集后**立刻**给一个轻量忙碌圈（**默认开**）。
///
/// 背景（用户原话）：「按下换集按钮的数秒内是完全没有反应，过一会才会转圈」。
/// 抽屉关掉到新首帧之间界面零变化 ⇒ 用户以为点漏了。光提速不够，必须补即时反馈。
///
/// 开 = `pan_detail_page` 在**任何 await 之前**把 `_epBusy` 置成目标格号，
///      `video_player_view` 在画面正中画一个 34dp 白圈（`IgnorePointer`，不拦手势），
///      观测到「firstFrame 由 false→true」即撤；失败/被丢弃 1.5s 后撤，硬上限 25s。
/// 关 = 不传 `epSwitchBusy` ⇒ 子树不进（与改前一致）。
///
/// 只由网盘两处调用点传（`pan_detail_page` 的小窗 + 全屏 xpg 分支）；
/// 短剧 / 影视 / 离线 / 播放历史不传 ⇒ `VideoPlayerView.epSwitchBusy` 默认 null。
const bool kPanEpTapBusy = true;

/// 诊断开关（2026-12-10，默认**开**，测完应关/删）。
///
/// 现象：网盘详情页点集数格子没有任何反应；仪器包 117 的指针日志证明
/// `down/up` 都到了 Flutter、坐标正好落在格子中心（`ptr down #6 36.7,336.7`），
/// 但格子的 `onTap` 不执行；同一时刻 `/gtree` 里有
/// `Texture 0.0 286.3 1280.0 720.0`（视频原始像素直接当 dp 用，未除 dpr）
/// —— 该盒子从 y≈286 往下盖住整片集数网格。
///
/// 开 = 详情页内联播放器整棵子树包 `IgnorePointer`（只用于确认「吞点击的是它」）。
/// 关 = 恢复原样。
///
/// **2026-12-10 03:05 实测结论：默认改回 false。** 包 `1.0.111/118` 打开它后点 01 格，
/// `pan.tile.tap` 仍然零行 ⇒ 当时 `playing == false`（画面是剧照 + 播放键），
/// 这层压根没挂上，这个假设没被验证到，不能留一个会关掉内联播放手势的开关。
const bool kPanInlineIgnorePointer = false;


// ── 剧场按源分派（2026-12-08 四源阶段 2）────────────────────────────

/// 剧场 tab 是**按源装排行榜**（**默认开** = 四源改造的目标形态）。
///
/// 背景（用户 2026-12-08 定死的口径）：入口名不改、仍叫「剧场」；
/// 红果 / 黄果 / 影视装各自原来的排行榜（红果 9 榜 / 黄果 7 榜 / 影视 4 榜），
/// 网盘装现有 5 频道剧场网格（`theater_page.dart` 原样）。
/// 12-03 那份「现剧场页红果榜单 → 删除入口」的任务书本条**已撤销**，入口恢复。
///
/// 开 = `pages/theater_gate.dart` 按 `SourceStore.current` 分派；
/// 关 = 四个源一律回到 12-03 形态（都是 5 频道容器），排行榜代码保留但不可达。
///
/// 消费点只有 `TheaterGate` 一处（一处定义、一处改）。
const bool kTheaterRankPerSource = true;

// ── 仅测试用开关（2026-12-09）──────────────────────────────────
//
// 这两个开关的存在目的只有一个：把两条**改完但真机一直验不到**的路径验掉。
// **默认必须 false；发布包不得打开。** 打开后行为是「人为制造故障」，不是功能。
// 下面三个 const 是**默认值**，读取方不再直接读它们，读的是本节末尾那组
// 运行期变量（见「运行期覆盖」）。

/// 测试用：把红果 v5 **取流**请求指到一个「只建连不返数据」的黑洞地址。
///
/// 用来验 `hg_v5_client.dart` 的 8 秒**整体**时限（`_overallTimeout`）。
/// 之前验不到的原因：设备没 root、包非 debuggable、`dart:io` 不认系统代理，
/// 没法把请求指到「接了不说话」的地址。
///
/// 开 = `HgV5Client.fetch()` 的 POST 目标改成 [kTestForceStreamBlackholeUrl]（签名照做，只换
///      URL）⇒ 请求悬空 ⇒ 8s 抛 `TimeoutException` ⇒ 走原有
///      `ok:false` / 换源路径。**不重试、不成环**（递归重取那条只在解析成功后才进）。
/// 关（默认）= 逐字走原路径，`url` 仍是签名器返回的官方地址。
///
/// 只影响 **取流** 一条 POST；分集列表 `fetchDetail()` 不碰（否则会先在分集阶段
/// 失败并回落官网 HTML，取流根本走不到，等于验不到目标）。
/// 红果/黄果/影视/网盘其它链路一律不读这个开关。
const bool kTestForceStreamBlackhole = false;

/// 黑洞取流地址：`10.255.255.1` 不在常见子网，正常经默认网关丢弃 ⇒ SYN 悬空
/// ⇒ 8s 整体时限先到，正是要验的场景。
///
/// 若所在网络/AP 对该地址立刻回 RST 或 ICMP unreachable，会变成「秒失败」而不是
/// 「8s 超时」——**改这一行**指向 PC 侧那个黑洞服务的 `ip:port` 即可，不用改代码。
/// 用 https 是为了不踩客户端明文流量策略这条与本次无关的坑。
const String kTestForceStreamBlackholeUrl = 'https://10.255.255.1:81/hole';

/// 测试用：网盘**转存**步骤直接抛错，模拟「转存失败」。
///
/// 用来验全屏页那条 2.6 秒失败提示浮层（`xpg/pages/player_page.dart` 的
/// `_showHint`）。之前造不出场景：调试桥点不动播放页控制按钮（点下去落到视频层）。
///
/// 开 = `PanTransferService.transferAndPlay()` 走到第 5 步
///      （`step('转存到网盘（夸克处理中）', 5, 6)`）之后立即抛 `QuarkException`
///      ⇒ 本方法既有 catch 打 `pan.transfer.err` + toast；
///      ⇒ 宿主 `_fsEpisodeRequest` 拿不到 `_fsSwapUrl` ⇒ 返回 `''`
///      ⇒ 全屏页 `_toast('换集失败，请重试')` ⇒ 浮层出现 2.6s。
/// 关（默认）= 逐字走原路径，那一行 `if` 永不执行。
///
/// 测试注意：全屏点集前先确认这一格**本页还没转存过** —— 命中 `_saved` 时
/// `_tryFastPlay` 会直接起播、根本不转存，开关自然不生效。
const bool kTestForceTransferFail = false;

// ── 运行期覆盖（2026-12-09）────────────────────────────────────
//
// 为什么加：上面三个 const 是编译期常量，装好的包里改不了 —— 上一包
// （sha256 `7b1651cb…`）「8 秒总超时」和「失败提示胶囊」两项都因此判
// 「无法验证」，等于每验一次都要单独出一个包。
//
// 做法：三个 const 保留为**默认值**，读取方改读下面这组运行期变量；
// 它们的初值就是那三个 const（false / 原 URL / false），所以不设置时
// 行为与改前逐字一致。
//
// 三条硬约束（别松）：
//   1. **不落盘**：纯内存变量，进程重启即回到默认关。避免验完忘记关、
//      让下一个包长期带病跑。
//   2. **只能从本机回环改**：唯一写入口是调试桥 `/testsw`，与其它写端点
//      同一道闸（`DebugBridge._ctrlOk` + bind 只听回环），不新开面。
//   3. **打点事件名不动**：`pan.transfer.test.fail` 等保持原名，要观测只加参数。
//
// 复位：`/testsw?reset=1`，或进程重启。

/// 运行期：黑洞取流开关（默认 = [kTestForceStreamBlackhole]）。
bool debugTestForceStreamBlackhole = kTestForceStreamBlackhole;

/// 运行期：黑洞取流地址（默认 = [kTestForceStreamBlackholeUrl]）。
String debugTestForceStreamBlackholeUrl = kTestForceStreamBlackholeUrl;

/// 运行期：强制转存失败开关（默认 = [kTestForceTransferFail]）。
bool debugTestForceTransferFail = kTestForceTransferFail;

/// 运行期：网盘「热池预热」强开（默认 false = 与现网逐字等价）。
/// 2026-12-09（A05 分因）：`kPanPoolWarmEnabled` 是**编译期**常量，**现值 `true`**
/// （2026-12-09 20:12 为 A05 换集提速打开；此前 12-08 曾为躲 C1 关成 `false`，见 A08），
/// 而任务书要的是「同一份代码、同一份内容、池开/池关各 ≥10 轮」的对照臂 ——
/// 编译期常量做不到同包对照（换常量就要换包，包一换网络/缓存条件也变了）。
/// 这里只加一条**或**逻辑：`panPoolWarm` = 常量 || 本条；本条默认 false ⇒ 不改变
/// 常量决定的现网行为（常量现已为 true ⇒ 现网就是「预热开着」）。
bool debugForcePanPoolWarm = false;

/// 网盘预热是否生效（编译期常量 + 运行期强开）。
bool get panPoolWarm => kPanPoolWarmEnabled || debugForcePanPoolWarm;

/// 运行期：mpv `demuxer-lavf-probesize` 覆盖（默认 null = 走原逻辑：
/// 网盘 131072 / 采集站 1000000）。
///
/// 2026-12-09（批C 首帧归因）：4K「第一次点某集」实测 `fetch=90ms` 但 `decode=4529ms`，
/// 要分清这 4.5s 是「读首片找流参数」还是「真解码」。只改这一个字节数就能分开：
/// 调小 = 少读，调大 = 多读。默认 null ⇒ 行为逐字不变。
int? debugProbeSizeOverride;

/// 运行期：mpv `hwdec` 覆盖（默认 null = 走原逻辑 `auto-copy-safe`）。
///
/// 2026-12-09（批C 首帧归因）：4K 冷启 `decode` 实测 1756~3263ms，probesize 已排除，
/// 剩下的大头是解码器模式本身。只换这一个字符串就能量：
///   `mediacodec`      = 零拷贝直出（历史上「等 surface 6.8s 盲等」那一段的来源）
///   `auto-copy-safe`  = 默认（copy-back，不等 surface）
///   `no`              = 纯软解（对照臂，4K 预期更慢）
/// 默认 null ⇒ 与现网逐字一致。
String? debugHwdecOverride;

/// 运行期：强制「收藏列表加载失败」（默认 false）。
///
/// 2026-12-09（A27）：`FavStore.load()` 失败时只 `debugPrint` 一行，界面什么都不说 ——
/// 用户看到的是「收藏空了」。要验「失败时界面确实有提示」，得能稳定制造一次失败，
/// 不能靠拔网。这条开关让 `load()` 走 catch 分支（不清缓存，与真实失败同一路径）。
bool debugForceFavLoadFail = false;

/// 运行期：强制「所有搜索源都失败」（默认 false）。
///
/// 2026-12-09（A11/A16/A43）：验收要求「全源失败时界面显示 N 个来源失败」，
/// 且「一个源都没成」与「真没搜到」两句话必须不同。要验这两句，就得能稳定
/// 造出「全源失败」——拔网会让 UI 卡在别处，不如直接让聚合器里每个源都抛。
bool debugForceSearchAllFail = false;

/// 运行期：让**前 N 次**转存失败（默认 0 = 不干预）。
///
/// 2026-12-09（A06 成功分支）：验收要一条「首条来源被拒、后面那条成了」的样本。
/// 现有的 `debugTestForceTransferFail` 是**每次都失败**，只能造出 `alt.none`；
/// 这个计数器打完 N 次就恢复，正好让 `_tryFallbacks` 的第二条命中并打出
/// `pan.detail.alt.hit tried=1`。
int debugFailTransfersOnce = 0;

/// 把运行期覆盖恢复成编译期默认值（= 全关）。
///
/// 只改内存，不写盘。调试桥 `/testsw?reset=1` 调的就是它。
void resetTestSwitches() {
  debugTestForceStreamBlackhole = kTestForceStreamBlackhole;
  debugTestForceStreamBlackholeUrl = kTestForceStreamBlackholeUrl;
  debugTestForceTransferFail = kTestForceTransferFail;
  debugForcePanPoolWarm = false;
  debugProbeSizeOverride = null;
  debugHwdecOverride = null;
  debugForceFavLoadFail = false;
  debugForceSearchAllFail = false;
  debugFailTransfersOnce = 0;
}
