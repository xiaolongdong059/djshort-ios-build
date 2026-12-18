/// 多源搜索聚合（2026-12-03 阶段 2 步骤 6）。
///
/// ## 任务书 §4.2 的三条硬要求
///
/// 1. **结果缓存 ≥30 分钟**：同关键词不重复打（内存 Map，进程生命周期）；
/// 2. **源间请求间隔 ≥1s**：每个源记 `lastAt`，不满 1s 先补齐等待；
///    403/429 → 指数退避 1/2/4s，退避完仍失败 → 轮换到下一个源；
/// 3. **容忍截断响应**：jsonDecode 失败在源内重试一次（见 PanSouSource）。
///
/// ## 分组口径（对齐沃TV 结果行「来源｜清晰度｜组数」）
///
/// 多个源常给出同一条目的不同分享组。聚合按**归一化标题**分组：
/// 一组 = 一部片，行内展示 `主来源｜清晰度｜N 组分享`；组内的每条
/// 分享进详情页供挑选（点组 → 详情页列每个分享的文件/清晰度/大小）。
library;

import 'dart:async';

import '../../infra/link_capacity.dart';
import '../../infra/trace.dart';
import '../../app/ui_switches.dart';
import '../local/pan_index_store.dart';
import 'pan_search_sources.dart';
import 'pan_title.dart';

/// 结果行（扁平列表的一条）。
class PanSearchResult {
  const PanSearchResult({
    required this.title,
    required this.quality,
    required this.groups,
    String? posterTitle,
    this.cover = '',
  }) : posterTitle = posterTitle ?? title;

  /// 片名（组内最长的原始标题，比截断的更有信息量）。
  final String title;

  /// 清晰度标签（从组内标题提取：4K/1080P/…；没有给空串）。
  final String quality;

  /// 同名分享组（每条一个夸克分享链接）。
  final List<RawShare> groups;

  /// 源自带的封面（有就不用去豆瓣搜了，2026-12-04 照抄沃TV）。
  final String cover;

  /// 拿去豆瓣搜海报用的**最短片名**（2026-12-04）。
  ///
  /// `title` 是给人看的（`泥面人 外挂(2026)`），豆瓣搜不到带版本后缀的词；
  /// 这里取清洗后片名的**第一个词**（`泥面人`），命中率高得多。
  final String posterTitle;

  /// 来源名（组内第一个的来源；混合来源取条数最多的那个）。
  String get source {
    var best = '';
    var bestN = -1;
    final byName = <String, int>{};
    for (final g in groups) {
      byName[g.source] = (byName[g.source] ?? 0) + 1;
    }
    byName.forEach((k, v) {
      if (v > bestN) {
        bestN = v;
        best = k;
      }
    });
    return best;
  }

  int get groupCount => groups.length;

  /// 卡片第二行用的「规格」串（2026-12-05，对齐沃TV 的原始标题信息量）。
  ///
  /// 我们的卡片标题是**清洗后的干净片名**（`兰香如故`），沃TV 是原始长标题
  /// （`兰香如故（2026）【谭松韵/刘学义】【4K SDR】【更新E24】`）。
  /// 干净片名的代价是「哪条是全集、哪条只有 24 集」完全看不出来 ——
  /// 所以从**原始标题**里把规格抠出来，单独占一行，最多 3 段。
  String get spec {
    final raw = groups.isEmpty ? title : groups.first.title;
    final out = <String>[];
    void add(String v) {
      if (v.isNotEmpty && !out.contains(v)) out.add(v);
    }

    if (RegExp(r'杜比视界|Dolby\s*Vision|\bDV\b', caseSensitive: false)
        .hasMatch(raw)) {
      add('杜比视界');
    } else if (RegExp(r'\bHDR\b', caseSensitive: false).hasMatch(raw)) {
      add('HDR');
    }
    if (RegExp(r'4K|2160P?', caseSensitive: false).hasMatch(raw)) {
      add('4K');
    } else if (RegExp(r'1080P?', caseSensitive: false).hasMatch(raw)) {
      add('1080P');
    } else if (RegExp(r'720P?', caseSensitive: false).hasMatch(raw)) {
      add('720P');
    }
    final m = RegExp(r'(全\s*\d+\s*集|完结|更新至\s*第?\s*\d+\s*集?)')
        .firstMatch(raw);
    if (m != null) add(m.group(1)!.replaceAll(RegExp(r'\s+'), ''));
    return out.take(3).join(' · ');
  }
}

/// A11/A16/A43（2026-12-09）：全源失败时把「失败源数」带出来。
///
/// 原来只把最后一个源的原始异常 `addError` 给 UI，界面显示的是
/// `TimeoutException after 0:00:08` 这种东西 —— 用户既不知道是几个源挂了，
/// 也分不清「一个源都没成」和「真没搜到」。
class AllSourcesFailed implements Exception {
  const AllSourcesFailed(this.failed, this.attempted);

  /// 真正失败的源数。
  final int failed;

  /// 本轮参与（含被跳过）的源总数。
  final int attempted;

  @override
  String toString() => 'AllSourcesFailed($failed/$attempted)';
}

class SearchAggregator {
  /// 公开构造（测试要新实例验证缓存/退避，不共用单例状态）。
  SearchAggregator();

  static final SearchAggregator instance = SearchAggregator();

