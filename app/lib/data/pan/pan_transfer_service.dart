/// 网盘转存 + 播放服务（2026-12-03 阶段 2 步骤 7）。
///
/// ## 为什么抽出来
///
/// PanPage 的 `_open()` 是全链路唯一实现（token → detail → 建目录 →
/// 复用检查 → save → 定位 → 播放，12-03 真机跑通）。阶段 2 的
/// 详情页（pan_detail_page）要点「选一个网盘资源 → 转存播放」，
/// **调同一份实现**，不是复制一份 PanPage 出来（龙哥 14:36 修正 ②）。
///
/// ## 进度回调
///
/// 转存一条链 1~2 秒、6 步。页面把 [onStep] 渲染成进度卡
///（PanPage 现有样式），服务本体不碰 UI。
library;

import 'package:flutter/material.dart';

import '../../app/ui_switches.dart';
import '../../infra/trace.dart';
import '../pan/episode_name.dart';
import '../pan/pan_account.dart';
import '../pan/quark_client.dart';
import '../search/pan_search_sources.dart';
import '../../pages/player_page.dart';
// 影视源那套播放页（2026-12-08 网盘搬家目标）。两个类同名 `PlayerPage`，
// 必须用别名，否则编译期歧义。
import '../../xpg/pages/player_page.dart' as xpg;

/// 网盘里我们自己的根目录（固定，不跟别家混）。
///
/// 沃TV 固定转存到 `TVBoxMac/`；我们用 `djshort/`，好处是用户想回收空间
/// 直接删这一个目录，也不至于和沃TV 转的文件互相干扰。
const String kPanRootDir = 'djshort';

/// 一步进度。label 是人话文案，i/n 是步数。
class TransferStep {
  const TransferStep(this.label, this.i, this.n);
  final String label;
  final int i;
  final int n;
  bool get isDone => i >= n;
}

class PanTransferService {
  PanTransferService._();

  static final PanTransferService instance = PanTransferService._();

  /// 防重入：转存链在飞时忽略新请求（对应 PanPage `_step != null` 的锁）。
  bool _busy = false;
  bool get busy => _busy;

  /// 剧目录 fid 记忆（剧名 → 目录 fid）。见第 3 步 `step('准备目录')` 处注释：
  /// 省掉每次点某一集的两次 `ensureDir` API（实测 1520ms）。
  /// 只活在本进程内存里，进程重启即清空；目录被删时由第 4 步的 catch 清掉。
  final Map<String, String> _dirCache = <String, String>{};

  /// O1（2026-12-07）：后台「预转存下一集」的独立锁。
  ///
  /// 为什么要跟 [_busy] 分开：预取是**用户没要求**的活，绝不能因为它占着
  /// 锁而让用户点的那一集静默失败（那是最坏的一种 bug：点了没反应）。
  /// 反过来用户一动，[_abortPf] 置位，预取在下一个阶段边界自尽。
  bool _pfBusy = false;
  bool _abortPf = false;
  bool get prefetching => _pfBusy;

