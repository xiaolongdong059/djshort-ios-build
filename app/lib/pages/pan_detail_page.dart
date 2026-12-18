/// 网盘资源详情页（2026-12-03 建，2026-12-04 按沃TV 逐屏 1:1 重排）。
///
/// ## 形态（对照沃TV 真机截图 `D:/tmp/w6.png` 剧集、`t1_04.png` 电影）
///
/// ```
/// ┌──────────────────────────────┐
/// │       16:9 预览区（静图）      │  ← 返回(44dp 黑底圆) 播放(56dp 空心白圈)
/// ├──────────────────────────────┤     右下全屏
/// │ 八仙!                  🔖     │  ← 片名 28sp w700 + 书签
/// │ 2026·喜剧·动画·奇幻·144分钟 简介>│  ← 元信息 12sp 灰
/// │ 播放            5 个视频  ⇅   │
/// │ ┌──────────────────────────┐ │
/// │ │ 4K DV杜比视界 高码率  31.3G│ │  ← 电影 = 版本列表
/// │ └──────────────────────────┘ │
/// ```
///
/// 剧集则是 6 列连续方格 `01 02 03…`（不是按分享分组各排一套）：
/// 沃TV 一部剧只有一套编号，我们这里把各分享的视频合并后按集号去重排序，
/// 点哪一格就从它所属的那个分享转存那一集。
///
/// ## 两个口径
///
/// · **预览区只能显示静图**（没有预告片源）：图 = 豆瓣 16:9 剧照，
///   点了才转存再播，**不是**沃TV 那种「点一集立刻在预览区播」。
/// · **元信息 / 简介全来自豆瓣条目**（年份、类型、地区、时长、集数、剧情、
///   首播、演职人员），网盘数据里没有这些。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/session/playback_session.dart';
import '../app/license.dart';
import '../app/play_gate.dart';
import '../widgets/activate_dialog.dart';
import '../app/ui_switches.dart';
import '../data/douban/douban_client.dart';
import '../data/pan/pan_account.dart';
import '../data/pan/episode_name.dart';
import '../data/search/pan_title.dart';
import '../data/pan/pan_proxy.dart';
import '../data/pan/pan_transfer_service.dart';
import '../data/pan/quark_client.dart';
import '../data/pan/episode_merge.dart';
// D7：collectShareVideos/CallBudget 已抽到独立文件（debug_bridge 用假 transport 测它）
import '../data/pan/share_collect.dart';
import '../data/pan/starve_pick.dart';
export '../data/pan/share_collect.dart';
import '../data/search/pan_search_sources.dart';
import '../data/search/search_aggregator.dart';
import '../data/net/source_store.dart';
import '../data/pan/pan_vid.dart';
import '../data/store/fav_store.dart';
import '../data/store/history_store.dart';
import '../domain/models/history.dart';
import '../domain/models/vod.dart' show Episode, EpisodeGroup;
import '../infra/audio_route.dart';
import '../infra/trace.dart';
import '../theme/app_theme.dart';
import 'player_page.dart';
// 影视源那套播放页（2026-12-08 网盘搬家目标）。两个类同名 `PlayerPage`，
// 必须用别名，否则编译期歧义。
import '../xpg/pages/player_page.dart' as xpg;
import '../widgets/douban_image.dart';
import '../widgets/video_player_view.dart';
import '../widgets/skin_background.dart';

/// 一个可点条目：某个分享里的某个文件，外加从文件名里解析出来的集号。
class _Pick {
  const _Pick({required this.group, required this.entry, required this.ep});
  final RawShare group;
  final QuarkEntry entry;

  /// 集号（1 基）。解析不出给 0，排序时排在后面。
  final int ep;
}

class PanDetailPage extends StatefulWidget {
  const PanDetailPage({
    super.key,
    required this.result,
    this.fallbacks = const <PanSearchResult>[],
    this.siblings = const <PanSearchResult>[],
    this.expectedEps = 0,
  });

  /// D5（2026-12-07）：卡片那一层算出来的「这部剧多少集」。
  ///
  /// 详情页自己拿不到这个数 —— 实测（兰香如故）：进来时 `_active` 只有一个组，
  /// 标题就是 `兰香如故`，一个字都不带集数（`pan.detail.want eps=0 groups=1`）。
  /// 卡片上那句「47集」是聚合层扫了**整条结果的所有组**才得出的。
  /// 所以由调用方把卡片算好的数传进来，详情页只在拿不到时才自己扫。
  final int expectedEps;

  final PanSearchResult result;

  /// 后面的候选（2026-12-05）。
  ///
  /// 现实：《兰香如故》搜出 133 条，前 12 条点开全是空的（10 条 0 文件、
  /// 2 条「好友已取消了分享」）。用户没有耐心一条条试，所以详情页自己兜底：
  /// 当前这条列不出视频，就按顺序往下试，找到能播的直接换过去。
  /// 由搜索页按「当前下标之后」截取传入，最多 [_maxFallback] 条。
  final List<PanSearchResult> fallbacks;

  /// **同片名的全部结果**（2026-12-05，对齐沃TV「视频源选择」）。
  ///
  /// 沃TV 详情页播放行左侧是 `不二尘 ｜ 夸克 ˅`，点开是 20 个来源的弹层，
  /// 每条带大小和清晰度，随手换。我们原来只有「播放」两个字 ——
  /// 一条挂了整页就死。这里把同片名的分享全传进来做选择列表。
  final List<PanSearchResult> siblings;

  @override
  State<PanDetailPage> createState() => _PanDetailPageState();
}

class _PanDetailPageState extends State<PanDetailPage> {
  static const int _maxGroups = 6;

  /// 自动兜底最多往下试几条（每条一次 token + 一次 detail，约 0.3~0.8 秒）。
  /// 2026-12-05 二次调整：8 → 20。
  ///
  /// 《兰香如故》138 条里前 8 条全是「已失效/已取消」（真机 trace 连续 8 个
  /// 41011/41012），一条都点不开。热剧的分享成片被清理，活的往往在十几条之后，
  /// 只试 8 条等于直接判死刑。
  static const int _maxFallback = 40;

  bool _loading = true;

  /// 当前实际在用的那条结果（自动兜底成功后会换成后面的条目）。
  late PanSearchResult _active;

  /// 自动跳过了几条（>0 时页面顶部给一行小字，不弹窗）。
  int _autoSwitched = 0;


  /// 2026-12-07：被夸克**明确拒绝转存**的分享（`403 41020 转存文件token校验异常`）。
  /// 真机实测这是**分享级**限制：同一账号换一部剧（我的有罪之人）转存秒过，
  /// 「此刻的生活」两条来源全部被拒；夸克手机端也转不了这一条。
  /// 记下来两件事：① 下次同一条分享不再白跑一遍转存；② 兜底时直接跳过它。
  final Set<String> _noSave = <String>{};

  /// 上一轮换源（[_tryFallbacks]）真试过几条别的来源。
  ///
  /// 2026-12-09：真机实测「6 条备选 3.53s 全试完」但提示还是原样，用户不知道
  /// 已经试过别的。这里只用来选文案，不影响任何判定逻辑。
  int _fallbackTried = 0;

  /// 当前这条 + 兜底都试完了，一个视频都没有。
  bool _allEmpty = false;

  /// 转存链在飞。**只做防重入，不上屏**（2026-12-04 龙哥口径：
  /// 点一集到出画面全程不弹窗、不显示任何「转存 / 保存 / 准备中」文案，
  /// 只剩播放器自己的加载圈）。进度全部进 trace（`pan.step`）。
  bool _busy = false;

  /// O1（2026-12-07）：下一集预取的定时器。
  /// 2026-12-08：3s → 800ms（从**真正起播**之后计时）：用户看完首帧常常
  /// 1~2s 就点下一集，3s 的预取根本来不及完成（实测切集仍 4.5s）。
  Timer? _pfTimer;

  /// O5（2026-12-07）：供给不足看门狗（每 5 秒问一次会话的 `starveStreak`）。
  Timer? _starveTimer;

  /// 已经因「带宽不够」降过档的集号（每集只降一次，防止连环跳档）。
  final Set<int> _starveDown = <int>{};

  /// **分享 ID → 文件列表**（null/缺失 = 该分享还没列或列失败）。
  ///
  /// D6（2026-12-07）：原来是「组下标 → 文件列表」，而且每次切换主源都
  /// `_files.clear()` —— 等于只留一条分享的文件，跨分享合并**从来没生效过**。
  /// 《兰香如故》A 分享 10 集、B 分享 47 集，用户只能二选一。
  ///
  /// 改成按 **shareId** 存（不随下标失效），切主源时不再清空：
  /// 探过的分享都留在表里，`_picks` 自然能把 A 的 1-10 和 B 的 11-47 拼起来。
  final Map<String, List<QuarkEntry>> _files = {};

  /// 豆瓣条目（元信息 / 简介面板 / 判断电影还是剧集）。
  DoubanSubject? _sub;

  // ───────── 2026-12-08：换集垫片改海报（`kPanPosterPadEnabled`）─────────
  //
  // 背景（用户实测 21 个 4K 切集样本）：换集前那句 `await grabTransitionFrame()`
  // 抓 4K 全帧 JPEG，中位 **3196ms**，占整段等待 78%，还伴随 `Audio device underrun`。
  // 改法：用页面**已经在显示**的剧照/海报当垫片（用户拍板的改法 1）。
  //
  // 怎么做到不碰会话层：`PlaybackSession.transitionFrame` 本来就是 public 字段，
  // 而 `grabTransitionFrame()` 第一行就有闸门 `if (… || transitionFrame != null) return;`。
  // 换集前把它填上 ⇒ 那句 `await` 当场早退，一个字节都不截、0ms。

  /// 垫片字节（先剧照 16:9，后海报 2:3），页面加载时静默预取。
  Uint8List? _padImg;

  /// 垫片来源标记，只用于打点参数（`player.pad.frame src=still|poster|skip`）。
  String? _padImgSrc;

  bool _padPrefetching = false;

  /// 拿不到图时的「没有垫片」顶位（2×2 全透明 PNG，68 字节）。
  ///
  /// 为什么不用 `null`：`transitionFrame == null` 会让会话去抓 4K 全帧
  /// —— 用户拍板的是「拿不到就跳过垫片（黑场可接受）」，**绝不回退到抓帧**。
  /// 塞一张全透明像素：视觉上就是没有垫片，但同一道闸门照样挡住抓帧。
  static final Uint8List _kNoPadPixel = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAC0lEQVR42mNgQAcAABIAAeRVjecAAAAASUVORK5CYII=');

  // ───────── 2026-12-08：点选集后的即时反馈（`kPanEpTapBusy`）─────────
  //
  // 用户原话：「按下换集按钮的数秒内是完全没有反应，过一会才会转圈」。
  // 值 = 正在等的那一格（仅用于「非 null 即等待中」）；小窗与全屏共用这一个。
  final ValueNotifier<int?> _epBusy = ValueNotifier<int?>(null);
  Timer? _epBusyTimer;

  /// 当前点中的格子（`_picks` 的下标）。
  int? _picked;

  /// 选集正序 / 倒序（播放行右侧那个 ⇅）。
  bool _desc = false;

  /// 已收藏。**真源是 `FavStore`**（2026-12-09 接真），这里只是镜像。
  ///
  /// 改前：纯 `setState`，图标会变实心但一个字节都没落盘，退出页面即丢。
  bool _fav = false;

  /// 收藏写盘在飞时的闸（防连点：add 与 remove 各发一条会互相盖）。
  bool _favBusy = false;

  /// 本次页面会话里**真的起播过**（电影/剧集都算）。
  ///
  /// 退出时只在这之后才写进度：只点开详情页看一眼就退出，不该平白多出一条
  /// 「看过」的记录。
  bool _played = false;

  /// 预览区里就地播放的会话（沃TV `_CinemaInlinePlayer` 同形态）。
  /// 点某一集 → 转存 → 直接把 pan:// 交给它播，**不推全屏页**。
  PlaybackSession? _sess;

  /// 预览区当前那一路的伪地址（全屏键要用它再开一次）。
  String _inlineUrl = '';

  // ───────── P0（2026-12-08，只动展示层）：已转存条目短路 ─────────
  //
  // 现象：同一集第二次点，`transferAndPlay` 虽然命中 `pan.transfer.reuse`，
  // 但仍要先付 5 次前置 RTT（token → detail → ensureDir×2 → collect），
  // 实测切集 4483 / 4575ms（`MEASURE-剧场真机实测-20261207.md` §4.2）。
  // 这里把「转存成功的条目」记在页面里：再次点同一格直接拼 `pan://` 起播。
  //
  // 纪律：
  //   · 不落盘、不跨页面复用（转存后的 fid 只在本次会话里有效）；
  //   · key 用**分享内 fid**（转存前后的 fid 不同，不能用转存后的）；
  //   · `kPanFastResumeEnabled=false` 时一条都不写，行为回到 12-07。
  final Map<String, QuarkEntry> _saved = <String, QuarkEntry>{};

  /// A4（2026-12-08）：这一集**正在被哪条链转存**（key 同 [_saveKey]）。
  ///
  /// 现象（`MEASURE-剧场网盘修复实测-20261208.md` §5.3b）：用户点下一集时，
  /// 预取链已经在转存同一集，点击却又发一条 → 双链并行、无 standby、
  /// `decode=3243ms` + `starve=3`。
  ///
  /// 现在点击先查这张表：在飞就 await 它，绝不再发第二条 `transferAndPlay`。
  /// 完成即摘牌（`whenComplete`），表只存活于「转存中」这一小段。
  /// `kPanFastResumeEnabled=false` 时这张表不参与任何判断（回退口径）。
  final Map<String, Future<void>> _inflight = <String, Future<void>>{};

  /// 转存链在飞时用户又点了一格：记下来，转存完自动补播（原来直接丢弃）。
  int? _pendingTapIdx;

  // ───────── 2026-12-08：全屏内切集（`kPanFsEpisodeInline`）──────────

  /// 推全屏时交给全屏页的那一路会话（用来核对「会话还是不是同一路」）。
  PlaybackSession? _fsSess;

  /// 全屏页正在等哪一格换完（`_picks` 下标）。null = 没有全屏换集在飞。
  int? _fsWantIdx;

  /// 全屏换集的**成功哨兵**：`_swapInline` 真把这一集的流换上去了才写。
  ///
  /// 为什么不能拿 `_inlineUrl` 比对：`_pickTile` 一进来就改 `_picked`，
  /// 失败时 `_inlineUrl` 还是**旧集**那一串，会把旧集的 url 当成新集回给
  /// 全屏页 —— 表现是「画面还在 A 集、标题已经跳到 B 集」。
  String? _fsSwapUrl;

  /// 全屏页那一层路由（由 [_openFullscreen] 创建）。
  ///
  /// 只在「需要把用户送回详情页」时用来确认它还压在栈顶：
  /// 用户已经自己退出全屏了再 `pop()`，会把**详情页**一起弹掉。
  PageRoute<void>? _fsRoute;

  /// `kPanPreTransferEnabled` 的定时器（默认关，代码保留）。
  Timer? _ptTimer;

  PanSearchResult get r => _active;