  /// 源顺序 = 轮换顺序：主源 → 备源 → 垂直/SSR。
  /// 2026-12-04（P1-1）源清单调整：
  ///
  /// · **去掉云库宝**：实测它和 `so.252035.xyz` 是**同一个 PanSou 后端**
  ///   （同一关键词返回完全相同的 27 条），但它的链接是 `/go/xxx` 前端跳转
  ///   （202 无 Location），拿不到 `pan.quark.cn/s/<id>` ⇒ 每条都被
  ///   `isQuark` 丢掉，永远 0 条。留着只多付一次请求和一次限流风险。
  /// · PanSou 官方站挪到第一位：它是**直出夸克直链**的那个，
  ///   同一个词实测 11 条夸克。
  final List<SearchSource> sources = const [
    // 2026-12-05：**盘搜放第一位**。实测搜「兰香如故」52 条、第一条是
    // 48 文件 / 394G 的活分享；而原来的主力「小强盘」140 条抽检 13 条全死。
    PanssSource(),
    // 秒搜鸭（2026-12-05 新增）：`GET https://msouy.com/miov1/search?keyword=`
    // 一个词只回 1 条，但那条几乎「整理好了一部」—— 兰香如故 47 集正片、
    // 两京十五日 4K HDR 60帧、再婚皇后 杜比视界，零音频零空壳。
    // 定位：保底一条能播的，放在盘搜后面当第二顺位。
    MsouySource(),
    // 爱盼第二：影视库（标题就是干净片名 + 海报元数据），但要 1+N 次请求。
    AiPanSource(),
    // 不二尘 + 海豚搜 + 云搜：同一套 PHP 模板（`/s/<词>.html` + copyText），
    // SSR 页面直接给明文链接。云搜（wpys.cc）3 条里 2 条是活的。
    BuerchenSource(),
    BuerchenSource(host: 'www.haitunsou.com', name: '海豚搜', gapSeconds: 10),
    BuerchenSource(host: 'wpys.cc', name: '云搜', gapSeconds: 10),
    // 虎斑 + 闪电：同一套苹果 CMS 模板（huban.go / shandian.go 路径逐字相同），
    // 只是 base 不同 —— 一个类实例化两次，**封面都来自源站**
    HubanSource(),
    HubanSource(base: 'http://sd.sduc.site', name: '闪电'),
    PanSouSource(name: 'PanSou', host: 'https://so.252035.xyz'),
    UuukaSource(),
    WangpansouSource(),
    QixipanSource(),
    // 醉都音：WordPress SSR，一部片一篇文，量小但准（2026-12-04 抓包）。
    ZuidouyinSource(),
    // 小强盘：数据是 melost 的历史存档，量最大（兰香如故 local 150 条 +
    // remote 369 条）但杂。**2026-12-05 改**：它的 `local` 块带
    // `state`（ok / untested），旧代码只读 `remote` 把这块整个跳过了 ——
    // 现在两块都读，`state=ok` 的标 `verified`，排序时浮上来
    // （兰香如故那 2 条 ok 里，有一条是 47 集正片）。
    // 仍放最后：量太大，别让它把别的好源挤下去。
    XiaoqiangSource(),
  ];

  /// 关键词 → (结果, 时间)。30 分钟内直接给缓存。
  final Map<String, (List<PanSearchResult>, DateTime)> _cache = {};
  static const Duration _cacheTtl = Duration(minutes: 30);

  /// 每源上次请求时间（间隔 ≥1s）。
  final Map<String, DateTime> _lastAt = {};

  /// D1（2026-12-06）：搜索代际。
  ///
  /// 改造前 `_runStream` 里是 `await Future.wait(tasks)` —— 一旦开始就只能等到底，
  /// 用户连按 5 个关键词就会有 5 代任务同时在跑，谁先回来谁往 controller 里写，
  /// 屏幕上跳的是**上一个词**的结果。而且任务越多，各源的 `_respectGap` 排队越久，
  /// 越搜越慢。
  ///
  /// 现在每次搜索领一个代际号：新代一开，旧代的 task 在**三个位置**自检并退出
  /// （取间隔前 / 拿到间隔后 / 源返回后），旧代既不再 emit 也不写缓存。
  /// 已经发出的 HTTP 请求无法收回，但**结果会被丢弃**，排队与重绘不再累积。
  int _gen = 0;

  /// 主动取消当前搜索（页面 dispose、换词、下拉刷新前都调）。
  void cancel() {
    if (_gen == 0) return;
    _gen++;
    trace('agg.cancel', 'now gen=$_gen');
  }

  /// 退避计数（按源）：连续限流次数 → 退避 1/2/4s，3 次后本轮跳过该源。
  final Map<String, int> _strikes = {};

  /// 搜关键词，**只等最终结果**（测试与「必须一次拿到」的调用方用）。
  Future<List<PanSearchResult>> search(String keyword,
      {ShareFetcher? fetch}) async {
    var out = const <PanSearchResult>[];
    await for (final list in searchStream(keyword, fetch: fetch)) {
      out = list;
    }
    return out;
  }

