// 本机数据源（2026-11-25）：让 App 脱离自有服务器运行。
//
// ## 职责
//
// 只有一个：**在 `Api` 发出 HTTP 之前把答案给出来**。所有页面、模型的解析
// 代码一行不动 —— 数据形状与线上 `/api/j/*` 完全一致（见 docs/PLAN-OFFLINE-EXEC.md
// 第三节的契约表）。
//
// 接在 `BootStore.intercept` 之后（`api.dart` 里两行），优先级：
//   BootStore（落盘的 boot 快照）→ LocalSource（本机生成）→ 真实网络
//
// ## 数据从哪来
//
// 只用一份内置快照 `assets/catalog.json`（6275 部：sid / title / cover / ep）。
// 列表、详情、搜索、频道页全部由它**确定性生成**：
//   · 顺序 = 文件顺序（服务端给的就是推荐序，不要打乱）
//   · 详情 = 按集数展开 `hg://<sid>/<n>`，线路给三档（1080P/720P/480P），
//     与线上 `groups` 同构，播放源面板仍是三条
//   · 搜索 = 标题包含（去空白标点），<10ms
//
// ## 取流为什么也在这里
//
// `hg://<sid>/<n>` 只有剧 id 和集号，真地址要现取。线上这条路是
// `/api/j/hg/play`，服务端替客户端查「第 n 集的 episode_id」再签名取流。
// 本机模式下这一步改由两段自有代码完成：
//   `HgSeriesClient`（官网分集页拿 episode_id）→ `HgPlayClient`（签名取流）
// `hg_play_client` 的二级回退链原样复用，一行没改。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:shared_preferences/shared_preferences.dart';

import '../net/api_contract.dart';
import '../../app/ui_switches.dart';
import '../../domain/models/playback.dart';
import '../../domain/ports/drama_source.dart';
import '../../domain/ports/prefetch_port.dart';
import '../hg/hg_play_client.dart';
import '../hg/hg_v5_client.dart';
import 'local_fav.dart';
import 'v5_guard.dart';
import '../hg/hg_prefetch.dart';
import '../hg/hg_reg.dart';
import '../hg/hg_search_client.dart';
import '../hg/hg_search_merge.dart';
import '../cms/cms_source.dart';
import '../douban/douban_client.dart';
import '../hg/hg_series_client.dart';
import '../store/history_store.dart';
import '../hy/hy_source.dart';
import './local_hls_server.dart';
import '../net/source_store.dart';
import '../../infra/trace.dart';

/// 一页多少部（列表/分类页翻页粒度）。
///
/// 线上实测（2026-11-26）：首页推荐流 40 条/页，剧场榜单 10~12 条。
/// 首页取 40 —— 用户一屏只放一条，20 条意味着滑到第 21 条就要等一次加载；
/// 40 条能连续刷几十秒不卡。剧场没有翻页（`rank_page` 不实现加载更多），
/// 取 20 比线上那 10~12 条多，一屏填满还留余量。
const int _kPageFeed = 40;
const int _kPageOther = 20;

/// 每页条数：首页（id=100）与其它入口分开算。
int _pageSizeOf(String id) => id == '100' ? _kPageFeed : _kPageOther;

/// 全局开关。false = 完全退回原行为（所有请求照旧打后端）。
/// 回滚方式见 docs/PLAN-OFFLINE-EXEC.md 第六节。
class LocalSource {
  LocalSource._();

  static bool enabled = true;

  /// 是否允许用官网公开直链兜底。默认关 —— 那条只有 10 秒预告，见上。
  static bool _useHqPublic = false;

  /// 内置目录：`{sid, title, cover, ep}`，保持文件顺序。
  static List<Map<String, dynamic>> _items = const [];
  static Map<String, Map<String, dynamic>> _byId = const {};

  /// 卡片补充字段（2026-11-26，`assets/catalog_meta.json`）：
  /// `{sid: {c:ctype, b:brief, t:tags, h:heat, hn:heatNum, l:like,
  ///         bd:badge, r:remark, y:year, a:area, ac:actor, d:director}}`。
  ///
  /// 由 `tools/fetch_catalog_meta.py` 从 `/api/j/list` 翻页抓下来（约 160 页
  /// 覆盖全库，比逐部问详情省 6000 多次请求）。文件不存在时整套功能降级 ——
  /// 只是简介/热度/角标/类型回到空值，不影响列表和播放。
  static Map<String, Map<String, dynamic>> _meta = const {};

  /// 类型（`catalog_meta` 的 `c` 字段）：`漫剧` / `真人剧` / `AI剧` / 空。
  ///
  /// 2026-12-06：观看记录和收藏要在剧名前标「短剧/剧集/电影/动漫/综艺」。
  /// 红果这套数据只有前三种（漫剧 1031 / 真人剧 567 / AI剧 129 / 空 3052），
  /// 所以映射和兜底都在调用方做（见 `mine_page` 的 `_typeLabel`）。
  static String typeOf(String sid) => '${_meta[sid]?['c'] ?? ''}'.trim();
  static Future<void>? _init;

  /// 目录是否已就绪（调试桥/验收用）。
  static bool get ready => _items.isNotEmpty;

  static int get count => _items.length;

  /// 预热：读内置目录。失败不抛 —— 最坏情况退回全部走网络。
  ///
  /// 顺手注册取流源（2026-11-27）：`DramaSources` 是注册制，这里是最早能
  /// 保证被调到的位置。重复注册幂等。
  static Future<void> warmup() {
    DramaSources.register(HgDramaSource());
    DramaSources.register(HyDramaSource());
    DramaSources.register(CmsDramaSource());
    // 预取端口（2026-11-27）：界面通过 PrefetchPorts 取，不直接认 HgPrefetch
    PrefetchPorts.register(HgPrefetch.instance);
    return _init ??= _load();
  }

  static Future<void> _load() async {
    if (!enabled) return;
    final sw = Stopwatch()..start();
    try {
      final raw = await rootBundle.loadString('assets/catalog.json');
      final items = await compute(_decodeCatalog, raw);
      if (items == null || items.isEmpty) {
        trace('local.cat.empty', '${raw.length}B');
        return;
      }
      _items = items;
      final idx = <String, Map<String, dynamic>>{};
      for (final it in items) {
        final sid = '${it['sid'] ?? ''}';
        if (sid.isNotEmpty) idx[sid] = it;
      }
      _byId = idx;
      trace('local.cat.ok', 'n=${items.length} ${sw.elapsedMilliseconds}ms');
    } catch (e) {
      trace('local.cat.err', '$e');
    }
    // 补充字段（可缺）：单独 try，读不到不影响主目录
    try {
      final raw = await rootBundle.loadString('assets/catalog_meta.json');
      final meta = await compute(_decodeMeta, raw);
      if (meta != null && meta.isNotEmpty) {
        _meta = meta;
        trace('local.meta.ok',
            'n=${meta.length} ${sw.elapsedMilliseconds}ms ${raw.length ~/ 1024}KB');
      }
    } catch (e) {
      trace('local.meta.skip', '$e');
    }
  }

  /// isolate 里解补充字段表。
  static Map<String, Map<String, dynamic>>? _decodeMeta(String raw) {
    try {
      final m = jsonDecode(raw);
      if (m is! Map) return null;
      final out = <String, Map<String, dynamic>>{};
      m.forEach((k, v) {
        if (v is Map) out['$k'] = Map<String, dynamic>.from(v);
      });
      return out;
    } catch (_) {
      return null;
    }
  }