  @override
  void initState() {
    // 2026-12-07：网盘播放器页一打开就不该还有别的声音在响（首页短剧还在后台播）。
    // 让当前音频 owner 让位（暂停、不自动续播）；真正起播时 `bind()` 还会再兜一次。
    AudioRouteController.instance.silenceOwner('pan.detail.open');
    super.initState();
    _active = widget.result;
    // 2026-12-05：预览区下移后，顶部是一条**浅色留白**，而全局状态栏样式是
    // 「深色背景画白字」（main.dart），白字压在浅色上直接看不见。
    // 这个页面单独改成深色图标，退出时恢复全局口径。
    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.dark,
      statusBarBrightness: Brightness.light,
    ));
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
    // 2026-12-09：书签真状态从 FavStore 读（磁盘已落的那份），并订阅它的版本号。
    // 全屏页那颗书签写的是同一个 FavStore，这里跟着实时同步，不会两边不一致。
    _fav = FavStore.isFaved(_histId);
    FavStore.revision.addListener(_onFavRevision);
    unawaited(_syncFav());
  }

  @override
  void dispose() {
    // 恢复全局（深色背景 + 白图标），否则回到首页状态栏就变黑字了
    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      statusBarBrightness: Brightness.dark,
    ));
    FavStore.revision.removeListener(_onFavRevision);
    _pfTimer?.cancel();
    _ptTimer?.cancel();
    _starveTimer?.cancel();
    _epBusyTimer?.cancel();
    _epBusyTimer = null;
    _epBusy.dispose();
    // 退出页面：**唯一**的进度落盘点（起播那一次在 `_histOnStart`）。
    // 必须在 `_sess.dispose()` 之前读位置 —— 会话一收摊就再也读不到了。
    _histOnExit();
    _sess?.dispose();
    super.dispose();
  }

  // ───────── 2026-12-08：垫片 / 即时反馈的两个小助手 ────────

  /// 静默预取垫片图（剧照 → 海报）。
  ///
  /// 纪律：**不在关键路径上**（`_load` 里 `unawaited` 调用）、失败即放弃、
  /// 换集本身永远不因它变慢或失败（连超时都不会向外抛）。
  Future<void> _prefetchPadImage(DoubanSubject s) async {
    if (!kPanPosterPadEnabled || _padImg != null || _padPrefetching) return;
    _padPrefetching = true;
    try {
      final cands = <(String, String)>[
        if (s.still.trim().isNotEmpty) (s.still, 'still'),
        if (s.poster.trim().isNotEmpty) (s.poster, 'poster'),
      ];
      for (final c in cands) {
        final b = await fetchDoubanBytes(c.$1);
        if (b == null || b.isEmpty) continue;
        _padImg = b;
        _padImgSrc = c.$2;
        trace('player.pad.frame', 'src=${c.$2} bytes=${b.length} prefetch=1');
        return;
      }
      trace('player.pad.frame', 'src=none prefetch=1 n=${cands.length}');
    } finally {
      _padPrefetching = false;
    }
  }

  /// 换集**前**把垫片摆好：同步、**0ms**、不抓帧、不 await 任何 IO。
  ///
  /// 只写会话已有的 public 字段 `transitionFrame`：
  ///   · 有图 → 写剧照/海报字节，画面立刻换成海报（有过渡）；
  ///   · 无图 → 写 2×2 全透明像素（视觉=无垫片/黑场），**同样挡住抓帧**；
  ///   · `kPanPosterPadEnabled=false` → 直接 return，会话走原路（抓 4K 全帧）。
  void _primeTransitionPad(PlaybackSession s) {
    if (!kPanPosterPadEnabled || s.disposed) return;
    final img = _padImg;
    final pad = img ?? _kNoPadPixel;
    s.transitionFrame = pad;
    trace('player.pad.frame',
        'src=${img == null ? 'skip' : (_padImgSrc ?? 'poster')} '
        'bytes=${pad.length}');
  }

  /// 点选集那一刻打上「等待中」标记（**同帧**，在任何 await 之前调）。
  ///
  /// 撤离规则（120ms 轮询一次，不挂在会话上、不新开监听）：
  ///   ① 看到 `firstFrame` 由 false → true ⇒ 新首帧已可见，立即撤；
  ///   ② 一直没进「等首帧」那一段（转存失败 / 点击被丢弃）⇒ `_busy` 收尾
  ///      1.5s 后撤（不能只看 firstFrame：旧集还在播时它一直是 true）；
  ///   ③ 硬上限 25s，防任何一条没盖到的异常路径把圈永久挂在屏幕上。
  void _epBusyMark(int idx) {
    if (!kPanEpTapBusy || !mounted) return;
    _epBusy.value = idx;
    _epBusyTimer?.cancel();
    final sw = Stopwatch()..start();
    var sawWait = false;
    _epBusyTimer = Timer.periodic(const Duration(milliseconds: 120), (t) {
      // 页面已经走了 ⇒ 只收定时器，不碰 notifier（它已随 dispose 释放，写值会断言）。
      if (!mounted) {
        t.cancel();
        return;
      }
      final s = _sess;
      if (s == null || s.disposed) {
        t.cancel();
        _epBusy.value = null;
        return;
      }
      if (!s.firstFrame) sawWait = true;
      if (sawWait && s.firstFrame) {
        t.cancel();
        _epBusy.value = null;
        return;
      }
      if (!sawWait && !_busy && sw.elapsedMilliseconds > 1500) {
        t.cancel();
        _epBusy.value = null;
        return;
      }
      if (sw.elapsedMilliseconds > 25000) {
        t.cancel();
        _epBusy.value = null;
      }
    });
  }

  /// 失败/放弃时立即撤圈（不等轮询）。
  void _epBusyClear() {
    _epBusyTimer?.cancel();
    _epBusyTimer = null;
    if (!mounted) return;
    if (_epBusy.value != null) _epBusy.value = null;
  }

  // ───────── O6（2026-12-07）：换集复用同一个播放器实例 ─────────

  /// 预览区换源/换集入口：**同一个会话换 URL**，而不是 dispose 一个再新建一个。
  ///
  /// 为什么要改：原来每次换集都 `_sess?.dispose()` + `PlaybackSession(url:)`，
  /// 等于把 mpv 实例、surface（texture）、音频会话、看门狗全重建一遍 ——
  /// 换集那一刻用户看到的是「黑一下 + 加载圈」，实测这段 300~800ms（见 `player.new` 日志）。
  /// `openUrl` 是同一实例换流的既有通道（短剧切集、全屏接力都在用），
  /// 复用后只换代理路由和流，surface 不动。
  ///
  /// 失败退路：只要旧会话已经 disposed 或还没起过流（`!hasUrl`），就走原来的新建路径。
  Future<void> _swapInline(String url, String name) async {
    final s = _sess;
    // T133：网盘剧集也带集号（电影=null 放行），低层会话再兜一道。
    final int? gateEp = _isTv ? _picked : null;
    if (s != null && !s.disposed && s.hasUrl) {
      trace('pan.swap.reuse', 'name=$name old=${s.hasUrl}');
      // 2026-12-08：垫片必须在 `openUrl` **之前**填：它里面那句
      // `await grabTransitionFrame()` 一旦发现 `transitionFrame != null` 就早退。
      _primeTransitionPad(s);
      setState(() => _inlineUrl = url);
      // 2026-12-08：这里改成 await —— 快速路径要拿它当「换流中」的闸，
      // 免得用户连点两下时同一会话被两路 openUrl 互相盖（真机踩过）。
      await s.openUrl(url, epIndex: gateEp);
      // 2026-12-09：**换流成功之后**才写记录（点击时、失败了都不写）。
      if (!s.disposed && s.error == null) _histOnStart();
      return;
    }
    _sess?.dispose();
    final ns = PlaybackSession(url: url, epIndex: gateEp);
    // 新会话同样先摆垫片：首帧之前显示海报，而不是会话自己再去抓 4K 帧。
    _primeTransitionPad(ns);
    setState(() {
      _inlineUrl = url;
      _sess = ns;
    });
    trace('pan.detail.inline', name);
    // 新会话拿到 url 就算「开始播这一集」——去重口径见 [_histOnStart]。
    _histOnStart();
  }

  /// 记一笔「第 [idx] 集的流已经换上去了」（全屏换集的成功哨兵）。
  ///
  /// 只在 [idx] 与全屏页要的那一格对得上时写：降档看门狗、详情页自己的
  /// 点击都会走 `_swapInline`，不核对下标会把它们的成功算到全屏头上。
  void _markFsSwap(int idx, String url) {
    if (_fsWantIdx != null && _fsWantIdx == idx) _fsSwapUrl = url;
  }

  // ───────── 2026-12-09：观看记录 / 书签接线（只动本文件）─────────
  //
  // 补三个点：①起播/换集写一条记录；②退出详情把进度写回同一条；③书签真落盘。
  //
  // 纪律（照任务书）：
  //   · 只在**两个时刻**写盘（起播/换集、退出），页面存活期间一律不写；
  //   · id 一律 `panDramaId(剧名)`（**按剧算**，分享编号不参与）：同一部剧换一条
  //     分享也是同一个 id，收藏/记录不会再变成两条（2026-12-09 真机实测缺陷）；
  //     分享编号只当附加信息写进记录（`shareId`），供以后回跳用；
  //   · 假 id 的老记录不迁移；
  //   · `src = 'pan'` 是四源隔离的来源章；
  //   · 打点事件名不改（`pan.detail.fav` 只在后面加参数）。

  /// 记录 id：**按剧算**，分享编号不参与。
  ///
  /// 2026-12-09 修（真机实测）：原来用 `panVidInt(分享编号, 剧名)`，而分享编号
  /// 取「这次搜索命中的第一条」—— 同一部剧两次进来可能不同 ⇒ 收藏变成两条
  /// （`id=759888834` 与 `788275833`，取消只取消新的那条）。
  ///
  /// 现在只吃剧名（先过 `cleanPanTitle` 去掉年份/清晰度/演员这些尾巴），
  /// 换分享、换进程都算同一个 id；代价（同名不同剧会合并）与兜底见
  /// `docs/PLAN-网盘记录按剧算id与换源失败文案-20261209.md`。
  late final int _histId = panDramaId(widget.result.title);

  /// 当前真在用的那条分享的编号 —— **只写进记录，不参与 id**。
  ///
  /// 用 `_active` 而不是进来时命中的第一条：自动换源/手动换线路后它会跟着变，
  /// 记录里要留的应该是「用户看的这一路以后能回跳到哪条分享」。
  String get _curShareId =>
      _active.groups.isEmpty ? '' : _active.groups.first.shareId;

  /// 集号：电视剧 = 选集格下标（0 起，与其它三个源一致）；
  /// 电影页是「版本列表」没有集号概念，统一记 0。
  int get _histEpIndex {
    if (!_isTv) return 0;
    final n = _picks.length;
    final i = _picked ?? 0;
    if (i < 0) return 0;
    return n <= 0 ? i : i.clamp(0, n - 1);
  }

  /// 记录封面：优先豆瓣海报（2:3 竖图，历史卡片是 66×92），其次来源自带图。
  String get _histCover {
    final p = _sub?.poster.trim() ?? '';
    if (p.isNotEmpty) return p;
    final c = widget.result.cover.trim();
    if (c.isNotEmpty) return c;
    return _sub?.still.trim() ?? '';
  }

  /// 写一条网盘观看记录。
  ///
  /// 为什么带 `force`：`HistoryStore.save` 有一道「<3 秒不记」的闸门
  ///（防「点开就退」污染列表）。起播那一刻位置本来就是 0，不显式放行这条
  /// 记录根本写不进去；所以「位置不可信」的两种写入都带 `force: true`。
  /// 闸门本身不改 —— 其它三个源的连续写盘照旧被它挡着。
  Future<void> _writeHist({int posMs = 0, int durMs = 0}) async {
    final name = r.title.trim();
    if (name.isEmpty) return;
    final idx = _histEpIndex;
    final p = posMs < 0 ? 0 : posMs;
    final d = durMs < 0 ? 0 : durMs;
    await HistoryStore.save(
      HistoryItem(
        id: _histId,
        name: name,
        cover: _histCover,
        epIndex: idx,
        epTitle: '第${idx + 1}集',
        source: SourceStore.pan,
        positionMs: p,
        durationMs: d,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
        // 来源章：切源瞬间这条记录也只进网盘自己的桶。
        src: SourceStore.pan,
        // 分享编号：只存不判等，供以后从记录回跳到那条分享。
        shareId: _curShareId,
      ),
      force: p < 3000,
    );
    trace('pan.hist.write', 'id=$_histId ep=${idx + 1} pos=${p}ms dur=${d}ms');
  }

  /// 起播 / 换集成功之后写一条。
  ///
  /// **只在首次写**（任务书允许的口径）：这一集已经有记录就一个字不动。
  /// 因为 `save` 是「整条覆盖」，起播固定写 0 会把上次看到的位置抹成 0 ——
  /// 重进页面看一眼就丢进度，代价不值。换到新的一集时 `find` 自然落空，照常写。
  void _histOnStart() {
    _played = true;
    unawaited(_startHistWrite());
  }

  Future<void> _startHistWrite() async {
    final name = r.title.trim();
    if (name.isEmpty) return;
    final old = await HistoryStore.find(_histId, _histEpIndex, SourceStore.pan,
        name: name);
    if (old != null) return; // 这一集已有记录：不动它（见 [_histOnStart]）
    await _writeHist();
  }

  /// 退出详情：把会话当前位置写回同一条记录。
  ///
  /// 只写这一次（页面存活期间不写盘）。拿不到位置（会话已收/还没出画面）就沿用
  /// 旧记录的位置，不瞎填；连旧记录都没有才写 0（表示「点开过」）。
  void _histOnExit() {
    if (!_played) return; // 只打开详情页看一眼，不产生记录
    final s = _sess;
    var pos = 0;
    var dur = 0;
    if (s != null && !s.disposed) {
      try {
        pos = s.livePosition.inMilliseconds;
      } catch (_) {
        pos = 0;
      }
      try {
        dur = s.durationOut.value.inMilliseconds;
      } catch (_) {
        dur = 0;
      }
    }
    // 必须在 `_sess.dispose()` 之前读位置 —— 会话一收摊就再也读不到了。
    unawaited(_exitHistWrite(pos, dur));
  }

  Future<void> _exitHistWrite(int pos, int dur) async {
    if (pos < 3000) {
      final name = r.title.trim();
      final old = name.isEmpty
          ? null
          : await HistoryStore.find(_histId, _histEpIndex, SourceStore.pan,
              name: name);
      if (old != null) {
        // 位置不可信：只刷新集号/封面/时间，进度原样保留。
        await _writeHist(posMs: old.positionMs, durMs: old.durationMs);
        return;
      }
    }
    await _writeHist(posMs: pos, durMs: dur);
  }

  // ───────── 书签：真收藏（`fav_local_pan`）─────────

  /// 从 `FavStore`（API → `LocalFav` → 磁盘，外层一层内存缓存）拉一次真状态。
  Future<void> _syncFav() async {
    await FavStore.ensureLoaded();
    if (!mounted) return;
    final v = FavStore.isFaved(_histId);
    if (v != _fav) setState(() => _fav = v);
  }

  /// 收藏版本号变了（本页写入，或全屏页那颗书签）→ 图标跟着走。
  void _onFavRevision() {
    if (!mounted) return;
    final v = FavStore.isFaved(_histId);
    if (v != _fav) setState(() => _fav = v);
  }

  /// 点书签：真的 add / remove（`FavStore.toggle` → `LocalFav` → `fav_local_pan`）。
  Future<void> _toggleFav() async {
    if (_favBusy) return;
    _favBusy = true;
    final want = !_fav;
    try {
      final now = await FavStore.toggle(
        id: _histId,
        name: r.title.trim(),
        cover: _histCover,
        // 分享编号：只存不判等（id 按剧名算，换分享也是同一条收藏）。
        shareId: _curShareId,
      );
      if (!mounted) return;
      setState(() => _fav = now);
      // 事件名不变（`pan.detail.fav`），只加参数：id / 目标态。
      trace('pan.detail.fav', '$now id=$_histId want=$want');
    } catch (e) {
      trace('pan.detail.fav.err', '$e');
      if (!mounted) return;
      // 失败时回读真状态：图标不许说谎（原来是本地翻转，掉了也不知道）。
      setState(() => _fav = FavStore.isFaved(_histId));
      _snack('收藏没存上，稍后再点一次');
    } finally {
      _favBusy = false;
    }
  }

  /// `pan://` 串的**唯一**生成处。
  ///
  /// 预取、快速路径、全屏接力全部走这里：只要有一处自己拼，名字/转义一有差
  /// 就会让 `_swapToStandby` 的 `warmUrl != url` 永远成立（红果侧同款坑，
  /// `MEASURE` §4.5 有 trace）。
  String _panUrlOf(QuarkEntry e) =>
      'pan://${e.fid}?q=${Uri.encodeComponent(e.name)}';

  /// 页面级「已转存」表的键：分享 id + **分享内** fid。
  String _saveKey(String shareId, String shareFid) => '$shareId#$shareFid';

  /// 记一笔「这格已经在我们网盘里了」。开关关掉时什么都不写（完整回退）。
  void _rememberSaved(_Pick p, QuarkEntry file) {
    if (!kPanFastResumeEnabled) return;
    _saved[_saveKey(p.group.shareId, p.entry.fid)] = file;
  }

  /// 把「下一集」交给播放器池预热（`_warmStandby` 会把首帧解好）。
  ///
  /// 只在展示层调用既有公开入口 `enqueueNext`，**不改 session**。
  /// 若这一集正好就是当前正在播的那一路，直接跳过（避免预热自己）。
  void _warmNextFor(_Pick next, QuarkEntry file, {int? epIndex}) {
    if (!panPoolWarm || !kPlayerPoolEnabled) return;
    final s = _sess;
    if (s == null || s.disposed) return;
    final url = _panUrlOf(file);
    if (url == s.url) return;
    // T133：被激活门拦住的集不预热；epIndex 由调用方给（电影=null）。
    if (shouldBlockPrefetch(activated: License.activated, epIndex: epIndex)) {
      trace('lic.block.prefetch', 'where=pan.warmNext ep=$epIndex');
      return;
    }
    unawaited(s.enqueueNext(url, epIndex: epIndex));
  }

  /// 转存链刚结束：如果用户在飞的时候又点了一格，补播它。
  void _drainPendingTap() {
    // 回退口径：开关关掉时连「排队补播」也不做，连点仍是旧行为（直接丢弃）。
    if (!kPanFastResumeEnabled) {
      _pendingTapIdx = null;
      return;
    }
    // 全屏换集在飞（2026-12-08）：这次补播会和全屏那一路抢同一个会话
    // （两路 `openUrl` 互相盖），直接丢弃 —— 全屏页自己会补足它的最后意图。
    if (_fsWantIdx != null) {
      _pendingTapIdx = null;
      return;
    }
    final i = _pendingTapIdx;
    if (i == null || !mounted) return;
    _pendingTapIdx = null;
    // 用户点的就是正在起播的这格 → 不必再开一次（会把同一集从头重开）。
    if (i == _picked) return;
    unawaited(Future<void>.delayed(Duration.zero, () {
      if (mounted) unawaited(_pickTile(i));
    }));
  }

  // ───────── O1b（2026-12-07）：把下一集的首片预热进代理缓存 ─────────

  /// 对一个**还没播**的 fid 拉首片 4MB，写进代理的分段缓存。
  ///
  /// 走的是和播放器完全同一条路：`PanProxy.publishFid` 登记路由 → 请求
  /// `127.0.0.1:<proxy>/pan/<id>` 带 `Range: bytes=0-4194303`。代理那边按
  /// `cacheKey`（`quark://fid?q=…`）落盘，用户点下一集时同一个 key 直接命中，
  /// 起播不再等 CDN 首字节。
  ///
  /// 纪律：① 只拉 4MB（不整集，别抢当前播放的带宽）；② 任何失败只记 trace，
  /// 绝不弹窗、绝不影响当前播放；③ 用完就 `close(force:true)`，不留长连接。
  Future<void> _warmFirstSlice(String fid, String name) async {
    final sw = Stopwatch()..start();
    HttpClient? c;
    try {
      // 必须走和播放完全同一条 `pan://` 解析：缓存键是 `quark://fid?q=<名>`，
      // 少传名字就会写成 `q=default`，播放时 key 对不上，白拉（实测过一次）。
      final url = await PanProxy.instance
          .publishFromPseudo('pan://$fid?q=${Uri.encodeComponent(name)}');
      c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      final rq = await c.getUrl(Uri.parse(url));
      rq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${(4 << 20) - 1}');
      final r = await rq.close();
      if (r.statusCode != 200 && r.statusCode != 206) {
        trace('pan.warm.skip', 'fid=$fid st=${r.statusCode}');
        return;
      }
      var got = 0;
      await for (final ch in r) {
        got += ch.length;
      }
      trace('pan.warm.ok', 'fid=$fid bytes=$got +${sw.elapsedMilliseconds}ms');
    } catch (e) {
      trace('pan.warm.err', 'fid=$fid $e');
    } finally {
      c?.close(force: true);
    }
  }

  // ───────── O1（2026-12-07）：静默预取下一集 ─────────


  /// 起播之后在后台把「下一集」先转存好（只转存、不播）。
  ///
  /// 为什么值：本页点一集要走 6 步（准备→读分享→建目录→查已转存→转存→定位），
  /// 本轮真机实测 `pan.detail.tap → pan.transfer.ok` = **4.12s**；而同一集第二次
  /// 点（文件已在网盘里）走 `pan.transfer.reuse`，只要几百毫秒。
  /// 所以「提前把下一集转进去」等于把用户真正要等的那 4 秒挪到他在看剧的时候。
  ///
  /// 三条纪律（都是真机踩过的）：
  ///   ① 用 `quiet:true` 走独立锁 —— 用户点下一集时预取立刻让路，不能出现「点了没反应」；
  ///   ② 只预取**紧邻的下一集**，且同一时刻只允许一条在飞；
  ///   ③ 这条分享被夸克拒过（[_noSave]）就不再预取，否则每集都会白撞一次 41020。
  void _scheduleNextPrefetch(int idx) {
    _pfTimer?.cancel();
    final picks0 = _picks;
    if (idx + 1 >= picks0.length) return;
    // 用「这一集的分享 id + 分享内 fid」锁定目标，而不是只记下标：
    // `_upgrade`/`_deepen` 可能在后台往 `_files` 里补集，`_picks` 的下标会变。
    final target0 = picks0[idx + 1];
    final targetKey = _saveKey(target0.group.shareId, target0.entry.fid);
    final g0 = target0.group;
    if (_noSave.contains(g0.shareId)) {
      trace('pan.prefetch.ep.skip', 'share=${g0.shareId} 已被拒过');
      return;
    }
    // 2026-12-08：3s → 800ms，且从**实际起播之后**算（调用点都在 `_swapInline` 之后）。
    // 先等这么久是为了别和当前集的首帧/音频初始化抢带宽。
    // 回退口径：两个新开关都关掉时，定时器回到原来的 3s（与 12-07 完全一致）。
    final delay = (kPanFastResumeEnabled || panPoolWarm)
        ? const Duration(milliseconds: 800)
        : const Duration(seconds: 3);
    _pfTimer = Timer(delay, () async {
      if (!mounted) return;
      final picks = _picks;
      _Pick? next;
      var i = -1;
      for (var k = 0; k < picks.length; k++) {
        final q = picks[k];
        if (_saveKey(q.group.shareId, q.entry.fid) == targetKey) {
          next = q;
          i = k;
          break;
        }
      }
      // 后台合并把这一集挤掉了（或已经不在 `_picks` 里）→ 这轮不预取。
      if (next == null || i < 0) return;
      // 先落成非空局部：闭包（insteadOfPlay）里要用，提升不会跨闭包生效。
      final _Pick nextPick = next;
      final g = nextPick.group;
      if (_noSave.contains(g.shareId)) return;

      final key = targetKey;
      final have = _saved[key];
      if (have != null) {
        // 这一集已经转过了（上一轮的预取/首播）—— 别再打一次夸克。
        _warmNextFor(nextPick, have, epIndex: _isTv ? i : null);
        trace('pan.prefetch.ep.ok',
            'idx=$i reuse=1 name=${have.name}');
        return;
      }

      // A4（2026-12-08）：转存本体抽成可 await 的 Future 并登记。
      // 这样「点击」能看见它、等它 —— 同一 fid 永远只有一条转存链。
      final fut = _prefetchTransfer(nextPick, i);
      _inflight[key] = fut;
      unawaited(fut.whenComplete(() {
        // 只摘自己的牌：万一这期间又登记了新链，别把新的删掉。
        if (identical(_inflight[key], fut)) _inflight.remove(key);
      }));
    });
  }

  /// A4（2026-12-08）：预取链本体 —— 原 Timer 回调里的 try/catch 原样搬出来，
  /// 只是多了「返回 Future」这一个能力，打点与顺序都没变。
  Future<void> _prefetchTransfer(_Pick nextPick, int i) async {
    if (!mounted) return;
    final g = nextPick.group;
    trace('pan.prefetch.ep.start',
        'idx=$i name=${nextPick.entry.name} share=${g.shareId}');
    try {
      await PanTransferService.instance.transferAndPlay(
        context,
        share: g,
        ep: 1,
        preferEntry: nextPick.entry,
        preferName: nextPick.entry.name,
        quiet: true,
        insteadOfPlay: (title, file) {
          _rememberSaved(nextPick, file);
          // P0（2026-12-08）：转存完 → 让播放器池把这一集预热到首帧。
          // 用户点下去时 `openUrl` 命中 standby，出现 `pool.swap.done`。
          _warmNextFor(nextPick, file, epIndex: _isTv ? i : null);
          trace('pan.prefetch.ep.ok',
              'idx=$i fid=${file.fid} size=${file.size} name=${file.name} '
              'warm=${panPoolWarm && kPlayerPoolEnabled ? 1 : 0}');
          // 池 warm 会把首片自己读进代理缓存；两条同时跑会抢同一条 CDN 连接，
          // 所以只在池关闭时保留 4MB 预热（回退路径与原行为一致）。
          if (!panPoolWarm || !kPlayerPoolEnabled) {
            unawaited(_warmFirstSlice(file.fid, file.name));
          }
        },
      );
    } catch (e) {
      // 预取被夸克拒（41020）⇒ 把这条分享记进 `_noSave`，否则后面每一集
      // 都会白撞一次「token校验异常」，白白多打三四次接口。
      final msg = '$e';
      if (msg.contains('41020') ||
          msg.contains('token校验异常') ||
          msg.contains('不让单集转存')) {
        _noSave.add(g.shareId);
        trace('pan.prefetch.ep.nosave', 'share=${g.shareId}');
      }
      trace('pan.prefetch.ep.fail', '$e');
    }
  }

  /// `kPanPreTransferEnabled`（默认 **关**）：首屏出集后静默把第 1 集转存好。
  ///
  /// 开 = 首次点击也能走快速路径（省 1.8~4s），代价是占网盘配额；
  /// 默认关是 2026-12-08 的拍板：先看热池命中，再讨论要不要开。
  /// 关着时本函数在第一个 `if` 就 return，与 12-07 行为完全一致。
  void _maybePreTransferFirst() {
    if (!kPanPreTransferEnabled) return;
    if (!mounted || _inlineUrl.isNotEmpty) return;
    final picks = _picks;
    if (picks.isEmpty) return;
    final first = picks.first;
    final key = _saveKey(first.group.shareId, first.entry.fid);
    if (_saved.containsKey(key)) return;
    _ptTimer?.cancel();
    _ptTimer = Timer(const Duration(milliseconds: 1200), () async {
      if (!mounted || _inlineUrl.isNotEmpty) return;
      final cur = _picks;
      if (cur.isEmpty) return;
      final p0 = cur.first;
      // A4（2026-12-08）：首集预转存同样登记，保持「同一 fid 单一入口」不变式。
      final key0 = _saveKey(p0.group.shareId, p0.entry.fid);
      final fut = _preTransferFirst(p0);
      _inflight[key0] = fut;
      unawaited(fut.whenComplete(() {
        if (identical(_inflight[key0], fut)) _inflight.remove(key0);
      }));
    });
  }

  /// A4（2026-12-08）：首集预转存本体（默认关，开关打开才执行到这里）。
  Future<void> _preTransferFirst(_Pick p0) async {
    if (!mounted) return;
    trace('pan.prefetch.ep.start',
        'idx=0 pre=1 name=${p0.entry.name} share=${p0.group.shareId}');
    try {
      await PanTransferService.instance.transferAndPlay(
        context,
        share: p0.group,
        ep: 1,
        preferEntry: p0.entry,
        preferName: p0.entry.name,
        quiet: true,
        insteadOfPlay: (title, file) {
          _rememberSaved(p0, file);
          trace('pan.prefetch.ep.ok',
              'idx=0 pre=1 fid=${file.fid} size=${file.size} name=${file.name}');
        },
      );
    } catch (e) {
      trace('pan.prefetch.ep.fail', 'pre=1 $e');
    }
  }

  // ───────── O5（2026-12-07）：带宽不够就换小一档的文件 ─────────

  /// 每 5 秒问一次会话：连续 3 拍 `speed < bitrate`（D12 的判定）就算供给不足。
  ///
  /// 为什么不在会话里直接降：网盘的「清晰度」是**不同的文件**，会话手上只有一个
  /// fid，它没法凭空换文件；本页手里有全部候选，才是该做这件事的地方。
  void _armStarveWatch(int idx) {
    _starveTimer?.cancel();
    _starveTimer = Timer.periodic(const Duration(seconds: 5), (t) {
      final s = _sess;
      if (!mounted || s == null || s.disposed) {
        t.cancel();
        return;
      }
      if (s.starveStreak < 3) return;
      t.cancel();
      _onStarveDown(idx);
    });
  }

  /// 找同一集里「明显更小」的那一份（取其中最大的 = 只降一档，不跳到 360P）。
  void _onStarveDown(int idx) {
    final picks = _picks;
    if (idx < 0 || idx >= picks.length) return;
    final cur = picks[idx];
    final ep = cur.ep;
    // 电影页（`!_isTv`）= 版本列表，没有集号概念：72.5G 的原盘 REMUX 卡起来，
    // 换 10.6G 的「4K高码」才是正解。候选直接从本页 `_picks`（= 版本列表）里挑。
    //
    // 注意不能只靠 `ep == 0` 判断：版本名常以数字开头（`4K高码60帧.mkv` →
    // `_epOf` 给 4），真机就因此误走了「同集号」分支，换到了另一个片子的
    // `4K高码.mp4`（10833MB，1126x1490 竖屏）。所以判据用页面自己的 `_isTv`。
    final bool movie = !_isTv || ep <= 0;
    if (_starveDown.contains(movie ? -1 : ep)) return;
    final curSize = cur.entry.size;
    // 候选挑选交给纯函数 `pickDowngrade`（`data/pan/starve_pick.dart`）：
    // 规则 = 只在同一条分享内换档、低于当前 80% 才算换档、取其中最大的一份。
    // 抽出去的原因见那个文件头注释（跨分享曾换到另一部片）。
    final all = <PickItem>[];
    final byFid = <String, QuarkEntry>{};
    for (var i = 0; i < r.groups.length && i < _maxGroups; i++) {
      final g = r.groups[i];
      final list = _files[g.shareId];
      if (list == null) continue;
      for (final e in list) {
        byFid[e.fid] = e;
        all.add(PickItem(
          fid: e.fid,
          name: e.name,
          size: e.size,
          share: g.shareId,
          ep: _epOf(e.name),
        ));
      }
    }
    final curItem = PickItem(
      fid: cur.entry.fid,
      name: cur.entry.name,
      size: curSize,
      share: cur.group.shareId,
      ep: ep,
    );
    final hit = pickDowngrade(all: all, cur: curItem, isTv: !movie);
    final hitEntry = hit == null ? null : byFid[hit.fid];
    final best = hitEntry == null
        ? null
        : _Pick(group: cur.group, entry: hitEntry, ep: ep);
    if (best == null) {
      trace('pan.starve.down.skip',
          'ep=$ep size=$curSize 这一集没有更小的候选');
      // O5c（2026-12-07）：没有更小的档位可换 ⇒ **重取直链、从当前位置重开**。
      //
      // 为什么要有这一步：夸克 CDN 慢的时候，同一条直链上的 TCP 已经半死，
      // 会话侧重开同一个 URL 是没用的（`_recoverTick` 只会 pause→play）。
      // 重新 `publishFromPseudo` 会拿到**新的签名直链**（新 host/新节点），
      // 等于换一条 CDN 连接；`startAt` 保住用户看到的位置。
      // 只在「这一集确实没有更小档」时走，避免和降档互相打架。
      final pos = _sess?.positionOut.value;
      if (pos != null && pos.inSeconds > 2) {
        trace('pan.starve.relink',
            'ep=$ep pos=${pos.inSeconds}s 换直链重开');
        unawaited(_sess?.openUrl(_inlineUrl,
                startAt: pos, epIndex: _isTv ? idx : null) ??
            Future<void>.value());
        // 90s 后再挂一次看门狗：最多一分钟量级的重试节奏，不会打成风暴。
        Future<void>.delayed(const Duration(seconds: 90), () {
          if (mounted) _armStarveWatch(idx);
        });
      }
      return;
    }
    _starveDown.add(movie ? -1 : ep);
    trace('pan.starve.down',
        'ep=$ep movie=${movie ? 1 : 0} ${cur.entry.name}(${curSize ~/ 1048576}MB) → '
        '${best.entry.name}(${best.entry.size ~/ 1048576}MB)');
    // 电影没有「第几格」的概念，`_picked` 指向版本行号即可（UI 只用来高亮）。
    if (!movie) setState(() => _picked = idx);
    _playInline(best, idx);
  }

  Future<void> _load() async {
    // D7（2026-12-07）计时起点：用来量「首屏要多久出多少集」。
    final paintT0 = DateTime.now();
    // 豆瓣条目与「列文件」并行，谁先到都不挡对方。
    // 豆瓣一律查**进页面时那条**的片名：兜底换的是分享，不是剧。
    final subFut = DoubanClient.subjectOf(widget.result.title);
    final cookie = await PanAccount.instance.cookie();
    if (cookie.isNotEmpty) {
      final c = QuarkClient(cookie);
      // 2026-12-05 修「选集 26 变 10」：原来「第一条能列出文件就用」，
      // 于是同一部剧不同分享的**集数差**被直接吃掉了 —— 搜「两京十五日」，
      // 78 文件那条（26 集）和 10 文件那条（10 集）谁先被兜底到就显示谁。
      // 现在：先探当前这条，集数不够（< 豆瓣 70%）就继续往下试，
      // **在最多 3 条里选视频数最多的那条**。
      // 2026-12-05 提速：豆瓣从 6 秒砍到 1.2 秒。
      //
      // 原来这里 `await subFut.timeout(6s)` —— 豆瓣慢的时候（限流 403，
      // 见 DoubanClient 的滑动窗口），**首屏白等满 6 秒**才出集数。
      // 而 wantEps 只影响两件事：`enough`（够多少集就不升级）和 `cap`
      //（每条最多收几个）。这两件都不是「必须等到」的 —— 拿不到就用默认值，
      // 1.2 秒换一次可能不准的集数预期，值。
      // 2026-12-05 提速：这一句原来也在等豆瓣（最多 1.2 秒），现在**直接不等**。
      //
      // wantEps 只决定两件事：
      //   ① `enough` —— 够多少集就不用再升级（用 20 兜底，够用）；
      //   ② `cap` —— 每条最多收几个视频（改成 0 = 不收上限，一次请求就全返回）。
      // 所以它不值得阻塞首屏。豆瓣真回来了由下面的 fire-and-forget 补元数据。
      // D5（2026-12-07）：**集数按剧的真实集数算，不再用固定 20 兜底。**
      //
      // 原来 `wantEps=0 / enough=20`：不管这部剧是 47 集还是 12 集，
      // 只要首条探到不足 20 集就触发 `_upgrade` 去翻更多分享。
      // 12 集的短剧因此永远「升级不完」—— 每轮翻 20+ 条分享做无用功，
      // 详情页迟迟定不下来。反过来 47 集的长剧 `enough=20` 又太早收手。
      //
      // 现在从标题里抠真实集数（`全47集` / `更新至26集` / `12集`）：
      //   expectedEps > 0 ⇒ enough = min(expectedEps, 60)   ← 够了就不再翻
      //   else            ⇒ enough = max(24, 首条×0.9)      ← 没集数时按首条估
      final wantEps = widget.expectedEps > 0
          ? widget.expectedEps
          : expectedEpsOf(_active);
      trace('pan.detail.want',
          'eps=$wantEps card=${widget.expectedEps} groups=${_active.groups.length} '
          't0="${_active.groups.isEmpty ? _active.title : _active.groups.first.title}"');
      // cap 跟随预期集数，但不超过 60（cap 越大首屏越慢，§D5 注释里的实测）。
      final cap = wantEps > 24 ? (wantEps > 60 ? 60 : wantEps) : 24;

      // 2026-12-05 提速：cap 试过 0 / 60，**都会让首屏变慢**。
      // 实测（同一部剧、同一条分享）：
      //   cap=24 → 首屏 1.9s（其中豆瓣占 1.2s，探活实际 ~0.7s）
      //   cap=60 → 首屏 4.6~5.4s
      //   cap=0  → 首屏 11.6s
      // 原因：`collectShareVideos` 是「逐层展开子目录」的，cap 越大就要多钻
      // 几层、多发几个 `shareDetail`。而 47 集那种「根 → 1 个文件夹 → 47 集」
      // 的分享本来一次请求就全收，cap=24 也够（循环内不检查 stopAt）。
      // 所以回到 24，速度优先；深层目录的分享靠后台 `_upgrade` 慢慢补。
      // （D5：`cap` 已在上面按 `wantEps` 算好，这里不再重复定义。）

      // 2026-12-05 二次调整（龙哥）：**先上屏，后台再升级**。
      //
      // 上一版是"探 3 条挑最多的"，正确但要多等 8~10 秒。现在：
      // ① 当前这条能出文件就立刻显示（哪怕只有 10 集），马上能点；
      // ② 后台继续探，找到集数更多的就静默替换（不打断播放）。
      final first = await _probe(c, _active, stopAt: cap);
      // D5：`enough` 依赖首条实际集数，所以放在 `first` 之后算。
      final enough = wantEps > 0
          ? (wantEps > 60 ? 60 : wantEps)
          : ((first?.$1.length ?? 0) * 9 ~/ 10 > 24
              ? (first!.$1.length * 9 ~/ 10)
              : 24);
      if (first != null) {
        if (!mounted) return;
        setState(() {
          // D6：不再清空 —— 之前探过的分享留着，`_picks` 才能跨分享拼集。
          _files[_active.groups[first.$2].shareId] = first.$1;
          _loading = false;
        });
        _traceMerged();
        trace('pan.detail.first',
            'n=${first.$1.length} want=$wantEps enough=$enough '
            'paint=${DateTime.now().difference(paintT0).inMilliseconds}ms');
        if (first.$1.length < enough) {
          // D7：先在同一条分享里往下展开（多目录分享被 24 截断的情形），
          // 再交给 _upgrade 去翻别的分享。
          unawaited(_deepen(c, _active, _active.groups[first.$2].shareId));
          unawaited(_upgrade(c, first, enough, cap));
        }
      } else {
        // 当前条是空壳 → 必须同步找到一条能出文件的，不能让用户看空页。
        (List<QuarkEntry>, int)? found;
        var foundActive = _active;
        var tried = 0;
        for (var i = 0;
            i < widget.fallbacks.length && i < _maxFallback;
            i++) {
          tried++;
          final cand = widget.fallbacks[i];
          final got = await _probe(c, cand, stopAt: cap);
          if (got == null) continue;
          found = got;
          foundActive = cand;
          break;
        }
        if (found != null) {
          if (!mounted) return;
          setState(() {
            _active = foundActive;
            // D6：同上，不清空；按 shareId 记。
            _files[foundActive.groups[found!.$2].shareId] = found.$1;
            _autoSwitched = tried;
            _loading = false;
          });
          _traceMerged();
          trace('pan.detail.fallback',
              'skip=${tried - 1} n=${found.$1.length} want=$wantEps');
          if (found.$1.length < enough) {
            // D7：同上，先在同一条分享里往下展开。
            unawaited(_deepen(
                c, foundActive, foundActive.groups[found.$2].shareId));
            unawaited(
                _upgrade(c, found, enough, cap, startAt: tried));
          }
        } else {
          trace('pan.detail.allEmpty', 'tried=$tried');
          if (mounted) {
            setState(() {
              _allEmpty = true;
              _loading = false;
            });
          }
        }
      }
    }
    // 2026-12-05 提速（关键）：豆瓣**不再阻塞首屏**。
    //
    // 原来这里又 `await subFut` 了一次 —— 前面虽然写了 1.2 秒超时，
    // 但这一句会把完整的豆瓣响应再等一遍（限流时 403 重试，能拖到几秒）。
    // 真机实测：点卡片到出集数 1.9 秒，一大半耗在这。
    // 豆瓣只用来补「2026·真人秀」这行元数据，晚到就晚到。
    unawaited(subFut.then((s) {
      if (!mounted || s == null) return;
      setState(() => _sub = s);
      // 2026-12-08：垫片图静默预取（剧照→海报）。换集时才有东西可摆，
      // 这里不 await、失败即放弃 —— 换集本身永不因它变慢。
      unawaited(_prefetchPadImage(s));
    }));
    if (mounted && _loading) setState(() => _loading = false);
    // 第二阶段可选项（默认关，见 `kPanPreTransferEnabled`）：
    // 首屏出集后静默把第 1 集转存好，首次点击即可走快速路径。
    _maybePreTransferFirst();
  }

  /// 后台升级（2026-12-05）：当前显示的分享集数不够，就继续往下试，
  /// 找到更多的**静默替换**。
  ///
  /// 三条纪律：
  /// 1. 已经在播（`_inlineUrl` 非空）→ 立刻放弃，不打断用户；
  /// 2. 最多再试 2 条，别无限探；
  /// 3. 只在「更多」时替换，同数量不动（避免列表跳动）。
  Future<void> _upgrade(QuarkClient c, (List<QuarkEntry>, int) cur,
      int enough, int cap,
      {int startAt = 0}) async {
    var best = cur;
    var bestActive = _active;
    var tried = startAt;
    // 2026-12-05 三次修（真机「兰香如故只有 10 集」）：2 → 8 → 20 → 不限。
    //
    // 现场链条：卡片化后一个「4K」档能聚 **44 条**候选，而搜索页探活只探
    // 前 24 条（`_kProbeMax`）—— 这一档的候选排在第 156 位之后，`_aliveN`
    // 全是 0，排序退化成原序，47 集那条照样在后面。
    // 靠「重排」救不了没被探过的候选，只能让升级真的往下试到底。
    // `want=47 → enough=33`，试到 33 集就 return，所以不会真跑满 44 条。
    final limit = startAt + 100;
    for (var i = startAt;
        i < widget.fallbacks.length && i < _maxFallback && tried < limit;
        i++) {
      tried++;
      final cand = widget.fallbacks[i];
      final got = await _probe(c, cand, stopAt: cap);
      if (got == null) continue;
      if (got.$1.length <= best.$1.length) continue;
      if (!mounted) return;
      if (_inlineUrl.isNotEmpty) {
        trace('pan.detail.upgrade.skip', 'playing');
        return;
      }
      best = got;
      bestActive = cand;
      setState(() {
        _active = bestActive;
        // D6：不清空，按 shareId 累积。
        _files[bestActive.groups[best.$2].shareId] = best.$1;
        _autoSwitched = tried;
      });
      _traceMerged();
      trace('pan.detail.upgrade',
          'n=${best.$1.length} want=$enough tried=$tried');
      if (best.$1.length >= enough) return;
    }
  }

  /// 探测一条结果：返回（视频列表, 命中的组下标），一条视频都没有给 null。
  ///
  /// 逻辑在顶层 [probeShare]（弹层也要用，不能锁在 State 里）。
  /// D7（2026-12-07）：**首屏先给 24 集，后台把同一条分享继续展开到底。**
  ///
  /// 原来 `cap=24` 是**硬截断**：`collectShareVideos(stopAt: 24)` 一收满 24 个视频就 return，
  /// 多目录分享（剧名/清晰度/集 三层，每层一个目录）因此永远只出前 24 集，
  /// 用户以为「这剧只有 24 集」。
  ///
  /// 现在 `cap` 的语义改成 **firstPaint**：首屏仍用 24 集抢时间，
  /// 拿到首屏后立刻起这一轮「无上限」的补齐（`stopAt: 0`），补到多少算多少，
  /// 补完 `setState` 增量上屏。预算仍是每轮 48 次 `shareDetail`（不会一次打满）。
  Future<void> _deepen(QuarkClient c, PanSearchResult res, String shareId) async {
    final before = _files[shareId]?.length ?? 0;
    final t0 = DateTime.now();
    try {
      final full = await _probe(c, res, stopAt: 0);
      if (!mounted || full == null) return;
      final list = full.$1;
      if (list.length <= before) {
        trace('pan.detail.deepen',
            'share=$shareId $before → ${list.length} (no gain) '
            'ms=${DateTime.now().difference(t0).inMilliseconds}');
        return;
      }
      setState(() {
        _files[shareId] = list;
      });
      _traceMerged();
      trace('pan.detail.deepen',
          'share=$shareId $before → ${list.length} '
          'ms=${DateTime.now().difference(t0).inMilliseconds}');
    } catch (e) {
      trace('pan.detail.deepen.err', 'share=$shareId $e');
    }
  }

  Future<(List<QuarkEntry>, int)?> _probe(
          QuarkClient c, PanSearchResult res, {int stopAt = 0}) =>
      probeShare(c, res, stopAt: stopAt);

  /// D6（2026-12-07）：把当前已探到的所有分享并一遍，打一条 `pan.detail.merged`。
  ///
  /// 这条打点是 D6 的判据之一（PLAN：「`pan.detail.merged` 打点可见」）。
  /// 只做统计与缺口提示，不改 UI —— UI 走 `_picks`（同一份 shareId 表）。
  void _traceMerged() {
    final sources = <ShareFiles>[];
    // D6/D7 修正（2026-12-07）：遍历 `_files` 本身，而不是 `r.groups`。
    // 按 `r.groups` 遍历时，一旦 `_active` 被 `_upgrade` 换成另一条结果，
    // 之前那条分享就不在 `groups` 里了 —— 打点永远 `shares=1`，
    // 跨分享合并到底有没有发生根本看不出来（实测就是这么被误导的）。
    _files.forEach((shareId, list) {
      if (list.isNotEmpty) {
        sources.add(ShareFiles(shareId: shareId, files: list));
      }
    });
    if (sources.isEmpty) return;
    final merged = mergeEpisodes(sources);
    trace(
        'pan.detail.merged',
        '${mergeSummary(merged, expectedEps: widget.expectedEps)} '
        'shares=${sources.length}');
  }

  // ───────────────────────── 数据整理 ─────────────────────────

  /// 是否按「剧集」排：豆瓣说 tv / 有集数；豆瓣没条目时看文件名像不像分集。
  bool get _isTv {
    final s = _sub;
    if (s != null) return s.isTv;
    final eps = <int>{};
    for (final list in _files.values) {
      for (final e in list) {
        final n = _epOf(e.name);
        if (n > 0) eps.add(n);
      }
    }
    return eps.length > 3;
  }

  /// 合并所有分享里的视频（沃TV 一部剧只有一套编号）。
  List<_Pick> get _picks {
    final raw = <_Pick>[];
    for (var i = 0; i < r.groups.length && i < _maxGroups; i++) {
      final list = _files[r.groups[i].shareId];
      if (list == null || list.isEmpty) continue;
      for (final e in list) {
        raw.add(_Pick(group: r.groups[i], entry: e, ep: _epOf(e.name)));
      }
    }
    if (_isTv) {
      raw.sort((a, b) {
        final x = a.ep == 0 ? 9999 : a.ep;
        final y = b.ep == 0 ? 9999 : b.ep;
        if (x != y) return x - y;
        return a.entry.name.compareTo(b.entry.name);
      });
      // 同一集在多个分享里都有 → 只留第一个（组顺序即优先级）。
      final seen = <int>{};
      final out = <_Pick>[];
      for (final p in raw) {
        if (p.ep > 0) {
          if (!seen.add(p.ep)) continue;
        }
        out.add(p);
      }
      return _desc ? out.reversed.toList() : out;
    }
    // 电影：版本列表，大的在前（沃TV 也是码率高的在上）。
    raw.sort((a, b) => b.entry.size.compareTo(a.entry.size));
    return _desc ? raw.reversed.toList() : raw;
  }

  /// 从文件名抠集号：`E24.mp4` / `第03集.mp4` / `19.mkv` / `S01E05.mp4`。
  /// 抠不出给 0（不瞎猜）。
  static int _epOf(String name) {
    final n = name.toLowerCase();
    var m = RegExp(r'e(?:p)?(\d{1,3})(?!\d)').firstMatch(n);
    if (m != null) return int.tryParse(m.group(1)!) ?? 0;
    m = RegExp(r'第\s*(\d{1,3})\s*[集话期]').firstMatch(name);
    if (m != null) return int.tryParse(m.group(1)!) ?? 0;
    m = RegExp(r'^(\d{1,3})(?!\d)').firstMatch(n);
    if (m != null) return int.tryParse(m.group(1)!) ?? 0;
    return 0;
  }

  // ───────────────────────── 动作 ─────────────────────────

  /// 打开「视频源选择」弹层（2026-12-05，对齐沃TV `不二尘 ｜ 夸克 ˅`）。
  void _openSourceSheet() {
    if (widget.siblings.length <= 1) return;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => _SourceSheet(
        siblings: widget.siblings,
        current: _active,
        onPick: (x) {
          Navigator.of(ctx).pop();
          _switchTo(x);
        },
      ),
    );
  }

  /// 切到另一条来源：清掉旧文件表 / 播放会话，按新来源重新加载。
  void _switchTo(PanSearchResult x) {
    trace('pan.detail.switch', 'to=${x.source} ${x.groups.isEmpty ? '' : x.groups.first.shareId}');
    _pfTimer?.cancel();
    _ptTimer?.cancel();
    _pendingTapIdx = null;
    setState(() {
      _active = x;
      _files.clear();
      // 换源后旧的「已转存」条目不再对应这一套 `_picks`，一律作废。
      _saved.clear();
      _autoSwitched = 0;
      _allEmpty = false;
      _picked = null;
      _inlineUrl = '';
      _sess?.dispose();
      _sess = null;
      _loading = true;
    });
    _load();
  }

  Future<void> _transfer(RawShare group,
      {String? preferFid, String? preferName}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await PanTransferService.instance.transferAndPlay(
        context,
        share: group,
        ep: 1,
        preferFid: preferFid,
        preferName: preferName,
        // 进度只进 trace：onStep 里一个字都不上屏。
        onStep: null,
      );
    } catch (_) {
      // 2026-12-09：转存被拒现在会从服务层上抛（F2）；这里没有换源候选可试
      // （直连单条来源），提示已由服务层 toast 过，接住异常只为不让它变成
      // 「Unhandled Exception」打到 zone error handler。
      return;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 快速路径：命中页面级「已转存」表就直接起播，返回 true = 这一路已经处理完。
  ///
  /// 失败自愈：`openUrl` 成功返回但会话已带 `error`（典型是网盘里的文件被删、
  /// 直链 404/401）⇒ 作废这一格，返回 false，由调用方回落完整转存。
  Future<bool> _tryFastPlay(_Pick p, int idx) async {
    if (!kPanFastResumeEnabled) return false;
    final key = _saveKey(p.group.shareId, p.entry.fid);
    final ready = _saved[key];
    if (ready == null) return false;
    // 这次起播是不是「已经有画面在放」：不是的话（首播/会话刚建），
    // 先不排预取 —— 否则转存下一集会跟首帧抢同一条 CDN 连接。
    final wasPlaying = _sess?.hasUrl ?? false;
    // 命中也要挡住连点：同一会话两路 openUrl 会互相盖（`_openSeq` 会让前一路
    // 直接作废，等于白取一次直链），所以等这一路完成再接下一格。
    setState(() => _busy = true);
    try {
      await _swapInline(_panUrlOf(ready), ready.name);
      if (!mounted) return true;
      if (_sess?.error != null) {
        // 缓存里的 fid 可能已被删：作废这一格，收掉坏会话，回落完整转存。
        _saved.remove(key);
        setState(() {
          _inlineUrl = '';
          _sess?.dispose();
          _sess = null;
        });
        return false;
      }
      // 用户在这一路里又点了一格：预取交给那一格自己的起播去排（别排错集）。
      if (wasPlaying && _pendingTapIdx == null) _scheduleNextPrefetch(idx);
      _armStarveWatch(idx);
      _markFsSwap(idx, _panUrlOf(ready));
      return true;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 点某一集：转存后在**预览区就地播**（沃TV `_CinemaInlinePlayer` 同形态）。
  ///
  /// 转存这一步省不掉：夸克分享必须先 `share/sharepage/save` 到自己网盘才能
  /// 取到播放直链。沃TV 的 `libapp.so` 里那串符号
  /// `_quarkSaveUncached` / `_quarkWaitForVisibleSavedFile` / `_quarkPlaySavedFile`
  /// 说明它走的也是这条路，不是别的什么采集源（2026-12-04 反查）。
  /// 差别只在于：它把结果喂给内嵌播放器，我们原来直接推全屏页。
  /// 返回 true = 这一集最终有画面（或点击被挂起等补播）；false = 彻底没播成。
  ///
  /// 2026-12-09：加返回值只为一件事 —— `_pickTile` 先把高亮挪到被点那一格，
  /// 失败时必须能挪回去（原来失败后高亮停在「没播成的那一集」上，而画面还是上一集）。
  Future<bool> _playInline(_Pick p, int idx) async {
    // T133：网盘剧集入口的激活门（电影无集号放行；已激活放行）。
    final int? gateEp = _isTv ? idx : null;
    if (shouldBlockPlay(activated: License.activated, epIndex: gateEp)) {
      trace('lic.block.pan', 'idx=$idx tv=$_isTv');
      final ok = await ensurePlayAllowed(context, gateEp);
      if (!ok) return false;
      return _playInline(p, idx);
    }
    // P0（2026-12-08）：转存正在飞时再点一集 → 记下来，转存完自动补播。
    // 原来直接 `return`，用户看到的是「点了没反应」（真机最坏的一种 bug）。
    if (_busy) {
      if (kPanFastResumeEnabled) _pendingTapIdx = idx;
      return true;
    }

    // P0（2026-12-08）：这一集已经转存过（本页缓存命中）→ 不再走 6 步。
    // 这是「切集 4483 / 4575ms」里最大的一段：复用也要先付 5 次前置 RTT。
    if (await _tryFastPlay(p, idx)) {
      _drainPendingTap();
      return true;
    }
    // 快速路径里有 await；回落转存要用 context，先把「页面还在」钉死。
    if (!mounted) return true;

    // A4（2026-12-08）：这一集正在被预取链转存 → 等它，绝不再发第二条
    // `transferAndPlay`（根因 N2：双链并行会抢带宽，解码从 522ms 涨到 3243ms）。
    if (kPanFastResumeEnabled) {
      final key0 = _saveKey(p.group.shareId, p.entry.fid);
      final inflight = _inflight[key0];
      if (inflight != null) {
        setState(() => _busy = true);
        var ok = false;
        try {
          // 8s：比一次 4K 转存（实测 5.4s）留足余量；超时就落回原完整转存。
          await inflight.timeout(const Duration(seconds: 8), onTimeout: () {});
          if (mounted) {
            final ready = _saved[key0];
            if (ready != null) {
              await _swapInline(_panUrlOf(ready), ready.name);
              if (!mounted) return true;
              // 用户在这段等待里又点了别的格 → 预取交给那一格，别排错集。
              if (_pendingTapIdx == null) _scheduleNextPrefetch(idx);
              _armStarveWatch(idx);
              _markFsSwap(idx, _panUrlOf(ready));
              ok = true;
            }
          }
        } finally {
          if (mounted) setState(() => _busy = false);
        }
        if (ok) {
          _drainPendingTap();
          return true;
        }
        if (!mounted) return true;
      }
    }

    setState(() => _busy = true);
    try {
      await PanTransferService.instance.transferAndPlay(
        context,
        share: p.group,
        ep: 1,
        preferFid: p.entry.fid,
        preferName: p.entry.name,
        // 关键：把这个条目本身传下去，才能只转这一集（哪怕它在分享子目录里）。
        preferEntry: p.entry,
        onStep: null, // 同上：进度只进 trace，不上屏
        // 2026-12-09：先不弹服务层那句「这条分享不让单集转存」—— 下面还有一轮
        // 换源（最长 3.5s）。不压住的话，最终结论会被这句盖掉，用户以为没试过
        // 别的。失败结论统一由下面两个 catch 给一条（登录过期/Cookie 提示不受
        // `suppressToast` 影响，照旧上屏）。
        suppressToast: true,
        insteadOfPlay: (title, file) {
          if (!mounted) return;
          _rememberSaved(p, file);
          // 拼串一律走 `_panUrlOf`：预取与点击用同一串，swap 才可能命中。
          final String url = _panUrlOf(file);
          unawaited(_swapInline(url, file.name));
          _markFsSwap(idx, url);
          // 转存期间用户又点了别的格 → 预取交给那一格，别排错集。
          if (_pendingTapIdx == null) _scheduleNextPrefetch(idx);
          _armStarveWatch(idx);
        },
      );
      return true;
    } on TransferRefusedException catch (e) {
      // 2026-12-05：夸克拒绝单集转存（多层目录 + 几十文件的分享常见）。
      trace('pan.detail.refused', '$e');
      _noSave.add(p.group.shareId);
      if (!mounted) return false;
      // **先自动换源**：卡片已经把同一清晰度的候选排好序带进来了，
      // 用户点一次就该出画面，不该让他自己去挑。
      if (await _tryFallbacks(p.entry.name)) return true;
      _snack(_transferFailMsg());
      _openSourceSheet();
      return false;
    } catch (e) {
      // 41020「转存文件token校验异常」也走这里 —— 这是实测最常见的失败。
      trace('pan.detail.transfer.err', '$e');
      _noSave.add(p.group.shareId);
      if (!mounted) return false;
      if (await _tryFallbacks(p.entry.name)) return true;
      if (mounted) {
        // 换源循环真的跑过 → 必须说「已经试过别的」（2026-12-09），
        // 否则用户看到原生错误串还以为换源没生效。
        if (_fallbackTried > 0) {
          _snack(_transferFailMsg());
        } else {
          // 原生错误串（含 token 十六进制）对用户没有信息量。
          final msg = '$e';
          final shareLevel = msg.contains('token校验异常') ||
              msg.contains('41020') ||
              msg.contains('分享');
          _snack(shareLevel
              ? '这条分享不让转存（夸克侧限制），换一部或换条源试试'
              : msg);
        }
      }
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
      _drainPendingTap();
    }
  }

  /// 转存全失败时给用户的那一句。
  ///
  /// 2026-12-09：换源循环真试过别的来源且全失败 → 明说「已试过 N 条」。
  /// 只有一条候选（没得换）→ 保持原文案，不许暗示「试过别的」。
  String _transferFailMsg() => _fallbackTried > 0
      ? '这条分享不让转存（夸克侧限制），已试过另外 $_fallbackTried 条来源，也都拿不到这一集'
      : '这条分享不让转存（夸克侧限制），换一部或换条源试试';

  /// 当前分享转不了 → 按候选顺序换下一条，找到同名的这一集再转。
  ///
  /// 2026-12-05 真机：搜「兰香如故」点第 1 集，夸克直接回
  /// `403 41020 转存文件token校验异常`，用户看到的就是「点了没反应」。
  /// 同一部剧在结果里压了十几个分享，换一条常常就能转 —— 这条链路必须自动。
  ///
  /// 只试前 6 条：每条要「取 token + 列目录 + 转存」，全试完会让用户干等十几秒。
  Future<bool> _tryFallbacks(String name) async {
    var tried = 0;
    _fallbackTried = 0;
    for (final cand in widget.fallbacks) {
      if (tried >= 6) break;
      if (identical(cand, _active)) continue;
      final g = cand.groups.isEmpty ? null : cand.groups.first;
      if (g == null) continue;
      // 已经被夸克明确拒过的分享不再试（真机实测这两条来源是全拒）。
      if (_noSave.contains(g.shareId)) continue;
      tried++;
      try {
        var got = false;
        await PanTransferService.instance.transferAndPlay(
          context,
          share: g,
          ep: 1,
          preferName: name,
          onStep: null,
          // 2026-12-09：换源循环里连续试多条，逐条 toast 会叠成一堆 SnackBar；
          // 结论由调用方（`_playInline`）统一给。
          suppressToast: true,
          insteadOfPlay: (title, file) {
            if (!mounted) return;
            got = true;
            final url = 'pan://${file.fid}?q=${Uri.encodeComponent(file.name)}';
            unawaited(_swapInline(url, file.name));
            // 自动换源换到的还是同一集（按名字定位）：全屏那次换集算成功。
            if (_fsWantIdx != null) _fsSwapUrl = url;
            setState(() => _active = cand);
            trace('pan.detail.inline', 'alt ${file.name}');
          },
        );
        if (got) {
          trace('pan.detail.alt.hit', 'share=${g.shareId} tried=$tried');
          return true;
        }
      } catch (e) {
        trace('pan.detail.alt.fail', '${g.shareId} ${e.toString().split('\n').first}');
      }
      // 每轮都写回：调用方要用它决定「最终提示说不说试过别的」。
      _fallbackTried = tried;
    }
    trace('pan.detail.alt.none', 'tried=$tried');
    return false;
  }

  /// 轻提示（3 秒）。
  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 3)),
    );
  }

  /// 预览区右下全屏键：**借小窗那一路会话**给全屏页。
  ///
  /// 2026-12-07 用户报「进全屏要重新加载、从头播，退出全屏也一样」。
  /// 原因是这里原来只传 `localUrl`：全屏页 `session == null` ⇒
  /// `VideoPlayerView.initState` 里 `PlaybackSession(url: ...)` **另起一路**，
  /// 重新起流、位置归零；退出时全屏页 dispose 掉那一路（日志
  /// `lifecycle.dispose.done who=session`），小窗又是自己那一路 ——
  /// 两头都在重来。
  ///
  /// 现在把小窗会话直接传过去：`VideoPlayerView` 拿到 `session` 只做
  /// `attachView()`，不新建、不取流、不动位置；退出只是 `detachView()`。
  void _openFullscreen() {
    if (_inlineUrl.isEmpty) return;
    final s = _sess;
    final shared = (s != null && !s.disposed) ? s : null;
    // 换集请求里要核对「会话还是不是全屏页手里这一路」，先记住这一路。
    _fsSess = shared;
    // 选集清单：全屏那把「选集」按红果抽屉展开。
    final picks = _picks;
    final groups = <EpisodeGroup>[
      EpisodeGroup(
        source: 'pan',
        sourceCn: shared != null ? '当前线路' : '',
        episodes: [
          // 2026-12-09（A09）：抽屉标题原来一律用**列表序号**（`第${i + 1}集`），
          // 而同一份 `_picks` 在网格上用的是**真集号**（见 `_tile`：`ep > 0 ? ep : idx + 1`）。
          // 分享里的文件名不从 1 开始（只收后半段、`第27集` 这种）时，两处就对不上：
          // 用户按抽屉写着的「第2集」点下去，播的是 28.mkv。
          // 现在两处同源：能抠出集号就写集号，抠不出才退回序号。
          for (var i = 0; i < picks.length; i++)
            Episode(
                title: '第${picks[i].ep > 0 ? picks[i].ep : i + 1}集', url: ''),
        ],
      ),
    ];
    trace('pan.fs.drawer.labels',
        'n=${picks.length} head=${picks.take(4).map((p) => '${p.ep}/${p.entry.name}').join(',')}');
    trace('pan.fs.open',
        'shared=${shared != null} pos=${shared?.positionOut.value.inSeconds}s');
    // 2026-12-08 搬家：进/退各开一段「会话静默窗」。
    // 短剧那套在播放页 initState（2500ms）与 dispose（1600ms）里各有一段，
    // xpg 页没有 —— 放在宿主这一侧，xpg 页对影视就能保持零改动
    //（`quietFor` 挂在会话上，与哪套播放页无关）。
    shared?.quietFor(const Duration(milliseconds: 2500));
    final route = MaterialPageRoute<void>(
      builder: (_) => _fsPlayer(shared, groups),
    );
    _fsRoute = route;
    final pushed = Navigator.of(context).push(route);
    unawaited(pushed.then((_) {
      if (shared == null || shared.disposed) return;
      shared.quietFor(const Duration(milliseconds: 1600));
      trace('pan.fs.quiet', 'exit 1600ms');
    }));
  }

  /// 全屏播放页：走哪一套由 `kPanPlayerViaXpg` 决定（一键回退）。
  ///
  /// 老分支（短剧那套 `pages/player_page.dart`）**与 12-08 之前逐字一致**，
  /// 包括 `shortDrama` / `sideSwipe` / `topTitleWithEp` 三个「网盘专用」参数 ——
  /// 回退开关翻 false 就能回到旧行为，不需要再改这里。
  ///
  /// 新分支（影视那套 `xpg/pages/player_page.dart`）**不传** `shortDrama` /
  /// `sideSwipe` / `topTitleWithEp`：
  ///   · xpg 页 `_short` 只认显式 `shortDrama`（默认 false）⇒ 竖滑天然是
  ///     「左半屏亮度 / 右半屏音量」，不再需要 `sideSwipeOverride` 反向让路；
  ///   · 顶栏「剧名 + 第N集」由 xpg 页页内固定传 `kPanFsTopTitleWithEp`；
  ///   · 误传 `shortDrama: true` 会让 `episodeSwipe` 变真，而网盘每集 url 是空串
  ///     ⇒ 竖滑既不切集也不调亮度/音量（滑了没反应）。
  Widget _fsPlayer(PlaybackSession? shared, List<EpisodeGroup> groups) {
    final picks = _picks;
    if (!kPanPlayerViaXpg) {
      return PlayerPage(
        // 2026-12-09：全屏页的书签/落盘也用同一把稳定 id。改前是直链哈希
        // （每次进页都变、且每集一个），现在详情页与全屏页写的是同一条。
        vodId: _histId,
        title: r.title,
        // 集数用本页当前选中的那格（原来是写死的 0，全屏里选集抽屉高亮会错位）
        epIndex: _picked ?? 0,
        shortDrama: true,
        // 2026-12-08：竖滑改回「左半屏亮度 / 右半屏音量」。
        // `shortDrama` / `episodeGroups` 仍然保留 —— 全屏里的选集抽屉靠它们，
        // 这里只覆盖「竖滑解释成什么」，不碰布局与抽屉。
        sideSwipe: kPanFsSideSwipe,
        // 左上角「剧名 + 第N集」：集数取本页当前选中的那格（`epIndex`）。
        // 开关见 `ui_switches.kPanFsTopTitleWithEp`，一行回退。
        topTitleWithEp: kPanFsTopTitleWithEp,
        // 选集抽屉头部那张封面：不传就是一块灰占位（真机复测看到的）
        cover: _sub?.poster ?? '',
        localUrl: _inlineUrl,
        session: shared,
        startAt: shared?.positionOut.value,
        episodeGroups: picks.isEmpty ? const [] : groups,
        groupIndex: 0,
        // 点某集：
        //   · kPanFsEpisodeInline=true  → 本页原地转存 + 同一会话换流，**不退出全屏**
        //     （`_fsEpisodeRequest` 返回 pan:// = 成功 / '' = 失败 / null = 宿主接管）；
        //   · false                     → 2026-12-08 之前的行为：先 pop 再回本页转存。
        onEpisodeRequest: kPanFsEpisodeInline
            ? _fsEpisodeRequest
            : (i) async {
                trace('pan.fs.eppick', 'i=$i');
                Navigator.of(context).pop();
                unawaited(_pickTile(i));
                return null;
              },
      );
    }
    return xpg.PlayerPage(
      // 同上：全屏那颗书签与详情页共用 `panDramaId` 的 id。
      vodId: _histId,
      title: r.title,
      epIndex: _picked ?? 0,
      cover: _sub?.poster ?? '',
      localUrl: _inlineUrl,
      session: shared,
      startAt: shared?.positionOut.value,
      episodeGroups: picks.isEmpty ? const [] : groups,
      groupIndex: 0,
      // 网盘 = 不拉远程元数据：三条假 id 请求（sources / detail / danmu）全门掉，
      // 避免「假 id 撞真剧 → 播放源面板换成采集站线路 → 串源」。
      fetchRemoteMeta: false,
      // 全屏内切集的三态回调（宿主原地转存 + 同会话换流）。
      onEpisodeRequest: kPanFsEpisodeInline
          ? _fsEpisodeRequest
          : (i) async {
              trace('pan.fs.eppick', 'i=$i');
              Navigator.of(context).pop();
              unawaited(_pickTile(i));
              return null;
            },
      // 全屏里点选集的即时反馈：与小窗共用宿主这一个 notifier。
      // 影视源不传 ⇒ 默认 null ⇒ 那里一个字节不变。
      epSwitchBusy: kPanEpTapBusy ? _epBusy : null,
    );
  }

  /// 全屏页发起的换集（2026-12-08）：**在详情页原地转存 + 同一会话换流**，
  /// 全程不退出全屏。返回值契约见 `PlayerPage.onEpisodeRequest`。
  ///
  /// 为什么能力留在详情页、不搬进全屏页：转存要的东西全在这里 —— `_picks`
  ///（带 token 的分享/条目）、`widget.fallbacks`（失败自动换源候选）、
  /// `_saved`/`_inflight`（去重 + 「在飞就等它」的互斥），还有 `context`。
  /// 搬到全屏页等于再养一份清单，还会和本页的预取链撞成 N2（双链并行抢带宽）。
  ///
  /// 为什么能「不退出全屏」：全屏页是压在**同一个 `PanDetailPage`** 上的路由，
  /// 本 State 没被 dispose，回调照常执行；`_sess` 就是全屏页手里那一路，
  /// `openUrl` 同实例换流 ⇒ 不新建会话、不重建 texture、不重播。
  ///
  /// 「共享会话只有一路流」这条约束仍然成立：全程只有一路会话、转存也只由
  /// 本页发起（靠 [_drainPendingTap] 的闸避免两路 openUrl 互相盖）。
  Future<String?> _fsEpisodeRequest(int i) async {
    final s = _sess;
    final bool inline =
        s != null && !s.disposed && _fsSess != null && identical(s, _fsSess);
    final picks = _picks;
    // 会话已经不是全屏页那一路（被换源/作废掉了），或索引越界 ⇒ 没法在原地换，
    // **退回老路**：pop 掉全屏、由详情页接管（与改前行为一致，只是不再是常态）。
    if (!inline || i < 0 || i >= picks.length) {
      trace('pan.fs.eppick.legacy',
          'i=$i inline=$inline sess=${s != null} n=${picks.length}');
      if (_fsRoute?.isCurrent ?? false) Navigator.of(context).pop();
      unawaited(_pickTile(i));
      return null;
    }
    trace('pan.fs.eppick', 'i=$i');
    // 另一条链在飞（预取降档/上一路换集）：不排第二路，直接告诉全屏页失败。
    // 全屏页自己也有一道闸，正常进不来；进得来就说明真撞了 —— 宁可不切也别抢流。
    if (_busy) {
      trace('pan.fs.eppick.busy', 'i=$i');
      return '';
    }
    // 点的就是正在播的这一集：**不重开流**。`openUrl` 同串也会重新取一次直链
    // （`_forceNextFetch`），画面会黑一下 —— 全屏里这就是「点了个没用的」
    // 却还要重加载。直接把当前这一路回给全屏页，等于「确认选中」。
    if (i == _picked && _inlineUrl.isNotEmpty) {
      trace('pan.fs.eppick.same', 'i=$i');
      return _inlineUrl;
    }
    // 全屏意图优先：别让旧的排队补播在收尾时把画面又换回上一集。
    _pendingTapIdx = null;
    _fsSwapUrl = null;
    _fsWantIdx = i;
    setState(() => _picked = i);
    // 2026-12-08：同帧反馈（全屏里抽屉关掉后到新首帧之间不能一片静默）。
    _epBusyMark(i);
    final p = picks[i];
    try {
      await _playInline(p, i);
    } finally {
      _fsWantIdx = null;
    }
    final String got = _fsSwapUrl ?? '';
    _fsSwapUrl = null;
    // 转存把会话换掉了（缓存命中但文件已删 ⇒ `_tryFastPlay` 会 dispose 旧的
    // 另起一路）：全屏页手里那一路已经死了，原地换不了 ⇒ 同样退回老路。
    final now = _sess;
    if (now == null || now.disposed || !identical(now, _fsSess)) {
      trace('pan.fs.eppick.resess', 'i=$i got=${got.isEmpty ? 0 : 1}');
      _epBusyClear();
      if (mounted && (_fsRoute?.isCurrent ?? false)) {
        Navigator.of(context).pop();
      }
      return null;
    }
    if (got.isEmpty) {
      trace('pan.fs.eppick.fail', 'i=$i');
      _epBusyClear();
      return '';
    }
    return got;
  }

  /// 预览区「播放」：第一条（剧集 = 第 1 集，电影 = 最大那个版本）。
  void _playFirst() {
    if (_busy) {
      if (kPanFastResumeEnabled) _pendingTapIdx = 0;
      return;
    }
    final list = _picks;
    if (list.isEmpty) return;
    setState(() => _picked = 0);
    final f = list.first;
    trace('pan.detail.tap',
        'idx=0 name=${f.entry.name} first=1'
        '${kPanFastResumeEnabled && _saved.containsKey(_saveKey(f.group.shareId, f.entry.fid)) ? ' fast=1' : ''}');
    _playInline(f, 0);
  }

  /// 预览区右下那颗「全屏」：没在播就先起播，起播成功再推全屏；在播就直接推。
  ///
  /// 2026-12-09：这个入口原来压根不存在（那颗键接的是 [_playFirst]），
  /// 是全屏通路的**唯一**门 —— 门接错了，A09（全屏抽屉集号）、红线②、
  /// 全屏换集在真机上全都无从验证。这里只做「把门接对」，不碰播放语义：
  /// 起播仍走 [_playInline]、推全屏仍走 [_openFullscreen]。
  Future<void> _enterFullscreen() async {
    trace('pan.detail.fsbtn',
        'inline=${_inlineUrl.isEmpty ? 0 : 1} picked=$_picked n=${_picks.length}');
    if (_inlineUrl.isEmpty) {
      final list = _picks;
      if (list.isEmpty) {
        trace('pan.detail.fsbtn.empty', 'n=0');
        return;
      }
      setState(() => _picked = 0);
      await _playInline(list.first, 0);
      if (!mounted) return;
      if (_inlineUrl.isEmpty) {
        trace('pan.detail.fsbtn.fail', 'url=0');
        return;
      }
    }
    _openFullscreen();
  }

  /// 点某一格 = 直接起播。
  ///
  /// 2026-12-04 龙哥实测沃TV：点一集到出画面 1~3 秒，**没有任何弹窗 /
  /// 进度条 / toast**。所以这里不再弹「文件大小 + 会转存到哪」确认框，
  /// 选中态 + 预览区加载圈就是全部反馈。
  Future<void> _pickTile(int idx) async {
    // 2026-12-08：**任何 await 之前**先给反馈（同帧）。用户点了抽屉里那一格，
    // 抽屉立刻关掉，如果这里不出东西，到新首帧之间就是一片静默。
    _epBusyMark(idx);
    // P0：转存在飞时不再丢弃点击，记下来补播（开关关掉 = 旧行为）。
    if (_busy) {
      if (kPanFastResumeEnabled) _pendingTapIdx = idx;
      return;
    }
    final picks = _picks;
    if (idx < 0 || idx >= picks.length) return;
    // 2026-12-09：先记住「原来选的是哪一格」，失败时挪回去。
    final int prev = _picked ?? -1;
    setState(() => _picked = idx);
    final p = picks[idx];
    trace('pan.detail.tap',
        'idx=$idx name=${p.entry.name}'
        '${kPanFastResumeEnabled && _saved.containsKey(_saveKey(p.group.shareId, p.entry.fid)) ? ' fast=1' : ''}');
    final bool ok = await _playInline(p, idx);
    // 这一集最终没播成（转存被拒 + 换源全失败）：高亮必须退回原来那一格，
    // 否则用户看到「第 20 集」高亮着、画面却是第 1 集（真机 20:15 复现）。
    if (!ok && mounted && prev >= 0 && _picked == idx) {
      setState(() => _picked = prev);
      trace('pan.detail.tap.rollback', 'idx=$idx -> prev=$prev');
    }
  }

  String _sizeOf(int bytes) {
    if (bytes <= 0) return '';
    const g = 1024 * 1024 * 1024;
    const m = 1024 * 1024;
    if (bytes >= g) return '${(bytes / g).toStringAsFixed(1)} G';
    if (bytes >= m) return '${(bytes / m).toStringAsFixed(0)} M';
    return '${(bytes / 1024).toStringAsFixed(0)} K';
  }

  // ───────────────────────── 简介面板 ─────────────────────────

  void _openIntro() {
    final s = _sub;
    if (s == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('豆瓣没找到这部片的资料'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (_) => _IntroSheet(subject: s),
    );
  }

  // ───────────────────────── UI ─────────────────────────

  @override
  Widget build(BuildContext context) {
    return SkinBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          // 预览区要顶到状态栏（沃TV §4），所以不吃上边距。
          top: false,
          bottom: false,
          child: _loading && _picks.isEmpty ? _skeleton() : _body(),
        ),
      ),
    );
  }

  /// 首屏骨架（2026-12-05 提速）。
  ///
  /// 原来 `_loading` 时是**整屏一个转圈** —— 用户点进卡片看到白屏，
  /// 等 1~2 秒才出内容，主观感受是「卡」。
  /// 现在先按标题里能解析出的集数（解析不到给 12 个）把格子轮廓画出来，
  /// 数据到了原地点亮，视觉上是「已有内容、正在填充」。
  Widget _skeleton() {
    final m = RegExp(r'全\s*(\d{1,4})\s*集|(\d{1,4})\s*集')
        .firstMatch(widget.result.title);
    final n = int.tryParse(m?.group(1) ?? m?.group(2) ?? '') ?? 0;
    final cells = n > 0 && n <= 120 ? n : 12;
    final dash = AppTheme.textSub.withOpacity(0.16);
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        AspectRatio(
          aspectRatio: 16 / 9,
          child: Container(
            decoration: BoxDecoration(
              color: AppTheme.textSub.withOpacity(0.10),
              image: widget.result.cover.isEmpty
                  ? null
                  : DecorationImage(
                      image: NetworkImage(widget.result.cover),
                      fit: BoxFit.cover,
                    ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.result.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 20,
                    height: 1.3,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.textMain),
              ),
              const SizedBox(height: 8),
              Container(height: 12, width: 160, color: dash),
              const SizedBox(height: 20),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (var i = 0; i < cells; i++)
                    Container(
                      width: 44,
                      height: 36,
                      decoration: BoxDecoration(
                        color: AppTheme.textSub.withOpacity(0.08),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: dash),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              Text('正在取集数…',
                  style: TextStyle(fontSize: 12, color: AppTheme.textSub)),
            ],
          ),
        ),
      ],
    );
  }

  Widget _body() {
    final picks = _picks;
    final tv = _isTv;
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        _preview(),
        Padding(
          padding: const EdgeInsets.fromLTRB(22, 25, 22, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 片名 + 书签（沃TV 片名右侧就是这一颗）
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      r.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 30,
                          fontWeight: FontWeight.w700,
                          height: 1.4),
                    ),
                  ),
                  const SizedBox(width: 8),
                  GestureDetector(
                    // 2026-12-09：真写盘（改前只有 `setState`，观感有、数据没有）。
                    onTap: _toggleFav,
                    child: SizedBox(
                      width: 44,
                      height: 44,
                      child: Icon(
                        _fav ? Icons.bookmark : Icons.bookmark_border,
                        size: 24,
                        color: AppTheme.textMain,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 7),
              // 元信息行 → 右「简介 >」
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _metaLine(_sub),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: AppTheme.textSub),
                    ),
                  ),
                  GestureDetector(
                    onTap: _openIntro,
                    behavior: HitTestBehavior.opaque,
                    child: Padding(
                      // 热区往四周放 10dp：只有文字高的话很难点中（真机踩过）。
                      padding: const EdgeInsets.fromLTRB(10, 11, 9, 9),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text('简介',
                              style: TextStyle(
                                  fontSize: 12, color: AppTheme.textSub)),
                          Icon(Icons.chevron_right,
                              size: 16, color: AppTheme.textSub),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 33),
              // 「播放」行 → 左：源选择（对齐沃TV `不二尘 ｜ 夸克 ˅`）
              //              右：N 集 / N 个视频 + 排序
              Row(
                children: [
                  GestureDetector(
                    onTap: _openSourceSheet,
                    behavior: HitTestBehavior.opaque,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 210),
                          child: Text(
                            _active.source.isEmpty
                                ? '播放'
                                : '${_active.source} ｜ 夸克',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 16, fontWeight: FontWeight.w600),
                          ),
                        ),
                        if (widget.siblings.length > 1)
                          Icon(Icons.keyboard_arrow_down,
                              size: 18, color: AppTheme.textSub),
                      ],
                    ),
                  ),
                  const Spacer(),
                  Text(
                    // 沃TV 剧集写「全 26 集」（豆瓣总集数，不是手上文件数），
                    // 电影写「5 个视频」（w6 / t1_04）。
                    tv
                        ? '全 ${(_sub?.episodes ?? 0) > 0 ? _sub!.episodes : picks.length} 集'
                        : '${picks.length} 个视频',
                    style: TextStyle(fontSize: 11, color: AppTheme.textSub),
                  ),
                  const SizedBox(width: 4),
                  GestureDetector(
                    onTap: () => setState(() => _desc = !_desc),
                    behavior: HitTestBehavior.opaque,
                    child: Icon(Icons.swap_vert,
                        size: 16, color: AppTheme.textSub),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              // 自动兜底生效时给一行小字（不弹窗、不打断，龙哥 12-04 口径）。
              if (_autoSwitched > 0)
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      '前 $_autoSwitched 条分享没视频，已自动换到这条',
                      style: TextStyle(fontSize: 11, color: AppTheme.textSub),
                    ),
                  ),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: picks.isEmpty
              ? _fallbackRow()
              : (tv ? _grid(picks) : _versionList(picks)),
        ),
        const SizedBox(height: 24),
      ],
    );
  }

  /// 元信息行：豆瓣有就用 `2026 · 喜剧 · 动画 · 144分钟`；
  /// 没有就退回 `来源 ｜ 3 组分享`（至少不空着）。
  String _metaLine(DoubanSubject? s) {
    if (s != null && s.metaLine.isNotEmpty) return s.metaLine;
    return [
      if (r.source.isNotEmpty) r.source,
      '${r.groupCount} 组分享',
    ].join(' ｜ ');
  }

  Widget _preview() {
    final topInset = MediaQuery.of(context).padding.top;
    final playing = _sess != null && _sess!.hasUrl;
    // **2026-12-05 修：预览区被状态栏压住**。
    // 原来 `topInset` 只用来摆返回按钮，封面图本身从 y=0 开始，
    // 状态栏（时间/信号/电量）直接盖在画面上。沃TV 的做法是
    // 状态栏下方留一整条空再放画面 —— 这里用同样口径：
    // 外面套一层 `SizedBox(height: topInset)`，画面整体下移。
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(height: topInset),
        AspectRatio(
          aspectRatio: 16 / 9,
          child: Stack(
        fit: StackFit.expand,
        children: [
          // 有会话 → 就地播（沃TV 那格）；没会话 → 豆瓣剧照静图。
          if (playing)
            // 2026-12-10（诊断 kPanInlineIgnorePointer，见 ui_switches 注释）：
            // 指针日志证明点击到了、却没进格子，而同屏有个按视频原始像素
            // 铺开（1280x720 dp）的视频面盖住整片网格。这里先把它整棵子树
            // 变成不拦手势，验证「吞点击的就是这层」。
            IgnorePointer(
              ignoring: kPanInlineIgnorePointer,
              child: VideoPlayerView(
              url: _inlineUrl,
              session: _sess,
              title: r.title,
              subtitle: '',
              embedded: true,
              // 点选集后的即时反馈（`kPanEpTapBusy`）：宿主自己的 notifier，
              // 小窗与全屏共用同一个；不传即 null = 子树不进。
              epSwitchBusy: kPanEpTapBusy ? _epBusy : null,
              onFullscreen: _openFullscreen,
              onBack: () {
                setState(() {
                  _sess?.dispose();
                  _sess = null;
                  _inlineUrl = '';
                });
              },
            ),
            )
          else
            _PreviewStill(url: _sub?.still ?? '', poster: _sub?.poster ?? ''),
          // 播放中不再盖我们自己的三颗按钮：播放器自带控制层。
          if (!playing) ...[
            _backButton(topInset),
            Center(
              child: _busy
                  // 转存那 1~2 秒什么字都不写，只留一个加载圈（龙哥 12-04 口径）。
                  ? const SizedBox(
                      width: 34,
                      height: 34,
                      child: CircularProgressIndicator(
                          strokeWidth: 2.4, color: Colors.white),
                    )
                  : GestureDetector(
                      onTap: _playFirst,
                      child: Container(
                        width: 54,
                        height: 54,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 1.5),
                        ),
                        child: const Icon(Icons.play_arrow,
                            size: 28, color: Colors.white),
                      ),
                    ),
            ),
            Positioned(
              // A24（2026-12-09）：热区 44→48dp（Material 最小可点 48）。
              // 只放大盒子、不放图标：盒子从 (right:6,bottom:4) 挪到 (4,2)，
              // 48×48 的中心正好落在原来 44×44 的中心上（各让 2dp）。
              // 量到的原始盒子（1.0.97/104，竖屏 dp）：
              //   GestureDetector x=356.7 y=222.1 w=44.0 h=44.0 centre=(378.7,244.1)
              right: 4,
              bottom: 2,
              child: GestureDetector(
                // 2026-12-09：这颗「全屏」原来接的是 `_playFirst`（= 从头播第一集），
                // 和左上那圈「播放」逐字同义 —— 于是用户点全屏永远进不了全屏。
                // 真机原证据（包 1.0.92/99）：
                //   tap (378.7,244.1)  →  trace `pan.detail.tap idx=0 name=01.mkv first=1`
                //                          + `player.firstframe 3840x2160 +1679ms`
                //                          窗口内 **没有** `pan.fs.open`
                // 现在接到 [\_enterFullscreen]：没在播就先起播再推全屏，在播就直接推。
                onTap: _busy ? null : _enterFullscreen,
                behavior: HitTestBehavior.opaque,
                child: const SizedBox(
                  width: 48,
                  height: 48,
                  child: Icon(Icons.fullscreen,
                      size: 24, color: Colors.white),
                ),
              ),
            ),
          ],
        ],
      ),
        ),
      ],
    );
  }

  /// 左上返回：44dp 半透明黑底圆 + 白箭头（沃TV 实测有底圆）。
  Widget _backButton(double topInset) => Positioned(
        left: 12,
        // 预览区已经整体下移过 topInset，这里只用相对偏移（否则双重下移）
        top: 8,
        child: GestureDetector(
          onTap: () => Navigator.of(context).maybePop(),
          child: Container(
            width: 44,
            height: 44,
            decoration: const BoxDecoration(
              color: Colors.black38,
              shape: BoxShape.circle,
            ),
            child:
                const Icon(Icons.arrow_back, size: 24, color: Colors.white),
          ),
        ),
      );

  /// 剧集：连续方格（沃TV 就是一套 01..N，不按分享分组）。
  ///
  /// **2026-12-05 二次调整**：早上按「一屏多看两行」收紧到 8 列，
  /// 但真机对照沃TV（`w_detail.png`）它是 **6 列**、横向 8 / 纵向 10 的间距，
  /// 格子更大更好点。这里改回 6 列对齐。
  Widget _grid(List<_Pick> picks) {
    return GridView.count(
      crossAxisCount: 6,
      mainAxisSpacing: 10,
      crossAxisSpacing: 8,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      children: [
        for (var i = 0; i < picks.length; i++) _tile(i),
      ],
    );
  }

  Widget _tile(int idx) {
    final selected = _picked == idx;
    final bg = selected ? const Color(0xFF1A1A1A) : AppTheme.card;
    final fg = selected ? Colors.white : AppTheme.textMain;
    // 格子上的数字 = **集号本身**（沃TV 就是这么标的：19.mkv 显示 19），
    // 解析不出集号才退回列表序号。
    final picks = _picks;
    final ep = idx < picks.length ? picks[idx].ep : 0;
    final label = (ep > 0 ? ep : idx + 1).toString().padLeft(2, '0');
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      // 2026-12-10（诊断一件）：真机点集数格子时 `/trace` 里连 `pan.detail.tap`
      // 都没有，而同一页的「全屏」键正常。这条日志只为分清三种可能：
      // ① onTap 根本没被执行（盒子没被打到）、② `_busy` 为真、③ `_picks` 越界。
      // 进来就先打一行，`_pickTile` 里的静默 return 保持原样。
      onTap: () {
        trace('pan.tile.tap',
            'idx=$idx busy=$_busy n=${_picks.length} picks=${_picked ?? -1}');
        _pickTile(idx);
      },
      child: Container(
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: selected ? const Color(0xFF1A1A1A) : AppTheme.cardBorder,
          ),
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          style:
              TextStyle(fontSize: 13, color: fg, fontWeight: FontWeight.w500),
        ),
      ),
    );
  }

  /// 电影：一行一个版本（沃TV 电影详情就是列表，不是方格）。
  Widget _versionList(List<_Pick> picks) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < picks.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: GestureDetector(
              onTap: _busy ? null : () => _pickTile(i),
              child: Container(
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
                decoration: BoxDecoration(
                  color: _picked == i ? const Color(0xFF1A1A1A) : AppTheme.card,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: AppTheme.cardBorder),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _displayName(picks[i].entry.name),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          color: _picked == i
                              ? Colors.white
                              : AppTheme.textMain,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      _sizeOf(picks[i].entry.size),
                      style: TextStyle(
                        fontSize: 12,
                        color:
                            _picked == i ? Colors.white70 : AppTheme.textSub,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// 列表项名字 —— **2026-12-04 按沃TV 的标准格式重写**。
  ///
  /// 原来只去扩展名，于是列表里全是
  /// `欢迎来龙餐馆 (2026)剧情 战争 沈腾 蒋奇明 4KHQHDR60FPS 杜比视界 全音轨`
  /// 这种脏串（龙哥：「播放页界面列表是标准的，我们是脏数据」）。
  ///
  /// 现在两条规则：
  /// · 能解析出集号 → 统一写 **`第 N 集`**（和沃TV 的剧集列表一致）；
  /// · 解析不出 → 去扩展名后过一遍标题清洗（片名 + 版本括注），
  ///   例如 `Clayface.2026.1080p.WEB-DL…mkv` → `Clayface`。
  static String _displayName(String name) {
    final ep = episodeOfFile(name);
    if (ep != null) return '第 $ep 集';
    var base = name;
    final i = name.lastIndexOf('.');
    if (i > 0) {
      final ext = name.substring(i + 1).toLowerCase();
      const video = {
        'mp4', 'mkv', 'm3u8', 'ts', 'flv', 'mov', 'avi', 'wmv', 'm4v'
      };
      if (video.contains(ext)) base = name.substring(0, i);
    }
    final t = cleanPanTitle(base);
    return t.display.isNotEmpty ? t.display : base;
  }

  /// 一个文件都没列出来（没登录 / 分享全失效）时的兜底：整组转存。
  Widget _fallbackRow() {
    if (r.groups.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 24),
        child: Text('这条结果没有可用分享',
            style: TextStyle(fontSize: 12.5, color: AppTheme.textSub)),
      );
    }
    // 当前这条 + 后面 8 条都试过、一条视频都没有（2026-12-05）。
    // 这时再让用户点「转存」是骗他 —— 直接告诉他换一条。
    if (_allEmpty && !PanAccount.instance.expired.value) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 20),
        child: Text(
          '这几条分享里都没有视频，回上一页换一条试试',
          style: TextStyle(fontSize: 12.5, color: AppTheme.textSub),
        ),
      );
    }
    return InkWell(
      onTap: _busy ? null : () => _transfer(r.groups.first),
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        decoration: BoxDecoration(
          color: AppTheme.card,
          border: Border.all(color: AppTheme.cardBorder),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                PanAccount.instance.expired.value
                    ? '夸克登录已过期，先去「我的 → 设置 → 网盘」重新登录'
                    : '没列出文件，点这里转存整组并播放',
                style: TextStyle(fontSize: 12.5, color: AppTheme.textMain),
              ),
            ),
            Icon(Icons.play_circle_outline, size: 18, color: AppTheme.textSub),
          ],
        ),
      ),
    );
  }

}