  /// 流式搜索：**每完成一个源就推一次当前结果**（2026-12-04，先出第一批）。
  ///
  /// 真机实测源间差得极远：小强盘 0.8 秒回 25 条，盘搜搜 12 秒才回 ——
  /// 串着等完再显示，用户就得干瞪 18 秒。这里改成谁先回谁先上屏，
  /// 后续源到了再增量刷新（结果只在**条数变化**时才推，避免无意义重绘）。
  Stream<List<PanSearchResult>> searchStream(String keyword,
      {ShareFetcher? fetch, bool force = false}) {
    final kw = keyword.trim();
    if (kw.isEmpty) return Stream.value(const <PanSearchResult>[]);
    if (force) _cache.remove(kw);
    final hit = _cache[kw];
    if (hit != null && DateTime.now().difference(hit.$2) < _cacheTtl) {
      trace('agg.search.cache', 'kw=$kw n=${hit.$1.length}');
      return Stream.value(hit.$1);
    }
    final ctrl = StreamController<List<PanSearchResult>>();
    // D1：领代际号，顺手把上一代作废（连按关键词时只有最后一次算数）。
    final gen = ++_gen;
    // 计量用：新代起点。`首源上屏` = 第一条 `agg.src gen=N` 的时间戳 − 这一行的时间戳。
    trace('agg.gen', 'kw=$kw gen=$gen');
    // D3（2026-12-06）：先看磁盘索引，有就先上屏，再照常跑实时搜索。
    unawaited(_runStream(kw, fetch, ctrl, gen, useDisk: !force));
    return ctrl.stream;
  }

  Future<void> _runStream(String kw, ShareFetcher? fetch,
      StreamController<List<PanSearchResult>> ctrl, int gen,
      {bool useDisk = true}) async {
    // D1：本代是否还活着。旧代在这里自检退出，不再 emit、不再写缓存。
    bool alive() => gen == _gen;

    // 2026-12-04（P1-1）：**并发**打所有源。
    //
    // 原来是串行 + 每源间隔 1s：真机「泥面人」五个源排队 18 秒，
    // 其中盘搜搜一个源就超时 10 秒（`agg.fail TimeoutException`）——
    // 用户看到的就是「搜个词等半分钟」。
    // 现在同时发，总耗时 = 最慢那个源（并把源自身超时收到 8s）；
    // 「同源两次请求间隔 ≥1s」的保护仍然保留（按源记 lastAt，跨关键词生效）。
    final shares = <RawShare>[];
    Object? lastErr;
    var anyOk = false;
    // A11：失败的源计数（用于界面「N 个来源失败」）。
    var failCount = 0;
    var skipped = 0;
    var lastLen = -1;
    // 只在「结果行数变了」才推 —— 一个源回来但没新增可展示的行就不重绘。
    void emit() {
      if (!alive()) return;
      final r = group(shares, kw);
      if (r.length == lastLen) return;
      lastLen = r.length;
      if (!ctrl.isClosed) ctrl.add(r);
    }

    // D3：磁盘索引先说一遍（杀进程后的第一次搜同一个词，能立刻看到列表）。
    // 注意**不写 lastLen**，让实时结果照常推 —— 相当于 stale-while-revalidate：
    // 旧列表先顶上，等实时源回来再覆盖。
    if (useDisk) {
      final disk = await PanIndexStore.instance.get(kw);
      if (disk != null && disk.isNotEmpty && alive() && !ctrl.isClosed) {
        ctrl.add(disk);
        trace('pan.index.emit', 'kw=$kw n=${disk.length}');
      }
    }
    final tasks = <Future<void>>[];
    for (final src in sources) {
      if ((_strikes[src.name] ?? 0) >= 3) {
        trace('agg.skip', 'src=${src.name} strikes=${_strikes[src.name]}');
        skipped++;
        continue;
      }
      tasks.add(() async {
        try {
          if (!alive()) return;
          // A11 验收用：强制每个源都抛（默认 false，行为不变）。
          if (debugForceSearchAllFail) {
            throw StateError('测试开关：强制搜索源失败');
          }
          if (!await _respectGap(src)) {
            trace('agg.cooldown', 'src=${src.name} gap=${src.minGap.inSeconds}s');
            return;
          }
          if (!alive()) {
            // 等到间隔位了但这一代已作废：不浪费请求，也不占用源。
            trace('agg.drop', 'src=${src.name} gen=$gen stale(queued)');
            return;
          }
          final got = await src.search(kw, fetch: fetch);
          if (!alive()) {
            trace('agg.drop',
                'src=${src.name} n=${got.length} gen=$gen stale(returned)');
            return;
          }
          anyOk = true;
          _strikes[src.name] = 0;
          shares.addAll(got);
          trace('agg.src', 'src=${src.name} n=${got.length} gen=$gen');
          emit();
        } on RateLimitedException catch (e) {
          // 退避 1/2/4s 后**本轮直接放弃该源**（用户在等，下一轮搜索再试它）。
          _strikes[src.name] = (_strikes[src.name] ?? 0) + 1;
          final backoff = [1, 2, 4][(_strikes[src.name]! - 1).clamp(0, 2)];
          trace('agg.backoff',
              'src=${src.name} ${_strikes[src.name]}x ${backoff}s');
          failCount++;
          _lastAt[src.name] =
              DateTime.now().add(Duration(seconds: backoff)); // 退避期占用间隔位
          lastErr = e;
        } catch (e) {
          trace('agg.fail', 'src=${src.name} $e');
          failCount++;
          lastErr = e;
        }
      }());
    }
    await Future.wait(tasks);
    if (!alive()) {
      // 整代作废：结果丢弃，缓存不动（否则旧词的结果会污染新词的缓存）。
      trace('agg.drop.all', 'kw=$kw gen=$gen shares=${shares.length}');
      if (!ctrl.isClosed) await ctrl.close();
      return;
    }
    final results = group(shares, kw);
    if (!anyOk && lastErr != null && results.isEmpty) {
      // 一个源都没成：把「失败源数」抛给 UI（A11/A16/A43），原始异常留 trace。
      trace('agg.allfail',
          'kw=$kw failed=$failCount attempted=${sources.length} skipped=$skipped');
      if (!ctrl.isClosed) {
        ctrl.addError(AllSourcesFailed(failCount, sources.length));
      }
    } else if (!anyOk && lastErr == null && results.isEmpty && skipped > 0) {
      // 全被熔断跳过：这也不是「真没搜到」，同样要告诉用户有几个源没跑。
      trace('agg.allskip', 'kw=$kw skipped=$skipped attempted=${sources.length}');
      if (!ctrl.isClosed) {
        ctrl.addError(AllSourcesFailed(skipped, sources.length));
      }
    } else {
      _cache[kw] = (results, DateTime.now());
      trace('agg.search',
          'kw=$kw shares=${shares.length} results=${results.length}');
      // D3：落盘（内部节流 2s，不阻塞这里）。
      if (results.isNotEmpty) unawaited(PanIndexStore.instance.put(kw, results));
      if (!ctrl.isClosed && results.length != lastLen) ctrl.add(results);
    }
    if (!ctrl.isClosed) await ctrl.close();
  }