  /// isolate 里解 1.8MB JSON（主 isolate 上约 40~80ms，启动期能省则省）。
  static List<Map<String, dynamic>>? _decodeCatalog(String raw) {
    try {
      final m = jsonDecode(raw);
      if (m is! Map) return null;
      // 资产里存的是线上原样响应：{code,msg,data:{total,items}}。
      // 也兼容裸 {items:[...]}（方便以后裁剪）。
      final data = m['data'] is Map ? m['data'] as Map : m;
      final list = data['items'];
      if (list is! List) return null;
      final out = <Map<String, dynamic>>[];
      for (final e in list) {
        if (e is Map) {
          out.add({
            'sid': '${e['sid'] ?? ''}',
            'title': '${e['title'] ?? ''}',
            'cover': '${e['cover'] ?? ''}',
            'ep': int.tryParse('${e['ep'] ?? 0}') ?? 0,
            'priority': e['priority'] == true,
            'aliases': e['aliases'] is List ? e['aliases'] : const <String>[],
          });
        }
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  // ── 入口 ───────────────────────────────────────────────────────────────

  /// 返回 `null` = 不拦截，继续走 HTTP。
  ///
  /// 注意：本函数**不接受**「拦截后仍然要网络」的语义 —— 一旦返回非 null，
  /// `Api.get/post` 就直接把它当 `data` 返回，不再发请求。
  static Future<dynamic>? intercept(String path, Map<String, String>? query,
      {Map<String, dynamic>? body}) {
    if (!enabled) return null;
    final q = query ?? const <String, String>{};
    if (path != '/api/j/ev' && path != '/api/j/presence/heartbeat') {
      trace('local.req', path);
    }
    // 取流统一入口（2026-11-27）：**先于源分流**。
    //
    // 以前 `/api/j/hg/play` 在两个源里各有一份实现，加第三个源要改两处。
    // 现在只有一个入口，源通过 `DramaSources` 注册进来。
    if (path == '/api/j/hg/play') {
      return _resolvePlayback(q);
    }
    // 源分发（2026-11-26）：黄果模式下整个 `/api/j/*` 交给 HySource 应答。
    // 它一定返回非 null（未实现的接口给空形状），所以不会漏到下面的红果逻辑。
    if (SourceStore.isHy) {
      // body 要透传（2026-12-08）：收藏 add 的 id/name/cover 全在 POST body 里，
      // 只传 path/q 的话黄果收藏只能存下空壳。
      return HySource.intercept(path, q, body: body);
    }
    // 采集源（2026-11-28）：同上，整段接管，未实现的接口给空形状。
    if (SourceStore.isCms) {
      return _cmsIntercept(path, q, body);
    }
    switch (path) {
      case '/api/v1/catalog':
        return _catalog();

      case '/api/j/cate/list':
        return _cateList();

      case '/api/j/list':
        return _list(q);

      case '/api/j/detail':
        return _detail(q['id']);

      case '/api/j/search':
        // 带 `paged=1` 时返回 `{items, hasMore, next}`（搜索页要分页 + 加载更多）；
        // 不带时仍是老契约（数组），调试桥与旧调用方不用改。
        if (q['paged'] == '1') {
          return _searchPaged(q['kw'] ?? '', int.tryParse(q['offset'] ?? '') ?? 0);
        }
        return _search(q['kw'] ?? '');

      // 分季补齐（T139 M4）：首屏先返回，页面异步来取补齐后的整页缓存。
      case '/api/j/search/seasons':
        return _searchSeasons(q['kw'] ?? '');

      // 搜索联想词（输入框下方那几行）。拿不到就空列表，不报错。
      case '/api/j/suggest':
        return _suggest(q['kw'] ?? '');

      // 搜索页空态的热搜（猜你想搜 + 热搜榜）。一次请求，进程内缓存 10 分钟。
      case '/api/j/hot':
        return _hotCards();

      // 搜索结果的「简介 / 标签」补全：`ids` 逗号分隔，服务端一次最多 10 部。
      // 搜索接口本身不带简介，这一步是二次请求，页面异步补，不挡首屏。
      case '/api/j/detail/batch':
        return _batchDetails(q['ids'] ?? '');

      case '/api/j/recommend':
        return _recommend(q['id'] ?? '', int.tryParse('${q['limit']}') ?? 15);

      case '/api/j/filters':
        return Future<dynamic>.value(<String, dynamic>{'rows': <dynamic>[]});

      // ── 取流 ──
      // `/api/j/hg/play` 不列在这里：上面的「取流统一入口」已经先于源分流接走了。
      case '/api/j/hg/orient':
        return _hgOrient(q['sids'] ?? '');
      case '/api/j/hg/episodes':
        return _hgEpisodes(q['series'] ?? '');
      case '/api/j/play':
        return _play(q);
      case '/api/j/play/sources':
        return _playSources(q);

      // ── 空态兜底（S5）：形状与原接口一致，列表置空 ──
      case '/api/j/comment':
        return Future<dynamic>.value(<String, dynamic>{
          'items': <dynamic>[],
          'total': 0,
        });
      case '/api/j/comment/add':
        return _commentAdd();
      case '/api/j/danmu':
        return Future<dynamic>.value(<Map<String, dynamic>>[]);
      case '/api/j/danmu/add':
        return Future<dynamic>.value(<String, dynamic>{'ok': true});
      case '/api/j/like':
        return Future<dynamic>.value(<String, dynamic>{'count': 0, 'liked': false});
      // 收藏（2026-12-08 红果空桩修复）：纯本机落盘，按源分库。
      // 之前这里是空桩 —— 点了收藏不报错也不存，等于白点。实现与采集源
      // （`_cmsIntercept` 里那一段）同构；键由 `LocalFav._key` 按
      // `SourceStore.current` 现取，红果落 `fav_local_hg`，不串到别的源。
      case '/api/j/fav':
        return LocalFav.count().then((n) => <String, dynamic>{'count': n});
      case '/api/j/fav/list':
        return LocalFav.list();
      case '/api/j/fav/add':
        return LocalFav.add(body ?? const <String, dynamic>{})
            .then((_) => <String, dynamic>{'ok': true});
      case '/api/j/fav/remove':
        return LocalFav.removeByBody(body ?? const <String, dynamic>{})
            .then((n) => <String, dynamic>{'ok': true, 'removed': n});
      case '/api/j/theme/list':
        return Future<dynamic>.value(<String, dynamic>{'skins': <dynamic>[]});
      case '/api/j/feedback':
        return Future<dynamic>.value(<String, dynamic>{'ok': true});
      case '/api/j/refresh':
        return Future<dynamic>.value(<String, dynamic>{'ok': true});
      case '/api/j/app/config':
        return Future<dynamic>.value(<String, dynamic>{
          'tgUrl': '',
          'siteUrl': '',
          'notice': <dynamic>[],
        });
      case '/api/app/version':
        return Future<dynamic>.value(<String, dynamic>{
          'versionCode': 0,
          'hasUpdate': false,
        });
      case '/api/j/down/manifest':
        return Future<dynamic>.value(<String, dynamic>{'items': <dynamic>[]});
      case '/api/j/ev':
      case '/api/j/presence/heartbeat':
        return Future<dynamic>.value(<String, dynamic>{});

      // ── 账号：本机模式没有账号体系 ──
      case '/api/j/user/me':
      case '/api/j/user/login':
      case '/api/j/user/register':
      case '/api/j/user/logout':
        return Future<dynamic>.error(
            ApiException('本机模式暂不支持账号功能'));
    }
    return null;
  }

  // ── 目录 / 卡片 ────────────────────────────────────────────────────────

  static Future<dynamic> _catalog() async {
    await warmup();
    return <String, dynamic>{'total': _items.length, 'items': _items};
  }

  /// `VodCard`（`VodCard.fromJson` 认的 key，见 lib/models/vod.dart:60）
  ///
  /// 2026-11-26：简介/热度/点赞/角标/标签/类型/年份/地区/演员全部从
  /// `catalog_meta.json` 取（抓自线上列表卡片）。缺字段时给**空**而不是编造 ——
  /// 尤其 `ctype`：以前没有数据时硬写「真人剧」，结果漫剧也被标成真人剧。
  /// 现在没有就写「短剧」（那是 `cate` 的通用值，不会说错话）。
  /// 按 sid 取一张「列表卡」（2026-12-02）。
  ///
  /// 给播放页的「打开另一部剧」用：从一个播放页跳到另一部剧时手里只有 id，
  /// 而 `PlayerPage` 要靠 name/cover 才能画出信息区与底栏 —— 传空的话
  /// 整个底部（剧名/简介/进度条/全集条）都不渲染，用户看到的是「按钮没了」。
  static Map<String, dynamic>? cardOf(String sid) {
    final id = sid.trim();
    if (id.isEmpty) return null;
    for (final it in _items) {
      if ('${it['sid']}' == id) return _card(it);
    }
    return null;
  }

  static Map<String, dynamic> _card(Map<String, dynamic> it) {
    final ep = (it['ep'] as num?)?.toInt() ?? 0;
    final sid = '${it['sid']}';
    final m = _meta[sid] ?? const <String, dynamic>{};
    final ctype = '${m['c'] ?? ''}'.trim();
    final remark = '${m['r'] ?? ''}'.trim();
    final tags = m['t'];
    return <String, dynamic>{
      'id': int.tryParse(sid) ?? 0,
      'name': it['title'],
      'cover': it['cover'],
      'brief': '${m['b'] ?? ''}',
      'remark': remark.isNotEmpty ? remark : (ep > 0 ? '全$ep集' : '红果'),
      'year': (m['y'] as num?)?.toInt() ?? 0,
      'area': '${m['a'] ?? ''}',
      'actor': '${m['ac'] ?? ''}',
      'director': '${m['d'] ?? ''}',
      'stars': (m['rating'] as num?)?.toDouble() ?? 0,
      'clazz': '短剧',
      'cate': '短剧',
      'ctype': ctype.isNotEmpty ? ctype : '短剧',
      // 画幅（2026-12-02）：`catalog_meta` 的 `v` 字段，false = 横屏片源。
      // 播放页判「全屏要不要转横屏」时第一优先用它 —— 从系列剧跳转过来的
      // 播放页没有 session，拿不到实测尺寸，只能靠这个声明。
      'heat': '${m['h'] ?? ''}',
      'heatNum': (m['hn'] as num?)?.toInt() ?? 0,
      'like': (m['l'] as num?)?.toInt() ?? 0,
      'badge': '${m['bd'] ?? ''}',
      'tags': tags is List ? tags.map((e) => '$e').toList() : const <String>[],
      'season': '',
      // 2026-12-01 修「全屏胶囊时有时无」：原来写死 true，导致首帧前所有剧都被
      // OrientStore 判成竖屏（land=false），横屏漫剧的「⛶全屏观看」胶囊要等首帧
      // 实测后才冒出来（跳动/时有时无）。本地目录没有每集 vertical 精确值，用
      // ctype 推断：漫剧横屏（vertical=false），真人剧/AI剧/短剧竖屏（vertical=true）。
      // 与 recFrom 同一套判定（102=漫剧），首帧后仍以 videoSize 实测为准会再纠正。
      'vertical': m['v'] is bool ? m['v'] : ctype != '漫剧',
      'hg': 1,
      // `recFrom`（2026-11-26）：首页 `_isManju()` 优先读它判「漫剧」。      // 以前不给，页面就退回「看当前 tab 是不是 102」—— 于是同一部剧切个 tab
      // 文案就在「观看完整漫剧 / 观看完整短剧」之间跳，用户以为分类没生效。
      // 102=漫剧 103=AI剧 101=真人剧（与 `_FeedTab` 的 listId 同一套编号）。
      'recFrom': ctype == '漫剧' ? 102 : (ctype == 'AI剧' ? 103 : 101),
      // T139 M5 来源备注：本地目录卡标「本地」。
      'source': '本地',
    };
  }

  static List<Map<String, dynamic>> _slice(int from, int n) {
    if (from >= _items.length) return const [];
    final end = (from + n) > _items.length ? _items.length : from + n;
    return _items.sublist(from, end).map(_card).toList();
  }

  /// 按 sid 取一张完整卡片（2026-11-26）。
  ///
  /// 给首页「继续观看」注入用：那个流程只拿得到本地历史（片名+封面），
  /// 插进列表后是一张**没有标签/简介/类型**的残卡 —— 推荐流第一条正好是它时，
  /// 用户第一眼看到的就是那一屏空白。这里按 sid 从内置目录补全。
  /// 目录没就绪（或 sid 不在库里）返回 null，调用方保持原样。
  static Map<String, dynamic>? cardForSid(String sid) {
    final it = _byId[sid];
    if (it == null) return null;
    return _card(it);
  }

  /// 资料完整度打分（0~3）：有简介 +1、有热度或点赞 +1、有类型 +1。
  ///
  /// 只用于排序（见 [_poolFor]），不参与展示逻辑 —— 分数低只是排后面。
  static int _metaScore(String sid) {
    final m = _meta[sid];
    if (m == null) return 0;
    var s = 0;
    if ('${m['b'] ?? ''}'.isNotEmpty) s++;
    if (('${m['h'] ?? ''}'.isNotEmpty) || ((m['l'] as num?)?.toInt() ?? 0) > 0) {
      s++;
    }
    if ('${m['c'] ?? ''}'.isNotEmpty) s++;
    return s;
  }

  // ── 候选集（2026-11-26）──────────────────────────────────────────────

  /// 101/102/103 的题材池缓存（题材来自 `catalog_meta.json` 的 ctype）。
  static final Map<String, List<Map<String, dynamic>>> _typePool = {};

  /// 「系列剧」近似判据：标题里带「第N季 / 第N部 / 第N部第X季」。
  /// 片库没有季字段，只能从标题认（《一品布衣4：割据篇》这种数字结尾的会漏）。
  static final RegExp _seasonRe =
      RegExp(r'第\s*([一二三四五六七八九十百零两0-9]+)\s*[季部期]');

  /// 首页推荐流的本次会话顺序缓存。
  ///
  /// 2026-11-29 起缓存键从「日期」改成「随机种子」：日期键的语义是
  /// 「同一天所有人、所有次打开都同一屏，隔天换一批」——用户实测的
  /// 「每次打开顺序都一样」就是它。现在改成会话级种子，冷启动换一次，
  /// 同一次运行内固定（翻页才不会重/漏）。
  static int _feedSeed = DateTime.now().microsecondsSinceEpoch & 0x7FFFFFFF;
  static int _feedPoolSeed = 0;
  static List<Map<String, dynamic>> _feedPool = const [];

  /// 正在构建中的池（并发复用）。
  ///
  /// 2026-11-29 真机实测：冷启时 306ms / 314ms **两次** `/api/j/list` 并发进来
  /// （首页 + 预取各一次），都越过了「`_feedPoolSeed == _feedSeed`」这道检查
  /// （检查在第一页 `await` 之前），于是各排一遍 —— trace 里 `local.feed.order`
  /// 出现两次，第二次的 exposed 比第一次多 20。两份 pool 顺序不同，
  /// 先后返回 page1 又拿它切 page2，就可能重复或漏剧。
  /// 加这个 pending：同一次运行里第二个调用者直接等第一个的结果。
  static Future<List<Map<String, dynamic>>>? _feedPending;
  static int _feedPendingSeed = 0;

  /// 曝光表：`sid → 最近一次被推出去的时间（秒）`。
  ///
  /// 为什么要有：片库 6275 部，一页 40 条，用户滑两屏就 80 部。
  /// 只换顺序不记曝光，第二次打开照样可能撞上前一次前几条 ——
  /// 看起来还是「没变」。排到未曝光之后，前几屏每次都是新的。
  static final Map<String, int> _exposed = <String, int>{};
  static bool _exposedLoaded = false;
  static int _exposedSavedAt = 0;
  static const String _kExposed = 'feed.exposed.v1';
  /// 曝光表上限 = **滚动窗口**（2026-12-01 改，原为 7000「大于片库」）。
  ///
  /// 为什么要改小：原设计是「推过的永不再排前面」，结果——
  ///   漫剧 1031 部、资料最全 → 第一批被推光 → 之后首页只能拿「从没推过的
  ///   低资料片」（这些片没有 ctype，`recFrom` 只能给 101 ⇒ 全部判竖屏）。
  ///   真机复现：曝光 1760 条时，前 40 条 **100% 是无类型竖屏片**。
  /// 改成 400 的滚动窗口：老曝光自动过期，漫剧会循环回来，横屏不再断供。
  /// 7000 条 JSON ≈ 140KB，SharedPreferences/NSUserDefaults 都放得下。
  static const int _kExposedMax = 400;

  /// 换一批（下拉刷新 / 切 tab / 换源都能用）。
  ///
  /// 只换种子，不动曝光表 —— 曝光表是「推过什么」，跨会话有效。
  static void reseed() {
    _feedSeed = DateTime.now().microsecondsSinceEpoch & 0x7FFFFFFF;
    _feedPoolSeed = 0;
    _feedPool = const [];
    _feedPending = null;
    _typePool.clear();      // 101/102/103 的题材池也按种子排的，一起作废
    trace('local.feed.reseed', 'seed=$_feedSeed');
  }

  static Future<void> _loadExposed() async {
    if (_exposedLoaded) return;
    _exposedLoaded = true;
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_kExposed) ?? '';
      if (raw.isEmpty) {
        trace('local.feed.exposed', 'n=0 (first run)');
        return;
      }
      final m = jsonDecode(raw);
      if (m is Map) {
        m.forEach((k, v) {
          if (v is num) _exposed['$k'] = v.toInt();
        });
      }
      // 2026-12-01：**加载即裁剪**。原来只在 save 时裁，用户看到的第一屏
      // 仍然是旧逻辑（1800 条曝光压着漫剧）——真机实测首屏依旧全竖屏。
      if (_exposed.length > _kExposedMax) {
        final keys = _exposed.keys.toList()
          ..sort((a, b) => (_exposed[b] ?? 0).compareTo(_exposed[a] ?? 0));
        final keep = keys.take(_kExposedMax).toSet();
        _exposed.removeWhere((k, _) => !keep.contains(k));
      }
      trace('local.feed.exposed', 'n=${_exposed.length} (window=$_kExposedMax)');
    } catch (e) {
      trace('local.feed.exposed.err', '$e');
    }
  }

  /// 记一批「已经推给用户看过的」sid。落盘 2 秒节流，滑得快也不会写爆；
  /// [force] 给首屏用（用户滑一屏就退出时，最后那 40 条也不会丢）。
  static void _markExposed(List<Map<String, dynamic>> rawItems,
      {bool force = false}) {
    if (rawItems.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    for (final it in rawItems) {
      final sid = '${it['sid'] ?? ''}';
      if (sid.isEmpty) continue;
      _exposed[sid] = now;
    }
    final ms = DateTime.now().millisecondsSinceEpoch;
    if (!force && ms - _exposedSavedAt < 2000) return;
    _exposedSavedAt = ms;
    try {
      if (_exposed.length > _kExposedMax) {
        // 只留最近的一半：老记录已经没有「避免重复」的价值了
        final keys = _exposed.keys.toList()
          ..sort((a, b) => (_exposed[b] ?? 0).compareTo(_exposed[a] ?? 0));
        final keep = keys.take(_kExposedMax ~/ 2).toSet();
        _exposed.removeWhere((k, _) => !keep.contains(k));
      }
      final body = jsonEncode(_exposed);
      SharedPreferences.getInstance()
          .then((p) => p.setString(_kExposed, body))
          .catchError((Object e) {
        trace('local.feed.exposed.save.err', '$e');
        return false;
      });
    } catch (e) {
      trace('local.feed.exposed.save.err', '$e');
    }
  }


  /// 看过的剧 id（只读一次，之后走内存）。
  static Future<Set<String>>? _watched;

  static Future<Set<String>> _watchedSids() =>
      _watched ??= () async {
        try {
          final hs = await HistoryStore.getAll();
          return <String>{for (final h in hs) '${h.id}'};
        } catch (_) {
          return <String>{};
        }
      }();

  /// 按入口给候选集。
  ///
  /// [typeKey] 是剧场那 6 个类型（`all/series/comic/human/ai/actor`，
  /// 见 `rank_page.dart` 的 `_typeKeys`）—— 它和首页 tab 的 `id` 是两套参数，
  /// 2026-11-26 之前只看了 `id`，所以剧场点哪个类型都没反应。
  ///
  /// · comic/human/ai：按 `ctype` 过滤。没有 ctype 的算真人剧（片库 95% 以上
  ///   是真人短剧，且这样「真人剧」不会空）。
  /// · series：标题里带「第N季 / 第N部」的算系列剧（近似，没有季字段）。
  /// · actor（角色榜）：没有演员维度数据，退回全部，不假装有。
  /// · 都没有（含 all/111+ 榜单）：推荐流顺序。
  static Future<List<Map<String, dynamic>>> _poolFor(
      int typeId, String typeKey) async {
    await _loadExposed();      // 曝光表只读一次，之后全内存
    final String kind;
    switch (typeKey) {
      case 'comic':
      case 'human':
      case 'ai':
      case 'series':
        kind = typeKey;
      case 'all':
      case 'actor':
      case '':
        kind = (typeId == 101 || typeId == 102 || typeId == 103)
            ? 'id$typeId'
            : '';
      default:
        kind = '';
    }

    if (kind.isNotEmpty) {
      final hit = _typePool[kind];
      if (hit != null) return hit;
      final out = <Map<String, dynamic>>[];
      for (final it in _items) {
        final c = '${_meta['${it['sid']}']?['c'] ?? ''}'.trim();
        final title = '${it['title'] ?? ''}';
        final bool ok;
        switch (kind) {
          case 'comic':
            ok = c == '漫剧';
          case 'ai':
            ok = c == 'AI剧';
          case 'series':
            ok = _seasonRe.hasMatch(title);
          case 'human':
          case 'id101':
            // 2026-11-26：只收**明确标了真人剧**的。
            // 以前把「没有类型」的也算进来（为了数量），结果 5971 部里混着一堆
            // 其实是漫剧的片 —— 用户切「真人剧」看到漫剧，还以为分类没生效。
            // 现在纯度优先：未知类型的片只出现在「推荐」流里。
            ok = c == '真人剧';
          case 'id102':
            ok = c == '漫剧';
          case 'id103':
            ok = c == 'AI剧';
          default:
            ok = true;
        }
        if (ok) out.add(it);
      }
      return _typePool[kind] = _sortPool(out);
    }

    final now = DateTime.now();
    final day = now.year * 10000 + now.month * 100 + now.day;
    if (_feedPoolSeed == _feedSeed && _feedPool.isNotEmpty) return _feedPool;
    // 并发去重：第二个调用者直接等第一个的结果，不要各排一遍
    if (_feedPending != null && _feedPendingSeed == _feedSeed) {
      return await _feedPending!;
    }
    final seed0 = _feedSeed;
    final fut = _buildFeedPool(seed0, day);
    _feedPendingSeed = seed0;
    _feedPending = fut;
    try {
      return await fut;
    } finally {
      if (identical(_feedPending, fut)) _feedPending = null;
    }
  }

  /// 真正建推荐池：读观看史 → 排序 → 缓存。只由 [_poolFor] 调用。
  static Future<List<Map<String, dynamic>>> _buildFeedPool(
      int seed, int day) async {
    final seen = await _watchedSids();
    final arr =
        _sortPool(List<Map<String, dynamic>>.from(_items), seen: seen, seed: seed);
    _feedPoolSeed = seed;
    _feedPool = arr;
    trace('local.feed.order',
        'day=$day seed=$seed watched=${seen.length} '
        'exposed=${_exposed.length} n=${arr.length}');
    return arr;
  }

  /// 统一排序（推荐池、题材池共用）。
  ///
  /// 排序键（2026-11-29 重排）：
  /// ① **没推过的先出** —— 「不重复」的主保证；
  /// ② 资料齐全的靠前（`catalog_meta.json` 只覆盖 ~1/6 的片，不优先首屏就是空白卡）；
  /// ③ 都推过时，最久没推的优先（一圈转完从最早的来，不会空屏）；
  /// ④ 看过的降权；
  /// ⑤ 最后用「种子 + sid 哈希」定序，保证同一次运行内翻页稳定、不重不漏。
  ///
  /// [seed] 不传时用会话种子（冷启动变一次）；[exposed] 不传时用内存曝光表。
  static List<Map<String, dynamic>> _sortPool(
    List<Map<String, dynamic>> arr, {
    Set<String>? seen,
    int? seed,
    Map<String, int>? exposed,
  }) {
    final sd = seed ?? _feedSeed;
    final w = seen ?? const <String>{};
    final ex = exposed ?? _exposed;
    // 伪随机键：`sid#种子` 的哈希。
    //
    // 不能用 `hashCode ^ 种子`：整数异或只翻低位，高位主导排序，
    // 换个种子顺序几乎不动（实测前 20 条 0/20 变化，等于没随机）。
    // 拼成字符串再取哈希，种子进了整个哈希，分布才真的换一批。
    // 预先算好放 map：排序比较是 O(n log n)，每次比较都拼字符串太浪费。
    final rk = <String, int>{};
    final msc = <String, int>{};
    for (final it in arr) {
      final sid = '${it['sid']}';
      rk[sid] = ('$sid#$sd'.hashCode) & 0x7fffffff;
      msc[sid] = _metaScore(sid);      // 比较次数是 O(n log n)，不能每次重算
    }
    arr.sort((a, b) {
      final sa = '${a['sid']}';
      final sb = '${b['sid']}';
      final ea = ex[sa];
      final eb = ex[sb];
      final priorityA = a['priority'] == true;
      final priorityB = b['priority'] == true;
      if (priorityA != priorityB) return priorityA ? -1 : 1;
      // ① 没推过的排前面
      if ((ea == null) != (eb == null)) return ea == null ? -1 : 1;
      // ② 资料齐全的排前面
      final ma = msc[sa] ?? 0;
      final mb = msc[sb] ?? 0;
      if (ma != mb) return mb - ma;
      // ③ 都推过：最久没推的优先
      if (ea != null && eb != null && ea != eb) return ea < eb ? -1 : 1;
      // ④ 看过的降权
      final wa = w.contains(sa) ? 1 : 0;
      final wb = w.contains(sb) ? 1 : 0;
      if (wa != wb) return wa - wb;
      return (rk[sa] ?? 0).compareTo(rk[sb] ?? 0);
    });
    return arr;
  }

  static Future<dynamic> _cateList() async {
    await warmup();
    const sectionMeta = <List<Object>>[
      ['推荐榜', 10, 111],
      ['热播榜', 12, 112],
      ['新剧榜', 12, 113],
    ];
    var off = 0;
    final sections = <Map<String, dynamic>>[];
    for (final m in sectionMeta) {
      final n = m[1] as int;
      sections.add(<String, dynamic>{
        'sectionName': m[0],
        'cardStyle': 4,
        'maxRow': 2,
        'tagId': m[2],
        'typeId': m[2],
        'moreText': '',
        'showArrow': 0,
        'items': _slice(off, n),
      });
      off += n;
    }
    final carousels = <Map<String, dynamic>>[];
    for (var i = 0; i < 5 && i < _items.length; i++) {
      final it = _items[i];
      final sid = '${it['sid']}';
      carousels.add(<String, dynamic>{
        'id': i + 1,
        'title': it['title'],
        'cover': it['cover'],
        'poster': it['cover'],
        'link': '/navigate/video?id=$sid',
        'themeColor': '',
      });
    }
    return <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 1,
        'name': '推荐🔥',
        'typeId': 0,
        'carousels': carousels,
        'sections': sections,
      },
      <String, dynamic>{
        'id': 101,
        'name': '真人剧',
        'typeId': 101,
        'carousels': const <dynamic>[],
        'sections': const <dynamic>[],
      },
      <String, dynamic>{
        'id': 102,
        'name': '漫剧',
        'typeId': 102,
        'carousels': const <dynamic>[],
        'sections': const <dynamic>[],
      },
      <String, dynamic>{
        'id': 103,
        'name': 'AI剧',
        'typeId': 103,
        'carousels': const <dynamic>[],
        'sections': const <dynamic>[],
      },
    ];
  }

  /// `/api/j/list` → `{sections:[{…items}], hasMore, typeId, page}`
  ///
  /// `id` 语义：100 = 推荐流（全部片库）；101/102/103 = 真人剧/漫剧/AI剧。
  /// 内置快照没有题材字段，所以 101 给全量、102/103 给空（见
  /// docs/OFFLINE-REPORT.md「已知取舍」），UI 结构与空态一致，不会崩。
  static Future<dynamic> _list(Map<String, String> q) async {
    await warmup();
    final id = q['id'] ?? '100';
    final page = int.tryParse(q['page'] ?? '1') ?? 1;
    final typeId = int.tryParse(id) ?? 100;
    final size = _pageSizeOf(id);
    // 候选集：`type` 优先（剧场 6 个类型筛选走的是 type，不是 id）；其次
    // id=101/102/103（首页三个 tab）；都没有就是推荐流。
    final pool = await _poolFor(typeId, (q['type'] ?? '').trim());
    final from = (page - 1) * size;
    final List<Map<String, dynamic>> rawSlice = (from >= pool.length)
        ? const <Map<String, dynamic>>[]
        : pool.sublist(from, (from + size).clamp(0, pool.length));
    // 这一页就算「已经推给用户看过了」，下次打开把它们排到未曝光之后
    _markExposed(rawSlice, force: page == 1);
    final items = rawSlice.map(_card).toList();   // raw item → VodCard 形状
    // C（2026-12-01）：推荐流**每页至少保 2 部漫剧（横屏）**。
    // 曝光窗口只解决「漫剧会不会回来」，解决不了「这一页是不是刚好全竖屏」；
    // 配额兜底，横向内容不断供（用户反馈：首页没有横屏视频了）。
    if (typeId == 100 && items.isNotEmpty) {
      // 漫剧池可能还没建（只在切到「漫剧」tab 时才会建），这里按需建一次
      final comicPool = await _poolFor(102, 'id102');
      _ensureComicQuota(items, rawSlice, comicPool, need: 3, headSlot: 3);
    }

    // 只给一个版块（2026-11-26）。以前首页那页拆成「8+12」两段，而剧场页
    // `rank_page` 只读 sections.first ⇒ 每个榜只有 8 条，是 bug。
    final List<Map<String, dynamic>> sections = items.isEmpty
        ? <Map<String, dynamic>>[]
        : <Map<String, dynamic>>[
            <String, dynamic>{
              'sectionName': page == 1 ? '为您推荐' : '',
              'tagId': typeId,
              'typeId': typeId,
              'cardStyle': 4,
              'maxRow': 2,
              'items': items,
            },
          ];

    return <String, dynamic>{
      'sections': sections,
      'hasMore': from + size < pool.length,
      'typeId': typeId,
      'page': page,
    };
  }