/// 预览区静图：豆瓣 16:9 剧照 → 竖版海报裁切 → 深灰底 + 大播放图标。
///
/// **这不是视频流**：没有预告片源，只是「点进去之前先看一眼长相」。
class _PreviewStill extends StatelessWidget {
  const _PreviewStill({required this.url, required this.poster});

  final String url;
  final String poster;

  @override
  Widget build(BuildContext context) {
    final u = url.isNotEmpty ? url : poster;
    if (u.isEmpty) {
      return const ColoredBox(
        color: Color(0xFF2A2A2A),
        child: Center(
            child: Icon(Icons.movie_outlined, size: 64, color: Colors.white38)),
      );
    }
    // DoubanImage 内部固定 BoxFit.cover：横图正好铺满 16:9，
    // 竖版兜底则居中裁掉上下（龙哥 12-03 定的降级口径）。
    return DoubanImage(url: u);
  }
}

/// 「影片简介」底部面板 —— 对照沃TV `t1_05.png`。
///
/// 结构：把手 / 标题「影片简介」+ ✕ / 片名 / `年份 · 地区 · 类型` /
/// 「剧情简介」+ 正文 / 首播 / 片长 / 「演职人员」。
/// 沃TV 末尾还有「相关推荐」横向卡片 —— 豆瓣没有现成接口，**未做**。
class _IntroSheet extends StatefulWidget {
  const _IntroSheet({required this.subject});