  /// 同一关键词**强制重搜**（用户点「重新搜索」）：丢缓存。
  Future<List<PanSearchResult>> research(String keyword,
      {ShareFetcher? fetch}) async {
    _cache.remove(keyword.trim());
    return search(keyword, fetch: fetch);
  }

  /// 流式 + 强制重搜。
  Stream<List<PanSearchResult>> researchStream(String keyword,
      {ShareFetcher? fetch}) {
    return searchStream(keyword, fetch: fetch, force: true);
  }

  /// 源间隔检查（含退避占位）。
  ///
  /// 2026-12-04：区分两种「间隔」
  /// · 短间隔（≤2s，默认 1s）→ **等**到满足再发，用户无感；
  /// · 长间隔（不二尘 60s）→ **本轮直接跳过**，不干等（它是硬限流，
  ///   等 60 秒用户早就走了，还不如这轮少它一个源）。
  ///
  /// 返回 false 表示本轮别打这个源。
  Future<bool> _respectGap(SearchSource src) async {
    final name = src.name;
    final last = _lastAt[name];
    final now = DateTime.now();
    if (last != null) {
      // lastAt 可能被「退避」写成未来时间（DateTime.now()+backoff）
      final wait = last.difference(now);
      if (wait > Duration.zero) {
        if (wait.inSeconds <= 2) {
          await Future<void>.delayed(wait);
        } else {
          return false;
        }
      } else {
        final since = now.difference(last);
        if (since < src.minGap) {
          final rest = src.minGap - since;
          if (rest.inSeconds <= 2) {
            await Future<void>.delayed(rest);
          } else {
            return false;
          }
        }
      }
    }
    _lastAt[name] = DateTime.now();
    return true;
  }

  // ── 分组（纯函数，可单测）────────────────────────────────────────

  /// 非视频分享的黑名单（2026-12-05 实测驱动）。
  ///
  /// 现象：《兰香如故》搜出 133 条，点开 12 条 —— 10 条「能打开但 0 个视频」，
  /// 2 条「好友已取消了分享」，一条能播的都没有。转存一条验证：
  /// 实际是 `兰香如故 (2026) 影视原声带 FLAC 24bit 48khz 68首`，
  /// 而结果列表上它被洗成了干干净净的「兰香如故」——用户完全看不出是音频。
  ///
  /// 所以在这里按**原始标题**剔除：音频 / 文档 / 花絮，这些点进去必然空。
  /// 不用「音乐」这种泛词（《音乐家》这类正片会被误杀）。
  static final RegExp _nonVideoHint = RegExp(
    r'原声带|原声大碟|影视原声|OST|FLAC|APE|WAV|无损|专辑|BGM|主题曲|插曲|'
    r'片尾曲|片头曲|电子书|小说|原著|EPUB|剧本|花絮|幕后|采访|预告片|预告|特辑',
    caseSensitive: false,
  );

  /// 片源完整度提示：全集 / 完结 / 全 47 集（有这些的优先）。
  static final RegExp _completeHint =
      RegExp(r'全集|完结|全\s*\d+\s*集|完整版|1-?\d+\s*集', caseSensitive: false);

  /// 更新中（只有前 N 集）—— 排在完整版后面。
  static final RegExp _updatingHint =
      RegExp(r'更新至|更新到|连载中|持续更新', caseSensitive: false);

  /// 清晰度提示（同分时 4K/1080 优先）。
  static final RegExp _qualityHint =
      RegExp(r'4K|2160|1080|蓝光|HDR|杜比', caseSensitive: false);