  /// 转存一个分享并播放。
  ///
  /// [share] 要转存的分享（pwdId + 提取码 + 展示标题）。
  /// [ep] 目标集号（1 基；0 = 不指定，挑第一个）。
  /// [preferFid] 详情页场景：用户在分享里**点选的那个文件**，转存后优先播它。
  /// [preferName] 同上，但按**文件名**匹配（2026-12-03 真机补）：
  ///   `preferFid` 是**分享体系**的 fid，转存到网盘后 fid 会变，靠它对不上，
  ///   结果「点 19.mkv 却播了 09.mkv」。文件名转存前后不变，是唯一稳的锚点。
  ///   两者都给时先 fid、后 name。
  Future<void> transferAndPlay(
    BuildContext context, {
    required RawShare share,
    int ep = 1,
    String? preferFid,
    String? preferName,
    void Function(TransferStep step)? onStep,
    /// 转存完**不播放**，把文件交给调用方（详情页预览区要就地播，
    /// 而不是推全屏页）。给了这个回调就跳过 `_play`。
    void Function(String title, QuarkEntry file)? insteadOfPlay,

    /// 详情页点中的**那个条目本身**（带 `share_fid_token`）。
    /// 有它就能做到「点哪集只转哪集」——夸克的 `sharepage/save` 接
    /// `fid_list`，分享内任意层级的文件都能单独转（2026-12-04 龙哥口径：
    /// 沃TV 选一集就只转一集）。
    ///
    /// 2026-12-09：**它自带的 `shareToken` 不再是首选票** —— 那是详情页扫描时
    /// 那把 stoken 签的，配第 5 步新取的 stoken 会被夸克回 41020。现在只当
    /// 「同源票都定位不到」时的最后一档兜底，见第 5 步那段注释。
    QuarkEntry? preferEntry,

    /// O1（2026-12-07）：后台预取模式。不置 [_busy]、不弹 toast、用户一动就中止。
    /// 传 true 时调用方必须自己保证「结果不用来改 UI」。
    bool quiet = false,

    /// F2 换源循环内部用（2026-12-09）：连续试多条候选分享时不再逐条 toast。
    /// 默认 false ⇒ 所有既有调用点行为不变；用户直接点的那一次不传，
    /// 所以「转存被拒」原来那句提示照旧会弹。
    bool suppressToast = false,
  }) async {
    if (quiet) {
      if (_busy || _pfBusy) return;
      _pfBusy = true;
    } else {
      if (_busy) return;
      _busy = true;
      _abortPf = true; // 用户点了 ⇒ 正在飞的预取收手
    }
    var stageLabel = '';
    void step(String label, int i, int n) {
      if (quiet && _abortPf) throw const _PrefetchAborted();
      stageLabel = label;
      final s = TransferStep(label, i, n);
      onStep?.call(s);
      trace('pan.step', '$i/$n $label');
    }

    try {
      step('正在准备', 1, 6);
      final cookie = await PanAccount.instance.cookie();
      if (cookie.isEmpty) {
        if (!quiet && context.mounted) _toast(context, '先粘贴网盘 Cookie');
        return;
      }
      if (share.shareId.isEmpty) {
        if (!quiet && context.mounted) _toast(context, '这条结果没有分享链接');
        return;
      }
      if (PanAccount.instance.expired.value) {
        if (!quiet && context.mounted) {
          _toast(context, '夸克登录已过期，请到「我的 → 设置 → 网盘」重新登录');
        }
        return;
      }
      final title = share.title.trim().isEmpty ? '未命名' : share.title.trim();

      step('读取分享', 2, 6);
      final c = QuarkClient(cookie);
      var info = await c.shareTokenInfo(share.shareId, passcode: share.pwd);
      var stoken = info.stoken;
      var pwdId = info.pwdId;
      final top = await c.shareDetail(pwdId, stoken);
      if (top.isEmpty) throw QuarkException('分享是空的或已失效');

      step('准备目录', 3, 6);
      // 2026-12-09（批C）：`ensureDir` 是两次夸克 API（建根目录 + 建/查剧目录），
      // 同一部剧每次点某一集都要重走一遍。实测 `pan.step 3/6 准备目录` →
      // `4/6 检查是否已转存` 花了 **1520ms**（tap 91853 → step3 92000 → step4 93520），
      // 而这段结果在一部剧的生命周期里不会变。加一层按剧名记忆的 fid 缓存：
      // 命中即跳过两次 API；未命中照旧，并记 trace 以便复算。
      // 失效保护：第 4 步列目录失败（目录被删/改名）时清掉这条缓存并原样抛出，
      // 下一次点会回到完整路径。
      final String dirKey = safeName(title);
      final String? cachedDir = _dirCache[dirKey];
      final String dir;
      if (cachedDir == null) {
        final root = await c.ensureDir(kPanRootDir, '0');
        dir = await c.ensureDir(dirKey, root);
        _dirCache[dirKey] = dir;
        trace('pan.dir.resolve', 'title=$dirKey fid=$dir cached=0');
      } else {
        dir = cachedDir;
        trace('pan.dir.cached', 'title=$dirKey fid=$dir');
      }

      // 目标文件名 = 版本标签 + 原扩展名（P0-3：复刻沃TV 的命名法）。
      // 转存前就定好，复用判断和新文件改名都用同一个名字。
      final wantName = (preferName == null || preferName.isEmpty)
          ? ''
          : targetNameOf(preferName);

      step('检查是否已转存', 4, 6);
      late final List<QuarkEntry> existing;
      try {
        existing = await collectVideos(c, dir);
      } catch (e) {
        // 目录缓存失效（被删/改名）：清掉，让下一次点回到完整路径。
        if (_dirCache[dirKey] == dir) _dirCache.remove(dirKey);
        trace('pan.dir.cache.drop', 'title=$dirKey $e');
        rethrow;
      }
      QuarkEntry? have;
      if (wantName.isNotEmpty) {
        have = _byTargetName(existing, wantName);
        // 兼容改名前的老文件：原名还在就直接改名，不重复转存。
        if (have == null) {
          final legacy = _lookup(existing, null, preferName);
          if (legacy != null && legacy.name != wantName) {
            try {
              await c.rename(legacy.fid, wantName);
              have = QuarkEntry(
                  fid: legacy.fid,
                  name: wantName,
                  size: legacy.size,
                  isDir: false);
              trace('pan.rename.migrate', '${legacy.name} → $wantName');
            } catch (e) {
              trace('pan.rename.err', 'migrate $e');
              have = legacy;
            }
          } else {
            have = legacy;
          }
        }
      } else {
        have = _lookup(existing, preferFid, null) ??
            (ep > 0 ? pickEpisode(existing, ep) : null);
      }
      if (have != null) {
        trace('pan.transfer.reuse',
            'dir=$dir ep=$ep files=${existing.length} pick=${have.name}');
        if (insteadOfPlay != null) {
          insteadOfPlay(title, have);
          return;
        }
        await _play(context, title, have);
        return;
      }
      if (existing.isNotEmpty) {
        trace('pan.transfer.partial',
            'dir=$dir ep=$ep 有 ${existing.length} 个文件但不是这一集，继续转存');
      }

      step('转存到网盘（夸克处理中）', 5, 6);
      // 仅测试用（`debugTestForceTransferFail`，运行期开关，默认 false）：
      // 模拟「转存失败」。
      // 放在第 5 步之后，前面 1~4 步（取 token / 列目录 / 建目录 / 复用检查）
      // 保持真实，进度卡走到 5/6 才失败；抛错落进本方法既有 catch
      //（打 `pan.transfer.err` + toast），`finally` 照常释放 _busy/_pfBusy。
      // 上层：宿主 `_fsEpisodeRequest` 拿不到 `_fsSwapUrl` ⇒ 返回 ''
      // ⇒ 全屏页 `_toast('换集失败，请重试')` ⇒ 2.6s 浮层。
      // 2026-12-09：从读编译期 const 改成读运行期变量，同一个包能验两条路径；
      // 变量初值就是那个 const，不设置时那一行 `if` 永不执行。
      // 2026-12-09（本轮）：抛的改成「转存失败」专用类型 —— 裸 QuarkException
      // 在本方法末尾只做 trace + toast（不重抛），详情页 `_tryFallbacks` 收到
      // 的不是这个异常而是「什么都没发生」，换源链一次都跑不起来。
      if (debugTestForceTransferFail) {
        trace('pan.transfer.test.fail', 'ep=$ep forced');
        throw const TransferFailedException('测试开关：强制转存失败');
      }
      // 2026-12-09（A06 成功分支验收）：只让前 N 次失败，之后恢复真实路径。
      // 用来造「首条来源被拒、第二条成功」的样本（`pan.detail.alt.hit tried=1`）。
      if (debugFailTransfersOnce > 0) {
        debugFailTransfersOnce--;
        trace('pan.transfer.test.fail.once', 'ep=$ep left=$debugFailTransfersOnce');
        throw const TransferFailedException('测试开关：首条来源强制失败');
      }
      // 「点哪集只转哪集」（龙哥 2026-12-04：沃TV 选一集就只转一集）。
      //
      // 2026-12-08（用户裁决「只存当前 1 集」）：最后一档「都没有才整包」取消 ——
      // 开关打开时改成「再去子目录找这一集」，找不到按错误路径上报，不再把整个
      // 分享（历史上有 66 / 78 个条目的）一次转进来。开关关掉 = 旧行为。
      //
      // 2026-12-09（403 / 41020「转存文件token校验异常」）：**票必须与会话票同源。**
      //
      // `saveAll` 一次提交两把 token：本次 `stoken`（第 2 步 `shareTokenInfo` 现取
      // 的那把）与每个文件的 `share_fid_token`；后者**属于产出那次 detail 响应的
      // 会话**（`quark_client.dart:70-76`）。改前是
      //     only = preferEntry ?? picked
      // 优先用详情页扫描时留下来的那个条目 —— 它的 `shareToken` 是几十秒前、
      // 另一把 stoken 签的 ⇒ 旧票配新会话票 ⇒ 夸克回 403 / code=41020。
      //
      // 现在按「同源优先」取票，顺序固定为：
      //   ① 根层 = `top`（第 2 步就是拿这把 stoken 列的，之后没再取过 token）；
      //   ② 子目录 = `_locateOne`（同一把 stoken 现列，只在 ① miss 时走）；
      //   ③ `preferEntry` 只作最后一档兜底：①② 都定位不到（分享层级比
      //      `_locateOne` 的下钻深）时才会用到它，票可能已过期，行为与改前完全
      //      一致 —— 照旧 403 → 既有「重取 token + 重列」救援 → 仍被拒则交给
      //      上层换源。不新增请求、不改变任何既有错误路径。
      // 开关关掉那条分支逐字保留旧顺序（它的契约就是「回到 12-08 之前」）。
      final picked = _lookup(top, preferFid, preferName);
      // `src` 只用于下面那行现场日志，不影响分支。
      String src;
      QuarkEntry? only;
      if (!kPanSingleEpisodeOnly) {
        only = preferEntry ?? picked;
        src = identical(only, picked) ? 'root' : 'ui';
      } else {
        only = picked;
        src = 'root';
        if (only == null) {
          only = await _locateOne(c, pwdId, stoken, top,
              preferFid: preferFid, preferName: preferName, ep: ep);
          src = 'locate';
        }
        // 2026-12-09（真机实证：`pan.save.ticket src=ui` 就地 403/41020）：
        // 一层下钻搜不到时，旧写法退到 `preferEntry`（详情页那次会话签的票），
        // 配本次 stoken 提交 ⇒ 必然「转存文件token校验异常」。
        // 所以这里**不再退旧票**，改成用同一把 stoken 深搜（最多 4 层目录）。
        if (only == null) {
          only = await _locateDeep(c, pwdId, stoken, top,
              preferFid: preferFid, preferName: preferName, ep: ep);
          src = 'deep';
        }
      }
      if (kPanSingleEpisodeOnly && only == null) {
        trace('pan.save.nolocate',
            'ep=$ep want=${preferName ?? preferFid ?? '-'} top=${top.length}');
        throw QuarkException('这条分享里定位不到要看的这一集（文件名/集号都对不上），换一条试试');
      }
      // 2026-12-09：把「这一集的票到底来自哪儿」写进现场日志（只记长度、不记内容），
      // 下一次真机复核时一眼能分出：root/locate = 本次 stoken 现场列的票；
      // ui = 退到旧票（同源票没定位到）；all = 整包。
      trace('pan.save.ticket',
          'src=${only == null ? 'all' : src} name=${only?.name ?? '-'}'
          ' tokLen=${only?.shareToken.length ?? 0} stokenLen=${stoken.length}');
      final toSave = only != null ? <QuarkEntry>[only] : top;
      // stoken 复用不重取（P0 实测：我们只读根层不递归，token 不刷新）；
      // 403 兜底一次「重取 token + 重发」。
      try {
        await c.saveAll(
            entries: toSave,
            toPdirFid: dir,
            pwdId: pwdId,
            stoken: stoken);
      } on QuarkException catch (e) {
        if (e.status == 403) {
          trace('pan.save.retry', '403 → 重取 token');
          info = await c.shareTokenInfo(share.shareId, passcode: share.pwd);
          stoken = info.stoken;
          pwdId = info.pwdId;
          // 2026-12-04 真机 bug：这里原来拿「整份 again」重发 —— 于是点一集
          // 却把整个分享（66 集）全转存了，网盘里瞬间多 66 个文件。
          // 重取 token 后 `share_fid_token` 会变，所以必须按名字重新定位
          // 那个文件（子目录里的还要再下钻一层），只转它一个。
          final again = await c.shareDetail(pwdId, stoken);
          final list2 = again.isEmpty ? top : again;
          var pick2 = _lookup(list2, preferFid, preferName);
          // 重取 token 之后旧票全部失效，必须用**新 token 现场再列**；
          // 一层搜不到就深搜（多层嵌套分享），仍然找不到就按「定位不到」报，
          // 绝不回退用重取前的 `only`（那是上一把会话的票，必然 41020）。
          pick2 ??= await _locateDeep(c, pwdId, stoken, list2,
              preferFid: preferFid, preferName: preferName, ep: ep);
          final retry = pick2;
          trace('pan.save.retry.pick', 'pick=${retry?.name ?? '-'}');
          if (retry == null) {
            trace('pan.save.refused', '重取 token 后定位不到 top=${top.length}');
            throw const TransferRefusedException();
          }
          try {
            await c.saveAll(
                entries: <QuarkEntry>[retry],
                toPdirFid: dir,
                pwdId: pwdId,
                stoken: stoken);
          } on QuarkException catch (e2) {
            // 2026-12-05 真机：403 重取 token 后仍报「token校验异常」。
            // 触发场景是「剧名/清晰度/集」三四层套娃、几十上百文件的分享
            //（PanSou 那条两京十五日 78 个文件）—— 这类分享不让单集转存。
            // 文件少 → 退回整包；文件多 → 抛「被拒」，由 UI 引导换源
            //（整包 394G 转下来既慢又吃配额，不能自动干）。
            trace('pan.save.refused', '$e2 top=${top.length}');
            if (!kPanSingleEpisodeOnly && top.isNotEmpty && top.length <= 12) {
              // 旧行为（开关关掉才走）：文件少就整包兜底。
              trace('pan.save.fallback2', '整包兜底 top=${top.length}');
              await c.saveAll(
                  entries: top,
                  toPdirFid: dir,
                  pwdId: pwdId,
                  stoken: stoken);
            } else {
              // 2026-12-08：文件多或开关打开 ⇒ 一律拒绝整包，交给上层换源（F2）。
              throw const TransferRefusedException();
            }
          }
        } else if (only != null && !kPanSingleEpisodeOnly) {
          // 旧行为（开关关掉才走）：有的分享不允许挑单个文件转 → 退回整包。
          trace('pan.save.fallback', '单文件转存失败，退回整包：$e');
          await c.saveAll(
              entries: top,
              toPdirFid: dir,
              pwdId: pwdId,
              stoken: stoken);
        } else {
          // 2026-12-08（只存当前 1 集）：单文件转存失败且不允许再退整包 ⇒
          // rethrow 到下面的 catch → toast / 详情页自动换源（F2）。
          // 2026-12-09（本轮）：原来的裸 `rethrow` 抛的还是 QuarkException，末尾
          // 那层 catch 会把它熄火，换源链同样收不到 ⇒ 这里包成专用类型再抛。
          if (kPanSingleEpisodeOnly) {
            trace('pan.save.single.err', '${only?.name ?? '-'} $e');
          }
          throw TransferFailedException('$e');
        }
      }

      step('定位视频文件', 6, 6);
      final vids = await collectVideos(c, dir);
      if (vids.isEmpty) {
        // 2026-12-05：原话是「转存后在 /djshort/xxx/ 里没找到视频」——
        // 路径对用户毫无意义。改成他能判断的：这条是音频/花絮，换一条。
        trace('pan.transfer.novideo', 'dir=/$kPanRootDir/$title/');
        throw QuarkException('这条分享里没有视频（可能是音频或花絮），换一条试试');
      }
      // 顺序：点名的那一个 → 按集号 → 第一个。
      // **不能**让 preferFid miss 后直接掉到按集号（那就是「点 19 播 09」的根因）。
      var file = _lookup(vids, preferFid, preferName) ??
          (preferName == null && ep > 0 ? pickEpisode(vids, ep) : null) ??
          vids.first;
      // P0-3：转存后按「版本标签 + 原扩展名」改名（沃TV 的命名法）。
      // 改名失败不影响播放 —— 名字丑一点，但能播。
      if (wantName.isNotEmpty && file.name != wantName) {
        try {
          await c.rename(file.fid, wantName);
          file = QuarkEntry(
              fid: file.fid, name: wantName, size: file.size, isDir: false);
        } catch (e) {
          trace('pan.rename.err', '${file.name} → $wantName $e');
        }
      }
      trace('pan.transfer.ok',
          'title=$title files=${vids.length} ep=$ep pick=${file.name}'
          ' want=${preferName ?? preferFid ?? '-'}');
      if (insteadOfPlay != null) {
        insteadOfPlay(title, file);
        return;
      }
      await _play(context, title, file);
    } on _PrefetchAborted {
      trace('pan.prefetch.ep.abort', 'stage=$stageLabel 用户已介入');
    } on QuarkAuthException {
      PanAccount.instance.markExpired();
      if (!quiet && context.mounted) _toast(context, '夸克登录已过期，请重新登录');
    } catch (e) {
      // 2026-12-09（F2 死代码修复）：`TransferRefusedException` 不许在这里熄火。
      //
      // 背景（docs/AUDIT-网盘单条视频不允许转存-20261209.md §0/§4）：12-08 起
      // 「403 重取 token 后仍被拒」一律 `throw const TransferRefusedException()`，
      // 设计意图是让详情页 `_playInline` 的 `on TransferRefusedException` 自动换源
      // （F2）。但这里原来既不 `rethrow` 也不返回状态 ⇒ 异常当场被吃掉，
      // `pan_detail_page.dart` 那段换源分支从未执行过。
      //
      // 修法：提示照发（用户点一下必须有可见反馈），然后原样上抛给上层判断。
      // 其余异常维持原行为（只 trace + toast），不扩大改动面。
      //
      // 2026-12-09（本轮）：这一条原来只让 `TransferRefusedException` 上抛，
      // 而「第 5 步转存失败」抛的是 `QuarkException` ⇒ 统统在这里熄火，
      // `pan_detail_page.dart` 的 `catch (e)` → `_tryFallbacks` 全程没执行过。
      // 现在把「转存失败」这一类（`TransferFailedException`，见文件末尾）一并
      // 上抛；其余类型（分享读取失败 / 定位不到这一集 / 非转存的 Quark 报错）
      // 一个字不改，仍然只 trace + toast。
      final refused = e is TransferRefusedException;
      final failed = e is TransferFailedException;
      trace(quiet ? 'pan.prefetch.ep.fail' : 'pan.transfer.err',
          refused ? '$e refused=1' : (failed ? '$e failed=1' : '$e'));
      if (!quiet && !suppressToast && context.mounted) _toast(context, '$e');
      if (refused || failed) rethrow;
    } finally {
      if (quiet) {
        _pfBusy = false;
      } else {
        _busy = false;
        _abortPf = false;
      }
    }
  }