  /// C：保证这一页里至少有 [need] 部「漫剧」（=横屏卡）。
  ///
  /// 做法：数一遍本页漫剧数，不够就从漫剧池里补**当前页没有的**，
  /// 替换掉本页尾部的非漫剧卡（尾部最不影响首屏观感）。
  /// 全部就地替换 [items]，[rawSlice] 同步（历史/曝光记录要用原始条目）。
  static void _ensureComicQuota(List<Map<String, dynamic>> items,
      List<Map<String, dynamic>> rawSlice, List<Map<String, dynamic>> pool,
      {required int need, int headSlot = -1}) {
    if (pool.isEmpty) return;
    final inPage = items.map((e) => '${e['id']}').toSet();
    var have = 0;
    for (final it in items) {
      if ('${it['recFrom'] ?? 0}' == '102') have++;
    }
    // ① 首屏位：前 headSlot 张里必须有一张漫剧（用户第一眼就要看见横屏）
    if (headSlot > 0 &&
        headSlot <= items.length &&
        !items.take(headSlot).any((e) => '${e['recFrom'] ?? 0}' == '102')) {
      for (final cand in pool) {
        final sid = '${cand['sid'] ?? ''}';
        if (sid.isEmpty || inPage.contains(sid)) continue;
        // 占用首屏最靠后的一张非漫剧位（保住第一条的随机性观感）
        final at = headSlot - 1;
        if ('${items[at]['recFrom'] ?? 0}' == '102') break;
        items[at] = _card(cand);
        rawSlice[at] = cand;
        inPage.add(sid);
        have++;
        trace('local.feed.quota', 'head sid=$sid at=$at');
        break;
      }
    }
    if (have >= need) return;
    // ② 全页配额：从尾部往前替换非漫剧卡
    var idx = items.length - 1;
    for (final cand in pool) {
      if (have >= need) break;
      final sid = '${cand['sid'] ?? ''}';
      if (sid.isEmpty || inPage.contains(sid)) continue;
      while (idx >= 0 && '${items[idx]['recFrom'] ?? 0}' == '102') {
        idx--;
      }
      if (idx < 0) break;
      items[idx] = _card(cand);
      rawSlice[idx] = cand;
      inPage.add(sid);
      have++;
      trace('local.feed.quota', 'tail sid=$sid at=$idx');
      idx--;
    }
  }

  /// `/api/j/detail` → `VodDetail.fromJson` 的形状（契约见 PLAN 3.2）
  ///
  /// `groups` 按线上同构成三档（`source/sourceCn/quality/realRes/eps`），
  /// 因为详情页「播放源」面板的条数就来自它 —— 只给一条会让 UI 从三条变一条。
  static Future<dynamic> _detail(String? id) async {
    await warmup();
    if (id == null || id.isEmpty) return null;
    final it = _byId[id] ?? _extra[id];
    if (it == null) return null;
    final n = (it['ep'] as num?)?.toInt() ?? 0;
    final sid = '${it['sid']}';
    final card = _card(it);
    // T142：红果详情页「累计收藏量」格的数据源（catalog_meta.favorite，
    // 5107 条里 544 条有值）。只给红果源详情响应加，不影响其它源。
    final metaOfIt = _meta[sid] ?? const <String, dynamic>{};
    final favCount = (metaOfIt['favorite'] as num?)?.toInt() ?? 0;
    if (n <= 0) {
      // 集数未知（快照里 65 部 `ep=0`）：给一份「只有标题和封面」的详情，
      // 集数区留空。比直接返回 null 好 —— null 会让详情页弹网络错误。
      return <String, dynamic>{
        'id': int.tryParse(sid) ?? 0,
        'name': it['title'],
        'cover': it['cover'],
        'brief': card['brief'],
        'remark': '红果',
        'clazz': '短剧',
        'cate': '短剧',
        'episodes': const <dynamic>[],
        'groups': const <dynamic>[],
        'stats': <String, dynamic>{'like': 0, 'comment': 0, 'fav': 0},
        'heat': card['heat'],
        'favoriteCount': favCount,
        'vertical': card['vertical'],
      };
    }
    final eps = List<Map<String, dynamic>>.generate(n, (i) {
      return <String, dynamic>{
        'title': '第${i + 1}集',
        'url': 'hg://$sid/${i + 1}',
        'vertical': card['vertical'],
      };
    });
    final groups = <Map<String, dynamic>>[];
    for (final g in const <List<String>>[
      ['hh_1080P', '红果 1080P', '1080P'],
      ['hh_720P', '红果 720P', '720P'],
      ['hh_480P', '红果 480P', '480P'],
    ]) {
      groups.add(<String, dynamic>{
        'source': g[0],
        'sourceCn': g[1],
        'quality': g[2],
        'realRes': '',
        'hasAd': false,
        'eps': List<Map<String, dynamic>>.generate(n, (i) {
          return <String, dynamic>{
            'title': '第${i + 1}集',
            'url': 'hg://$sid/${i + 1}?q=${g[2]}',
            'vertical': card['vertical'],
          };
        }),
      });
    }
    return <String, dynamic>{
      'id': int.tryParse(sid) ?? 0,
      'name': it['title'],
      'cover': it['cover'],
      'brief': '${it['brief'] ?? card['brief'] ?? ''}',
      'remark': '红果 · $n集',
      'year': card['year'],
      'area': card['area'],
      'actor': card['actor'],
      'director': card['director'],
      'stars': card['stars'],
      'clazz': '短剧',
      'cate': '短剧',
      'novel': '',
      'episodes': eps,
      'groups': groups,
      'stats': <String, dynamic>{'like': 0, 'comment': 0, 'fav': 0},
      'heat': card['heat'],
      'heatNum': card['heatNum'],
      'favoriteCount': favCount,
      'tags': it['tags'] ?? card['tags'],
      'ctype': card['ctype'],
      'heatNum': card['heatNum'],
      'vertical': card['vertical'],
    };
  }

  // ── 采集源（cms）────────────────────────────────────────────────────

  /// 采集源模式下接管 `/api/j/*`。
  ///
  /// 只做「搜索 / 详情 / 取流」这条主链 —— 首页那套 101/102/103 的剧集流
  /// 与采集站的分类体系对不上，硬映射会串内容，所以列表接口先给空形状，
  /// 由界面自己决定怎么展示（当前是：搜索页进、详情页出）。
  static Future<dynamic>? _cmsIntercept(
      String path, Map<String, String> q, Map<String, dynamic>? body) {
    final isApi = path.startsWith('/api/j/');
    if (!isApi && path != '/api/v1/catalog') return null;
    switch (path) {
      case '/api/j/search':
        return _cmsSearch(q['kw'] ?? '');
      case '/api/j/detail':
        return _cmsDetail(q['id'] ?? '');
      case '/api/j/cate/list':
        // 痞帅兔那套首页/排行榜读的是这个接口（CateTag 结构：
        // id/name/typeId/carousels/sections）。采集源模式下按四个叶子分类现拼。
        return kCmsLeanFirstPaint ? _cmsCateListCached() : _cmsCateList();
      // 下拉刷新（2026-12-08）：`xpg/pages/home_page._refresh` 会先打这个接口
      // 清服务端缓存再重拉 —— 本机模式没服务端，至少要清掉下面那份进程内缓存，
      // 否则下拉刷新拿回的还是同一份，等于白拉。
      case '/api/j/refresh':
        _cmsCateCacheClear();
        return Future<dynamic>.value(<String, dynamic>{'ok': true});
      case '/api/j/list':
        return _cmsList(q);
      case '/api/v1/catalog':
        return Future<dynamic>.value(<String, dynamic>{'items': const <dynamic>[]});
      // 热搜（空态那几部）：采集站没有「热榜」接口，用国产剧最新 10 部顶上。
      // 搜索页 `_loadHot` 要的是 List<VodCard> 形状，所以给卡片。
      case '/api/j/hot':
        return _cmsHot();
      // 联想词：搜索页 debounce 350ms 后打这里，要 List<String>。
      case '/api/j/suggest':
        return _cmsSuggest(q['kw'] ?? '');
      // 筛选行（2026-11-28）：原来返回空 rows，分类页就没有筛选条。
      // 结构照后端 `/api/j/filters`：{cate, rows:[{key,label,options}]}，
      // key 直接用后端那四个（vodOrderBy/vodClass/vodArea/vodYear），
      // 分类页把它们原样塞进下一个 /api/j/list 的 query。
      case '/api/j/filters':
        return Future<dynamic>.value(_cmsFilters(q['cate'] ?? ''));

      // 收藏（2026-11-28 A/C 条）：纯本机落盘，按源分库。
      // 之前这里是空桩，点了收藏不报错也存不下来。
      case '/api/j/fav':
        return LocalFav.count().then((n) => <String, dynamic>{'count': n});
      case '/api/j/fav/list':
        return LocalFav.list();
      case '/api/j/fav/add':
        return LocalFav.add(body ?? const <String, dynamic>{})
            .then((_) => <String, dynamic>{'ok': true});
      case '/api/j/fav/remove':
        return LocalFav.remove('${body?['ids'] ?? ''}')
            .then((n) => <String, dynamic>{'ok': true, 'removed': n});
      default:
        // 未实现的接口给空形状（不能返回 null，否则会漏到红果逻辑）
        return Future<dynamic>.value(const <String, dynamic>{});
    }
  }

  // ── 首页 `/api/j/cate/list` 进程内复用（2026-12-08）──────────────────
  //
  // 用户口径：「第一次进慢，来回切几次就正常」+「第二次进不应重复拉同样的东西」。
  // 现状：`HomeCache`（`xpg/core/home_cache.dart`）只负责**先把上次的快照画上屏**，
  // 网络那条仍会整条重跑 —— 子类抢首 + 豆瓣补图/封面回填一次不少。
  // 这里补一层 10 分钟进程内缓存（与 `Api.getDetail` 的 TTL 同档）：
  //   · 第二次进、来回切源后再进：直接命中，不再重复拉同一批数据；
  //   · 下拉刷新（`xpg/pages/home_page._refresh`）会先打 `/api/j/refresh`，
  //     本机模式下那一跳只做一件事：清掉这份缓存；
  //   · 杀进程/重启 App 自然重置。
  // 只在 cms 源生效（`_cmsIntercept` 调用），红果/黄果两条链路不经过这里。
  static List<dynamic>? _cmsCateCache;
  static DateTime? _cmsCateCacheAt;
  static Future<dynamic>? _cmsCateInflight;
  static const Duration _cmsCateTtl = Duration(minutes: 10);

  static void _cmsCateCacheClear() {
    _cmsCateCache = null;
    _cmsCateCacheAt = null;
  }

  /// `_cmsCateList` 的带缓存入口：命中直接还，未命中且已有请求在飞就合流。
  static Future<dynamic> _cmsCateListCached() {
    final at = _cmsCateCacheAt;
    final hit = _cmsCateCache;
    if (at != null &&
        hit != null &&
        DateTime.now().difference(at) < _cmsCateTtl) {
      trace('cms.cate.list.cache',
          'hit age=${DateTime.now().difference(at).inSeconds}s');
      return Future<dynamic>.value(hit);
    }
    final flying = _cmsCateInflight;
    if (flying != null) return flying;
    final f = _cmsCateList().then((v) {
      if (v is List) {
        _cmsCateCache = v;
        _cmsCateCacheAt = DateTime.now();
      }
      return v;
    });
    _cmsCateInflight = f;
    unawaited(f.then<void>((_) {
      if (identical(_cmsCateInflight, f)) _cmsCateInflight = null;
    }, onError: (Object _) {
      // 失败不进缓存（下次进页重试）；这里只负责把「在飞」摘掉。
      if (identical(_cmsCateInflight, f)) _cmsCateInflight = null;
    }));
    return f;
  }