  /// 按归一化标题分组 → 结果行。排序：组数多 > 标题完全等于关键词 > 时间新。
  ///
  /// ## 过滤口径（对齐沃TV 12-03 实测）
  ///
  /// 沃TV 的「八仙!（2026）」能匹配「八仙」（不要求精确匹配），所以：
  /// 1. **双向包含**：`key.contains(kw) || kw.contains(key)`（带年份/清晰度
  ///    后缀的标题也能匹配）；
  /// 2. **核心子串兜底**：关键词长度 ≥4 时，取前 4 个字作为核心串，标题
  ///    包含核心串也显示（「今天有朵云爱我」的核心串「今天有朵」能匹配
  ///    「今天有朵云爱我 全集」）。核心串太短（<2 字）不加（「八仙」匹配到
  ///    「八仙过海」是误匹配）。
  static List<PanSearchResult> group(List<RawShare> shares, String keyword) {
    final kw = norm(keyword);
    // 核心子串：关键词 ≥4 字时取前 4 字（「今天有朵云爱我」→「今天有朵」）。
    final core = kw.length >= 4 ? kw.substring(0, 4) : '';
    final byKey = <String, List<RawShare>>{};
    final titleOf = <String, String>{};
    final scoreOf = <String, int>{};
    final posterOf = <String, String>{};
    for (final s in shares) {
      // 2026-12-05：音频 / 文档 / 花絮类分享直接丢掉。
      // 它们在列表上看着和正片一模一样（标题被清洗过），点进去 100% 是空的。
      if (_nonVideoHint.hasMatch(s.title)) continue;
      // 2026-12-04（P1-1）：分组和展示都用**清洗后的标准片名**。
      // 原来按原始标题分组 —— 同一部剧的「4K 高码率」和「1080P」会被拆成
      // 两三组，卡片标题还会铺满规格词（沃TV 是干净片名 + 第二行标签）。
      final pt = cleanPanTitle(s.title);
      // 2026-12-04：以关键词开头、且后面是**空格**的，一律并到关键词那组。
      // 真实数据里剩下的脏尾巴基本都是演员名（`欢迎来龙餐馆 沈腾 蒋奇明`），
      // 不并的话同一部片会被演员名单拆成好几个结果行（我们 31 条 vs 沃TV 18 条）。
      // 只认「空格分隔」——`欢迎来龙餐馆2` 这种续集不能被吃掉。
      var groupName = pt.groupKey;
      // 取名字的**第一个 token**：`欢迎来龙餐馆 沈腾 蒋奇明` → `欢迎来龙餐馆`。
      // 如果这个 token 归一后正好等于关键词，就并到关键词那组 ——
      // 剩下的尾巴基本都是演员名，不并会把一部片拆成好几行。
      final firstTok = pt.name.split(RegExp(r'\s+')).first;
      if (firstTok != pt.name && norm(firstTok) == kw) {
        // 版本括注要保留（`欢迎来龙餐馆(双版本)` 是独立一版），只把脏尾巴切掉
        groupName = pt.note.isEmpty ? kw : '$kw(${pt.note})';
      }
      // **2026-12-04 照抄沃TV：按「源」分行**。
      // 沃TV 结果页同一部片会出现 5 行（不二尘/影搜/凌姬/影盘社/PSou 各一行），
      // 每行标「N 组分享」。我们原来跨源合并成一行，龙哥要求改成它那种。
      // 临时实验：每条分享独立成行（验证「沃TV 127 条是不是一条一行」）
      final key = '${norm(groupName)}|${s.source}|${s.link}';
      if (key.isEmpty) continue;
      byKey.putIfAbsent(key, () => []).add(s);
      // 海报用的短名：清洗后片名的第一个词（`泥面人 外挂` → `泥面人`）。
      final shortName = pt.name.split(RegExp(r'\s+')).first;
      if (shortName.isNotEmpty &&
          (posterOf[key] == null || shortName.length < posterOf[key]!.length)) {
        posterOf[key] = shortName;
      }
      // 组展示标题的选择顺序（2026-12-04）：
      //   ① 不带年份、不带版本括注的（最干净，`八仙` 优于 `八仙(2026)`）
      //   ② 同档里取更长的那条（副标题/别名信息量更大）
      // 分档（高→低）：完全等于关键词 > 无年份 > 无版本括注
      final score = (pt.year.isEmpty ? 2 : 0) +
          (pt.note.isEmpty ? 1 : 0) +
          (norm(pt.name) == kw ? 4 : 0);
      // 展示标题也要用**归一后的名字**：`欢迎来龙餐馆 沈腾 蒋奇明(双版本)`
      // 该显示成 `欢迎来龙餐馆(双版本)`，否则分组键对了、标题还带着演员名。
      final display = (firstTok != pt.name && norm(firstTok) == kw)
          ? groupName
          : pt.display;
      final cur = titleOf[key];
      if (cur == null ||
          score > (scoreOf[key] ?? -1) ||
          (score == (scoreOf[key] ?? -1) && display.length > cur.length)) {
        titleOf[key] = display;
        scoreOf[key] = score;
      }
    }
    final out = <PanSearchResult>[];
    byKey.forEach((key, groups) {
      // 双向包含 + 核心子串兜底（见上）。
      final match = key.contains(kw) ||
          kw.contains(key) ||
          (core.isNotEmpty && key.contains(core));
      if (!match) return;
      var cover = '';
      for (final g in groups) {
        if (g.cover.isNotEmpty) {
          cover = g.cover;
          break;
        }
      }
      out.add(PanSearchResult(
        title: titleOf[key] ?? groups.first.title,
        quality: qualityOf(groups),
        groups: _sortGroups(groups),
        posterTitle: posterOf[key],
        cover: cover,
      ));
    });
    out.sort((a, b) {
      final kwA = _relScore(a, kw);
      final kwB = _relScore(b, kw);
      final d = kwB - kwA;
      if (d != 0) return d;
      // 同分时：组数多的先（沃TV 结果页也是「12 组分享」排在「2 组」前面）
      final g = b.groupCount - a.groupCount;
      if (g != 0) return g;
      return a.title.compareTo(b.title);
    });
    return out;
  }