  /// 在分享里定位「当前要看的这一集」（2026-12-08 用户裁决「只存当前 1 集」）。
  ///
  /// 顺序：`preferFid` → `preferName` → 集号（根层）→ 集号（子目录一层，最多
  /// [maxDirs] 个）→ 「整条分享只有一个视频」时就是它（电影/单集分享）。
  ///
  /// **给了名字就只按名字认**：名字 miss 时绝不掉到按集号 —— 那就是
  /// 「点 19 播 09」的根因。全都对不上返回 null，由调用方按错误路径上报，
  /// **不退化整包**（整包转存历史上有 66 / 78 个条目，是最吃网盘容量的单点）。
  static Future<QuarkEntry?> _locateOne(
    QuarkClient c,
    String pwdId,
    String stoken,
    List<QuarkEntry> top, {
    String? preferFid,
    String? preferName,
    int ep = 0,
    int maxDirs = 8,
  }) async {
    final hit = _lookup(top, preferFid, preferName);
    if (hit != null) return hit;
    final named = preferName != null && preferName.isNotEmpty;
    // 只在**文件**里按集号认：目录名也可能叫「第01集」，那转进去就是一整集目录。
    if (!named && ep > 0) {
      final byEp = pickEpisode(top.where((e) => !e.isDir).toList(), ep);
      if (byEp != null) return byEp;
    }
    // 子目录一层：夸克分享常见「剧名/清晰度/集」两层结构。
    // 只读不写；单个子目录读失败不影响其他候选。
    for (final d in top.where((e) => e.isDir).take(maxDirs)) {
      try {
        final sub = await c.shareDetail(pwdId, stoken, pdirFid: d.fid);
        final inSub = _lookup(sub, preferFid, preferName);
        if (inSub != null) return inSub;
        if (!named && ep > 0) {
          final byEp = pickEpisode(sub.where((x) => !x.isDir).toList(), ep);
          if (byEp != null) return byEp;
        }
        // 单集/电影分享：整个子目录只有一个视频，那它就是要看的这一集。
        if (!named && ep <= 1) {
          final vids = sub.where((x) => !x.isDir && x.isVideo).toList();
          if (vids.length == 1) return vids.first;
        }
      } catch (e) {
        trace('pan.locate.dir.err', '${d.name} $e');
      }
    }
    if (!named && ep <= 1) {
      final vids = top.where((x) => !x.isDir && x.isVideo).toList();
      if (vids.length == 1) return vids.first;
    }
    return null;
  }

