import '../net/source_store.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/models/history.dart';
import '../local/catalog_store.dart';
import '../local/poster_resolver.dart';
import '../../infra/trace.dart';

/// 播放历史 + 单集进度统一存储（SharedPreferences 存 JSON 数组）
///
/// 设计取舍：M1-1 时进度是独立的 `pos_<id>_<ep>` 纯数字 key，
/// 但「继续观看」还需要片名/封面/集名/总时长，两套存储必然不同步。
/// 这里把进度也并进 HistoryItem，成为唯一真相源（旧的 pos_* key 不再读写）。
class HistoryStore {
  /// 2026-11-28（龙哥 C 条）：三个源各存各的，键按源分。
  /// 原来 `history_v1` 一份，切源后红果的历史里会混进影视的剧。
  static const String _baseKey = 'history_v1';

  static String _keyOf(String src) => '${_baseKey}_$src';
  static const int maxItems = 100;

  /// 内存缓存：首页「继续观看」同步渲染用，避免每次 build 都异步读盘
  static List<HistoryItem> _cache = const [];
  static bool _loaded = false;
  static bool _listening = false;

  /// 内存里这批记录**属于哪个源的桶**（2026-12-08 修跨源污染）。
  ///
  /// 只活在内存：不进 [HistoryItem]、不落盘、不改存储结构。
  /// 写盘前拿它跟 [SourceStore.current] 对一次 —— 对不上就说明内存里是上一个
  /// 源留下来的数据，整片写进新源的桶就是把 A 源的记录污染到 B 源。
  static String _boundSource = SourceStore.hg;

  /// 桶代际：每次重新绑定桶（init 装载 / 切源清空）自增。
  /// 长跑任务（补封面、换过期签名）写盘前比一次，发现自己跑在旧桶上就收手，
  /// 否则它们手里的旧快照会被写进新源的桶。
  static int _epoch = 0;

  /// 版本号：每次写盘自增，UI 用 ValueListenableBuilder 监听即可自动刷新
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static List<HistoryItem> get cached => _cache;

  /// 测试专用：把进程级缓存打回未加载状态，让下一次 [init] 重新读盘。
  /// 生产代码不要调 —— `_loaded` 一旦置 true，正常路径不会再走 init。
  @visibleForTesting
  static void resetForTest() {
    _cache = const [];
    _loaded = false;
  }

  /// 源切换后重读本源的库（C 条：三份历史互不可见）。
  static void _onSourceChanged() {
    _cache = const [];
    _loaded = false;
    _epoch++; // 作废在飞的旧桶任务（补封面 / 换签名）
    revision.value++;
    init();
  }

  /// 进程启动时调一次（main 里 await），之后 cached 可直接读
  ///
  /// 前置：`SourceStore.load()` 必须已经跑完（main 里已经排在它前面）。
  static Future<void> init() async {
    // 先定桶：整个装载过程都按捕获下来的这个 src 走，中途切源就不认这批数据。
    final src = SourceStore.current;
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_keyOf(src));
    if (src != SourceStore.current) {
      // 装载途中用户切了源：这批数据不属于当前源，不占内存也不写盘，
      // 交回给下一次装载（切源那侧的 notify 已经排过 init，这里再兜底排一次）。
      trace('history.load.stale', 'loaded=$src now=${SourceStore.current}');
      _loaded = false;
      unawaited(init());
      return;
    }
    _cache = _decode(raw);
    _boundSource = src;
    _epoch++;
    // R2/R3 一次性迁移：旧键 `'${id}_${source}_$epIndex'` 时代攒下来的同片
    // 多条记录（97 条里「小城良方 第01集」独占 3 条，三条线路各一条），
    // 在这里按 [HistoryItem.identityKey] 收敛成一条，留 updatedAt 最新的。
    // 不做的话要等用户把那部片重新播一遍才会被 [save] 顺带清掉。
    final before = _cache.length;
    _cache = _dedupe(_cache);
    if (_cache.length != before) {
      debugPrint('[history] migrate: $before → ${_cache.length}');
      await _write(_cache);
    }