  static int _relScore(PanSearchResult r, String kw) {
    final t = norm(r.title);
    var base = 0;
    if (t == kw) {
      base = 3000;
    } else if (t.contains(kw)) {
      base = 1000;
    } else if (kw.contains(t)) {
      base = 500;
    }
    // 2026-12-05：片源质量加权。
    //
    // 只看标题匹配是不够的 —— 《兰香如故》133 条里，「全 47 集完结」和
    // 「更新至第 38 集」排在一起，用户点前几条全踩空。这里按**原始标题**
    // （r.title 是清洗后的，规格词已经被洗掉了）判断：
    //   全集/完结 +150 > 清晰度 +60 > 更新中 -120。
    // 加权幅度远小于标题匹配的三档（3000/1000/500），不会把不相关的顶上来。
    var bonus = 0;
    final raw = r.groups.isEmpty ? r.title : r.groups.first.title;
    // ① 完整度：全集/完结打底 +150，再按**集数多少**加分（全 47 集 > 全 12 集）。
    if (_completeHint.hasMatch(raw)) {
      bonus += 150;
      final m = RegExp(r'全\s*(\d{1,4})\s*集').firstMatch(raw);
      if (m != null) {
        final n = int.tryParse(m.group(1)!) ?? 0;
        if (n > 0) bonus += n.clamp(0, 100);
      }
    }
    // ② 清晰度分档（2026-12-05 龙哥：清晰度高的排上面）：
    //    4K / 2160 / HDR / 杜比 → +90；1080 → +60；720 → +30。
    if (_qualityHint.hasMatch(raw) && !RegExp(r'720').hasMatch(raw)) {
      bonus += 90;
    } else if (RegExp(r'1080', caseSensitive: false).hasMatch(raw)) {
      bonus += 60;
    } else if (RegExp(r'720', caseSensitive: false).hasMatch(raw)) {
      bonus += 30;
    }
    // ③ 更新中（只有前 N 集）排在完整版后面。
    if (_updatingHint.hasMatch(raw)) bonus -= 120;
    // ④ 资源少 / 非正片（切片、花絮、预告、解说）沉底 —— 龙哥明确要求。
    if (RegExp(r'切片|花絮|预告|片段|解说|抢先看|reaction').hasMatch(raw)) {
      bonus -= 800;
    }
    // ⑤ 源头已探活通过（小强盘 `state: "ok"`）再加一档 —— 2026-12-05。
    //
    // 幅度 200：高于「完结 +150」，低于「标题完全匹配 3000」。
    // 也就是说它只把「同样叫这个名、都像正片」的两条分出先后，
    // 不会把不相干的顶上来。实测兰香如故 150 条 local 里只有 2 条 ok，
    // 而那 2 条是真有视频的。
    if (r.groups.any((g) => g.verified)) bonus += 200;
    return base + bonus;
  }

  /// 组内排序：无提取码 > 有提取码（多一步输入 = 多一次失败）。
  static List<RawShare> _sortGroups(List<RawShare> groups) {
    final list = List<RawShare>.from(groups);
    list.sort((a, b) {
      // 2026-12-05：源头说它活着的排最前 —— 详情页 `probeShare` 按这个顺序
      // 试分享，先试活链能少踩空好几次。
      if (a.verified != b.verified) return a.verified ? -1 : 1;
      final pa = a.pwd.isNotEmpty ? 1 : 0;
      final pb = b.pwd.isNotEmpty ? 1 : 0;
      if (pa != pb) return pa - pb;
      return b.updateTime.compareTo(a.updateTime);
    });
    return list;
  }

  /// 清晰度标签：扫组内标题，取最高规格。
  static String qualityOf(List<RawShare> groups) {
    const order = [
      '杜比视界', 'DV', 'HDR', '4K', '2160P', '蓝光',
      '1080P', '1080', '720P', '480P',
    ];
    for (final tag in order) {
      for (final g in groups) {
        if (g.title.toUpperCase().contains(tag.toUpperCase())) return tag;
      }
    }
    return '';
  }

  /// 归一化：去空白与标点（与 pan_search.rank 的 `_norm` 同款口径）。
  static String norm(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r'[\s（）()【】\[\]《》·,，.。:：\-_/|]'), '')
      .trim();
}

// ── 搜索结果卡片化（2026-12-05 龙哥要求）────────────────────────────
//
// 原来「一条分享一行」：搜「兰香如故」176 行，同一个剧名占了绝大部分，
// 用户只能一条条点、一条条踩空（真机实测：24 条探活 23 条失效）。
// 现在改成「一部剧一张卡，卡内按清晰度分档」，用户照自己网络条件挑一个档，
// 点进去就用这个档的候选去兜底 —— 一条转不了自动换下一条。

/// 一个清晰度档位。
class QualityOption {
  const QualityOption({
    required this.label,
    required this.episodes,
    required this.shares,
  });

  /// `4K` / `1080P` / `720P` / `高清` / `未知`。
  final String label;

  /// 从标题解析出的集数；0 = 标题里没写。
  final int episodes;