  /// 多层嵌套分享的**深搜**定位（2026-12-09，41020 真机实证后补）。
  ///
  /// 为什么需要：[`_locateOne`] 只下钻一层。真机那条 4K 分享是
  /// 「剧名 / 清晰度 / 集」两层往下，一层搜不到 → 旧代码退到详情页那次会话
  /// 签的票（`src=ui`）→ `save` 403 / `code=41020`。同一把 stoken 深搜拿到的票
  /// 与 `save` 的会话票必然同源，这才是唯一满足不变量的取票方式。
  ///
  /// 只读：只列目录（`sharepage/detail`），不写、不转存。
  /// 上限 [maxDepth] 层、[maxDirs] 个目录，避免分享目录爆炸时无限下钻。
  static Future<QuarkEntry?> _locateDeep(
    QuarkClient c,
    String pwdId,
    String stoken,
    List<QuarkEntry> top, {
    String? preferFid,
    String? preferName,
    int ep = 0,
    int maxDepth = 4,
    int maxDirs = 48,
  }) async {
    final sw = Stopwatch()..start();
    final named = preferName != null && preferName.isNotEmpty;
    final seen = <String>{};
    var frontier = <QuarkEntry>[for (final d in top) if (d.isDir) d];
    var dirs = 0;
    var calls = 0;
    for (var depth = 1; depth <= maxDepth && frontier.isNotEmpty; depth++) {
      final next = <QuarkEntry>[];
      for (final d in frontier) {
        if (dirs >= maxDirs) break;
        if (!seen.add(d.fid)) continue;
        dirs++;
        List<QuarkEntry> sub;
        try {
          sub = await c.shareDetail(pwdId, stoken, pdirFid: d.fid);
          calls++;
        } catch (e) {
          trace('pan.locate.deep.err', 'depth=$depth ${d.name} $e');
          continue;
        }
        final hit = _lookup(sub, preferFid, preferName);
        if (hit != null) {
          trace('pan.locate.deep.hit',
              'depth=$depth dirs=$dirs calls=$calls ms=${sw.elapsedMilliseconds} name=${hit.name}');
          return hit;
        }
        if (!named && ep > 0) {
          final byEp =
              pickEpisode(sub.where((x) => !x.isDir).toList(), ep);
          if (byEp != null) {
            trace('pan.locate.deep.hit',
                'depth=$depth dirs=$dirs calls=$calls ms=${sw.elapsedMilliseconds} name=${byEp.name} by=ep');
            return byEp;
          }
        }
        next.addAll(sub.where((x) => x.isDir));
      }
      frontier = next;
    }
    trace('pan.locate.deep.miss',
        'dirs=$dirs calls=$calls ms=${sw.elapsedMilliseconds} want=${preferName ?? preferFid ?? '-'} top=${top.length}');
    return null;
  }