  /// 采集源的「首页分类」：4 个 tab，每个带一屏最新内容。
  ///
  /// 结构必须与红果的 `/api/j/cate/list` 完全一致 —— 痞帅兔原版首页
  /// （`lib/xpg/pages/home_page.dart`）就是按那个契约读的，字段少一个
  /// 那一屏就是空的。
  /// 采集源的「首页分类」。
  ///
  /// **结构与痞帅兔原版首页完全对齐**（`lib/xpg/pages/home_page.dart` 直接读它）：
  ///
  /// - 第 0 个是**推荐页**：`typeId = 0` —— 这个值很关键，原版靠它判断
  ///   「要不要画顶部粉色渐变带 + banner 轮播」（`isCateTab = typeId > 0`）。
  ///   给了非 0 就会退化成"分类页"：纯白顶栏、没有轮播、只有一格网格。
  /// - 推荐页带 4 个 section（剧集热播 / 电影人气 / 综艺精选 / 动漫新番）
  ///   + 前 5 部当轮播图。
  /// - 后面 4 个是分类页（typeId 1~4），各带一格网格。
  static Future<dynamic> _cmsCateList() async {
    const cats = <(String, List<int>, int, String)>[
      // (tab 名, 源站叶子分类 id 列表, typeId, section 标题)
      //
      // 2026-11-28 鸭主④：原来每个板块只取**一个叶子类**（13 国产剧 / 11 剧情片 /
      // 25 大陆综艺 / 29 国产动漫），首页看到的就是「当天入库的国产土味剧」——
      // 因为这些类目一天能进几十条，把港台/日韩/欧美剧全挤在后面。
      // 现在按父类把子类都拉一遍再按 `vod_time` 倒序合并，才是真正的「最新」。
      ('剧集', <int>[13], 2, '剧集热播🎉'),
      ('电影', <int>[6, 7, 8, 9, 10, 11, 12], 1, '电影人气💯'),
      ('综艺', <int>[25, 26, 27, 28], 3, '综艺精选🎉'),
      ('动漫', <int>[29], 4, '动漫精选🥇'),
    ];
    final sw = Stopwatch()..start();
    // 板块内所有子类并行拉第一页，再合并按入库时间倒序 —— 一个板块 60~160 部候选，
    // 取前 8 就一定是「全站这个父类下最新更新的」。
    final pages = await Future.wait(cats.map((c) async {
      // 2026-12-08（用户：「影视源首页第一次进入慢」）：推荐页不展示综艺
      //（见下面 `recSections` 的 `continue`），综艺 tab 又由 `CategoryPage`
      // 自己按 typeId 拉（`xpg/pages/home_page.dart:390`）—— 这一档的 4 个子类
      // 抢首（12 路并发）与随后那段豆瓣补图对首屏是**纯白工**，首屏却要等它。
      // 跳过取数，tab 入口照旧下发（`items` 为空 ⇒ sections 为空，tab 仍保留）。
      if (kCmsLeanFirstPaint && c.$1 == '综艺') {
        return <String, dynamic>{'items': const <dynamic>[], 'total': 0};
      }
      final rs = await Future.wait(
        c.$2.map((t) => CmsSource.list(t, 1)),
      );
      final merged = <Map<String, dynamic>>[];
      for (final r in rs) {
        final its = r['items'];
        if (its is List) {
          for (final it in its) {
            if (it is Map<String, dynamic>) merged.add(it);
          }
        }
      }
      // 去重（同一部可能同时挂在两个子类里），保第一条。
      //
      // 2026-11-28：改按**片名**去重，不再按 id。实测同一部片（《舌尖上的中国》）
      // 在采集站有 3 个不同 id 的条目（不同季/不同上传），按 id 去重会在首页
      // 连着出现 3 张一模一样的卡。
      final seen = <String>{};
      final uniq = <Map<String, dynamic>>[];
      for (final m in merged) {
        final nm = '${m['name'] ?? ''}'
            .replaceAll(RegExp(r'[\s·:：\-—_]'), '')
            .toLowerCase();
        if (nm.isEmpty) continue;
        if (seen.add(nm)) uniq.add(m);
      }
      // 按 vod_time 倒序（字符串格式统一 `yyyy-MM-dd HH:mm:ss`，直接比字面量即可）。
      uniq.sort((a, b) => '${b['_t'] ?? ''}'.compareTo('${a['_t'] ?? ''}'));
      // 2026-11-28（龙哥要求）：板块只按最新上线排（vod_time 倒序，
      // 就是上面那条 uniq.sort），不再做「更新中优先」分档 —— 那套会把
      // 完结老剧顶到前面，看起来不是「最新上线」。

      // 过滤短剧（2026-11-28 龙哥）：采集站把竖屏短剧混在「国产剧」里，
      // 首页会变成一片土味短剧。判定看 class 或片名里的「短剧 / 微短剧」，
      // 宁可错杀几条，也不要它们占首页格子。
      bool isShortDrama(Map<String, dynamic> m) {
        final t = '${m['clazz'] ?? ''}${m['name'] ?? ''}';
        return t.contains('短剧');
      }

      var kept = uniq.where((m) => !isShortDrama(m)).toList();

      // 2026-11-28（龙哥）：剧集板块只留**国内**（内地/大陆/国产/中国/港澳台）。
      // 采集站「国产剧」这个类目下混着日剧、韩剧、美剧（它们也挂在 13 里），
      // 直接取会让 banner 出现日本剧。
      if (c.$1 == '剧集') {
        // 2026-11-28（龙哥）：不要港台，**只要 内地/大陆/国产**。
        // 原来是「排除外国」的反向白名单，港台会被留下；现在改成正向白名单，
        // area 或 clazz 里出现「内地/大陆/国产/中国」才算国内。
        const cnMarks = <String>['内地', '大陆', '国产', '中国'];
        bool isCn(Map<String, dynamic> m) {
          final t = '${m['area'] ?? ''}${m['clazz'] ?? ''}';
          for (final k in cnMarks) {
            if (t.contains(k)) return true;
          }
          return false;
        }

        kept = kept.where(isCn).toList();
      }

      // 2026-11-28：电影板块不再收「纪录片」(源站 id 20) —— 实测《守护解放西》
      // 这类连载体混进来，角标是「更新至第02集」，看着不像电影。
      // 2026-11-28（龙哥）：电影板块要「最新院线」。
      // 采集站没有「院线」这个分类，但刚出院线资源的片 `vod_remarks` 是
      // HD / 正片 / TC 这类，用它当院线标记，排在最前；同档保持上线时间倒序。
      if (c.$1 == '电影') {
        bool cinema(Map<String, dynamic> m) {
          final r = '${m['remark'] ?? ''}';
          return r.contains('HD') || r.contains('正片') || r.contains('TC');
        }

        final cidx = List<int>.generate(kept.length, (i) => i)
          ..sort((a, b) {
            final d = (cinema(kept[b]) ? 0 : 1) - (cinema(kept[a]) ? 0 : 1);
            return d != 0 ? d : a - b;
          });
        final ordered = <Map<String, dynamic>>[for (final i in cidx) kept[i]];
        kept
          ..clear()
          ..addAll(ordered);
      }

      return <String, dynamic>{'items': kept, 'total': kept.length};
    }));

    List<dynamic> itemsOf(int i) =>
        (pages[i]['items'] as List?) ?? const <dynamic>[];

    // 先用豆瓣把海报/简介补上（采集站的封面 CDN 在手机上不可用）。
    // 每类只补前 8 部 —— 一屏也就这么多，多的是滚动才出现。
    //
    // 2026-12-08（用户：「第一次进入慢」）：这几段原来是**串行** await ——
    // 每段「豆瓣补图 ≤3.5s + 采集站封面回填（按源分组，每组 8s）」串起来
    // 最坏十几秒，全压在首屏 await 链上。各段只改自己那份 items，互不依赖，
    // 并行即可（首屏等最长一段，而不是四段相加）。
    Future<void> fillOne(int i) async {
      final raw = pages[i]['items'];
      if (raw is! List || raw.isEmpty) return;
      // 2026-11-28：后端每个板块下发 10 条（原 8 条）
      final head = raw.take(14).whereType<Map<String, dynamic>>().toList();
      if (head.isEmpty) return;
      await CmsSource.enrich(head);
      await _coverBackfill(head);
      // 豆瓣有收录的排前面（2026-11-28 鸭主③：首页全是当天入库的土味短剧）。
      //
      // 源站没有热度字段（`order=hits` 实测无效，`ac=list` 也不回 hits/score），
      // 唯一能表示「这片有人知道」的外部信号就是豆瓣有没有条目。所以按
      // 「豆瓣命中 > 只有源站封面 > 都没图」分组，**组内保持入库时间序**。
      final order = List<int>.generate(head.length, (i) => i)
        ..sort((a, b) {
          int rank(Map<String, dynamic> m) {
            final c = '${m['cover'] ?? ''}';
            if (c.contains('doubanio')) return 0;
            if (c.isNotEmpty) return 1;
            return 2;
          }

          final d = rank(head[a]) - rank(head[b]);
          return d != 0 ? d : a - b;
        });
      final sorted = <Map<String, dynamic>>[for (final i in order) head[i]];
      for (var k = 0; k < sorted.length; k++) {
        raw[k] = sorted[k];
      }
    }

    if (kCmsLeanFirstPaint) {
      await Future.wait(<Future<void>>[
        for (var i = 0; i < pages.length; i++) fillOne(i),
      ]);
    } else {
      for (var i = 0; i < pages.length; i++) {
        await fillOne(i);
      }
    }

    // 推荐页：3 个板块 + 轮播
    //
    // 2026-11-28（对齐包1）：后端 `build_home` 的推荐页只有剧集/电影/动漫
    // **三个**板块（实测 sections 长度 3、各 10 条），综艺只作为分类 tab 存在。
    // 我们原来多塞了一个「综艺精选」，首屏比包1 长一截。
    final recSections = <Map<String, dynamic>>[];
    for (var i = 0; i < cats.length; i++) {
      if (cats[i].$1 == '综艺') continue;
      final items = itemsOf(i);
      if (items.isEmpty) continue;
      recSections.add(<String, dynamic>{
        'sectionName': cats[i].$4,
        'cardStyle': 4,
        'maxRow': 2,
        'tagId': cats[i].$2.first,
        'typeId': cats[i].$3,
        'moreText': '查看全部 ›',
        'showArrow': 1,
        // 板块只展示 10 条（与包1 一致）；池子里多取的几条留给 banner 用。
        'items': items.length > 10 ? items.take(10).toList() : items,
      });
    }
    final carousels = <Map<String, dynamic>>[];
    // 2026-11-28（对齐包1）：后端推荐页 carousels 实测 **10 张**，且是
    // 「三个板块前几条混着排」，不是单一板块。原来按封面质量重排只取 5 张，
    // 数量少一半、内容也完全是另一批。
    // 2026-11-28（龙哥）：banner **只放国内最新剧集**。
    // 之前是三个板块轮流混排，电影/动漫的海报混在首屏，跟包1 的观感不一致。
    // 现在只用第 0 个板块（剧集，源站 id 13 国产剧 + 港台日韩），按上线时间取前 12。
    // 只要**有封面**的：没有封面的卡在 banner 上就是一块灰白，
    // 比少几张更难看（实测第 2、3 张全白）。过滤不改变「最新」语义，只是跳过没图的。
    final pool = <Map<String, dynamic>>[];
    for (final it in itemsOf(0)) {
      if (it is Map<String, dynamic> && '${it['cover'] ?? ''}'.trim().isNotEmpty) {
        pool.add(it);
      }
    }
    // 补够 12 张（龙哥 2026-11-28：过滤后只剩 10 张，banner 少 2 张）。
    // 剧集板块只有 10 条，再拉第 2 页补进来；还是不够就保持现状，不硬凑。
    if (pool.length < 12) {
      try {
        final more = await CmsSource.list(13, 2, cls: '', area: '', year: '');
        final extra = ((more['items'] as List?) ?? const <dynamic>[])
            .whereType<Map<String, dynamic>>()
            .where((m) => '${m['cover'] ?? ''}'.trim().isNotEmpty)
            .toList();
        if (extra.isNotEmpty) await CmsSource.enrich(extra.take(12).toList());
        for (final m in extra) {
          if (pool.length >= 12) break;
          final nm = '${m['name'] ?? ''}';
          if (pool.any((e) => '${e['name'] ?? ''}' == nm)) continue;
          final t = '${m['area'] ?? ''}${m['clazz'] ?? ''}';
          const marks = <String>['内地', '大陆', '国产', '中国'];
          if (!marks.any(t.contains)) continue;
          pool.add(m);
        }
      } catch (_) {}
    }
    for (final it in pool.take(12)) {
      final gid = '${it['id'] ?? ''}';
      carousels.add(<String, dynamic>{
        'id': int.tryParse(gid) ?? 0,
        'title': '${it['name'] ?? ''}',
        'cover': '${it['cover'] ?? ''}',
        'poster': '${it['cover'] ?? ''}',
        'link': '/navigate/video?id=$gid',
        'themeColor': '',
      });
    }

    final out = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 100,
        'name': '推荐🔥',
        'typeId': 0, // 0 = 推荐页（渐变带 + 轮播），千万别写成 1~4
        'carousels': carousels,
        'sections': recSections,
      },
    ];
    for (var i = 0; i < cats.length; i++) {
      // 2026-11-28（界面一致化）：原来这里把「综艺」跳过，理由是照河豚 1.0.32
      // 只放 4 个 tab。但包1 真实下发的 cate.list 有 7 档（推荐/短剧/剧集/电影/
      // 动漫/综艺/海外剧），本机实测包1 首页是「推荐🔥 短剧🔥 剧集 电影 动漫 综艺」。
      // 采集源能填的只有 4 个分类，所以不再人为丢「综艺」—— 用户能看到的
      // 分类就要有入口，缺内容是另一回事（空板块会自动隐藏）。
      final items = itemsOf(i);
      out.add(<String, dynamic>{
        'id': cats[i].$2.first,
        'name': cats[i].$1,
        'typeId': cats[i].$3,
        'carousels': const <dynamic>[],
        'sections': items.isEmpty
            ? const <dynamic>[]
            : <dynamic>[
                <String, dynamic>{
                  'sectionName': '最新更新',
                  'cardStyle': 4,
                  'maxRow': 2,
                  'tagId': cats[i].$2.first,
                  'typeId': cats[i].$3,
                  'moreText': '',
                  'showArrow': 0,
                  'items': items,
                },
              ],
      });
    }
    trace('cms.cate.list',
        'tabs=${out.length} carousels=${carousels.length} '
        'lean=${kCmsLeanFirstPaint ? 1 : 0} ${sw.elapsedMilliseconds}ms');
    return out;
  }

  static Future<dynamic> _cmsSearch(String kw) async {
    final list = await CmsSource.search(kw);
    return list.map(CmsSource.stripInternal).toList();
  }

  static Future<dynamic> _cmsDetail(String gid) async {
    // 豆瓣榜单点进来的：拿片名回采集站搜，用搜到的第一条播放。
    final n = int.tryParse(gid) ?? 0;
    if (n >= _dbIdBase) {
      final title = _dbTitles[n] ?? '';
      if (title.isNotEmpty) {
        final list = await CmsSource.search(title);
        if (list.isNotEmpty) {
          final real = '${list.first['id']}';
          final d = await CmsSource.detail(real);
          if (d != null) return CmsSource.stripInternal(await _dbDeep(d));
        }
      }
      return null;
    }
    final d = await CmsSource.detail(gid);
    if (d != null) return CmsSource.stripInternal(await _dbDeep(d));
    // 解不成采集源 id（红果的 19 位 id）→ 回落内置目录，首页点进去不至于空白。
    return _detail(gid);
  }

  /// 豆瓣没补上封面的卡片，用采集站自己的图兜底。
  ///
  /// `ac=list` 不回 `vod_pic`，所以列表页的封面只有豆瓣一条路 —— 索引覆盖
  /// 55%，剩下 45%（尤其电影板块的冷门片）就是灰块。这里把还空着的 id 收起来
  /// 发一次 `ac=detail&ids=`，1 个请求换回全部源站封面。
  static Future<void> _coverBackfill(List<Map<String, dynamic>> head) async {
    final need = <int>[
      for (final m in head)
        if ('${m['cover'] ?? ''}'.isEmpty && m['id'] is int) m['id'] as int,
    ];
    if (need.isEmpty) return;
    try {
      final extra = await CmsSource.cardsByIds(need);
      var n = 0;
      for (final m in head) {
        final e = extra[m['id']];
        if (e == null) continue;
        if ('${m['cover'] ?? ''}'.isEmpty && '${e['cover'] ?? ''}'.isNotEmpty) {
          m['cover'] = e['cover'];
          n++;
        }
        if ('${m['brief'] ?? ''}'.isEmpty) m['brief'] = e['brief'];
        if ('${m['actor'] ?? ''}'.isEmpty) m['actor'] = e['actor'];
        if ('${m['director'] ?? ''}'.isEmpty) m['director'] = e['director'];
        // 年份 / 地区 / 题材：`ac=list` 不回这些，但排行榜第二行要显示
        // 「2026/已完结/国产剧」（河豚就是这个格式）。顺手一起补上。
        final y = (e['year'] as num?)?.toInt() ?? 0;
        if ((m['year'] as num? ?? 0) == 0 && y > 0) m['year'] = y;
        if ('${m['area'] ?? ''}'.isEmpty) m['area'] = e['area'];
        final genres = <String>[
          if ('${m['clazz'] ?? ''}'.isNotEmpty) '${m['clazz']}',
          if (y > 0) '$y',
        ];
        if (genres.isNotEmpty && (m['tags'] as List?)?.isEmpty != false) {
          m['tags'] = genres;
        }
      }
      trace('cms.cover.backfill', 'need=${need.length} got=$n');
    } catch (e) {
      trace('cms.cover.backfill.err', '$e');
    }
  }

  /// 详情页的豆瓣补全：一条一条查，走 `deep` 才有简介 / 演员。
  ///
  /// 列表页为了不被豆瓣 403 只做搜索层（海报 / 年份 / 评分），简介留到进
  /// 详情页再拉 —— 一次只有一个条目，配额和冷却都吃得消。
  static Future<Map<String, dynamic>> _dbDeep(Map<String, dynamic> d) async {
    try {
      final one = <Map<String, dynamic>>[d];
      await CmsSource.enrich(one, deep: true);
      return one.first;
    } catch (_) {
      return d;
    }
  }

  /// 豆瓣榜单 id 偏移：`tagId = _dbRankBase + 豆瓣 type`。
  static const int _dbRankBase = 2000;

  /// 豆瓣条目在项目里的 id 偏移（详情页要能认出来，再回采集站搜片名）。
  static const int _dbIdBase = 900000000;

  static final Map<int, String> _dbTitles = <int, String>{};

  /// 采集站分类热榜（2026-11-28 鸭主②）。
  ///
  /// 原来走豆瓣 `j/chart/top_list` —— 那是**豆瓣高分榜**，一屏全是
  /// 《肖申克的救赎》《霸王别姬》《泰坦尼克号》这种二三十年前的老片
  /// （鸭主原话「展示的还是旧的剧集」）。河豚的榜单写的是「根据实时热度整理」，
  /// 所以这里改成**采集站各分类的最新入库**：源站 `ac=list` 默认就是
  /// `vod_time desc`，按时间取前 30 就是当天/本周新上的。
  ///
  /// 界面样式不动（海报 + 片名 + 年份/集数/类型 + 3 行简介 + 演员），
  /// 简介走采集站自己的 `vod_blurb`（`ac=detail` 自带，比豆瓣快且不会 403）。
  static const int _cmsRankBase = 3000;

  static Future<dynamic> _cmsHotRank(int tagId) async {
    final type = tagId - _cmsRankBase;
    final sw = Stopwatch()..start();
    // 2026-12-18：电影热榜（3011）原来只拉叶子 11（剧情片），现在合并
    // 6..12 全部电影子类（动作/喜剧/爱情/科幻/恐怖/剧情/战争），才是完整电影榜。
    final List<int> types = type == 11
        ? const <int>[6, 7, 8, 9, 10, 11, 12]
        : <int>[type];
    final rs = await Future.wait(<Future<Map<String, dynamic>>>[
      if (types.length == 1) ...<Future<Map<String, dynamic>>>[
        CmsSource.list(type, 1),
        CmsSource.list(type, 2),
      ] else
        for (final t in types) CmsSource.list(t, 1),
    ]);
    final merged = <Map<String, dynamic>>[];
    final seenHot = <String>{};
    for (final r in rs) {
      final its = r['items'];
      if (its is List) {
        for (final it in its) {
          if (it is Map<String, dynamic>) {
            final nm = '${it['name'] ?? ''}'
                .replaceAll(RegExp(r'[\s·:：\-—_]'), '')
                .toLowerCase();
            if (nm.isEmpty || seenHot.add(nm)) merged.add(it);
          }
        }
      }
    }
    merged.sort((a, b) => '${b['_t'] ?? ''}'.compareTo('${a['_t'] ?? ''}'));
    final head = merged.take(30).toList();
    if (head.isEmpty) {
      return <String, dynamic>{
        'sections': const <dynamic>[],
        'hasMore': false,
        'typeId': tagId,
        'page': 1,
      };
    }
    // 列表接口没有封面/简介 → 批量补一次；豆瓣有官方竖版海报的再覆盖。
    await _coverBackfill(head);
    await CmsSource.enrich(head);

    final out = <Map<String, dynamic>>[
      for (final m in head)
        <String, dynamic>{
          'id': m['id'],
          'name': m['name'],
          'cover': m['cover'] ?? '',
          'brief': m['brief'] ?? '',
          'remark': m['remark'] ?? '',
          'year': m['year'] ?? 0,
          'area': m['area'] ?? '',
          'actor': m['actor'] ?? '',
          'director': m['director'] ?? '',
          'stars': m['stars'] ?? 0,
          'clazz': m['clazz'] ?? '',
          'cate': m['cate'] ?? '',
          'ctype': m['ctype'] ?? '',
          'heat': '',
          'heatNum': 0,
          'like': 0,
          'badge': '',
          'tags': m['tags'] ?? const <String>[],
          'season': '',
          'vertical': false,
          'hg': 0,
          'recFrom': 0,
        },
    ];
    trace('cms.hotrank',
        'type=$type n=${out.length} ${sw.elapsedMilliseconds}ms');
    return <String, dynamic>{
      'sections': <dynamic>[
        <String, dynamic>{
          'sectionName': '',
          'tagId': tagId,
          'typeId': tagId,
          'cardStyle': 4,
          'maxRow': 3,
          'items': out,
        },
      ],
      'hasMore': false,
      'typeId': tagId,
      'page': 1,
    };
  }

  /// 豆瓣分类榜 → 项目卡片形状。
  static Future<dynamic> _cmsDbRank(int tagId) async {
    final type = '${tagId - _dbRankBase}';
    final raw = await DoubanClient.chart(type, limit: 30);

    // 榜单接口（`j/chart/top_list`）只有片名/封面/评分，**没有简介** ——
    // 排行榜卡片右侧那片空白就是这么来的（2026-11-28 鸭主③：要 5 个卡片 + 简介）。
    // 前 12 条（够滚两屏）并发补一次详情，`/rexxar/.../detail` 不限流，3 并发约 1.5s。
    final items = List<DoubanItem>.from(raw);
    var cursor = 0;
    Future<void> worker() async {
      while (true) {
        final i = cursor++;
        if (i >= items.length || i >= 12) return;
        try {
          items[i] = await DoubanClient.detail(items[i]) ?? items[i];
        } catch (_) {}
      }
    }

    if (items.length > 1) {
      await Future.wait(<Future<void>>[worker(), worker(), worker()]);
    }
    trace('cms.dbrank.detail',
        'type=$type filled=${items.where((e) => e.intro.isNotEmpty).length}');

    final out = <Map<String, dynamic>>[];
    for (final it in items) {
      final id = _dbIdBase + (int.tryParse(it.id) ?? 0);
      if (id == _dbIdBase) continue;
      _dbTitles[id] = it.title;
      out.add(<String, dynamic>{
        'id': id,
        'name': it.title,
        'cover': it.poster,
        'brief': it.intro,
        'remark': it.rate > 0 ? '豆瓣 ${it.rate.toStringAsFixed(1)}' : '',
        'year': it.year,
        'area': it.country,
        'actor': it.actors.join(' '),
        'director': it.director,
        'stars': it.rate,
        'clazz': it.genres.isEmpty ? '' : it.genres.first,
        'cate': '电影',
        'ctype': '电影',
        'heat': '',
        'heatNum': 0,
        'like': 0,
        'badge': '',
        'tags': <String>[
          ...it.genres,
          if (it.rate > 0) '豆瓣 ${it.rate.toStringAsFixed(1)}',
        ],
        'season': '',
        'vertical': false,
        'hg': 0,
        'recFrom': 0,
      });
    }
    trace('cms.dbrank', 'type=$type n=${out.length}');
    return <String, dynamic>{
      'sections': out.isEmpty
          ? const <dynamic>[]
          : <dynamic>[
              <String, dynamic>{
                'sectionName': '',
                'tagId': tagId,
                'typeId': tagId,
                'cardStyle': 4,
                'maxRow': 3,
                'items': out,
              },
            ],
      'hasMore': false,
      'typeId': tagId,
      'page': 1,
    };
  }

  /// 空态热搜：国产剧最新 10 部（带封面，能直接点进去）。
  static Future<dynamic> _cmsHot() async {
    try {
      final r = await CmsSource.list(13, 1);
      final items = (r['items'] as List?) ?? const <dynamic>[];
      final head = items.take(10).whereType<Map<String, dynamic>>().toList();
      await CmsSource.enrich(head);
      return head.map(CmsSource.stripInternal).toList();
    } catch (_) {
      return <dynamic>[];
    }
  }

  /// 输入联想：拿采集站搜索结果里的片名去重后前 8 条。
  ///
  /// 采集站没有专门的 suggest 接口，用它自己的搜索做一次（有 5 秒缓存，
  /// 打字过程不会每次都打网络 —— `CmsSource.search` 内部带缓存）。
  static Future<dynamic> _cmsSuggest(String kw) async {
    final k = kw.trim();
    if (k.isEmpty) return <dynamic>[];
    try {
      final list = await CmsSource.search(k);
      final out = <String>[];
      for (final m in list) {
        final n = '${m['name'] ?? ''}'.trim();
        if (n.isEmpty || out.contains(n)) continue;
        out.add(n);
        if (out.length >= 8) break;
      }
      return out;
    } catch (_) {
      return <dynamic>[];
    }
  }

  /// 分类页筛选行。选项与后端 `build_filters` 保持一致（同一批中文类目名，
  /// 采集站的 `class/area/year` 参数就认这些词），这样切源前后筛选条长得一样。
  static Map<String, dynamic> _cmsFilters(String cate) {
    const dramaCls = <String>[
      '古装', '战争', '青春', '偶像', '喜剧', '家庭', '犯罪', '动作',
      '奇幻', '剧情', '历史', '经典', '乡村', '情景', '商战', '网剧', '其他',
    ];
    const movieCls = <String>[
      '动作', '喜剧', '爱情', '科幻', '恐怖', '剧情', '战争', '犯罪',
      '动画', '奇幻', '冒险', '悬疑', '惊悚', '纪录片', '其他',
    ];
    const varietyCls = <String>[
      '真人秀', '选秀', '情感', '访谈', '播报', '搞笑', '游戏', '晚会', '其他',
    ];
    const animeCls = <String>[
      '国产动漫', '日韩动漫', '欧美动漫', '港台动漫', '其他',
    ];
    const areas = <String>[
      '内地', '韩国', '香港', '台湾', '日本', '美国', '泰国', '英国', '新加坡', '其他',
    ];
    const years = <String>[
      '2026', '2025', '2024', '2023', '2022', '2021',
      '2020', '2019', '2018', '2017',
    ];
    List<String> cls;
    switch (cate) {
      case '1':
        cls = movieCls;
        break;
      case '3':
        cls = varietyCls;
        break;
      case '4':
        cls = animeCls;
        break;
      default:
        cls = dramaCls;
    }
    return <String, dynamic>{
      'cate': int.tryParse(cate) ?? 2,
      'rows': <dynamic>[
        <String, dynamic>{
          'key': 'vodOrderBy',
          'label': '排序',
          'options': const <String>['最新', '最热', '好评'],
        },
        <String, dynamic>{'key': 'vodClass', 'label': '类型', 'options': cls},
        <String, dynamic>{'key': 'vodArea', 'label': '地区', 'options': areas},
        <String, dynamic>{'key': 'vodYear', 'label': '年份', 'options': years},
      ],
    };
  }

  static Future<dynamic> _cmsList(Map<String, String> q) async {
    // 采集站要用**叶子分类**：父类（t=1/2/3/4）直属内容只有几条。
    //   国产剧 13 / 剧情片 11 / 大陆综艺 25 / 国产动漫 29
    // 首页三个 tab（101 漫剧 / 102 真人剧 / 103 AI剧）映射到最接近的叶子。
    final id = int.tryParse(q['id'] ?? '') ?? 101;
    final page = int.tryParse(q['page'] ?? '1') ?? 1;
    // 采集站热榜（剧场页，2026-11-28 起默认走这条）
    if (id >= _cmsRankBase && id < _cmsRankBase + 100) {
      return _cmsHotRank(id);
    }
    // 豆瓣榜单（保留，旧 tagId 还能打）
    if (id >= _dbRankBase && id < _dbRankBase + 100) {
      return _cmsDbRank(id);
    }
    // 2026-12-18 修「影视源电影分类展示成剧集」：首页「电影」分类 tab 的
    // tagId 是电影叶子数组第一个（6），原来不在下面映射表里 → ?? 13 掉到
    // 国产剧。这里 6..12 合并全部电影子类，才是电影分类。
    if (id >= 6 && id <= 12) {
      return _cmsMultiLeafList(const <int>[6, 7, 8, 9, 10, 11, 12], q, page, id);
    }
    final type = <int, int>{
      // 2026-11-28（龙哥）：排行榜的四个 tab 改成走采集站，**最新权重最高**。
      // 3011 电影热榜 / 3013 剧集热榜 / 3025 综艺热榜 / 3029 动漫热榜
      3011: 11, 3013: 13, 3025: 25, 3029: 29,
      13: 13, 11: 11, 25: 25, 29: 29,
      101: 13, // 漫剧 → 国产剧（采集站没有"漫剧"这个叶子）
      102: 11, // 真人剧 → 剧情片
      103: 29, // AI剧 → 国产动漫
    }[id] ?? 13;
    // 分类页筛选（2026-11-28）：键名与后端 `/api/j/filters` 一致
    // （vodClass / vodArea / vodYear / vodOrderBy），直接转给采集站。
    final r = await CmsSource.list(
      type,
      page,
      cls: q['vodClass'] ?? '',
      area: q['vodArea'] ?? '',
      year: q['vodYear'] ?? '',
      order: q['vodOrderBy'] ?? '',
    );
    final items = (r['items'] as List?) ?? const <dynamic>[];
    if (items.isNotEmpty) {
      final head = items.take(8).whereType<Map<String, dynamic>>().toList();
      if (head.isNotEmpty) {
        await CmsSource.enrich(head);
        await _coverBackfill(head);
        for (var k = 0; k < head.length; k++) {
          items[k] = head[k];
        }
      }
    }
    return <String, dynamic>{
      'sections': items.isEmpty
          ? const <dynamic>[]
          : <dynamic>[
              <String, dynamic>{
                'sectionName': page == 1 ? '最新更新' : '',
                'tagId': id,
                'typeId': id,
                'cardStyle': 4,
                'maxRow': 2,
                'items': items,
              },
            ],
      'hasMore': (r['total'] as int? ?? 0) > page * 20,
      'typeId': id,
      'page': page,
    };
  }

  /// 多个采集站叶子分类合并成一个列表（2026-12-18：电影分类页用）。
  ///
  /// 每个叶子各自翻同一页 → 按入库时间倒序合并去重 → 前 8 条补封面/简介。
  static Future<dynamic> _cmsMultiLeafList(
    List<int> types,
    Map<String, String> q,
    int page,
    int sectionTagId,
  ) async {
    final rs = await Future.wait(types.map((t) => CmsSource.list(
          t,
          page,
          cls: q['vodClass'] ?? '',
          area: q['vodArea'] ?? '',
          year: q['vodYear'] ?? '',
          order: q['vodOrderBy'] ?? '',
        )));
    final merged = <Map<String, dynamic>>[];
    final seen = <String>{};
    var total = 0;
    for (final r in rs) {
      total += (r['total'] as int? ?? 0);
      final its = r['items'];
      if (its is! List) continue;
      for (final it in its) {
        if (it is! Map<String, dynamic>) continue;
        final nm = '${it['name'] ?? ''}'
            .replaceAll(RegExp(r'[\s·:：\-—_]'), '')
            .toLowerCase();
        if (nm.isEmpty || seen.add(nm)) merged.add(it);
      }
    }
    merged.sort((a, b) => '${b['_t'] ?? ''}'.compareTo('${a['_t'] ?? ''}'));
    final items = <dynamic>[...merged];
    if (items.isNotEmpty) {
      final head = items.take(8).whereType<Map<String, dynamic>>().toList();
      if (head.isNotEmpty) {
        await CmsSource.enrich(head);
        await _coverBackfill(head);
        for (var k = 0; k < head.length; k++) {
          items[k] = head[k];
        }
      }
    }
    return <String, dynamic>{
      'sections': items.isEmpty
          ? const <dynamic>[]
          : <dynamic>[
              <String, dynamic>{
                'sectionName': page == 1 ? '最新更新' : '',
                'tagId': sectionTagId,
                'typeId': sectionTagId,
                'cardStyle': 4,
                'maxRow': 2,
                'items': items,
              },
            ],
      'hasMore': total > page * 20,
      'typeId': sectionTagId,
      'page': page,
    };
  }

  /// `/api/j/search` → `List<VodCard>`
  ///
  /// 2026-11-28 起**在线优先**（用户拍板：默认开、只做红果、设备档案共用）：
  ///   ① 有匿名设备 → 打上游 `search/tab/v`，能搜到全站（含当天新上线的）；
  ///   ② 上游不可用 / 超时 / 空结果 → 回落内置目录的标题匹配（离线也能搜）。
  ///
  /// 为什么之前搜不到：这里原来只有第 ② 步，内置目录 6275 部，目录外的剧
  /// 一律搜不出来。上游通道其实一直活着（2026-11-28 实测）。
  static Future<dynamic> _search(String kw) async {
    await warmup();
    final sw = Stopwatch()..start();
    final k = _norm(kw);
    if (k.isEmpty) return <dynamic>[];
    if (onlineSearch) {
      // 用归一化后的词（去空白/标点）打上游：用户输入「总裁！」也能搜到。
      final online = await _searchOnline(k);
      if (online != null && online.isNotEmpty) {
        trace('local.search.online',
            'kw=$kw hit=${online.length} ${sw.elapsedMilliseconds}ms');
        return _mergePrioritySearch(k, online);
      }
    }
    final out = <Map<String, dynamic>>[];
    for (final it in _items) {
      if (_matchesKeyword(it, k)) {
        out.add(_card(it));
        if (out.length >= 60) break;
      }
    }
    trace('local.search.local',
        'kw=$kw hit=${out.length} ${sw.elapsedMilliseconds}ms');
    return out;
  }

  /// 在线搜索开关。false = 完全退回「只搜内置目录」（回滚用）。
  static bool onlineSearch = true;

  static bool _matchesKeyword(Map<String, dynamic> item, String keyword) =>
      <String>[
        '${item['title'] ?? ''}',
        ...((item['aliases'] as List?) ?? const []).map((alias) => '$alias'),
      ].any((title) => _norm(title).contains(keyword));

  static List<Map<String, dynamic>> _mergePrioritySearch(
      String keyword, List<Map<String, dynamic>> online) {
    final result = <Map<String, dynamic>>[];
    final seen = <String>{};
    for (final item in _items.where((item) =>
        item['priority'] == true && _matchesKeyword(item, keyword)).take(60)) {
      final card = _card(item);
      if (seen.add('${card['id']}')) result.add(card);
    }
    for (final card in online) {
      if (seen.add('${card['id']}')) result.add(card);
    }
    return result;
  }

  /// 批量详情的进程内缓存（同一部剧只问一次，10 分钟）。
  static final Map<String, Map<String, dynamic>> _detailCache =
      <String, Map<String, dynamic>>{};
  static DateTime? _detailAt;

  /// 批量补简介/标签。返回 `{sid: {brief, tags}}`；拿不到就空 map，不抛。
  static Future<Map<String, dynamic>> _batchDetails(String idsParam) async {
    await warmup();
    final ids = idsParam
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (ids.isEmpty) return <String, dynamic>{};
    final at = _detailAt;
    if (at != null && DateTime.now().difference(at) > const Duration(minutes: 10)) {
      _detailCache.clear();
    }
    final miss = <String>[];
    for (final id in ids) {
      final item = _byId[id];
      if (item != null && '${_meta[id]?['b'] ?? ''}'.isNotEmpty) {
        final card = _card(item);
        _detailCache[id] = <String, dynamic>{
          ...card,
          'actors': '${card['actor']}'.split(' / ').where((actor) => actor.isNotEmpty).toList(),
        };
      }
      if (!_detailCache.containsKey(id)) miss.add(id);
    }
    if (miss.isNotEmpty) {
      try {
        final dev = await _device();
        if (dev != null) {
          final ou = await _openudid();
          final got = await HgSearchClient.details(
            miss,
            deviceId: dev.deviceId,
            iid: dev.iid,
            cdid: dev.cdid,
            openudid: ou,
          );
          got.forEach((sid, d) {
            final ep = (d['ep'] as num?)?.toInt() ?? 0;
            _detailCache[sid] = <String, dynamic>{
              'brief': d['brief'] ?? '',
              'tags': d['tags'] ?? const <String>[],
              'actors': d['actors'] ?? const <String>[],
              'title': d['title'] ?? '',
              'cover': d['cover'] ?? '',
              'ep': ep,
              'remark': ep > 0 ? '全$ep集' : '',
            };
            // 顺手把集数/封面补进「目录外剧」缓存，详情页更完整。
            final e = _extra[sid];
            if (e != null) {
              if ('${e['ep']}' == '0' && ep > 0) {
                e['ep'] = ep;
              }
              if ('${e['cover'] ?? ''}'.isEmpty &&
                  '${d['cover'] ?? ''}'.isNotEmpty) {
                e['cover'] = d['cover'];
              }
              if ('${e['title'] ?? ''}'.isEmpty &&
                  '${d['title'] ?? ''}'.isNotEmpty) {
                e['title'] = d['title'];
              }
              // 详情页也要用简介/标签，顺手存一份（否则点进去简介是空的）。
              if ('${d['brief'] ?? ''}'.isNotEmpty) e['brief'] = d['brief'];
              if ((d['tags'] as List?)?.isNotEmpty == true) e['tags'] = d['tags'];
            }
          });
          _detailAt = DateTime.now();
          trace('local.detail.batch',
              'ask=${miss.length} got=${got.length}');
        } else {
          trace('local.detail.nodev', 'ask=${miss.length}');
        }
      } catch (e) {
        trace('local.detail.batch.err', '$e');
      }
    }
    final out = <String, dynamic>{};
    for (final id in ids) {
      final hit = _detailCache[id];
      if (hit != null) out[id] = hit;
    }
    return out;
  }

  /// 联想词。在线不可用时给空（页面就不显示那一块）。
  static Future<List<String>> _suggest(String kw) async {
    final k = kw.trim();
    if (k.isEmpty) return const <String>[];
    try {
      final dev = await _device();
      if (dev == null) return const <String>[];
      final ou = await _openudid();
      final out = await HgSearchClient.suggest(
        k,
        deviceId: dev.deviceId,
        iid: dev.iid,
        cdid: dev.cdid,
        openudid: ou,
      );
      trace('local.suggest', 'kw=$k n=${out.length}');
      return out;
    } catch (e) {
      trace('local.suggest.err', '$e');
      return const <String>[];
    }
  }

  /// 热搜卡片（带 10 分钟缓存）。
  static List<Map<String, dynamic>> _hotCache = const <Map<String, dynamic>>[];
  static DateTime? _hotAt;
  static Future<Map<String, dynamic>>? _hotBusy;

  static Future<List<Map<String, dynamic>>> _hotCards() {
    final at = _hotAt;
    if (_hotCache.isNotEmpty &&
        at != null &&
        DateTime.now().difference(at) < const Duration(minutes: 10)) {
      return Future<List<Map<String, dynamic>>>.value(_hotCache);
    }
    final busy = _hotBusy;
    if (busy != null) {
      return busy.then((r) => (r['items'] as List).cast<Map<String, dynamic>>());
    }
    final f = _hotOnce();
    _hotBusy = f;
    return f.then((r) => (r['items'] as List).cast<Map<String, dynamic>>());
  }

  static Future<Map<String, dynamic>> _hotOnce() async {
    try {
      final dev = await _device();
      if (dev == null) return <String, dynamic>{'items': <Map<String, dynamic>>[]};
      final ou = await _openudid();
      final list = await HgSearchClient.hot(
        deviceId: dev.deviceId,
        iid: dev.iid,
        cdid: dev.cdid,
        openudid: ou,
      );
      if (list.isNotEmpty) {
        _hotCache = list;
        _hotAt = DateTime.now();
        _rememberExtra(list);
      }
      trace('local.hot', 'n=${list.length}');
      return <String, dynamic>{'items': list};
    } catch (e) {
      trace('local.hot.err', '$e');
      return <String, dynamic>{'items': <Map<String, dynamic>>[]};
    } finally {
      _hotBusy = null;
    }
  }

  /// 首屏结果缓存（同词 5 分钟内直接给，弱网/回退时少等一次）。
  static final Map<String, _SearchCache> _searchCache =
      <String, _SearchCache>{};
  static const Duration _searchTtl = Duration(minutes: 5);

  /// 分页搜索：`{items, hasMore, next}`。
  ///
  /// 设计取舍（弱网）：首屏只打**一页**（约 1.4s），比一次拉两页（3.2s）快一半；
  /// 剩余结果由页面滚动时按 next 继续要。失败时首屏回落本地匹配，
  /// 并明确告诉上层「没有更多」。
  /// 搜索归一化（T139 M1 回归项）：带标点 / 不带标点必须落到同一个 k。
  /// 实现见 [normalizeSearchKeyword]；`_norm` 保留给内部调用。
  static String normKeyword(String raw) => normalizeSearchKeyword(raw);

  static Future<Map<String, dynamic>> _searchPaged(String kw, int offset) async {
    await warmup();
    final k = _norm(kw);
    if (k.isEmpty) {
      return <String, dynamic>{
        'items': <Map<String, dynamic>>[],
        'hasMore': false,
        'next': 0,
      };
    }
    if (offset == 0) {
      // T139 M1：缓存键也用归一化后的 k（带标点 / 不带标点共享同一份，
      // 不再各打一次上游）。
      final hit = _searchCache[k];
      if (hit != null && DateTime.now().difference(hit.at) < _searchTtl) {
        trace('local.search.cache', 'kw=$kw n=${hit.items.length}');
        return <String, dynamic>{
          'items': hit.items,
          'hasMore': hit.hasMore,
          'next': hit.next,
        };
      }
    }
    if (onlineSearch) {
      try {
        final dev = await _device();
        if (dev != null) {
          final ou = await _openudid();
          // A：search/tab/v；B：名称索引（suggest，T138 字段口径）。
          // 两者并发，B 失败 / 超时不影响 A（首屏不被名称索引拖死）。
          final pageF = HgSearchClient.search(
            k,
            deviceId: dev.deviceId,
            iid: dev.iid,
            cdid: dev.cdid,
            openudid: ou,
            count: 20,
            offset: offset,
            maxPages: 1,
          );
          final idxF = offset == 0
              ? HgSearchClient.nameIndex(
                  k,
                  deviceId: dev.deviceId,
                  iid: dev.iid,
                  cdid: dev.cdid,
                  openudid: ou,
                  timeout: const Duration(milliseconds: 1500),
                ).timeout(const Duration(milliseconds: 1600), onTimeout: () {
                  trace('local.nameindex.timeout', 'kw=$k');
                  return const <Map<String, dynamic>>[];
                })
              : Future<List<Map<String, dynamic>>>.value(
                  const <Map<String, dynamic>>[]);
          final page = await pageF;
          final idx = await idxF;
          if (page != null && (page.items.isNotEmpty || idx.isNotEmpty)) {
            var combined = offset == 0
                ? <Map<String, dynamic>>[...page.items, ...idx]
                : page.items;
            var hasMore = page.hasMore;
            var next = page.nextOffset;
            // 2026-12-28：搜到系列中的任一季 → 用红果「系列剧行」把整系列
            // 补齐（实时跟官方，30 分钟缓存；0 集预约态带 reserved 标记）。
            if (offset == 0) {
              final ex = await _withSeriesSeasons(k, combined);
              if (ex != null) {
                combined = ex;
                // 系列接口已经给全所有季 → 不再翻页（否则翻出来的都是
                // 搜索接口的其它短剧，滚到底会混进列表）。
                hasMore = false;
                next = 0;
              }
            }
            _rememberExtra(combined);
            final items = offset == 0
                ? orderBySeasonForQuery(_mergePrioritySearch(k, combined), k)
                : combined;
            if (offset == 0) {
              _searchCache[k] = _SearchCache(items, hasMore, next, DateTime.now());
              // 2026-12-28：M4「联想补季」停用 —— 已有官方系列剧行接口
              // （_withSeriesSeasons），它还能把「期」组误判成缺 1~31 季、
              // 白打最多 10 次联想请求（手机上还 1.5s 超时）。代码保留备查。
              // _scheduleSeasonFill(k, items);
            }
            trace('local.search.paged',
                'kw=$k off=$offset n=${page.items.length} idx=${idx.length} more=$hasMore');
            return <String, dynamic>{
              'items': items,
              'hasMore': hasMore,
              'next': next,
            };
          }
        }
      } catch (e) {
        trace('local.search.paged.err', '$e');
      }
    }
    if (offset > 0) {
      return <String, dynamic>{
        'items': <Map<String, dynamic>>[],
        'hasMore': false,
        'next': 0,
      };
    }
    // 在线不可用 → 首屏回落内置目录
    final out = <Map<String, dynamic>>[];
    for (final it in _items) {
      if (_matchesKeyword(it, k)) {
        out.add(_card(it));
        if (out.length >= 60) break;
      }
    }
    trace('local.search.paged.local', 'kw=$k n=${out.length}');
    return <String, dynamic>{
      'items': out,
      'hasMore': false,
      'next': 0,
      // 明确告诉页面「这是本地兜底结果」，UI 才能提示用户网络不佳。
      'degraded': true,
    };
  }

  // ───────────────── 分季补齐（T139 M4）─────────────────

  /// 2026-12-28：搜索命中的任一季 → 调红果「系列剧行」补齐整个系列。
  ///
  /// 官方上一新季，系列行接口就多一条（[HgSearchClient.seasonsTtl] 30 分钟
  /// 缓存），所以搜「烛九阴」这种只带半季的关键词也能出全 1~11 季，
  /// 不依赖内置目录更新。返回 null = 没触发/失败（调用方保留原结果、照常翻页）。
  static Future<List<Map<String, dynamic>>?> _withSeriesSeasons(
      String kw, List<Map<String, dynamic>> cards) async {
    try {
      // 种子：标题带季号、且 base 与搜索词有包含关系的卡。
      // 不能只拿“第一条带季号的”——实测搜「烬九州」时结果里先冒出
      // 「持械入宋：第一季」，会把别人的整系列拉进来。
      // 同类有多个候选时取季号最大的：实测《烬九州》官方有两个并行系列组，
      // 「季」组只到 38 季，「期」组（官网后期把季写成「第N期」）到 42 期；
      // 取最新那一季当种子才会拿到官方最新的 42 条。
      final qBase = parseSeasonTitle(kw).base;
      Map<String, dynamic>? seed;
      var seedSeason = -1;
      for (final c in cards) {
        final t = parseSeasonTitle('${c['name'] ?? ''}');
        if (!t.hasSeason || t.base.isEmpty) continue;
        if (t.base != qBase &&
            !t.base.contains(qBase) &&
            !qBase.contains(t.base)) {
          continue;
        }
        if (t.season > seedSeason) {
          seedSeason = t.season;
          seed = c;
        }
      }
      if (seed == null) return null;
      final sid = '${seed['id'] ?? ''}';
      if (sid.isEmpty || sid == '0') return null;
      final dev = await _device();
      if (dev == null) return null;
      final ou = await _openudid();
      final list = await HgSearchClient.seasons(
        sid,
        deviceId: dev.deviceId,
        iid: dev.iid,
        cdid: dev.cdid,
        openudid: ou,
      );
      if (list.length < 2) return null;
      trace('local.search.series', 'sid=$sid n=${list.length}');
      // 系列内部的卡换成官方列表（全的、带封面的）；同系列基名的其它卡
      // （重复季、0 集预约季的「需补全」占位）丢掉不显示。
      final seasonIds = <String>{for (final s in list) s.seriesId};
      final seedBase = parseSeasonTitle('${seed['name'] ?? ''}').base;
      final kwNorm = normalizeSearchKeyword(kw);
      final rest = <Map<String, dynamic>>[];
      for (final c in cards) {
        final cid = '${c['id'] ?? ''}';
        if (seasonIds.contains(cid)) continue;
        if (seedBase.isNotEmpty &&
            parseSeasonTitle('${c['name'] ?? ''}').base == seedBase) {
          continue;
        }
        // 2026-12-28：搜系列剧时，搜索接口带出来的「其它短剧」（标题连
        // 搜索词都不含，如搜烬九州带出持械入宋）全部丢掉 —— 列表只剩系列。
        if (kwNorm.isNotEmpty &&
            !normalizeSearchKeyword('${c['name'] ?? ''}').contains(kwNorm)) {
          continue;
        }
        rest.add(c);
      }
      return <Map<String, dynamic>>[
        for (final s in list) _seasonCard(s),
        ...rest,
      ];
    } catch (e) {
      trace('local.search.series.err', '$e');
      return null;
    }
  }

  /// 官方系列剧的一季 → 项目卡片（形状对齐 `_card` 与在线搜索的卡）。
  ///
  /// [asSeries] = true 时补齐 `/api/j/recommend` 系列剧列表要的字段
  /// （`isSeason` / `season` / `isCurrent`），首页「系列剧」胶囊、详情页
  /// 「同系列剧」、播放器分集面板的「系列剧」tab 都吃这套。
  static Map<String, dynamic> _seasonCard(
    HgSeason s, {
    bool asSeries = false,
    String currentId = '',
  }) {
    final card = <String, dynamic>{
      'id': int.tryParse(s.seriesId) ?? 0,
      'name': s.title,
      'cover': s.cover,
      'seasonIndex': s.seasonIndex,
      // 简介：官方系列行带的 video_desc（2026-12-28 补读，第 10 季以后也有）。
      'brief': s.brief,
      // 0 集 = 官方预约态：灰色占位卡（不隐藏，避免系列断号）。
      'remark': s.episodeCount > 0 ? '全${s.episodeCount}集' : '预约',
      'reserved': s.episodeCount <= 0,
      'year': 0,
      'area': '',
      'actor': '',
      'director': '',
      'stars': 0,
      'clazz': '短剧',
      'cate': '短剧',
      'ctype': '短剧',
      'heat': '',
      'heatNum': 0,
      'like': 0,
      'badge': '',
      'tags': const <String>[],
      'season': '',
      'vertical': true,
      'hg': 1,
      'recFrom': 101,
      'source': '在线',
    };
    if (asSeries) {
      final m = _seasonRe.firstMatch(s.title);
      card['isSeason'] = true;
      card['season'] = m == null ? '' : m.group(0);
      card['isCurrent'] = s.seriesId == currentId;
    }
    return card;
  }


  static const int _kSeasonMaxQueries = 10;
  static const Duration _kSeasonBudget = Duration(milliseconds: 2500);
  static final Map<String, Future<void>> _seasonBusy =
      <String, Future<void>>{};

  /// 首屏返回后后台跑补季；候选词 ≤10、总超时 2.5s；超了保留现有并打 trace。
  ///
  /// 2026-12-28 起已被官方「系列剧行」接口（`_withSeriesSeasons`）取代，
  /// 调用处注释掉了；留着只为随时能回滚。
  // ignore: unused_element
  static void _scheduleSeasonFill(
      String k, List<Map<String, dynamic>> items) {
    if (keywordHasSeason(k)) return; // 带季号的词直接搜，不补
    if (_seasonBusy.containsKey(k)) return;
    final plans = planSeasonFill(items, maxQueries: _kSeasonMaxQueries);
    if (plans.isEmpty) return;
    final f = _fillSeasons(k, plans).whenComplete(() => _seasonBusy.remove(k));
    _seasonBusy[k] = f;
    unawaited(f);
  }

  static Future<void> _fillSeasons(
      String k, List<SeasonFillPlan> plans) async {
    final asked = <String>[];
    for (final p in plans) {
      asked.addAll(p.candidates);
    }
    if (asked.length > _kSeasonMaxQueries) {
      asked.removeRange(_kSeasonMaxQueries, asked.length);
    }
    if (asked.isEmpty) return;
    final sw = Stopwatch()..start();
    try {
      final dev = await _device();
      if (dev == null) return;
      final ou = await _openudid();
      List<List<Map<String, dynamic>>> lists;
      try {
        lists = await Future.wait(<Future<List<Map<String, dynamic>>>>[
          for (final w in asked)
            HgSearchClient.nameIndex(
              w,
              deviceId: dev.deviceId,
              iid: dev.iid,
              cdid: dev.cdid,
              openudid: ou,
            ),
        ]).timeout(_kSeasonBudget);
      } on TimeoutException {
        trace('local.search.seasons.timeout',
            'kw=$k asked=${asked.length} ${sw.elapsedMilliseconds}ms');
        return;
      }
      final hit = <Map<String, dynamic>>[];
      for (final list in lists) {
        for (final card in list) {
          final st = parseSeasonTitle('${card['name'] ?? ''}');
          if (!st.hasSeason) continue;
          var ok = false;
          for (final p in plans) {
            if (st.base == p.base && p.missing.contains(st.season)) {
              ok = true;
              break;
            }
          }
          if (ok) hit.add(card);
        }
      }
      if (hit.isEmpty) {
        trace('local.search.seasons',
            'kw=$k asked=${asked.length} hit=0 ${sw.elapsedMilliseconds}ms');
        return;
      }
      _rememberExtra(hit);
      final cache = _searchCache[k];
      if (cache == null) return;
      final merged = mergeByKey<Map<String, dynamic>>(
          cache.items, hit, (m) => m['id']);
      final sorted = sortCardsBySeason(merged);
      _searchCache[k] =
          _SearchCache(sorted, cache.hasMore, cache.next, cache.at);
      trace('local.search.seasons',
          'kw=$k asked=${asked.length} hit=${hit.length} total=${sorted.length} ${sw.elapsedMilliseconds}ms');
    } catch (e) {
      trace('local.search.seasons.err', 'kw=$k $e');
    }
  }

  /// 搜索页异步取补齐后的结果（等后台补齐最多 2.6s，不挡首屏）。
  static Future<Map<String, dynamic>> _searchSeasons(String kw) async {
    final k = _norm(kw);
    if (k.isEmpty) {
      return <String, dynamic>{
        'items': const <Map<String, dynamic>>[],
        'pending': false,
      };
    }
    final busy = _seasonBusy[k];
    if (busy != null) {
      try {
        await busy.timeout(const Duration(milliseconds: 2600));
      } catch (_) {}
    }
    final hit = _searchCache[k];
    return <String, dynamic>{
      'items': hit?.items ?? const <Map<String, dynamic>>[],
      'pending': _seasonBusy.containsKey(k),
    };
  }

  /// 把在线结果记进「目录外剧」缓存（详情页兜底要用）。
  ///
  /// T139 M5：从只存 sid/title/cover/ep 扩成存整张卡（含 brief/tags/ep），
  /// 详情页打开更快。同时保留 `sid/title/cover/ep` 兼容键（`_detail` 的
  /// `_card(it)` 还在用）。
  static void _rememberExtra(List<Map<String, dynamic>> items) {
    for (final it in items) {
      final sid = '${it['id']}';
      if (sid.isEmpty || sid == '0') continue;
      final old = _extra[sid];
      final remark = '${it['remark'] ?? ''}';
      final m = RegExp(r'(\d+)').firstMatch(remark);
      final ep = int.tryParse(m?.group(1) ?? '') ?? 0;
      final cover = '${it['cover'] ?? ''}';
      final next = <String, dynamic>{};
      if (old != null) next.addAll(old);
      next.addAll(Map<String, dynamic>.from(it));
      next['sid'] = sid;
      next['title'] = '${it['name'] ?? old?['title'] ?? ''}';
      next['cover'] = cover.isNotEmpty ? cover : '${old?['cover'] ?? ''}';
      next['ep'] = ep > 0 ? ep : (old?['ep'] ?? 0);
      if ('${next['brief'] ?? ''}'.trim().isEmpty &&
          old != null &&
          '${old['brief'] ?? ''}'.isNotEmpty) {
        next['brief'] = old['brief'];
      }
      if ((next['tags'] as List?)?.isNotEmpty != true &&
          old != null &&
          (old['tags'] as List?)?.isNotEmpty == true) {
        next['tags'] = old['tags'];
      }
      // 「需补全」占位卡不要盖掉已补好的 remark。
      if ('${it['remark'] ?? ''}' == '需补全' &&
          old != null &&
          '${old['remark'] ?? ''}'.isNotEmpty &&
          '${old['remark']}' != '需补全') {
        next['remark'] = old['remark'];
      }
      _extra[sid] = next;
    }
  }

  /// 打上游搜索；拿不到设备或失败返回 null（交给本地兜底）。
  static Future<List<Map<String, dynamic>>?> _searchOnline(String kw) async {
    try {
      final dev = await _device();
      if (dev == null) {
        trace('local.search.nodev', 'kw=$kw');
        return null;
      }
      final ou = await _openudid();
      final page = await HgSearchClient.search(
        kw,
        deviceId: dev.deviceId,
        iid: dev.iid,
        cdid: dev.cdid,
        openudid: ou,
        count: 40,
      );
      if (page != null) _rememberExtra(page.items);
      return page?.items;
    } catch (e) {
      trace('local.search.err', '$e');
      return null;
    }
  }

  /// 匿名档案里的 openudid（注册时随机生成，但历史版本没落盘）。
  ///
  /// 搜索参数里要用到它；只要前后一致即可，值本身不参与任何校验（实测）。
  static String? _openudidCache;
  static Future<String> _openudid() async {
    final cached = _openudidCache;
    if (cached != null) return cached;
    String make() {
      final r = Random.secure();
      return List<String>.generate(
              16, (_) => r.nextInt(16).toRadixString(16))
          .join();
    }

    try {
      final p = await SharedPreferences.getInstance();
      var v = p.getString('hg_openudid');
      if (v == null || v.length != 16) {
        v = make();
        await p.setString('hg_openudid', v);
      }
      _openudidCache = v;
      return v;
    } catch (_) {
      final v = make();
      _openudidCache = v;
      return v;
    }
  }

  /// 2026-12-07（海报：短剧走红果）：按片名去红果搜一次，拿同名/包含命中那条的封面。
  ///
  /// **只读**：不改搜索缓存、不改线路、不写任何红果链状态，只借 `_device()`
  /// 已有的匿名档案（这样不会因为补图多注册一个设备 id）。
  /// 找不到返回空串（调用方自己决定要不要落占位）。
  static Future<String> hgCoverOf(String title) async {
    final t = title.trim();
    if (t.isEmpty) return '';
    try {
      final dev = await _device();
      if (dev == null) {
        trace('hg.cover.nodev', 't="$t"');
        return '';
      }
      final ou = await _openudid();
      final page = await HgSearchClient.search(
        t,
        deviceId: dev.deviceId,
        iid: dev.iid,
        cdid: dev.cdid,
        openudid: ou,
        count: 20,
        offset: 0,
        maxPages: 1,
      );
      if (page == null || page.items.isEmpty) {
        trace('hg.cover.none', 't="$t"');
        return '';
      }
      String best = '';
      var bestScore = 0;
      for (final it in page.items) {
        final name = '${it['name'] ?? ''}'.trim();
        final cover = '${it['cover'] ?? ''}'.trim();
        if (name.isEmpty || cover.isEmpty) continue;
        var score = 0;
        if (name == t) {
          score = 3;
        } else if (name.contains(t) || t.contains(name)) {
          score = 2;
        }
        if (score > bestScore) {
          bestScore = score;
          best = cover;
        }
      }
      trace('hg.cover',
          't="$t" got=${best.isEmpty ? 0 : 1} score=$bestScore n=${page.items.length}');
      return best;
    } catch (e) {
      trace('hg.cover.err', '$e');
      return '';
    }
  }

  /// 详情页「猜你喜欢」：从当前这部往后取，末尾绕回开头。
  /// 不是真推荐，但保证「同系列其它季」这种相邻剧大概率落在同一屏。
  /// 「同系列 / 所有季」（2026-12-02 重写）。
  ///
  /// 原实现是把片库**顺延**取 N 条（`(at + i) % _items.length`）—— 跟当前剧
  /// 一点关系都没有，用户在「系列剧」tab 里看到的全是目录里挨着的别的剧。
  /// 这就是「推荐不对」的根因（不是排序问题，是压根没按系列找）。
  ///
  /// 片库没有季字段（`catalog_meta.json` 只有 ctype/remark/tags/演员），
  /// 只能从标题认 `第N季 / 第N部`。现在的口径：
  ///   · 取当前剧标题里「第N季/第N部」**之前**的部分当基名；
  ///   · 目录里基名相同的算同一系列（含当前这部剧本身）；
  ///   · 按季号升序，季号一样按标题兜底排序；
  ///   · 整个系列只有它自己 ⇒ 返回空 —— 页面据此**不显示**「系列剧」tab，
  ///     而不是拿一堆无关剧顶上。
  ///
  /// 实测（2026-12-02 扫全量 6275 部）：带季号 472 部，能凑成系列 56 组，
  /// 最大两组是《万妖图录传》14 季、《聚宝仙盆之杂灵根才是真BOSS》16 季。
  /// 绝大多数短剧（如《我坏端端的老婆怎么变好了》）没有季，tab 会直接消失，
  /// 这是正确行为。
  /// 2026-12-28：`/api/j/recommend` 的同系列剧优先取红果官方「系列剧行」。
  ///
  /// 官方接口实时（30 分钟缓存）且按系列组聚合，能拿到内置目录里没有的
  /// 新一季（如《烛九阴》第十、十一季）。<2 季或失败返回空，调用方回退
  /// 到旧的「内置目录按标题分组」逻辑。
  static Future<List<Map<String, dynamic>>> _seriesFromHg(
      String id, int limit) async {
    if (id.isEmpty) return const <Map<String, dynamic>>[];
    try {
      final dev = await _device();
      if (dev == null) return const <Map<String, dynamic>>[];
      final ou = await _openudid();
      final all = await HgSearchClient.seasons(
        id,
        deviceId: dev.deviceId,
        iid: dev.iid,
        cdid: dev.cdid,
        openudid: ou,
      );
      // 系列剧列表只要已上线的季（预约态 0 集不进列表，保持原行为）。
      final list = HgSearchClient.visibleSeasons(all);
      if (list.length < 2) return const <Map<String, dynamic>>[];
      final n = limit <= 0 ? 15 : (limit > 30 ? 30 : limit);
      final out = <Map<String, dynamic>>[
        for (final s in list.take(n))
          _seasonCard(s, asSeries: true, currentId: id),
      ];
      trace('local.recommend.series', 'id=$id n=${out.length}');
      return out;
    } catch (e) {
      trace('local.recommend.series.err', 'id=$id $e');
      return const <Map<String, dynamic>>[];
    }
  }

  static Future<dynamic> _recommend(String id, int limit) async {
    await warmup();
    // 先走官方系列剧行（首页「系列剧」胶囊 / 详情页同系列剧 / 分集面板都吃）。
    final viaHg = await _seriesFromHg(id, limit);
    if (viaHg.isNotEmpty) return viaHg;
    if (_items.isEmpty) return <dynamic>[];
    Map<String, dynamic>? cur;
    for (final it in _items) {
      if ('${it['sid']}' == id) {
        cur = it;
        break;
      }
    }
    if (cur == null) return <dynamic>[];
    final key = _seriesKey('${cur['title'] ?? ''}');
    if (key.isEmpty) return <dynamic>[];

    final members = <Map<String, dynamic>>[];
    // 按标题去重：片库里有同名重复条目（实测《烬九州》就有两条完全同名的），
    // 不去重会在海报墙上出现两张一样的封面。
    final seen = <String>{};
    for (final it in _items) {
      if (_seriesKey('${it['title'] ?? ''}') != key) continue;
      final t = '${it['title'] ?? ''}'.trim();
      if (!seen.add(t)) continue;
      members.add(it);
    }
    // 只有自己 = 没同系列。返回空，让 tab 消失（别用无关剧兜底）。
    if (members.length < 2) return <dynamic>[];

    members.sort((a, b) {
      final d = _seasonNo('${a['title'] ?? ''}') - _seasonNo('${b['title'] ?? ''}');
      if (d != 0) return d;
      return '${a['title']}'.compareTo('${b['title']}');
    });

    final n = limit <= 0 ? 15 : (limit > 30 ? 30 : limit);
    final out = <Map<String, dynamic>>[];
    for (final it in members.take(n)) {
      final card = _card(it);
      card['isSeason'] = true;
      final m = _seasonRe.firstMatch('${it['title'] ?? ''}');
      // 卡片上只写「第N季 / 第N部」；没季号的（系列第一部常见）留空，
      // 前端回退显示剧名。
      card['season'] = m == null ? '' : m.group(0);
      card['isCurrent'] = '${it['sid']}' == id;
      out.add(card);
    }
    return out;
  }

  /// 系列基名：标题去掉季号、标点、空白之后的「核心名」。
  ///
  /// 单纯取「第N季之前」不够（2026-12-02 用户反馈「很多剧本该有却没展示」，
  /// 实测根因是**同一部剧不同季的标题标点不一致**）：
  ///   · `认下混混老爹，我一路青云`   vs `认下混混老爹我一路青云`
  ///   · `庄园保姆，成了全家白月光！` vs 后面加「第三季」那条
  ///   · `全球死考：刚下刑场…第一季`  vs `…一季`（有的标题不写「第」）
  ///
  /// 但**绝不能**再往前砍到冒号（按副标题前缀合并）：实测会把
  /// `闪婚：我的神秘老公不好惹` 和 `闪婚，她甜的过头` 并成一部，
  /// `重返十八岁，我儿是大反派` 和 `重返十八岁，我真是你太奶奶` 也会被并 ——
  /// 那是两部完全不同的剧，推错了比推不出来更糟。所以只做「去标点」这一档。
  static String _seriesKey(String title) {
    var t = title.trim();
    if (t.isEmpty) return '';
    t = t.replaceAll(_seasonRe, '');
    t = t.replaceAll(
      // 引号用 \u0022 / \u0027 转义：raw string 里直接写会把正则字符串截断。
      RegExp(r'[\s:：·,，、。．\.\-—_/\\|()（）\[\]【】\u0022\u0027“”‘’!！?？~～]'),
      '',
    );
    return t;
  }

  /// 标题里的季号（中文数字也认）；没有季号返回 0，排在最前。
  static int _seasonNo(String title) {
    final m = _seasonRe.firstMatch(title);
    if (m == null) return 0;
    return _cnNum(m.group(1) ?? '');
  }

  /// 中文数字 → int，覆盖 `一`~`九十九`，够片库用（实测最大第十六季）。
  static int _cnNum(String s) {
    final v = int.tryParse(s);
    if (v != null) return v;
    const d = <String, int>{
      '零': 0, '一': 1, '二': 2, '两': 2, '三': 3, '四': 4,
      '五': 5, '六': 6, '七': 7, '八': 8, '九': 9,
    };
    var total = 0;
    var number = 0;
    for (final ch in s.split('')) {
      if (ch == '百') {
        total += (number == 0 ? 1 : number) * 100;
        number = 0;
      } else if (ch == '十') {
        total += (number == 0 ? 1 : number) * 10;
        number = 0;
      } else if (d.containsKey(ch)) {
        number = d[ch]!;
      }
    }
    return total + number;
  }

  // ── 取流 ───────────────────────────────────────────────────────────────

  /// 搜索/在线拿到的「目录外」剧（sid → {title, cover, ep}）。
  ///
  /// 为什么需要：内置目录只有 6275 部，在线搜索能搜到全站。搜到的剧点进
  /// 详情页时 `_byId` 里没有它，会直接返回 null（页面弹网络错误）。
  /// 这里把搜索结果的元信息缓存住，详情页就有东西可渲染、可播。
  static final Map<String, Map<String, dynamic>> _extra = <String, Map<String, dynamic>>{};

  static HgDevice? _dev;
  static Future<HgDevice?>? _devBusy;

  /// 本机红果匿名身份的**公开只读口**（T69）。
  ///
  /// 弹幕客户端（`data/hg/hg_danmaku_client.dart`）要同一台设备身份才去请求
  /// comment/list。走这里而不是自己读 prefs / 自己注册：注册只有一处
  /// （[_deviceOnce]），多一条注册路径就多一次撞上游注册风控的机会。
  static Future<HgDevice?> device() => _device();

  /// 本机红果匿名身份（`debug_bridge` 的 `/reg` 用的是同一个 prefs key）。
  static Future<HgDevice?> _device() async {
    final cached = _dev;
    if (cached != null) return cached;
    final busy = _devBusy;
    if (busy != null) return busy;
    final f = _deviceOnce().whenComplete(() => _devBusy = null);
    _devBusy = f;
    return f;
  }

  static Future<HgDevice?>? _rotateBusy;

  /// T144：换一台新身份。
  ///
  /// 背景：v5 回 `empty_body_200` 时，同一身份在 video_model / video_tab
  /// 都会继续空（T143/T144 探针都复现）。但本机刚注册的新身份马上能取到
  /// 5 档流（T144 `probe_app_reg_playback.txt`：新注册身份 21414 bytes）。
  /// 所以空正文主要是**身份被上游标了**，不是签名或参数错。旧代码只会
  /// 连续 fail 3 次进 30s 冷却、然后一直拿同一身份重试，永远出不来。
  ///
  /// 这里清掉本地 `hg_device` 重新注册一次；调用方在 v5 空正文时只用一次。
  static Future<HgDevice?> _rotateDevice() {
    final busy = _rotateBusy;
    if (busy != null) return busy;
    final f = _rotateDeviceOnce().whenComplete(() => _rotateBusy = null);
    _rotateBusy = f;
    return f;
  }

  static Future<HgDevice?> _rotateDeviceOnce() async {
    final old = _dev;
    try {
      final pending = _devBusy;
      if (pending != null) {
        try {
          await pending;
        } catch (_) {}
      }
      final p = await SharedPreferences.getInstance();
      await p.remove('hg_device');
      _dev = null;
      _devBusy = null;
      trace('local.dev.rotate',
          'old=${old == null ? '-' : old.deviceId.substring(0, 4)}***');
      final nd = await _device();
      if (nd != null) {
        trace('local.dev.rotate.ok',
            'new=${nd.deviceId.substring(0, 4)}***');
      }
      return nd;
    } catch (e) {
      trace('local.dev.rotate.err', '$e');
      return null;
    }
  }

  static Future<HgDevice?> _deviceOnce() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString('hg_device');
      if (raw != null && raw.isNotEmpty) {
        final j = jsonDecode(raw);
        if (j is Map) {
          final d = HgDevice(
            deviceId: '${j['device_id'] ?? ''}',
            iid: '${j['iid'] ?? ''}',
            cdid: '${j['cdid'] ?? ''}',
          );
          if (d.deviceId.isNotEmpty && d.iid.isNotEmpty) {
            _dev = d;
            trace('local.dev.hit', 'device=${d.deviceId.substring(0, 4)}***');
            return d;
          }
        }
      }
      final sw = Stopwatch()..start();
      final dev = await HgReg.register();
      if (dev == null) {
        trace('local.dev.fail', 'register null');
        return null;
      }
      await p.setString('hg_device', jsonEncode(dev.toJson()));
      _dev = dev;
      trace('local.dev.new', '${sw.elapsedMilliseconds}ms');
      return dev;
    } catch (e) {
      trace('local.dev.err', '$e');
      return null;
    }
  }

  static bool _isEmptyPlayback(PlaybackResult r) {
    final e = '${r.error ?? ''}';
    // v5: empty_body_200 / tab: tab_empty / legacy: empty body status=200。
    return r.reason == PlaybackReason.emptyBody ||
        e.contains('empty_body_') ||
        e.startsWith('empty body') ||
        e == 'tab_empty';
  }

  /// v5 取流的熔断状态（2026-11-27 改）。
  ///
  /// 旧逻辑是「失败一次就锁 10 分钟」，真机代价很大：随便一部剧抽一下，
  /// 整个红果源躺 10 分钟，后面所有剧都报「暂不可用」（实测撞到过两次）。
  /// 现在按「连续失败计数」熔断，对齐参考实现（hongguo-web 的 upstream-guard）：
  ///   连续 [_v5FailLimit] 次失败 → 暂停 [_v5Cool] → 自动恢复；
  ///   中间成功一次就把计数清零。
  /// T79：熔断状态搬进 [V5Guard]（纯状态机，可单测），语义逐条不变。
  static final V5Guard _v5 = V5Guard();

  /// 记一次失败，返回**本次连续失败序号**（达到阈值后清零，所以调用方要先拿返回值）。
  static int _v5Fail() {
    final int n = _v5.fail(DateTime.now());
    if (n >= _v5.failLimit) {
      trace('local.v5.trip', 'fails=$n cool=${_v5.cool.inSeconds}s');
    }
    return n;
  }

  static void _v5Success() {
    if (_v5.fails != 0 || _v5.downUntil != null) {
      trace('local.v5.reset', 'fails=${_v5.fails}');
    }
    _v5.success();
  }

  /// T79：用户主动点「重试」时强制放行一次。
  ///
  /// 为什么要有：冷却期内 `hgPlayLocal` 在**发出任何请求之前**就抛
  /// `local.play.v5cool`（见下面的 ② 段），所以用户点重试会立刻再抛一次，
  /// 表现就是「重试按钮点不动」。用户主动重试 ≠ 自动重试，语义上该放行。
  static void resetV5Cooldown() {
    if (_v5.downUntil != null) {
      trace('local.v5.userreset', 'remain=${_v5.remainSec(DateTime.now())}s');
    }
    _v5.reset();
    // T150：改前只清 V5Guard，不清通道冷却 —— 通道还在冷却里，点重试照样立刻
    // `all_channels_cooling`（T148 实测：冷却期内重试等于空转）。用户主动重试
    // 是「我就要现在再试一次」，闸门得一起放。
    HgPlayClient.clearChannelCooldowns('user_retry');
  }

  /// 当前是否在 v5 冷却期（调试桥 `/diag` 与单测用）。
  static bool get v5CoolingDown => _v5.isDown(DateTime.now());

  /// 冷却剩余秒数（不在冷却期为 0）。
  static int get v5CooldownRemainSec => _v5.remainSec(DateTime.now());

  /// `/api/j/hg/play` 的本机版本。
  ///
  /// 取源次序（前一级成功就不看后面）：
  ///   ① 官网 360p 直链（`_useHqPublic` 控制，默认关）
  ///   ② v5 签名取流（`HgPlayClient`）
  ///   ③ 都失败 → 返回 `ok=false` 的失败形状
  ///
  /// **2026-12-08：删掉「失败就 return null 交给 `Api` 打后端」的降级。**
  /// 客户端定位是纯客户端，这个接口不再有任何外联兜底 —— 取不到片源就让
  /// 调用方看到 `ok=false`（`playback_session` 会翻成人话报错），而不是把
  /// 请求悄悄发到自有服务端。
  ///
  /// 返回结构与线上逐字段对齐（`ok/episode_id/protected/key/expires_at/
  /// duration/streams/timing/vertical`），调用方（`playback_session`）零改动。
  /// 取流统一入口（插座，2026-11-27）。
  ///
  /// 不判断「哪个源」—— 由 `DramaSources.of(SourceStore.current)` 决定。
  /// 出口仍是 Map（对 `Api` 的契约），源内部一律用 `PlaybackResult`。
  static Future<dynamic>? _resolvePlayback(Map<String, String> q) async {
    final sid = q['series'] ?? '';
    final ep = int.tryParse(q['ep'] ?? '1') ?? 1;
    if (sid.isEmpty || ep <= 0) {
      return <String, dynamic>{'ok': false, 'error': 'bad_request'};
    }
    final src = DramaSources.of(SourceStore.current);
    // `line`（2026-11-28）：详情页把分集写成 `cms://gid/ep/<线路号>`，
    // 播放会话把它翻成 query 传进来。这里是最后一跳，直接交给插座。
    final line = int.tryParse(q['line'] ?? '-1') ?? -1;
    final r = await src.resolve(
      dramaId: sid,
      ep: ep,
      quality: (q['q'] ?? '').trim(),
      line: line,
    );
    if (r == null && SourceStore.isCms) {
      // 采集源不认这个 id（切源前留下的红果剧）→ 回落红果，别让用户白等。
      // 这是**本机换源**，不是外联，保留。
      final hg = await hgPlayLocal(sid, ep);
      if (hg != null) return hg.toJson();
    }
    if (r == null) return _noLocalStream;
    return r.toJson();
  }

  /// 本机取不到片源时的失败形状（字段与线上 `ok=false` 对齐）。
  ///
  /// `playback_session` 见到 `ok=false` 会按 `errCode` 翻成人话再抛给界面。
  /// 给 `upstream` 是有意的：它不是「下架 / 编码不支持 / 要登录」这三类确定性
  /// 拒绝，所以走通用文案，并保留那一次自动重试。
  static Map<String, dynamic> get _noLocalStream => <String, dynamic>{
        'ok': false,
        'errCode': 'upstream',
        'error': '本机取不到片源（上游无响应，稍后重试）',
      };

  /// 红果取流（给插座用）。
  ///
  /// 返回 `null` = **本机这一趟没取到**（分集查不到 / 设备注册失败 / v5 失败）。
  /// 2026-12-08 起它**不再意味着「交回网络」**：`/api/j/hg/play` 的降级已删，
  /// `_resolvePlayback` 会把 null 翻成 `ok=false` 的失败形状。
  /// 直接调用方（MDK 调试页 / MDK 播放页）仍按 null 当「没取到」处理。
  static Future<PlaybackResult?> hgPlayLocal(String sid, int ep) async {
    final sw = Stopwatch()..start();
    trace('local.play.enter', 'sid=$sid ep=$ep');
    try {
      final m = await _hgPlayInner(sid, ep, sw);
      if (m == null) return null;
      if (m is PlaybackResult) return m;
      return PlaybackResult.fromJson(Map<String, dynamic>.from(m as Map));
    } catch (e) {
      trace('local.play.err', 'sid=$sid ep=$ep $e');
      // T150：异常也要带原因回去。改前一律 `return null`，一路翻成
      // 「上游无响应」，现场看不出是本机哪一段炸的。
      return PlaybackResult(
        ok: false,
        errCode: 'upstream',
        error: '本机取不到片源（上游无响应，稍后重试）',
      );
    }
  }

  static Future<dynamic> _hgPlayInner(
      String sid, int ep, Stopwatch sw) async {
    // 设备信息先取：分集列表要走 App 的 video_detail 接口（数字 vid），
    // 官网 HTML 已经只给 5 个 v1_ 前缀 id（2026-11-27 上游改版）。
    final dev = await _device();
    final vids = await HgSeriesClient.vids(sid, dev: dev);
    trace('local.play.vids', 'sid=$sid n=${vids?.length} dev=${dev != null}');
    if (vids == null || vids.isEmpty) {
      trace('local.play.noep', 'sid=$sid ep=$ep');
      // T150：不再回 null（调用方分不清「没取到」和「没这一集」），带上 errCode。
      return <String, dynamic>{
        'ok': false,
        'errCode': 'noep',
        'error': '这部剧的分集没取到（上游分集接口没返回）',
      };
    }
    if (ep > vids.length) {
      return <String, dynamic>{
        'ok': false,
        'errCode': 'gone',
        'error': 'ep_out_of_range',
      };
    }
    final vid = vids[ep - 1];

    // ① 官网直链：**2026-11-26 起绕过**。
    //
    // 它确实存在且免费集必有，但内容只是**约 10 秒的预告片**（656KB，
    // 播放器底栏 `00:01 / 00:10`）—— 2026-11-25 就是因为这个才把
    // 本机取流默认关掉的。现在 ② 的 v5 签名能拿完整正片 5 档，
    // 没有理由再用预告片顶替。
    //
    // 保留这段代码是为了「v5 全挂时还能给出点什么」的兜底场景，
    // 由 `_useHqPublic` 控制，默认关。
    final pub = _useHqPublic ? await _probePublic(vid) : null;
    if (pub != null) {
      trace('local.play.pub', 'sid=$sid ep=$ep ${pub['size']}B '
          '${sw.elapsedMilliseconds}ms');
      return <String, dynamic>{
        'ok': true,
        'local': true,
        'episode_id': vid,
        'protected': false,
        'key': '',
        'expires_at': 0,
        'duration': 0,
        'streams': <Map<String, dynamic>>[pub],
        'timing': <String, dynamic>{
          'epid': sw.elapsedMilliseconds,
          'v5': 0,
          'tail': 0,
          'total': sw.elapsedMilliseconds,
        },
        'vertical': true,
        'verticalSrc': 'series',
      };
    }

    // ② v5 签名（有冷却）
    final down = _v5.downUntil;
    if (down != null && DateTime.now().isBefore(down)) {
      final String msg = _v5.cooldownMessage(DateTime.now());
      trace('local.play.v5cool',
          'sid=$sid ep=$ep remain=${_v5.remainSec(DateTime.now())}s');
      // T150（2026-12-16）：改前这里是 `throw ApiException`，`hgPlayLocal` 的
      // catch 把它吞成 null ⇒ `_resolvePlayback` 一律回「本机取不到片源（上游
      // 无响应，稍后重试）」—— 用户从来看不到真正的「请求过于频繁，N 秒后可重试」，
      // 也不知道要等多久。现在原样把 errCode + 倒计时带出去（T148 F08）。
      return <String, dynamic>{
        'ok': false,
        'errCode': 'rate_limit',
        'error': msg,
      };
    }
    if (dev == null) {
      // 设备注册失败是本机侧的问题，不算上游熔断次数
      trace('local.play.nodev', 'sid=$sid ep=$ep');
      return <String, dynamic>{
        'ok': false,
        'errCode': 'nodev',
        'error': '这台手机的设备身份注册失败，稍后重试',
      };
    }
    trace('local.play.dev',
        'sid=$sid ep=$ep vid=${vid.substring(vid.length - 4)}');
    var r = await HgPlayClient.playback(dev, vid, timeoutSec: 12);
    // T144：v5 空正文多半是这台匿名身份被上游标了。同一身份换通道
    // （tab/legacy）也会空；本机现注册的新身份能立刻取到流（探针复现）。
    // 因此只对空正文做一次「换身份 → 再取」，不扩大重试面。
    if (!r.ok && _isEmptyPlayback(r)) {
      trace('local.play.rotate',
          'sid=$sid ep=$ep err=${r.error}');
      final nd = await _rotateDevice();
      if (nd != null) {
        // 首趟已经让 HgChannel 把 v5/tab/legacy 全标了冷却，再走
        // HgPlayClient.playback 会直接跳过所有通道。这里只针对 v5 空正文，
        // 用新身份直取 v5，不碰通道健康度，也不扩大重试面。
        r = await HgV5Client.fetch(
          deviceId: nd.deviceId,
          iid: nd.iid,
          cdid: nd.cdid,
          episodeId: vid,
          timeoutSec: 12,
        );
        trace('local.play.rotate.retry',
            'sid=$sid ep=$ep ok=${r.ok} err=${r.error}');
        if (r.ok) {
          // T150：换身份取到流 ⇒ 通道本身是活的，是**旧身份**被上游拒。
          // 不把通道放回可用的话，下一条请求（用户点了重试/滑到下一集）还是
          // `all_channels_cooling` —— 这就是 T148 里 F03→F08 那条 30 秒全黑链。
          HgPlayClient.clearChannelCooldowns('rotate_ok');
          trace('local.play.rotate.chreset', 'sid=$sid ep=$ep');
        }
      }
    }
    if (!r.ok) {
      if ('${r.error ?? ''}' == 'all_channels_cooling') {
        // T150 ①：通道全在冷却 = **本机闸门**，不是上游又失败了一次。
        // 改前这里照样 `_v5Fail()`，三连兜底就把 V5Guard 顶成 30 秒全局熔断
        // （T148 冷启动实测：`fails=1/2/3` → `local.v5.trip` → 全剧不可播）。
        final int remain = HgPlayClient.coolRemainSec(DateTime.now());
        trace('local.play.cooling',
            'sid=$sid ep=$ep remain=${remain}s skipguard');
        return <String, dynamic>{
          'ok': false,
          'errCode': 'rate_limit',
          'error': '请求过于频繁，${remain < 1 ? 1 : remain} 秒后可重试',
        };
      }
      final n = _v5Fail();
      trace('local.play.fail',
          'sid=$sid ep=$ep ${r.error} fails=$n');
      // T150：把 errCode 和人话一起带出去（改前回 null，原因在 `_noLocalStream`
      // 里被压成一句「上游无响应」）。
      return <String, dynamic>{
        'ok': false,
        'errCode': 'upstream',
        'error': '本机取不到片源（上游无响应，稍后重试）',
      };
    }
    // 内部一律用对象（PlaybackStream），出口才转 Map —— 见 models/playback.dart 的边界说明
    final streams = List<PlaybackStream>.from(r.streams)
      ..sort((a, b) => b.height.compareTo(a.height));
    final ms = sw.elapsedMilliseconds;
    _v5Success();
    trace('local.play.ok', 'sid=$sid ep=$ep n=${streams.length} ${ms}ms');
    return <String, dynamic>{
      'ok': true,
      'local': true,
      'episode_id': vid,
      'protected': true,
      'key': r.key,
      'expires_at': 0,
      'duration': r.duration,
      'streams': streams.map((e) => e.toJson()).toList(),
      'timing': <String, dynamic>{
        'epid': ms,
        'v5': ms,
        'tail': 0,
        'total': ms,
      },
      'vertical': true,
      'verticalSrc': 'series',
    };
  }

  /// 官网公开直链：`https://hongguoduanju.com/video/public/<vid>/360p.mp4`
  ///
  /// 实测（2026-11-25，vid=7624009906571463705）：
  ///   HEAD 200 / video/mp4 / 656026B / `Accept-Ranges: bytes`
  ///   Range 206 / 0.29s，文件头 `ftypisom...avc1` = **H.264 明文**（无 CENC）。
  ///
  /// 所以这条能给 mpv 直接播，不需要 key、不需要签名 —— 全离线模式下的唯一
  /// 真源。付费集这条 404，自然落到下一级。
  static Future<Map<String, dynamic>?> _probePublic(String vid) async {
    final url = 'https://hongguoduanju.com/video/public/$vid/360p.mp4';
    final sw = Stopwatch()..start();
    trace('local.pub.probe', vid.substring(vid.length > 4 ? vid.length - 4 : 0));
    HttpClient? c;
    try {
      c = HttpClient()..connectionTimeout = const Duration(seconds: 3);
      final req = await c
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 4));
      req.headers.set('User-Agent',
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36');
      req.headers.set('Referer', 'https://hongguoduanju.com/');
      // 只取 1 字节：能拿到 206/200 就说明这条直链存在，不必下整个文件。
      // （原来用 HEAD + drain，实测在 volc-dcdn 上 drain 会一直挂着不返回。）
      req.headers.set('Range', 'bytes=0-0');
      final resp = await req.close().timeout(const Duration(seconds: 5));
      final code = resp.statusCode;
      final type = (resp.headers.contentType?.mimeType ?? '').toLowerCase();
      var total = resp.contentLength ?? 0;
      final cr = resp.headers.value('content-range') ?? '';
      final m = RegExp(r'/(\d+)\s*$').firstMatch(cr);
      if (m != null) total = int.tryParse(m.group(1)!) ?? total;
      c.close(force: true);
      c = null;
      if ((code == 200 || code == 206) && type.startsWith('video/')) {
        trace('local.pub.hit', 'code=$code ${total}B ${sw.elapsedMilliseconds}ms');
        return <String, dynamic>{
          'definition': '360P',
          // 走 loopback 透传：源站是热链保护的，mpv 不带 Referer 会 404
          'url': LocalHlsServer.instance.vidProxy(url),
          'size': total > 0 ? total : 0,
          'codec': 'h264',
          'width': 640,
          'height': 360,
          'playable': true,
          'local': 'official',
        };
      }
      trace('local.pub.miss', 'code=$code type=$type');
      return null;
    } catch (e) {
      trace('local.pub.err', '$e');
      return null;
    } finally {
      c?.close(force: true);
    }
  }

  /// `/api/j/hg/orient` → `{orient:{sid:{vertical,mixed,eps,src}}, unknown}`
  static Future<dynamic> _hgOrient(String sids) async {
    await warmup();
    final out = <String, dynamic>{};
    for (final s in sids.split(',')) {
      final sid = s.trim();
      if (sid.isEmpty) continue;
      final it = _byId[sid];
      if (it == null) continue;
      // 2026-12-01：原来写死 true（竖屏），漫剧也被 OrientStore 判竖屏，
      // land 判定的「声明值」层失效（与 _card 的 vertical 同一个坑）。
      // 本地目录没有每集精确画幅，按 ctype 推断：漫剧横屏，其余竖屏。
      final m = _meta[sid] ?? const <String, dynamic>{};
      final ctype = '${m['c'] ?? ''}'.trim();
      out[sid] = <String, dynamic>{
        'vertical': ctype != '漫剧',
        'mixed': false,
        'eps': (it['ep'] as num?)?.toInt() ?? 0,
        'src': 'catalog',
      };
    }
    return <String, dynamic>{'orient': out, 'unknown': 0};
  }

  static Future<dynamic> _hgEpisodes(String sid) async {
    await warmup();
    final it = _byId[sid];
    final n = (it?['ep'] as num?)?.toInt() ?? 0;
    // 同 _hgOrient：漫剧横屏、其余竖屏（原写死 true，同一个坑）。
    final m = _meta[sid] ?? const <String, dynamic>{};
    final ctype = '${m['c'] ?? ''}'.trim();
    return <String, dynamic>{
      'episodes': List<Map<String, dynamic>>.generate(n, (i) {
        return <String, dynamic>{
          'title': '第${i + 1}集',
          'url': 'hg://$sid/${i + 1}',
          'vertical': ctype != '漫剧',
        };
      }),
    };
  }
  /// B16（T146）：`/api/j/play` 原来只认内置目录 catalog.json 里的剧。
  ///
  /// T142 把搜索/剧场入口改成直进 PlayerPage 后，这两个入口走的是
  /// `/api/j/play`；在线专属剧不在 catalog 里，于是这里直接回空 url，
  /// 播放页抛「该集暂无可用播放地址」。真正取流的 `/api/j/hg/play`
  /// 并不查 catalog（`HgSeriesClient.vids` 现查分集），所以目录没有时
  /// 这里给出 `hg://` 伪协议地址，让后续取流链按 sid 现查。
  ///
  /// 入参 `ep` 保持 0-based（PlayerPage 的 `_epIndex`，0 = 第 1 集）；
  /// 返回的 `ep` 与 URL 都是 1-based，与目录命中的分支同形。
  @visibleForTesting
  static Map<String, dynamic> hgPlayUrlOnlineOnly(String sid, int ep) {
    final sidNum = int.tryParse(sid) ?? 0;
    if (sidNum <= 0) return <String, dynamic>{'url': ''};
    final e = ep < 1 ? 1 : ep;
    return <String, dynamic>{
      'url': 'hg://$sid/$e',
      'source': 'hongguo',
      'sourceCn': '红果',
      'ep': e,
    };
  }

  /// `/api/j/play` → `{url, source, sourceCn, ep}`（红果伪协议地址）
  static Future<dynamic> _play(Map<String, String> q) async {
    final sid = q['id'] ?? '';
    final ep = int.tryParse(q['ep'] ?? '1') ?? 1;
    // 黄果（2026-11-26）：`_byId` 是内置的红果目录（8715 部），黄果的
    // videoId（12/117 这种小整数）在里面永远查不到 —— 之前这里直接返回
    // `{'url': ''}`，播放器就抛「该集暂无可用播放地址」。
    // 黄果的详情已经把分集写成 `hy://<vid>/<ep>`，这里照同样格式给就行，
    // 后续 `_directUrlOf` 会走 dx150 取流。
    if (SourceStore.isHy) {
      final v = int.tryParse(sid) ?? 0;
      if (v <= 0) return <String, dynamic>{'url': ''};
      // ep 是 **0-based**（PlayerPage 的 `_epIndex`，0 = 第 1 集），
      // 而 `hy://` 的集号是 1-based。不 +1 的话 ep=0 会被下面的
      // `ep <= 0` 判成非法，播放器报「该集暂无可用播放地址」
      // —— 黄果「点观看完整就失败」就是这么来的（真机 12:24 复现）。
      // 红果那条 `_play` 早就有 `ep < 1 ? 1` 的兜底，这里对齐。
      final e = ep < 1 ? 1 : ep;
      return <String, dynamic>{
        'url': 'hy://$v/$e',
        'source': 'huangguo',
        'sourceCn': '黄果',
        'ep': e,
      };
    }
    await warmup();
    final it = _byId[sid];
    if (it == null) {
      // 在线专属剧（不在内置目录）：T142 之后搜索/剧场直进 PlayerPage 走这里，
      // 不能因为 catalog 没有就判空（B16）。后续 `/api/j/hg/play` 会现查分集。
      return hgPlayUrlOnlineOnly(sid, ep);
    }
    final n = (it['ep'] as num?)?.toInt() ?? 0;
    if (n <= 0) {
      return <String, dynamic>{'url': ''};
    }
    final e = ep < 1 ? 1 : (ep > n ? n : ep);
    return <String, dynamic>{
      'url': 'hg://$sid/$e',
      'source': 'hongguo',
      'sourceCn': '红果',
      'ep': e,
    };
  }

  static Future<dynamic> _playSources(Map<String, String> q) async {
    final sid = q['id'] ?? '';
    // 黄果同样不在内置目录里，按 info 接口给的集数直接回一条线路。
    if (SourceStore.isHy) {
      final v = int.tryParse(sid) ?? 0;
      final ep = int.tryParse(q['ep'] ?? '1') ?? 1;
      if (v <= 0) return <String, dynamic>{'sources': <dynamic>[]};
      return <String, dynamic>{
        'sources': <Map<String, dynamic>>[
          <String, dynamic>{
            'source': 'huangguo',
            'sourceCn': '黄果',
            'ep': ep,
          },
        ],
      };
    }
    await warmup();
    final it = _byId[sid];
    final n = (it?['ep'] as num?)?.toInt() ?? 0;
    if (it == null || n <= 0) {
      return <String, dynamic>{'sources': <dynamic>[]};
    }
    final ep = int.tryParse(q['ep'] ?? '1') ?? 1;
    return <String, dynamic>{
      'sources': <Map<String, dynamic>>[
        <String, dynamic>{
          'source': 'hongguo',
          'sourceCn': '红果',
          'sid': 'hongguo|红果',
          'epCount': n,
          'hasEp': ep >= 1 && ep <= n,
        },
      ],
    };
  }

  static Future<dynamic> _commentAdd() async {
    // 本机模式不落评论表：`item` 给 null，调用方（detail_page）判空后跳过插入，
    // 只留一句「评论已发布」的 toast。给一条空白评论反而更怪。
    return <String, dynamic>{'item': null};
  }

  static String _norm(String s) => normalizeSearchKeyword(s);
}