  /// 该档位的候选分享，**已按「能播的可能性」排好序**（第一个最优）。
  final List<PanSearchResult> shares;

  PanSearchResult get best => shares.first;

  /// 卡片上的角标：`4K · 47集`。
  String get badge => episodes > 0 ? '$label · $episodes集' : label;
}

/// 一部剧一张卡。
class SearchCard {
  const SearchCard({
    required this.title,
    required this.posterTitle,
    required this.cover,
    required this.options,
  });

  final String title;
  final String posterTitle;
  final String cover;

  /// 清晰度档位（最多 [buildSearchCards] 里截断到 4 个）。
  final List<QualityOption> options;
}

/// 清晰度归一：标题里可能有 `4K UHD`、`2160P`、`杜比视界 4K` 等写法。
String _qualityLabel(PanSearchResult r) {
  final raw = r.groups.isEmpty ? r.title : r.groups.first.title;
  if (RegExp(r'4K|2160', caseSensitive: false).hasMatch(raw)) return '4K';
  if (RegExp(r'2K|1440', caseSensitive: false).hasMatch(raw)) return '2K';
  if (RegExp(r'1080', caseSensitive: false).hasMatch(raw)) return '1080P';
  if (RegExp(r'720', caseSensitive: false).hasMatch(raw)) return '720P';
  if (RegExp(r'杜比视界|HDR|蓝光', caseSensitive: false).hasMatch(raw)) {
    return '高清';
  }
  return '未知';
}

/// 噪音：有声剧 / 小说 / 解说这类不该出现在「找片子」结果里的东西
/// （2026-12-05 龙哥明确要求）。
bool _isNoise(String title) => RegExp(
    r'小说|有声|听书|广播剧|评书|番外|团综|花絮|预告|解说|剪辑|reaction|字幕组|原声大碟|ost|背景音乐|纯音乐',
    caseSensitive: false).hasMatch(title);

/// 剧名清洗（2026-12-05）：剥掉「国剧」「4K」「全47集」「(2026)」这些非剧名成分。
///
/// 不洗的话「国剧 兰香如故(2026)」和「兰香如故 4K 全47集」会被当成两部剧，
/// 一张卡变成两张，用户得自己挑。
String cleanTitle(String s) {
  var t = s;
  t = t.replaceAll(
      RegExp(r'(4K|2160P?|2K|1440P?|1080P?|720P?|480P?|蓝光|HDR|杜比视界|DV)',
          caseSensitive: false),
      '');
  t = t.replaceAll(RegExp(r'更新至?第?\s*\d+\s*集?'), '');
  t = t.replaceAll(RegExp(r'[全更]\s*\d{1,4}\s*集'), '');
  t = t.replaceAll(RegExp(r'\d{1,4}\s*集'), '');
  t = t.replaceAll(RegExp(r'完结|已完结|连载中|全集'), '');
  t = t.replaceAll(
      RegExp(
          r'^(国剧|国产剧|番剧|动漫|美剧|韩剧|日剧|泰剧|港剧|台剧|短剧|电影|综艺|纪录片|真人秀|漫剧)\s*'),
      '');
  t = t.replaceAll(RegExp(r'[\(（]\s*(19|20)\d{2}\s*[\)）]'), '');
  return SearchAggregator.norm(t);
}

/// 这条结果是不是「用户搜的那部剧」。
///
/// 判据：清洗后的剧名与清洗后的搜索词**互相包含**，**且长度差 ≤ 8 字**。
///
/// 2026-12-05 真机调参：一开始设 3，结果「兰香如故」151 条只剩 1 条 ——
/// 47 集那条（标题就叫「兰香如故」、没清晰度标记 → 当时兜底成"标清"档，这是
/// T28 之前的行为，现在兜底词是「未知」）被连带剔掉，
/// 用户只剩一个 10 集的档，比改之前还差。放宽到 8：
/// 「兰香如故(2026)」「兰香如故 4K60帧」这类都能进，
/// 「兰香如故·花胜秋宴」(差 5) 也会进 —— 但它只有 2 集，按清晰度/集数
/// 排序会自然沉到后面，用户点不到也不亏。
bool _matchesQuery(String title, String query) {
  if (query.isEmpty) return true;
  final t = cleanTitle(title);
  final q = cleanTitle(query);
  if (t.isEmpty || q.isEmpty) return true;
  if (!(t.contains(q) || q.contains(t))) return false;
  return (t.length - q.length).abs() <= 8;
}