  final DoubanSubject subject;

  @override
  State<_IntroSheet> createState() => _IntroSheetState();
}

class _IntroSheetState extends State<_IntroSheet> {
  List<DoubanCast> _cast = const [];
  List<DoubanRec> _recs = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final s = widget.subject;
    final c = await DoubanClient.creditsOf(s.id, s.kind);
    final r = await DoubanClient.recommendationsOf(s.id, s.kind);
    if (!mounted) return;
    setState(() {
      _cast = c;
      _recs = r;
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.subject;
    return DraggableScrollableSheet(
      initialChildSize: 0.85,
      minChildSize: 0.4,
      maxChildSize: 0.95,
      expand: false,
      builder: (context, controller) => ListView(
        controller: controller,
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 28),
        children: [
          Center(
            child: Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: const Color(0xFFDDDDDD),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              const Text('影片简介',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
              const Spacer(),
              GestureDetector(
                onTap: () => Navigator.of(context).maybePop(),
                child: const Icon(Icons.close, size: 22),
              ),
            ],
          ),
          const SizedBox(height: 18),
          Text(s.title,
              style:
                  const TextStyle(fontSize: 28, fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Text(s.sheetMetaLine,
              style: TextStyle(fontSize: 12, color: AppTheme.textSub)),
          if (s.intro.isNotEmpty) ...[
            const SizedBox(height: 20),
            const Text('剧情简介',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            Text(s.intro,
                style: TextStyle(
                    fontSize: 13.5, height: 1.7, color: AppTheme.textMain)),
          ],
          if (s.pubdate.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text('首播　${s.pubdate}',
                style: TextStyle(fontSize: 13, color: AppTheme.textMain)),
          ],
          if (s.duration.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text('片长　${s.duration}',
                style: TextStyle(fontSize: 13, color: AppTheme.textMain)),
          ],
          // ── 演职人员：头像横滑卡片（沃TV `t1_05.png` 形态）──
          if (_cast.isNotEmpty) ...[
            const SizedBox(height: 20),
            const Text('演职人员',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
            const SizedBox(height: 12),
            SizedBox(
              height: 108,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: _cast.length,
                separatorBuilder: (_, _) => const SizedBox(width: 16),
                itemBuilder: (_, i) {
                  final c = _cast[i];
                  return SizedBox(
                    width: 68,
                    child: Column(
                      children: [
                        ClipOval(
                          child: SizedBox(
                            width: 56,
                            height: 56,
                            child: c.avatar.isEmpty
                                ? ColoredBox(
                                    color: AppTheme.surface,
                                    child: Icon(Icons.person,
                                        size: 26, color: AppTheme.textSub))
                                : DoubanImage(url: c.avatar),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(c.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12.5)),
                        const SizedBox(height: 2),
                        Text(c.role,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 11, color: AppTheme.textSub)),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
          // ── 相关推荐：海报横滑（沃TV 同款）──
          if (_recs.isNotEmpty) ...[
            const SizedBox(height: 20),
            const Text('相关推荐',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
            const SizedBox(height: 12),
            SizedBox(
              height: 186,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: _recs.length,
                separatorBuilder: (_, _) => const SizedBox(width: 10),
                itemBuilder: (_, i) {
                  final r = _recs[i];
                  return SizedBox(
                    width: 96,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: SizedBox(
                            width: 96,
                            height: 138,
                            child: DoubanImage(url: r.poster),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(r.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 12, height: 1.3)),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 分享目录最大下钻层数（2026-12-05 实测）。
///
/// 盘搜那条「兰香如故」（`pan.quark.cn/s/80e0e053db17`，48 文件 / 394.4G）真实结构：
///
/// ```
/// 根/
/// └── L 兰香茹姑/            ← 第 1 层
///     ├── 4K DV 杜比视界/     ← 第 2 层（8 项）
///     ├── 4K HDR 高码率/      ← 第 2 层（24 项）
///     ├── 4K SDR/            ← 第 2 层（7 项）
///     └── 花胜秋宴/           ← 第 2 层（2 项）
/// ```
///
/// 原来只钻 1 层 → 第 1 层全是文件夹 → 判 0 个视频 → 用户看到「一个都不能看」。

/// D5（2026-12-07）：从标题里抠「这部剧应该有多少集」。
///
/// **扫全部组**取最大值，不能只看第一条 —— 实测（2026-12-07，兰香如故）：
/// 当前播放项的 `groups.first.title` 是 `兰香如故(2026)`（不带集数），
/// 只扫第一条就返回 0，D5 等于没生效（`pan.detail.fallback … want=0`）。
/// 同一条结果里第 3 组才写着 `全47集`。
int expectedEpsOf(PanSearchResult res) {
  final pats = <RegExp>[
    RegExp(r'全\s*(\d{1,4})\s*集'),
    RegExp(r'更新至\s*(\d{1,4})\s*集'),
    RegExp(r'(\d{1,4})\s*集'),
  ];
  var best = 0;
  for (final g in res.groups) {
    for (final p in pats) {
      final m = p.firstMatch(g.title);
      if (m == null) continue;
      final v = int.tryParse(m.group(1)!) ?? 0;
      if (v > best && v <= 200) best = v;
      break;
    }
  }
  if (best > 0) return best;
  for (final p in pats) {
    final m = p.firstMatch(res.title);
    if (m == null) continue;
    final v = int.tryParse(m.group(1)!) ?? 0;
    if (v > 0 && v <= 200) return v;
  }
  return 0;
}

/// 探测一条搜索结果里到底有没有视频（2026-12-05 从 State 提到顶层）。
///
/// 详情页兜底和「视频源选择」弹层都要用，所以不能锁在某个 State 里。
/// 返回（视频列表, 命中的组下标），一条视频都没有给 null。
Future<(List<QuarkEntry>, int)?> probeShare(
    QuarkClient c, PanSearchResult res, {int stopAt = 0}) async {
  // 2026-12-05 二次修：6 → 20。结果行里同一部剧可能压了十几个分享
  // （缩写/不同清晰度各一条），只试前 6 个会把后面「47 集完整版」跳过。
  // 20 是 `_maxFallback` 同量级；命中就 return，不会真的打满。
  final groups = res.groups.take(20).toList();
  for (var i = 0; i < groups.length; i++) {
    final g = groups[i];
    try {
      final stoken = await c.shareToken(g.shareId, passcode: g.pwd);
      final vids = await collectShareVideos(c, g.shareId, stoken, '0',
          stopAt: stopAt);
      if (vids.isNotEmpty) {
        trace('pan.detail.videos', 'share=${g.shareId} n=${vids.length}');
        return (vids, i);
      }
      trace('pan.detail.empty', 'group=$i share=${g.shareId}');
    } catch (e) {
      trace('pan.detail.err', 'group=$i $e');
    }
  }
  return null;
}

/// 「视频源选择」底部弹层（2026-12-05，对齐沃TV `w_dropdown.png`）。
///
/// 沃TV 形态：标题「视频源选择」+ ✕；副行片名 + `N 个来源`；
/// 每条 `来源 ｜ 网盘` / `片名 · 2.0 G · 4K`，当前项深底 + 勾。
///
/// 我们搜到的都是夸克分享，所以网盘固定「夸克」；大小要打开分享才知道，
/// 打开弹层时 3 并发探测，边探边填（沃TV 也是「正在读取文件大小和清晰度」）。
class _SourceSheet extends StatefulWidget {
  const _SourceSheet({
    required this.siblings,
    required this.current,
    required this.onPick,
  });

  final List<PanSearchResult> siblings;
  final PanSearchResult current;
  final ValueChanged<PanSearchResult> onPick;

  @override
  State<_SourceSheet> createState() => _SourceSheetState();
}

class _SourceSheetState extends State<_SourceSheet> {
  /// index → `2.0 G · 12 个文件 · 4K`
  final Map<int, String> _info = {};

  /// 探测过但里面没有视频（灰掉 + 标「无视频」）。
  final Set<int> _bad = {};

  bool _scanning = true;

  /// 实际展示的条目。`widget.siblings` 里**不一定包含当前这条**
  /// —— 详情页自动兜底时 `_active` 会被换成 `widget.fallbacks` 里的某条，
  /// 两个列表是分开的，结果就是当前源永远高亮不出来（2026-12-07 实测）。
  /// 所以打开时若当前条不在列表里，把它插到第一条。
  late final List<PanSearchResult> _items;

  /// 展示顺序（扫描完把「有视频」的排前面 —— 123 个来源里大部分是空壳，
  /// 不排序用户要往下翻很久）。
  late List<int> _order;

  /// 最多探测多少条（每条 1~2 个夸克请求，太多会撞风控）。
  static const int _maxProbe = 20;

  @override
  void initState() {
    super.initState();
    _items = List<PanSearchResult>.of(widget.siblings);
    if (!_items.any((e) => _same(e, widget.current))) {
      _items.insert(0, widget.current);
    }
    _order = List<int>.generate(_items.length, (i) => i);
    _scan();
  }

  Future<void> _scan() async {
    final cookie = await PanAccount.instance.cookie();
    if (cookie.isEmpty) {
      if (mounted) setState(() => _scanning = false);
      return;
    }
    final c = QuarkClient(cookie);
    // 2026-12-07：**当前源必须先探**。
    // 原来只探前 `_maxProbe`(20) 条，而当前源在 `_items` 里可能排到 100 多位，
    // 于是选中那张卡永远停在「读取中…」（沃TV 那里是有大小的）。
    final curIdx = _items.indexWhere((e) => _same(e, widget.current));
    final queue = <int>[];
    if (curIdx >= 0) queue.add(curIdx);
    for (var i = 0; i < _items.length && queue.length < _maxProbe; i++) {
      if (i != curIdx) queue.add(i);
    }
    var next = 0;

    Future<void> worker() async {
      while (true) {
        final qi = next++;
        if (qi >= queue.length) return;
        final i = queue[qi];
        final r = _items[i];
        final got = await probeShare(c, r);
        if (!mounted) return;
        setState(() {
          if (got == null) {
            _bad.add(i);
          } else {
            final vids = got.$1;
            final bytes = vids.fold<int>(0, (a, e) => a + e.size);
            final q = r.quality.isEmpty ? '' : ' · ${r.quality}';
            _info[i] = '${_fmtSize(bytes)} · ${vids.length} 个文件$q';
          }
        });
      }
    }

    // 3 并发：20 条 × 约 0.4 秒 / 3 ≈ 3 秒填完。
    await Future.wait(List.generate(3, (_) => worker()));
    if (!mounted) return;
    trace('sheet.probe',
        'cur=$curIdx queued=${queue.length} ok=${_info.length} bad=${_bad.length}');
    setState(() {
      _scanning = false;
      // 当前源永远排第一（沃TV 的选中行也在最上面）；其余按
      // 有视频 -> 读取中 -> 没视频，同档按原顺序（稳定）。
      final curIdx = _items.indexWhere((e) => _same(e, widget.current));
      int rank(int i) => i == curIdx
          ? -1
          : (_bad.contains(i) ? 2 : (_info.containsKey(i) ? 0 : 1));
      _order.sort((a, b) {
        final d = rank(a) - rank(b);
        return d != 0 ? d : a - b;
      });
    });
  }

  static String _fmtSize(int b) {
    if (b <= 0) return '—';
    const g = 1024 * 1024 * 1024;
    const m = 1024 * 1024;
    if (b >= g) return '${(b / g).toStringAsFixed(1)} G';
    return '${(b / m).toStringAsFixed(0)} M';
  }

  /// U4（2026-12-07）：原来只比 `groups.first.link`，实测当前源常常高亮不出来
  /// （同一个分享在结果里可能出现两次，first.link 对不上）。
  /// 改成「任意链接相交」+ 同一实例兜底。
  static bool _same(PanSearchResult a, PanSearchResult b) {
    if (identical(a, b)) return true;
    final la = a.groups.map((g) => g.link).where((e) => e.isNotEmpty).toSet();
    final lb = b.groups.map((g) => g.link).where((e) => e.isNotEmpty).toSet();
    if (la.isEmpty || lb.isEmpty) {
      return a.source == b.source && a.title == b.title;
    }
    return la.intersection(lb).isNotEmpty;
  }

  @override
  Widget build(BuildContext context) {
    // U4（2026-12-07）：整层按沃TV 实测重排。
    // 沃TV：sheet 顶 235、高 669、底色 #F3F5F7；标题 20sp w700 在 x23/y271；
    // 副行 y310；状态行 y336；分隔线 y368.5；来源卡 x24 宽 358.3、高 70、
    // 行距 80、圆角 8、底色 #FCFDFE；选中 #292F37 白字 + 右侧勾。
    final h = MediaQuery.of(context).size.height;
    final subColor = AppTheme.textSub;
    return Container(
      height: h * 0.74,
      decoration: const BoxDecoration(
        color: Color(0xFFF3F5F7),
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      child: Column(
        children: [
          const SizedBox(height: 5),
          Container(
            width: 44,
            height: 4,
            decoration: BoxDecoration(
              color: const Color(0xFFC9CFD6),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(height: 14),
          SizedBox(
            height: 44,
            child: Row(
              children: [
                const SizedBox(width: 23),
                const Text('视频源选择',
                    style: TextStyle(
                        fontSize: 17,
                        height: 1.2,
                        fontWeight: FontWeight.w700)),
                const Spacer(),
                SizedBox(
                  width: 44,
                  height: 44,
                  child: IconButton(
                    padding: EdgeInsets.zero,
                    tooltip: '关闭',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(Icons.close, size: 22, color: AppTheme.textMain),
                  ),
                ),
                const SizedBox(width: 21),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(23, 4, 23, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    widget.current.posterTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14, color: subColor),
                  ),
                ),
                Text('${_items.length} 个来源',
                    style: TextStyle(fontSize: 14, color: subColor)),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(23, 6, 23, 0),
            child: SizedBox(
              height: 18,
              child: Row(
                children: [
                  if (_scanning)
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 1.6),
                    )
                  else
                    Icon(Icons.check_circle_outline,
                        size: 16, color: subColor),
                  const SizedBox(width: 6),
                  Text(_scanning ? '正在读取文件大小和清晰度' : '来源搜索已完成',
                      style: TextStyle(fontSize: 12, color: subColor)),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(23, 18, 23, 0),
            child: Container(height: 1, color: const Color(0xFFD5DADF)),
          ),
          Expanded(
            child: ListView.separated(
              padding: const EdgeInsets.fromLTRB(24, 21, 24, 16),
              itemCount: _order.length,
              // 沃TV 实测：卡片高 68、行距 12（行距 80 一拍）。
              separatorBuilder: (_, _) => const SizedBox(height: 12),
              itemBuilder: (context, pos) {
                final i = _order[pos];
                final r = _items[i];
                final cur = _same(r, widget.current);
                final bad = _bad.contains(i);
                final info = _info[i];
                final line2 = bad
                    ? '这条没有视频'
                    : (info == null
                        ? '读取中…'
                        : '${r.posterTitle} · $info');
                return GestureDetector(
                  onTap: () => widget.onPick(r),
                  behavior: HitTestBehavior.opaque,
                  child: Container(
                    height: 68,
                    padding: const EdgeInsets.fromLTRB(14, 0, 12, 0),
                    decoration: BoxDecoration(
                      color: cur ? const Color(0xFF292F37) : const Color(0xFFFCFDFE),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          // 沃TV 实测：两行墨迹在卡内 y18.0 / y41.8；我们的
                          // 文字盒居中后偏高 1.3dp，补一点上内边距压下去。
                          child: Padding(
                            padding: const EdgeInsets.only(top: 2.6),
                            child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${r.source.isEmpty ? '未知来源' : r.source} ｜ 夸克',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  height: 1.2,
                                  fontWeight: FontWeight.w500,
                                  color: cur ? Colors.white : AppTheme.textMain,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                line2,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  height: 1.2,
                                  color: cur
                                      ? Colors.white.withValues(alpha: .72)
                                      : (bad
                                          ? subColor.withValues(alpha: .6)
                                          : subColor),
                                ),
                              ),
                            ],
                          ),
                          ),
                        ),
                        if (cur)
                          const Icon(Icons.check, size: 18, color: Colors.white),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