/// 红果取流插头（2026-11-27）。
///
/// 薄适配器：真正的逻辑仍在 [LocalSource.hgPlayLocal] 里（含设备身份、熔断、
/// 官网兜底）。这里只负责"把自己注册成一种源"。
/// 之所以不把 130 行逻辑搬过来：`_hgPlayInner` 依赖 6 个 static 私有成员，
/// 搬动等于同时改逻辑和结构，出问题分不清是哪一层。
class HgDramaSource implements DramaSource {
  @override
  String get id => SourceStore.hg;

  @override
  String get displayName => '红果';

  /// 红果不需要预热：目录是包内资产（`LocalSource.warmup` 已经负责），
  /// 设备身份按需注册。这里留空实现是因为 `implements` 不继承默认方法体。
  @override
  Future<void> warmup() async {}

  @override
  Future<PlaybackResult?> resolve({
    required String dramaId,
    required int ep,
    String quality = '',
    int line = -1,
  }) =>
      LocalSource.hgPlayLocal(dramaId, ep);
}

/// 首屏搜索结果的短缓存。
class _SearchCache {
  const _SearchCache(this.items, this.hasMore, this.next, this.at);
  final List<Map<String, dynamic>> items;
  final bool hasMore;
  final int next;
  final DateTime at;
}