/// 卡片默认排序权重：**流畅优先**（2026-12-06 改）。
///
/// 2026-12-05 版是 4K(6) > 2K(5) > 1080P(4) > 720P(3) > 高清(2) > 标清(1)，
/// 也就是首条永远是 4K —— 等于默认把用户推到最吃带宽的源上。
/// （当时的「标清」是兜底档，T28 起兜底改「未知」，这一档不再产生。）
///
/// 为什么不这么排（有实测数字，不是感觉）：
/// - 夸克网盘单连接实测 **3.87MB/s ≈ 31Mbps**（`hg_proxy_server.dart:901` 注释）；
/// - 4K 原盘码率 **30~60Mbps**（项目经验「demuxer-max-bytes」那条实测）；
/// - 31 < 60 ⇒ 4K 在这条链路上**物理上跑不满**，缓存调多大只是拖延卡顿。
/// - 1080P 常见 5~8Mbps，同样链路有 3.8 倍余量。
///
/// 现顺序（链路不够快、`allows4k == false`）：1080P > 720P > 高清 > 2K > 4K > 未知。
/// 4K/2K 不删，只是沉底，想看的人仍点得到。
///
/// **「标清」这一档自 T28 起已无产生路径**：`_qualityLabel` 的兜底词从「标清」
/// 改成了「未知」（`:693`）。所以下面权重表里的 `'标清'` 键是死键，留着只为
/// 不改变其它档位的相对次序 —— 别以为它还能被排出来。
/// **「未知」沉在最底**：标题里没分辨率词 ≠ 低画质（真机抽到过标「标清」实为 4K），
/// 不知道画质就不能承诺它流畅，所以不能像旧版那样插到 4K 前面。
/// 链路实测够快（`allows4k == true`）时另走画质优先：4K > 2K > 1080P > 720P > 高清 > 未知。
int _qualityRank(String label) => LinkCapacity.allows4k    ? switch (label) {
        // D11（2026-12-06）：链路实测够快（≥36Mbps）时才恢复「画质优先」，
        // 让 4K 回到第一位。判据与记录点见 `infra/link_capacity.dart`。
        '4K' => 6,
        '2K' => 5,
        '1080P' => 4,
        '720P' => 3,
        '高清' => 2,
        '标清' => 1,
        _ => 0,
      }
    : switch (label) {
      '1080P' => 6,
      '720P' => 5,
      '高清' => 4,
      '标清' => 3,
      '2K' => 2,
      '4K' => 1,
      _ => 0,
    };

/// D11（2026-12-06）：把档位排序逻辑暴露给量测工装（`/rank`）。
///
/// 排序规则只此一份，工装与线上共用，避免「测的是 A、跑的是 B」。
List<String> sortLabelsByQuality(List<String> labels) {
  final out = List<String>.from(labels);
  out.sort((a, b) {
    final d = _qualityRank(b).compareTo(_qualityRank(a));
    return d != 0 ? d : a.compareTo(b);
  });
  return out;
}

/// 从原始标题里抠集数：`全47集` / `47集` / `更新至26集`。
int _episodesOf(PanSearchResult r) {
  final raw = r.groups.isEmpty ? r.title : r.groups.first.title;
  final m = RegExp(r'全\s*(\d{1,4})\s*集').firstMatch(raw);
  if (m != null) return int.tryParse(m.group(1)!) ?? 0;
  final m2 = RegExp(r'(\d{1,4})\s*集').firstMatch(raw);
  return m2 != null ? (int.tryParse(m2.group(1)!) ?? 0) : 0;
}

/// D5（2026-12-07）：把集数解析暴露给详情页所在页面（卡片 → 详情页传参用）。
int episodesOf(PanSearchResult r) => _episodesOf(r);
/// 一条分享「能播」的预期分：源头探活过 > 集数多 > 无提取码。
int _shareScore(PanSearchResult r) {
  var s = _episodesOf(r);
  if (r.groups.any((g) => g.verified)) s += 1000;
  if (r.groups.any((g) => g.pwd.isEmpty)) s += 5;
  return s;
}

/// 把扁平的搜索结果聚成卡片（2026-12-05）。
///
/// 规则：
/// 1. 按 `posterTitle`（最短片名）归并同一部剧；
/// 2. 组内按清晰度分档，每档内按 `_shareScore` 排序（探活过的在前）；
/// 3. 档位按「集数多 > 清晰度高」排，最多留 4 档；
/// 4. 卡片按「最高档集数多」排。
List<SearchCard> buildSearchCards(List<PanSearchResult> rows,
    {String query = ''}) {
  // ① 剔噪音（有声剧/小说/解说…）+ 只留跟搜索词对得上的那一部剧
  final kept = rows.where((r) {
    if (_isNoise(r.title)) return false;
    if (!_matchesQuery(r.title, query)) return false;
    return r.groups.isNotEmpty;
  }).toList(growable: false);
  trace('search.cards',
      'rows=${rows.length} kept=${kept.length} query="$query" '
      'noise=${rows.where((r) => _isNoise(r.title)).length} '
      'nomatch=${rows.where((r) => !_isNoise(r.title) && !_matchesQuery(r.title, query)).length}');
  if (kept.isEmpty) return const [];

  // ② 按清晰度分桶
  final byQ = <String, List<PanSearchResult>>{};
  for (final r in kept) {
    byQ.putIfAbsent(_qualityLabel(r), () => []).add(r);
  }
  final cards = <SearchCard>[];
  byQ.forEach((label, shares) {
    shares.sort((a, b) => _shareScore(b).compareTo(_shareScore(a)));
    var eps = 0;
    for (final s in shares) {
      final n = _episodesOf(s);
      if (n > eps) eps = n;
    }
    final head = shares.first;
    cards.add(SearchCard(
      title: head.title,
      posterTitle: head.posterTitle,
      cover: head.cover,
      options: [QualityOption(label: label, episodes: eps, shares: shares)],
    ));
  });

  // ③ 按 `_qualityRank` 排：默认流畅优先（1080P 打头，「未知」沉底），
  //    链路实测够快时才是画质优先（4K 打头）。
  cards.sort((a, b) {
    final ra = _qualityRank(a.options.first.label);
    final rb = _qualityRank(b.options.first.label);
    if (ra != rb) return rb - ra;
    return b.options.first.episodes - a.options.first.episodes;
  });
  return cards;
}