  /// 找用户点名的那个文件：**fid 优先、文件名兜底**。
  ///
  /// fid 只在同一个分享体系里有效；转存到网盘后 fid 全变（2026-12-03 真机：
  /// 传分享 fid 进来，转存后 `_findByFid` 必然 miss）。文件名转存前后一致。
  static QuarkEntry? _lookup(
      List<QuarkEntry> list, String? fid, String? name) {
    if (fid != null && fid.isNotEmpty) {
      for (final e in list) {
        if (e.fid == fid) return e;
      }
    }
    if (name != null && name.isNotEmpty) {
      for (final e in list) {
        if (e.name == name) return e;
      }
      // 重名转存会被夸克改名成 `xxx(1).mp4`：按去掉扩展名后的前缀再认一次。
      final stem = name.contains('.')
          ? name.substring(0, name.lastIndexOf('.'))
          : name;
      if (stem.isNotEmpty) {
        for (final e in list) {
          if (e.name.startsWith(stem)) return e;
        }
      }
    }
    return null;
  }

  /// 把网盘里的一个文件交给播放页（PlayerPage.localUrl = 完全不请求后端，
  /// 会话层把 `pan://` 换成本地代理地址）。
  Future<void> _play(BuildContext context, String title, QuarkEntry file) async {
    if (!context.mounted) return;
    final pseudo = 'pan://${file.fid}?q=${Uri.encodeComponent(file.name)}';
    // 2026-12-08（左上角要「剧名 + 集数」）：集号直接从文件名认
    // （`第09集` / `E09` / `09.mp4`）；认不出就不传，顶栏只画剧名，
    // 绝不编一个「第1集」出来。
    final epNo = episodeOfFile(file.name);
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) {
        // 一键回退（`kPanPlayerViaXpg`）：false = 逐字回到 12-08 之前那套。
        if (!kPanPlayerViaXpg) {
          return PlayerPage(
            vodId: vidOf(file.fid),
            title: title,
            // T133：文件名认得出第 N 集就按集号过门禁（0-based）。
            epIndex: epNo == null ? 0 : epNo - 1,
            // 只是展示用的文字（顶栏 / 分享文案）；播放链路不读它。
            epTitle: epNo == null ? '' : '第$epNo集',
            shortDrama: true,
            // 2026-12-08：网盘单文件播放同样是「竖滑调亮度/音量」，
            // 不是短剧那套上下滑切集（这条路本就没有下一集，滑了只会“没反应”）。
            sideSwipe: kPanFsSideSwipe,
            // 左上角「剧名 第N集」（开关见 `ui_switches.kPanFsTopTitleWithEp`）。
            topTitleWithEp: kPanFsTopTitleWithEp,
            localUrl: pseudo,
          );
        }
        return xpg.PlayerPage(
          vodId: vidOf(file.fid),
          title: title,
          // T133：同上，按文件名集号过门禁。
          epIndex: epNo == null ? 0 : epNo - 1,
          // 只是展示用的文字（顶栏 / 分享文案）；播放链路不读它。
          epTitle: epNo == null ? '' : '第$epNo集',
          localUrl: pseudo,
          // **不传** `shortDrama` / `sideSwipe` / `topTitleWithEp`（原因见
          // `pan_detail_page._fsPlayer` 的注释）：xpg 页 `_short` 只认显式入参
          //（默认 false）⇒ 竖滑天然是亮度/音量；顶栏开关由 xpg 页页内固定传。
          // 误传 `shortDrama: true` 会出现「竖滑既不切集也不调亮度/音量」。
          //
          // `fetchRemoteMeta: false`：单文件播放同样用假 id（`vidOf(fid)`），
          // sources / detail / danmu 三条请求一律不发。
          fetchRemoteMeta: false,
        );
      },
    ));
  }

  /// fid（32 位 hex）→ 稳定小整数，只当播放历史的分组键用。
  static int vidOf(String fid) {
    if (fid.length < 8) return fid.hashCode;
    return int.tryParse(fid.substring(0, 8), radix: 16) ?? fid.hashCode;
  }

  /// 在目录里找视频文件（最多下钻 3 层：夸克分享常套一层同名文件夹）。
  /// 在目录里找视频文件（2026-12-05 重写：**合并所有分支** + 深到 4 层）。
  ///
  /// 转存后我们的网盘目录结构 = 分享原结构（整包转存时），实测「兰香如故」
  /// 是 `剧名/清晰度/集`，集分散在 4K DV / HDR / SDR 四个子目录里 ——
  /// 原来 `if (out.isNotEmpty) break` 只取第一个非空分支，会缺集。
  ///
  /// [box] 是单次调用的请求预算（`[48]`，递归里递减），防打爆夸克。
  static Future<List<QuarkEntry>> collectVideos(QuarkClient c, String fid,
      [int depth = 0, List<int>? box]) async {
    final b = box ?? <int>[48];
    if (b[0] <= 0) return const <QuarkEntry>[];
    b[0]--;
    final out = <QuarkEntry>[];
    final list = await c.listDir(fid);
    for (final e in list) {
      if (e.isVideo) out.add(e);
    }
    if (depth < 4) {
      for (final e in list.where((e) => e.isDir)) {
        if (b[0] <= 0) break;
        out.addAll(await collectVideos(c, e.fid, depth + 1, b));
      }
    }
    // 文件名里通常带「第01集」，字典序在补零的情况下等于集数序
    out.sort((a, b) => a.name.compareTo(b.name));
    return out;
  }

  /// 目录名去掉非法字符（夸克会拒掉 `/` 和超长名）。
  static String safeName(String s) {
    var t = s.replaceAll(RegExp(r'[\\/:*?"<>|\r\n]'), ' ').trim();
    if (t.length > 60) t = t.substring(0, 60);
    return t.isEmpty ? '未命名短剧' : t;
  }

  /// 把原始文件名变成「版本标签 + 原扩展名」。
  ///
  /// 沃TV 转存后网盘里叫 `4K HDR 高码率.mkv` / `4K.mkv`（2026-12-04 实测），
  /// 不是分享里的原始长名。我们照这个做法：去扩展名 → 砍引流尾巴
  ///（方括号里带网址/「更多」的那种）→ 清非法字符 → 截断 → 拼回扩展名。
  ///
  /// **不做「猜哪几个字是片名」**：猜错会把不同版本改成同一个名字，
  /// 反而互相覆盖。
  static String targetNameOf(String src) {
    final i = src.lastIndexOf('.');
    final hasExt = i > 0 && i < src.length - 1;
    final ext = hasExt ? src.substring(i + 1).toLowerCase() : 'mp4';
    var stem = hasExt ? src.substring(0, i) : src;
    stem = stem.replaceAll(
        RegExp(r'[\[\(（【][^\]\)）】]*(https?://|www\.|更多|公众号|关注)[^\]\)）】]*[\]\)）】]'),
        ' ');
    stem = stem
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (stem.length > 60) stem = stem.substring(0, 60).trim();
    if (stem.isEmpty) stem = '视频';
    return '$stem.$ext';
  }

  /// 按**目标名**找已转存的文件（复用判据）。
  static QuarkEntry? _byTargetName(List<QuarkEntry> list, String want) {
    if (want.isEmpty) return null;
    for (final e in list) {
      if (e.name == want) return e;
    }
    // 重名转存会被夸克改成 `xxx(1).mp4`：按去扩展名的前缀再认一次
    final stem =
        want.contains('.') ? want.substring(0, want.lastIndexOf('.')) : want;
    if (stem.isEmpty) return null;
    for (final e in list) {
      if (e.name.startsWith(stem)) return e;
    }
    return null;
  }

  static void _toast(BuildContext context, String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 3)),
    );
  }
}