    // 2026-12-06：老记录里空封面的，加载时补一次。
    // 规则和 [save] 里一致 —— 只认**完全同名**且有图的，宁可空着不贴错图。
    // `ensureLoaded` 是幂等的（main 里已经调过一次），这里兜底避免时序问题。
    await CatalogStore.instance.ensureLoaded();
    var patched = 0;
    _cache = _cache.map((e) {
      if (e.cover.trim().isNotEmpty || e.name.trim().isEmpty) return e;
      final segs = CatalogStore.instance.search(e.name.trim(), limit: 8);
      for (final h in segs) {
        if (h.title.trim() == e.name.trim() && h.cover.trim().isNotEmpty) {
          patched++;
          return e.copyWith(cover: h.cover);
        }
      }
      return e;
    }).toList();
    if (patched > 0) {
      debugPrint('[history] cover backfill: $patched');
      await _write(_cache);
    }
    // 只在「这批数据仍然属于当前源」时才宣布就绪：这一路 await 期间可能又被切源，
    // 那种情况下新桶的装载会自己接管状态，这里不要抢。
    if (_boundSource == SourceStore.current) _loaded = true;
    // 海报根治 + 签名过期 + 死链探活（2026-12-07）：
    // 三步**必须串行** —— 它们各自「读 _cache 快照 → 改 → 写盘」，
    // 并发跑会互相覆盖（实测：refresh 换好了新 URL，被前面 repair 的旧快照写回）。
    unawaited(_posterBootstrap());
    // M1-1 遗留的 pos_<id>_<ep> 纯数字进度 key 已废弃（信息不足以渲染卡片），清掉免得残留
    try {
      for (final k in p.getKeys().where((e) => e.startsWith('pos_')).toList()) {
        await p.remove(k);
      }
    } catch (_) {}
    if (!_listening) {
      _listening = true;
      SourceStore.changes.addListener(_onSourceChanged);
    }
  }

  /// 按 [HistoryItem.identityKey] 去重，保留 `updatedAt` 最新的一条。
  /// 输入已按 updatedAt 倒序（[_decode] 排过），所以先遇到的就是最新的。
  static List<HistoryItem> _dedupe(List<HistoryItem> src) {
    final seen = <String>{};
    final out = <HistoryItem>[];
    for (final e in src) {
      if (seen.add(e.identityKey)) out.add(e);
    }
    return out;
  }

  /// 把一批记录写回存储。
  ///
  /// 2026-12-08（方案 A）：**按每条记录自己的 `src` 分桶**，不再“整片拒绝”。
  /// 之前的问题：切源瞬间旧会话那条记录进来，`SourceStore.current` 已经是
  /// 新源、内存桶 `_boundSource` 也可能被重绑成新源，两边都说不清这条记录
  /// 是谁产生的，于是被当成新源的数据写了进去。
  ///
  /// 现在：记录自带 `src` → 落它自己的桶；老数据 `src == null` → 落内存桶
  /// `_boundSource`（等价于旧行为，不做迁移）。
  static Future<void> _write(List<HistoryItem> list) async {
    final cur = SourceStore.current;
    final byBucket = <String, List<HistoryItem>>{};
    for (final e in list) {
      final bucket = e.src ?? _boundSource;
      byBucket.putIfAbsent(bucket, () => <HistoryItem>[]).add(e);
    }
    // 空列表也要写一次：`remove` 把最后一条删完时靠这个把桶清成 `[]`。
    if (byBucket.isEmpty) byBucket[_boundSource] = const <HistoryItem>[];

    final p = await SharedPreferences.getInstance();
    var touchedCurrent = false;
    for (final ent in byBucket.entries) {
      if (ent.key != cur && ent.key != _boundSource) {
        // 护栏：内存里出现了既不属于当前源、也不属于内存桶的记录。
        // 不丢数据（仍写回它的源桶），但要留痕——这是不该发生的状态。
        trace('history.write.blocked',
            'why=cache-foreign bucket=${ent.key} cache=$_boundSource '
                'now=$cur n=${ent.value.length}');
        debugPrint('[history] write foreign bucket=${ent.key} '
            'cache=$_boundSource now=$cur');
      }
      await p.setString(_keyOf(ent.key),
          jsonEncode(ent.value.map((e) => e.toJson()).toList()));
      if (ent.key == cur) touchedCurrent = true;
    }
    if (touchedCurrent) revision.value++;
  }

  /// 把**一条**记录写进它自己的桶（`bucket`），完全不碰当前源的内存缓存。
  ///
  /// 跨源写入专用：切源瞬间旧会话落盘时，`_cache` 已经在装载新源的桶了，
  /// 不能把这条记录塞进 `_cache`，否则又变成污染。直接从盘上读目标桶、
  /// 合并、写回。
  static Future<void> _saveToBucket(String bucket, HistoryItem item) async {
    final p = await SharedPreferences.getInstance();
    final key = _keyOf(bucket);
    // 注意：`_decode` 空值/损坏时返回 `const []`（不可变），必须拷一份再改。
    final list = List<HistoryItem>.from(_decode(p.getString(key)));
    final k = item.key;
    list.removeWhere((e) => e.key == k);
    final n = item.name.trim();
    if (n.isNotEmpty) {
      list.removeWhere((e) => e.name.trim() == n);
    }
    list.insert(0, item);
    if (list.length > maxItems) list.removeRange(maxItems, list.length);
    await p.setString(
        key, jsonEncode(list.map((e) => e.toJson()).toList()));
    // 极端情况：目标桶正好是当前源（理论上不会走到），那就刷一下 UI。
    if (bucket == SourceStore.current) revision.value++;
    trace('history.write.reroute',
        'bucket=$bucket name="${item.name}" pos=${item.positionMs}');
  }

  static List<HistoryItem> _decode(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return const [];
      final items = list
          .whereType<Map>()
          .map((e) => HistoryItem.fromJson(e.cast<String, dynamic>()))
          .where((e) => e.id > 0 && e.updatedAt > 0)
          .toList();
      items.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      return items;
    } catch (e) {
      // 数据损坏不该让 App 起不来：直接丢弃
      debugPrint('[history] decode failed: $e');
      return const [];
    }
  }

  static Future<List<HistoryItem>> getAll() async {
    if (!_loaded || _boundSource != SourceStore.current) await init();
    return _cache;
  }

  /// 按片聚合：同一部片看过 N 集只留最新一条（列表和继续观看都不该出现重复片）
  ///
  /// 用 [HistoryItem.identityKey] 而不是裸 id：同一部剧在不同线路下拿到的
  /// gid 是不同的（「小城良方」占 1629132 / 850200 / 729881），按 id 去重
  /// 会在列表里摆出三张同样的卡片。
  static List<HistoryItem> aggregated() {
    final seen = <String>{};
    final out = <HistoryItem>[];
    for (final e in _cache) {
      if (seen.add(e.identityKey)) out.add(e);
    }
    return out;
  }

  /// 「继续观看」用：未看完的，按片去重，最多 limit 条
  static List<HistoryItem> continueWatching({int limit = 10}) => aggregated()
      .where((e) => !e.finished && e.positionMs > 0)
      .take(limit)
      .toList();

  /// 保存/更新一条进度。同剧覆盖并置顶，超上限裁掉最旧的。
  /// positionMs < 3 秒不记，避免"点开就退"污染列表。
  ///
  /// [force]（2026-12-09）：跳过上面那道「<3 秒」闸。只有一个叫方用 ——
  /// 网盘详情页的「起播/退出」两个点：那里本来就拿不到有意义的位置
  ///（起播位置恒为 0），不放行就一条记录都写不进去。默认 false，
  /// 红果/黄果/影视三源的连续写盘行为一个字节不变。
  ///
  /// 去重两级：
  /// 1. 同 [HistoryItem.key]（同一部剧）—— 对齐河豚的 `drama_<id>` 覆盖写；
  /// 2. 同片名 —— 不同线路给出不同 gid，同一部剧会攒成 2~3 条，
  ///    只留当前写入的这条。片名为空时不合并，避免把无关片子并到一起。
  static Future<void> save(HistoryItem item, {bool force = false}) async {
    if (!force && item.positionMs < 3000) return;

    // 2026-12-08（方案 A）写入归属按**记录产生时的源**判定，不按当前界面源。
    // 切源瞬间旧会话最后那一下落盘（首页 dispose 的强制存盘、播放页 5 秒
    // 心跳）到达时，`SourceStore.current` 已经是新源了：这条记录属于旧源，
    // 必须回它自己的桶，绝不能进新源的桶。
    final own = item.src;
    if (own != null && own != SourceStore.current) {
      // 护栏：跨源写入被拦。上一轮实测 0 次，就是因为当时判的是 `_boundSource`
      // （它可能已被重绑成新源），根本没走进这个分支。
      trace('history.write.blocked',
          'why=save-reroute from=$own now=${SourceStore.current} '
              'name="${item.name}" pos=${item.positionMs}');
      debugPrint('[history] write blocked(reroute): '
          'from=$own now=${SourceStore.current}');
      await _saveToBucket(own, item);
      return;
    }

    // 缓存不是当前源的桶就重装一次 —— 切源瞬间进来的保存不能续在旧桶上
    if (!_loaded || _boundSource != SourceStore.current) await init();
    if (!_loaded || _boundSource != SourceStore.current) {
      // 切源正好卡在装载途中：这次写入没有归属明确的桶，宁可留痕不写
      trace('history.save.stale',
          'cache=$_boundSource now=${SourceStore.current} name="${item.name}"');
      return;
    }

    // 2026-12-06 龙哥：「修历史记录不存封面这个源头」。
    //
    // 结论：**不是调用方漏传**。详情页 / 剧场 / 播放页四个写入点都在传 `cover`，
    // 但传进来本身就是空串 —— 本机模式的详情数据来自 `catalog.json`，
    // 有些片目录里没有、或那一条就没图。
    //
    // 所以在落盘这一层兜一次：拿片名回 catalog 找**完全同名**且有图的记录补上。
    // 只认完全同名 —— 放宽成包含匹配会把「凡人修仙传」贴成「凡人修仙，我比极阴更阴」，
    // 贴错图比空着更糟。
    if (item.cover.trim().isEmpty && item.name.trim().isNotEmpty) {
      final segs = CatalogStore.instance.search(item.name.trim(), limit: 8);
      for (final h in segs) {
        if (h.title.trim() == item.name.trim() && h.cover.trim().isNotEmpty) {
          item = item.copyWith(cover: h.cover);
          break;
        }
      }
    }

    final list = List<HistoryItem>.from(_cache);
    final k = item.key;
    list.removeWhere((e) => e.key == k);
    final n = item.name.trim();
    if (n.isNotEmpty) {
      list.removeWhere((e) => e.name.trim() == n);
    }
    list.insert(0, item);
    if (list.length > maxItems) list.removeRange(maxItems, list.length);

    _cache = list;
    await _write(list);
    // 海报根治（2026-12-07）：这次进来就没封面 → 异步补一次，补到写回存储。
    if (item.cover.trim().isEmpty && item.name.trim().isNotEmpty) {
      unawaited(_repairOne(item.name));
    }
  }

  /// 单条补封面（[save] 落盘后调用，不阻塞播放）。
  static Future<void> _repairOne(String name) async {
    final t = name.trim();
    if (t.isEmpty) return;
    final url = await PosterResolver.instance.resolve(t);
    if (url.isEmpty) return;
    var hit = false;
    _cache = _cache.map((e) {
      if (e.name.trim() == t && e.cover.trim().isEmpty) {
        hit = true;
        return e.copyWith(cover: url);
      }
      return e;
    }).toList();
    if (hit) {
      await _write(_cache);
      trace('history.cover.one', 't="$t"');
    }
  }


  /// 2026-12-07（海报根治）：把「从未解析出封面」的记录补一遍并**写回存储**。
  ///
  /// 沃TV 的做法（`libapp.so` 字符串实证）：它存源给的 `vod_pic`，另外有
  /// `_repairMissingPersonalPosters` / `_scheduleMissingPersonalPosterRepair`
  /// 这类**定时修补通道**，补不到再走 `_doubanPosterUrl` / `_feikuaiPoster`。
  /// 也就是说：修封面是**数据层**的事，修好写回去，卡片永远有图。
  ///
  /// 我们之前在 UI 层做（`_CoverImage`），只解决「这一次显示」；
  /// 这里补上数据层一环：解析到就落盘，下次进页面直接读 `cover`。
  static Future<int> repairMissingCovers({int limit = 30}) async {
    // 缓存不属于当前源也要重装（切源瞬间进来的写操作不能续在旧桶上）
    if (!_loaded || _boundSource != SourceStore.current) await init();
    final ep = _epoch;
    var patched = 0;
    var tried = 0;
    final out = <HistoryItem>[];
    for (final e in _cache) {
      if (tried >= limit) {
        out.add(e);
        continue;
      }
      if (e.cover.trim().isNotEmpty || e.name.trim().isEmpty) {
        out.add(e);
        continue;
      }
      tried++;
      final url = await PosterResolver.instance.resolve(e.name);
      if (url.isEmpty) {
        out.add(e);
        continue;
      }
      patched++;
      out.add(e.copyWith(cover: url));
    }
    if (patched > 0) {
      if (_epoch != ep) {
        trace('history.abort.ep', 'repairMissingCovers patched=$patched');
        return 0;
      }
      _cache = out;
      await _write(_cache);
    }
    trace('history.cover.repair', 'tried=$tried patched=$patched');
    return patched;
  }

  /// 启动时的海报三步曲，**串行**跑（并发会互相覆盖 `_cache` 快照）。
  static Future<void> _posterBootstrap() async {
    try {
      final a = await repairMissingCovers();
      final b = await refreshExpiredCovers(probeUnsigned: true);
      trace('history.poster.boot',
          'repaired=$a checked=${b.$1} retried=${b.$2} fixed=${b.$3}');
    } catch (e) {
      trace('history.poster.boot.err', '$e');
    }
  }

  /// 2026-12-07（签名过期）：把记录里**快要过期 / 已过期**的封面换成新 URL。
  ///
  /// 红果/番茄的图带 `x-expires`（本次样本 2027-02-05 到期），到期后 CDN 直接 404，
  /// 卡片就会退回占位。这里在启动时巡一遍，提前换掉，不等它烂掉。
  /// 返回 `(检查数, 重取数, 换新数)`。
  static Future<(int, int, int)> refreshExpiredCovers({
    int withinDays = 7,
    bool forceAll = false,
    bool probeUnsigned = false,
    int probeLimit = 12,
  }) async {
    // 缓存不属于当前源也要重装（切源瞬间进来的写操作不能续在旧桶上）
    if (!_loaded || _boundSource != SourceStore.current) await init();
    final ep = _epoch;
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final window = withinDays * 86400;
    var checked = 0;
    var retried = 0;
    var fixed = 0;
    var probed = 0;
    final list = List<HistoryItem>.from(_cache);
    for (var i = 0; i < list.length; i++) {
      final e = list[i];
      final url = e.cover.trim();
      if (url.isEmpty || e.name.trim().isEmpty) {
        continue;
      }
      checked++;
      final exp = PosterResolver.expiryOf(url);
      var due = forceAll || (exp > 0 && exp - nowSec <= window);
      // 无签名的链接静态判断不出死活：主动探一次（数量有上限，别把启动拖住）。
      if (!due && probeUnsigned && exp == 0 && probed < probeLimit) {
        probed++;
        final code = await PosterResolver.probeStatus(url);
        trace('poster.probe', 'code=$code t="${e.name.trim()}"');
        if (code > 0 && code != 200 && code != 206) due = true;
      }
      if (!due || retried >= 40) {
        continue;
      }
      retried++;
      final fresh = await PosterResolver.instance
          .resolve(e.name.trim(), force: true);
      if (fresh.isNotEmpty && fresh != url) {
        fixed++;
        list[i] = e.copyWith(cover: fresh);
        // 换一条写一次：探活很慢（每条最多 8s），不能等整轮跑完才落盘，
        // 否则用户看着卡片还是死图，得等一分钟才自愈（实测踩过）。
        if (_epoch != ep) {
          // 切源了：手里的 list 是旧桶快照，写回去就是污染，直接收手
          trace('history.abort.ep', 'refreshExpiredCovers fixed=$fixed');
          break;
        }
        _cache = list;
        await _write(_cache);
        trace('poster.probe.fixed', 't="${e.name.trim()}"');
      }
    }
    trace('history.cover.refresh',
        'checked=$checked retried=$retried fixed=$fixed probed=$probed window=${withinDays}d');
    return (checked, retried, fixed);
  }

  /// 2026-12-07（死链）：UI 加载失败后重新解析到的新封面，回写到记录里。
  ///
  /// 与 [forceCoverForTest] 不同：这里只替换**当前还是旧 URL** 的那条，
  /// 避免把用户刚看过的新数据覆盖掉。
  static Future<bool> replaceCover(String name, String oldUrl, String newUrl) async {
    // 缓存不属于当前源也要重装（切源瞬间进来的写操作不能续在旧桶上）
    if (!_loaded || _boundSource != SourceStore.current) await init();
    final t = name.trim();
    if (t.isEmpty || newUrl.trim().isEmpty) return false;
    var hit = false;
    _cache = _cache.map((e) {
      if (e.name.trim() == t && e.cover.trim() == oldUrl.trim()) {
        hit = true;
        return e.copyWith(cover: newUrl.trim());
      }
      return e;
    }).toList();
    if (hit) await _write(_cache);
    trace('history.cover.replace', 't="$t" hit=$hit');
    return hit;
  }

  /// 测试专用：把某条记录的封面直接改成给定 URL（造「已过期」现场用）。
  static Future<bool> forceCoverForTest(String name, String cover) async {
    // 缓存不属于当前源也要重装（切源瞬间进来的写操作不能续在旧桶上）
    if (!_loaded || _boundSource != SourceStore.current) await init();
    final t = name.trim();
    var hit = false;
    _cache = _cache.map((e) {
      if (e.name.trim() == t) {
        hit = true;
        return e.copyWith(cover: cover.trim());
      }
      return e;
    }).toList();
    if (hit) await _write(_cache);
    trace('history.force.cover', 't="$t" hit=$hit');
    return hit;
  }

  /// 删除指定片名的历史记录（我给压测造的假片名留的清理口）。
  static Future<int> removeByNames(Set<String> names) async {
    // 缓存不属于当前源也要重装（切源瞬间进来的写操作不能续在旧桶上）
    if (!_loaded || _boundSource != SourceStore.current) await init();
    final before = _cache.length;
    _cache = _cache
        .where((e) => !names.contains(e.name.trim()))
        .toList(growable: false);
    final removed = before - _cache.length;
    if (removed > 0) await _write(_cache);
    trace('history.remove', 'names=${names.length} removed=$removed left=${_cache.length}');
    return removed;
  }

  /// 查某片某集的历史（决定是否续播）
  ///
  /// 三级命中，从精确到宽泛：
  /// 1. 同 id + 同集 + 同线路 —— 原路返回；
  /// 2. 同 id + 同集 + 任意线路 —— 换线后也能接上；
  /// 3. 同片名 + 同集 —— 跨源换了 gid 的情况（「小城良方」三个 id），
  ///    只靠 id 会让用户在换源后从头看起。
  static Future<HistoryItem?> find(int id, int epIndex, String? source,
      {String? name}) async {
    // 缓存不属于当前源也要重装（切源瞬间进来的写操作不能续在旧桶上）
    if (!_loaded || _boundSource != SourceStore.current) await init();
    for (final e in _cache) {
      if (e.id == id && e.epIndex == epIndex && e.source == source) return e;
    }
    // 换线路后找同集的任意记录，也能续上（源不同但集数对得上）
    for (final e in _cache) {
      if (e.id == id && e.epIndex == epIndex) return e;
    }
    final n = name?.trim() ?? '';
    if (n.isNotEmpty) {
      for (final e in _cache) {
        if (e.name.trim() == n && e.epIndex == epIndex) return e;
      }
    }
    return null;
  }

  /// 删除某片全部历史（按 id）
  static Future<void> remove(int id) async {
    // 缓存不属于当前源也要重装（切源瞬间进来的写操作不能续在旧桶上）
    if (!_loaded || _boundSource != SourceStore.current) await init();
    final list = _cache.where((e) => e.id != id).toList();
    _cache = list;
    await _write(list);
  }

  static Future<void> clear() async {
    final src = SourceStore.current;
    _cache = const [];
    _boundSource = src;
    _epoch++;
    final p = await SharedPreferences.getInstance();
    await p.remove(_keyOf(src));
    revision.value++;
  }
}