/// 转存被夸克拒绝（2026-12-05）。
///
/// 具体表现是 `pan.transfer.err 转存文件token校验异常` —— 出在
/// 「剧名/清晰度/集」多层目录、文件数几十以上的分享上。
/// 上层捕获后不要直接报错，应该提示「换个源」并弹源选择列表。
class TransferRefusedException implements Exception {
  const TransferRefusedException();
  @override
  String toString() => '这条分享不让单集转存';
}

/// 「转存这一步」失败（2026-12-09）。
///
/// 语义边界只有一个：**第 5 步 `sharepage/save`（把这集存进自己网盘）没成功**。
/// 分享读取失败（分享空 / 失效）、定位不到这一集、登录过期、直链取不到
/// 都**不是**这一类，照旧只 trace + toast，不上抛。
///
/// 为什么要单独一个类型：本方法末尾的 catch 原来只放
/// [TransferRefusedException] 过去，`QuarkException` 一律被吃掉 ⇒
/// 详情页 `_playInline` 的换源链（`_tryFallbacks`）从来没被触发过
/// （A06：`/testsw?transferfail=1` 进集级转存失败，trace 里没有
/// `alt.none` / `alt.hit` / `tried=N`，屏上也无 toast）。
///
/// 消息原样透传：`toString()` 就是失败原因本身，所以服务层原有的
/// `pan.transfer.err` 打点与 toast 文案逐字不变；上层若按关键字判
/// （如 `41020` / `token校验异常`）也照旧能命中。
class TransferFailedException implements Exception {
  const TransferFailedException(this.reason);

  /// 原样保留的失败原因（通常是 `QuarkException` 的 message）。
  final String reason;

  @override
  String toString() => reason;
}

/// O1（2026-12-07）：后台预取被用户操作打断。
///
/// 只在 `quiet: true` 的那条链里抛，用来在**阶段边界**退出 —— 已经发出去的
/// 那一两个 HTTP 请求不追回（夸克那边无所谓），但不会再往下走第 5 步的
/// `saveAll`，也就不会跟用户点的那一集抢接口。
class _PrefetchAborted implements Exception {
  const _PrefetchAborted();
}
