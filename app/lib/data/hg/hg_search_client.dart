// 红果「搜索」接口客户端（在线，走匿名设备 + 自有签名）。
//
// ## 为什么要有它
//
// 2026-11-28 之前，App 的红果搜索是**本地标题过滤**：只在内置的 6275 部里
// `title.contains(kw)`，永远搜不到新上线的剧。上游其实一直是通的
// （同日 `ohg search 总裁` 实测返回 95 集、97 集的新剧），缺的只是客户端
// 没发这个请求。
//
// ## 与播放通道的关系
//
// 搜索走 `search/tab/v`（v04.06.04 档签名，见 hg_search_sign.dart）；
// 播放走 `video_model/v1`（v04.10.03 档，见 hg_medusa.dart）。
// 两条通道**互不影响**：上游收紧播放时搜索照样能用，反之亦然。
//
// ## 设备
//
// 复用 `hg_reg` 注册的那台匿名设备（用户 2026-11-28 拍的板：共用一份档案）。
// 实测不需要 Cookie / ttreq，只要 device_id + iid + cdid + openudid。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import './hg_search_sign.dart';
import '../../infra/trace.dart';

/// B11：批量详情单批最多尝试次数。
///
/// 上游对该接口是**间歇性**回 `HTTP 200 + 0 字节`（T144 真机/探针复现：
/// 同一身份、同一路径、同一请求体，连续 3 次里 1~2 次为空，另外几次回
/// 1.1MB 正常 JSON）。这不是路径/签名/参数错误，靠客户端重试即可补齐。
const int hgDetailMaxAttempts = 3;

/// 只在「空正文」时重试；签名/参数/网络错误重试也不会变好。
bool shouldRetryDetailEmpty({
  required int attempts,
  required String error,
  int maxAttempts = hgDetailMaxAttempts,
}) =>
    attempts < maxAttempts && error.startsWith('post empty');

/// 一页搜索结果。
class HgSearchPage {
  const HgSearchPage({
    required this.items,
    required this.hasMore,
    required this.nextOffset,
  });

  /// 已经映射成项目内部卡片形状（与 `LocalSource._card` 同构，
  /// 上层 `VodCard.fromJson` 直接吃）。
  final List<Map<String, dynamic>> items;
  final bool hasMore;
  final int nextOffset;

  static const HgSearchPage empty =
      HgSearchPage(items: <Map<String, dynamic>>[], hasMore: false, nextOffset: 0);
}

/// 红果「系列剧」里的一季（详情页系列剧行 `plan/v1` 的 show_type=547）。
class HgSeason {
  const HgSeason({
    required this.seriesId,
    required this.title,
    required this.cover,
    required this.episodeCount,
    required this.seasonIndex,
    this.brief = '',
  });

  final String seriesId;
  final String title;
  final String cover;
  final int episodeCount;
  final int seasonIndex;

  /// 这一季的简介：官方系列行里的 `video_desc`（2026-12-28 补：之前没读，
  /// 导致系列补齐出来的第 10 季以后卡片没有简介）。
  final String brief;
}

class _SeasonsCache {
  const _SeasonsCache(this.list, this.at);
  final List<HgSeason> list;
  final DateTime at;
}

class HgSearchClient {
  HgSearchClient._();

  /// 最近一次失败原因（给调试桥与单测用；成功时清空）。
  static String lastError = '';

  /// 综合 tab（`search/tab/v` 的 tab_type）。
  static const String _tabAll = '11';

  static const String _pathSearch = '/reading/bookapi/search/tab/v';
  static const String _pathSuggest = '/reading/bookapi/search/suggest/v1/';
  static const String _pathHot = '/reading/bookapi/plan/v1/';

  /// 系列剧行：`/reading/bookapi/plan/v1/`，`from=single_col_same_ip_series`。
  ///
  /// 红果详情页的「系列剧」胶囊读的就是这一行（openhongguo 的 `seasons()`
  /// 走同一接口）。**它是唯一实时跟着官方走的入口**：官方上一季，这里
  /// 就多一条，不用等内置目录更新。
  ///
  /// 缓存 [seasonsTtl]（30 分钟，内存）——官方上新一季最多 30 分钟跟上。
  ///
  /// 返回**全部**季（含 `episode_cnt=0` 的预约态）：搜索页把它显示成灰色
  /// 「预约」占位卡（龙哥 2026-12-28 13:16 定）；只想拿已上线的调用方用
  /// [visibleSeasons] 过滤。
  static const Duration seasonsTtl = Duration(minutes: 30);
  static final Map<String, _SeasonsCache> _seasonsCache =
      <String, _SeasonsCache>{};

  /// 磁盘缓存（2026-12-28 龙哥定「也加上缓存」）：跨进程重启仍有效，
  /// 过期时间沿用内存里的 [seasonsTtl]（每条带写入时间 at，超 30 分钟不读）。
  /// SharedPreferences 存一个 JSON 数组：`[{at, sids[], list[[sid,title,
  /// cover,ep,idx,brief], ...]}]`（同一系列只存一份，sids 记所有共用它的 sid）。
  ///
  /// v2：每条加了第 6 项 brief（video_desc 简介）。v1 的旧盘缓存没有简介，
  /// 换 key 直接作废（否则旧缓存命中会导致简介又空掉）。
  static const String _seasonsDiskKey = 'hg_seasons_cache_v2';
  static bool _seasonsDiskLoaded = false;

  static Future<void> _loadSeasonsDisk() async {
    if (_seasonsDiskLoaded) return;
    _seasonsDiskLoaded = true;
    try {
      final sp = await SharedPreferences.getInstance();
      final raw = sp.getString(_seasonsDiskKey);
      if (raw == null || raw.isEmpty) return;
      final j = jsonDecode(raw);
      if (j is! List) return;
      final now = DateTime.now();
      for (final e in j) {
        if (e is! Map) continue;
        final at = DateTime.fromMillisecondsSinceEpoch(
            (e['at'] as num?)?.toInt() ?? 0);
        if (now.difference(at) >= seasonsTtl) continue;
        final rows = e['list'];
        final sids = e['sids'];
        if (rows is! List || sids is! List || rows.isEmpty) continue;
        final list = <HgSeason>[];
        for (final r in rows) {
          if (r is! List || r.length < 5) continue;
          list.add(HgSeason(
            seriesId: '${r[0]}',
            title: '${r[1]}',
            cover: '${r[2]}',
            episodeCount: (r[3] as num?)?.toInt() ?? 0,
            seasonIndex: (r[4] as num?)?.toInt() ?? 0,
            brief: r.length > 5 ? '${r[5]}' : '',
          ));
        }
        if (list.isEmpty) continue;
        final entry = _SeasonsCache(list, at);
        for (final s in sids) {
          _seasonsCache['$s'] = entry;
        }
      }
      trace('hgseasons.diskload', 'n=${_seasonsCache.length}');
    } catch (_) {}
  }

  static Future<void> _saveSeasonsDisk() async {
    try {
      final sp = await SharedPreferences.getInstance();
      final now = DateTime.now();
      final groups = <Map<String, dynamic>>[];
      final visited = Set<_SeasonsCache>.identity();
      for (final e in _seasonsCache.values) {
        if (!visited.add(e)) continue;
        if (now.difference(e.at) >= seasonsTtl) continue;
        final sids = <String>[
          for (final kv in _seasonsCache.entries)
            if (identical(kv.value, e)) kv.key,
        ];
        groups.add(<String, dynamic>{
          'at': e.at.millisecondsSinceEpoch,
          'sids': sids,
          'list': [
            for (final s in e.list)
              <dynamic>[
                s.seriesId,
                s.title,
                s.cover,
                s.episodeCount,
                s.seasonIndex,
                s.brief,
              ],
          ],
        });
      }
      await sp.setString(_seasonsDiskKey, jsonEncode(groups));
    } catch (_) {}
  }

  /// 取一个系列的当前全部「已上线」季（按季号升序）。
  ///
  /// 传任意一季的 seriesId 都行（官方按系列聚合）。失败返回空列表。
  static Future<List<HgSeason>> seasons(
    String seriesId, {
    required String deviceId,
    required String iid,
    required String cdid,
    required String openudid,
  }) async {
    final sid = seriesId.trim();
    if (sid.isEmpty) return const <HgSeason>[];
    await _loadSeasonsDisk();
    final hit = _seasonsCache[sid];
    if (hit != null && DateTime.now().difference(hit.at) < seasonsTtl) {
      trace('hgseasons.cache', 'sid=$sid n=${hit.list.length}');
      return hit.list;
    }
    final sw = Stopwatch()..start();
    try {
      // 参数顺序照 openhongguo 的 SignedSeasonPairs（顺序参与签名）。
      final pairs = <List<String>>[
        ..._devicePairs(deviceId, iid, cdid, openudid),
        <String>['book_id', sid],
        <String>['from', 'single_col_same_ip_series'],
        <String>['scene', '10'],
        <String>['session_uuid', _uuid4()],
        <String>['user_is_login', '0'],
        <String>['filter_ids', sid],
      ];
      final js = await _get(_pathHot, pairs, deviceId);
      if (js == null) {
        trace('hgseasons.fail',
            'sid=$sid ${sw.elapsedMilliseconds}ms err=$lastError');
        return const <HgSeason>[];
      }
      final all = parseSeasonsResponse(js);
      final entry = _SeasonsCache(all, DateTime.now());
      _seasonsCache[sid] = entry;
      // 同系列各季共用一份缓存：拿另一季的 sid 再问不会再打上游。
      for (final s in all) {
        _seasonsCache[s.seriesId] = entry;
      }
      trace('hgseasons.ok', 'sid=$sid n=${all.length} ${sw.elapsedMilliseconds}ms');
      unawaited(_saveSeasonsDisk());
      return all;
    } catch (e) {
      trace('hgseasons.err', 'sid=$sid $e');
      return const <HgSeason>[];
    }
  }

  /// 解析 `plan/v1` 的系列剧行（`show_type=547`，`video_data` 每行一季）。
  ///
  /// 纯函数，单测直接吃；生产走 [seasons]。
  static List<HgSeason> parseSeasonsResponse(Map<String, dynamic> js) {
    final data = js['data'];
    if (data is! List) return const <HgSeason>[];
    final out = <HgSeason>[];
    final seen = <String>{};
    for (final cell in data) {
      if (cell is! Map) continue;
      if ('${cell['show_type'] ?? ''}' != '547') continue;
      final rows = cell['video_data'];
      if (rows is! List) continue;
      for (final r in rows) {
        if (r is! Map) continue;
        final id = '${r['series_id'] ?? ''}'.trim();
        final title = '${r['title'] ?? ''}'.trim();
        if (id.isEmpty || title.isEmpty) continue;
        if (!seen.add(id)) continue;
        out.add(HgSeason(
          seriesId: id,
          title: title,
          cover: '${r['cover'] ?? ''}',
          episodeCount: (r['episode_cnt'] as num?)?.toInt() ?? 0,
          seasonIndex: (r['season_index'] as num?)?.toInt() ?? 0,
          brief: '${r['video_desc'] ?? ''}'.trim(),
        ));
      }
    }
    out.sort((a, b) {
      final d = a.seasonIndex - b.seasonIndex;
      return d != 0 ? d : a.seriesId.compareTo(b.seriesId);
    });
    return out;
  }

  /// 只留已上线（有集数）的季：预约态（`episode_cnt=0`，如第 12 季）不展示。
  static List<HgSeason> visibleSeasons(List<HgSeason> all) => <HgSeason>[
        for (final s in all)
          if (s.episodeCount > 0) s,
      ];

  static String _uuid4() {
    final r = Random.secure();
    final b = List<int>.generate(16, (_) => r.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    String h(int s, int e) => b
        .sublist(s, e)
        .map((x) => x.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${h(0, 4)}-${h(4, 6)}-${h(6, 8)}-${h(8, 10)}-${h(10, 16)}';
  }
  /// 批量详情：`POST /novel/player/multi_video_detail/v1/`。
  ///
  /// T139 M5 修正：原来写的是 `.../multi_video_detail/player/v1`（多了一段
  /// `player`）。参考实现（dddmiku/hongguo-desktop `hongguo.py` 与
  /// sunnysky123/hongguo-web `client.js`）都是 `.../multi_video_detail/v1/`；
  /// 后者还记录了旧 `.../preload/v1` 静默回 HTTP 200 + 0 字节空正文，
  /// 与 T134 trace 里 17 次 `hgsearch.detail ... got=0`、无 error 文本一致。
  static const String _pathBatch = '/novel/player/multi_video_detail/v1/';

  /// 批量详情一次最多 10 部（服务端收 20，但匿名设备 10 更稳）。
  static const int _batchSize = 10;
  static const String _host = HgSearchSign.apiHost;

  /// 搜索。失败返回 null（调用方回落到内置目录的标题匹配）。
  ///
  /// [deviceId]/[iid]/[cdid]/[openudid] 来自 `hg_reg` 的匿名档案。
  static Future<HgSearchPage?> search(
    String keyword, {
    required String deviceId,
    required String iid,
    required String cdid,
    required String openudid,
    int count = 20,
    int offset = 0,
    int maxPages = 1,
  }) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return HgSearchPage.empty;
    lastError = '';
    final sw = Stopwatch()..start();
    try {
      final pairs = <List<String>>[
        ..._devicePairs(deviceId, iid, cdid, openudid),
        <String>['query', kw],
        <String>['tab_type', _tabAll],
        <String>['count', '$count'],
        <String>['offset', '$offset'],
        <String>['use_correct', 'true'],
        <String>['bookshelf_search_plan', '4'],
        <String>['search_source', '1'],
        <String>['tab_name', 'feed'],
        <String>['bookstore_tab', '16'],
        <String>['user_is_login', '0'],
      ];
      // 服务端一页只回 5~20 行，且跨页会重复，所以这里自己翻几页并去重
      // （与 openhongguo 的 SearchPager 同一套做法）。
      final items = <Map<String, dynamic>>[];
      final seen = <int>{};
      var cursor = offset;
      var hasMore = false;
      var pages = 0;
      while (pages < maxPages) {
        final js = await _get(_pathSearch, pairs, deviceId, offset: cursor);
        if (js == null) {
          if (items.isEmpty) {
            trace('hgsearch.fail', 'kw=$kw ${sw.elapsedMilliseconds}ms');
            return null;
          }
          break;
        }
        final page = _parse(js, count);
        for (final it in page.items) {
          final id = it['id'] as int;
          if (seen.add(id)) items.add(it);
        }
        hasMore = page.hasMore;
        pages++;
        if (!page.hasMore || page.nextOffset <= cursor) break;
        cursor = page.nextOffset;
      }
      if (items.isEmpty) {
        lastError = 'parse empty';
        trace('hgsearch.empty', 'kw=$kw');
        return HgSearchPage.empty;
      }
      trace('hgsearch.ok',
          'kw=$kw pages=$pages n=${items.length} more=$hasMore ${sw.elapsedMilliseconds}ms');
      return HgSearchPage(items: items, hasMore: hasMore, nextOffset: cursor);
    } catch (e) {
      lastError = '$e';
      trace('hgsearch.err', '$e');
      return null;
    }
  }

  /// 搜索联想词。失败返回空列表（搜索结果不受影响）。
  static Future<List<String>> suggest(
    String prefix, {
    required String deviceId,
    required String iid,
    required String cdid,
    required String openudid,
  }) async {
    final kw = prefix.trim();
    if (kw.isEmpty) return const <String>[];
    try {
      final pairs = <List<String>>[
        ..._devicePairs(deviceId, iid, cdid, openudid),
        <String>['query', kw],
        <String>['count', '10'],
        <String>['search_source', '1'],
        <String>['user_is_login', '0'],
      ];
      final js = await _get(_pathSuggest, pairs, deviceId);
      if (js == null) return const <String>[];
      final out = <String>[];
      void walk(dynamic node, int depth) {
        if (depth > 4 || out.length >= 10) return;
        if (node is List) {
          for (final e in node) {
            walk(e, depth + 1);
          }
        } else if (node is Map) {
          final word = node['word'] ?? node['query'] ?? node['text'];
          if (word is String && word.trim().isNotEmpty) {
            out.add(word.trim());
          }
          for (final v in node.values) {
            walk(v, depth + 1);
          }
        }
      }

      walk(js, 0);
      return out.toSet().take(10).toList();
    } catch (_) {
      return const <String>[];
    }
  }

  /// 解析入口（单测用；生产走 [search]）。
  static HgSearchPage parseResponse(Map<String, dynamic> js, {int count = 20}) =>
      _parse(js, count);

  /// series_id 必须是 19 位数字（T138：suggest 里 `series_id_str` 不存在，
  /// 数值来自 `video_data.series_id` 或 `keyword`；非 19 位数字一律不要）。
  static final RegExp _sid19 = RegExp(r'^\d{19}$');

  static bool isValidSeriesId(String v) => _sid19.hasMatch(v.trim());

  /// 名称索引：`search/suggest/v1` → `data.query_result_v2[]` 里的
  /// `word_type_str == "short_play_name"` 条目（T138 实测口径）。
  ///
  /// 不按数值 `word_type` 过滤：T138「总裁」返回里 `word_type=2` 同时对应
  /// title 3 条与 short_play_name 7 条，分不开。
  ///
  /// sid 取法：`video_data.series_id ?? keyword`（并校验 19 位数字）；
  /// 没有 `series_id_str` 这个字段，不要找。
  ///
  /// 无 `video_data` 的条目只有 name/keyword/pic_url/sug_abstract：这里标
  /// `needsFill=true`、封面留空、remark 写「需补全」，由 M5 用 sid 调详情
  /// 补封面 / 集数 / 简介；不当作完整卡展示。
  static Future<List<Map<String, dynamic>>> nameIndex(
    String keyword, {
    required String deviceId,
    required String iid,
    required String cdid,
    required String openudid,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const <Map<String, dynamic>>[];
    try {
      final pairs = <List<String>>[
        ..._devicePairs(deviceId, iid, cdid, openudid),
        <String>['query', kw],
        // T138：count 固定 10 条，count=50 无效（仍回 10 条），不试放大。
        <String>['count', '10'],
        <String>['search_source', '1'],
        <String>['user_is_login', '0'],
      ];
      final js = await _get(_pathSuggest, pairs, deviceId).timeout(timeout);
      if (js == null) return const <Map<String, dynamic>>[];
      final out = parseNameIndex(js);
      var need = 0;
      for (final it in out) {
        if (it['needsFill'] == true) need++;
      }
      trace('hgsearch.nameindex',
          'kw=$kw n=${out.length} needsFill=$need');
      return out;
    } catch (e) {
      trace('hgsearch.nameindex.err', 'kw=$kw $e');
      return const <Map<String, dynamic>>[];
    }
  }

  /// 解析 `search/suggest/v1` 返回（单测直接吃）。规则见 [nameIndex]。
  static List<Map<String, dynamic>> parseNameIndex(Map<String, dynamic> js) {
    final data = js['data'];
    if (data is! Map) return const <Map<String, dynamic>>[];
    final list = data['query_result_v2'];
    if (list is! List) return const <Map<String, dynamic>>[];
    final out = <Map<String, dynamic>>[];
    final seen = <String>{};
    for (final raw in list) {
      if (raw is! Map) continue;
      if ('${raw['word_type_str'] ?? ''}' != 'short_play_name') continue;
      final vdRaw = raw['video_data'];
      final vd = vdRaw is Map ? vdRaw : null;
      // sid = video_data.series_id ?? keyword，且必须是 19 位数字。
      final sid = '${vd?['series_id'] ?? raw['keyword'] ?? ''}'.trim();
      if (!isValidSeriesId(sid)) continue;
      // 1001 切片不并入搜索结果（T138 都钊首条话题切片）。
      if (vd != null && '${vd['content_type'] ?? ''}' == '1001') continue;
      final title = '${vd?['title'] ?? raw['name'] ?? ''}'.trim();
      if (title.isEmpty) continue;
      if (!seen.add(sid)) continue;
      final needsFill = vd == null;
      final card = _card(
        sid: sid,
        title: title,
        cover: needsFill ? '' : '${vd['cover'] ?? ''}',
        episodes:
            needsFill ? 0 : (vd['episode_cnt'] as num?)?.toInt() ?? 0,
        heat: '',
      );
      card['source'] = '在线';
      card['needsFill'] = needsFill;
      if (needsFill) {
        card['remark'] = '需补全';
        card['suggestKey'] = '${raw['keyword'] ?? ''}';
      }
      out.add(card);
    }
    return out;
  }

  /// 搜索页热搜（猜你想搜 + 热搜榜）。
  ///
  /// 走 `/reading/bookapi/plan/v1/`，返回的 `data[].lynx_data` 是一段
  /// 「字符串里套 JSON」的渲染数据，这里只抽剧名/id/热度，够空态展示即可。
  static Future<List<Map<String, dynamic>>> hot({
    required String deviceId,
    required String iid,
    required String cdid,
    required String openudid,
  }) async {
    try {
      final pairs = <List<String>>[
        ..._devicePairs(deviceId, iid, cdid, openudid),
        <String>['user_is_login', '0'],
        <String>['bookstore_tab', '16'],
        <String>['bookstore_tab_type', '16'],
        <String>['scene', '10'],
        <String>['limit', '0'],
        <String>['tab_name', 'feed'],
        <String>['from', 'search_input_page'],
        <String>['query_history_removed', 'false'],
        <String>['offset', '0'],
        <String>['search_middle_page_version', '4'],
        <String>['search_source', '1'],
        <String>['new_search_middle_page', 'true'],
        <String>['hot_word_exchange', 'false'],
      ];
      final js = await _get(_pathHot, pairs, deviceId);
      if (js == null) return const <Map<String, dynamic>>[];
      return _parseHot(js);
    } catch (e) {
      lastError = 'hot $e';
      return const <Map<String, dynamic>>[];
    }
  }

  /// 批量取剧集详情（简介 / 标签 / 热度）。
  ///
  /// 搜索接口本身只给标题、封面、集数——**不带简介**。简介在详情接口里，
  /// 单部一把的话 20 条要 20 次请求；这里用官方的批量详情，10 部一次。
  ///
  /// 返回 `{sid: {brief, tags, title, cover, ep}}`，拿不到的 id 不出现。
  static Future<Map<String, Map<String, dynamic>>> details(
    List<String> ids, {
    required String deviceId,
    required String iid,
    required String cdid,
    required String openudid,
  }) async {
    final out = <String, Map<String, dynamic>>{};
    final uniq = <String>[];
    final seen = <String>{};
    for (final id in ids) {
      if (id.isNotEmpty && seen.add(id)) uniq.add(id);
    }
    if (uniq.isEmpty) return out;
    final pairs = _devicePairs(deviceId, iid, cdid, openudid);
    for (var start = 0; start < uniq.length; start += _batchSize) {
      final end = (start + _batchSize) > uniq.length ? uniq.length : start + _batchSize;
      final chunk = uniq.sublist(start, end);
      final body = utf8.encode(jsonEncode(<String, dynamic>{
        'biz_param': <String, dynamic>{
          'detail_page_version': 0,
          'disable_digg_stat': false,
          'disable_video_relate_book': false,
          'need_all_video_definition': false,
          'need_mp4_align': false,
          'screen_width_px': '900',
          'source': 7,
          'use_os_player': false,
          'use_server_dns': false,
        },
        // 参考实现（hongguo-web client.js）是 `preload`；旧值是 `player`。
        'dr_scene': 'preload',
        'series_id': chunk.join(','),
      }));
      Map<String, dynamic>? js;
      for (var attempt = 1; attempt <= hgDetailMaxAttempts; attempt++) {
        js = await _post(_pathBatch, pairs, body, deviceId);
        if (js != null) break;
        if (!shouldRetryDetailEmpty(attempts: attempt, error: lastError)) {
          break;
        }
        trace('hgsearch.detail.retry',
            'attempt=$attempt ids=${chunk.length} err=$lastError');
        // 给上游节点一点缓冲；同一秒内连续打，空正文概率更高。
        await Future<void>.delayed(Duration(milliseconds: 200 * attempt));
      }
      if (js == null) continue;
      out.addAll(parseDetailsResponse(js));
    }
    trace('hgsearch.detail', 'ids=${uniq.length} got=${out.length}');
    return out;
  }

  /// 解析批量详情返回（单测直接吃）。
  ///
  /// 结构：`data[sid].video_data` → `series_intro / series_title /
  /// series_cover / episode_cnt / secondary_infos[]`。
  /// 失败 / 空 data / 没有 video_data 一律返回空 map（调用方不显示简介，
  /// 不假装有）。
  static Map<String, Map<String, dynamic>> parseDetailsResponse(
      Map<String, dynamic> js) {
    final out = <String, Map<String, dynamic>>{};
    final data = js['data'];
    if (data is! Map) return out;
    data.forEach((key, value) {
      if (value is! Map) return;
      final vd = value['video_data'];
      if (vd is! Map) return;
      final sid = '${vd['series_id'] ?? key}'.trim();
      if (sid.isEmpty) return;
      final tags = <String>[];
      final actors = <String>[];
      final infos = vd['secondary_infos'];
      if (infos is List) {
        for (final t in infos) {
          if (t is! Map) continue;
          var c = '${t['content'] ?? ''}'.trim();
          if (c.isEmpty) continue;
          // 「角色·陈叶」「演员·李佳轩」是演员，「全135集」是集数胶囊 ——
          // 都不该混进题材标签里。
          if (RegExp(r'^全\d+集$').hasMatch(c)) continue;
          if (RegExp(r'^\d+(\.\d+)?分$').hasMatch(c)) continue;
          if (c.startsWith('角色·') || c.startsWith('演员·')) {
            c = c.substring(3).trim();
            for (final name in c.split(RegExp(r'[\s、,，/]+'))) {
              if (name.isNotEmpty && !actors.contains(name)) actors.add(name);
            }
            continue;
          }
          if (!tags.contains(c)) tags.add(c);
        }
      }
      // `series_sub_title_list` 是副标题列表（「全77集」这类），
      // 混进标签会很吵，不用它。
      out[sid] = <String, dynamic>{
        'brief': '${vd['series_intro'] ?? ''}'.trim(),
        'tags': tags.take(6).toList(),
        'actors': actors.take(6).toList(),
        'title': '${vd['series_title'] ?? ''}'.trim(),
        'cover': '${vd['series_cover'] ?? ''}',
        'ep': (vd['episode_cnt'] as num?)?.toInt() ?? 0,
        'heat': (vd['hot_score'] as num?)?.toInt() ?? 0,
      };
    });
    return out;
  }

  // ------------------------------------------------------------ 内部

  /// 照 openhongguo 的 `DeviceQueryPairs` 排；**顺序参与签名**，不要重排。
  static List<List<String>> _devicePairs(
      String deviceId, String iid, String cdid, String openudid) {
    return <List<String>>[
      <String>['iid', iid],
      <String>['device_id', deviceId],
      <String>['ac', 'wifi'],
      <String>['channel', 'xiaomi_8662_64'],
      <String>['aid', '8662'],
      <String>['app_name', 'novelread'],
      <String>['cdid', cdid],
      <String>['version_code', '73932'],
      <String>['version_name', HgSearchSign.appVersionName],
      <String>['device_platform', 'android'],
      <String>['os', 'android'],
      <String>['ssmix', 'a'],
      <String>['device_type', '23127PN0CC'],
      <String>['device_brand', 'Xiaomi'],
      <String>['language', 'zh'],
      <String>['os_api', '34'],
      <String>['os_version', '14'],
      <String>['manifest_version_code', '73932'],
      <String>['resolution', '1200*2670'],
      <String>['dpi', '460'],
      <String>['update_version_code', '73932'],
      <String>['host_abi', 'arm64-v8a'],
      <String>['dragon_device_type', 'phone'],
      <String>['pv_player', '73932'],
      <String>['compliance_status', '0'],
      <String>['need_personal_recommend', '1'],
      <String>['player_so_load', '1'],
      <String>['is_android_pad_screen', '0'],
      <String>['openudid', openudid],
    ];
  }

  static Future<Map<String, dynamic>?> _get(
      String path, List<List<String>> pairs, String deviceId,
      {int? offset}) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final effective = offset == null
        ? pairs
        : <List<String>>[
            for (final p in pairs)
              if (p[0] == 'offset') <String>['offset', '$offset'] else p,
          ];
    final signed = HgSearchSign.signGet(
      path: path,
      pairs: effective,
      deviceId: deviceId,
      nowMs: nowMs,
    );
    final url = 'https://$_host$path?${signed.query}';
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    try {
      final req = await client.getUrl(Uri.parse(url));
      signed.headers.forEach(req.headers.set);
      req.headers.set('User-Agent', HgSearchSign.ua);
      req.headers.set('x-ss-dp', '8662');
      req.headers.set('lc', '101');
      // 客户端习惯用「毫秒-随机数」；不影响签名，只是让请求看着像官方客户端。
      req.headers.set('x-reading-request',
          '$nowMs-${(nowMs % 1000000) + 1}');
      // 弱网兜底：整体 5 秒没回就放弃（首页本地结果已经先出了，别让用户干等）。
      final resp = await req.close().timeout(const Duration(seconds: 5));
      final raw = await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
      if (raw.isEmpty) {
        lastError = 'empty body ${resp.statusCode}';
        trace('hgsearch.empty', 'code=${resp.statusCode}');
        return null;
      }
      var plain = raw;
      if (raw.length > 2 && raw[0] == 0x1f && raw[1] == 0x8b) {
        try {
          plain = gzip.decode(raw);
        } catch (e) {
          // HttpClient 默认已自动解压；走到这里说明是二次解压，直接用原字节。
          trace('hgsearch.gzip', '$e');
        }
      }
      final js = jsonDecode(utf8.decode(plain, allowMalformed: true));
      if (js is! Map) {
        lastError = 'not a map: ${js.runtimeType}';
        return null;
      }
      final code = '${js['code'] ?? ''}';
      if (code.isNotEmpty && code != '0') {
        lastError = 'code=$code msg=${js['message']}';
        trace('hgsearch.code', code);
        return null;
      }
      return Map<String, dynamic>.from(js);
    } catch (e) {
      lastError = '$e';
      trace('hgsearch.http', '$e');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<Map<String, dynamic>?> _post(String path,
      List<List<String>> pairs, List<int> body, String deviceId) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final signed = HgSearchSign.signPost(
      path: path,
      pairs: pairs,
      body: body,
      deviceId: deviceId,
      nowMs: nowMs,
    );
    final url = 'https://$_host$path?${signed.query}';
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    try {
      final req = await client.postUrl(Uri.parse(url));
      signed.headers.forEach(req.headers.set);
      req.headers.set('User-Agent', HgSearchSign.ua);
      req.headers.set('x-ss-dp', '8662');
      req.headers.set('lc', '101');
      req.headers.set('x-reading-request', '$nowMs-${(nowMs % 1000000) + 1}');
      // 必须显式给 Content-Length：不给的话 Dart 会走 chunked，
      // 上游网关对 chunked 的 POST 直接回 200 + 空正文（实测）。
      req.contentLength = body.length;
      req.add(body);
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final raw = await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
      if (raw.isEmpty) {
        lastError = 'post empty ${resp.statusCode}';
        // T134 的 got=0 没有 error 文本，就是因为这里静默返回：把状态码
        // 打出来，下次定位路径/参数/被拒不用再猜。
        trace('hgsearch.post.empty', 'status=${resp.statusCode}');
        return null;
      }
      var plain = raw;
      if (raw.length > 2 && raw[0] == 0x1f && raw[1] == 0x8b) {
        try {
          plain = gzip.decode(raw);
        } catch (_) {}
      }
      final js = jsonDecode(utf8.decode(plain, allowMalformed: true));
      if (js is! Map) return null;
      final code = '${js['code'] ?? ''}';
      if (code.isNotEmpty && code != '0') {
        lastError = 'post code=$code';
        trace('hgsearch.post.code',
            'code=$code msg=${js['message'] ?? ''}');
        return null;
      }
      return Map<String, dynamic>.from(js);
    } catch (e) {
      lastError = 'post $e';
      trace('hgsearch.post', '$e');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 解析 `search_tabs`，抽综合 tab 的剧集卡片。
  ///
  /// 结构（2026-11-28 实测）：
  /// ```
  /// { code: 0, search_tabs: [
  ///     { tab_type: 11, has_more, next_offset,
  ///       data: [ { video_data: [ { title, cover, series_id, episode_cnt, ... } ] } ] },
  ///     ... 小说/用户/听书 tab（不要）
  /// ] }
  /// ```
  static HgSearchPage _parse(Map<String, dynamic> js, int count) {
    final tabs = js['search_tabs'];
    if (tabs is! List) return HgSearchPage.empty;
    for (final t in tabs) {
      if (t is! Map) continue;
      if ('${t['tab_type']}' != _tabAll) continue;
      final rows = t['data'];
      final items = <Map<String, dynamic>>[];
      final seen = <String>{};
      if (rows is List) {
        for (final row in rows) {
          if (row is! Map) continue;
          final vids = row['video_data'];
          if (vids is List) {
            for (final v in vids) {
              if (v is! Map) continue;
              _addVideo(items, seen, v);
            }
          }
          // 有些行把剧卡塞在 book_data 里（搜「小说」时才有），跳过。
        }
      }
      return HgSearchPage(
        items: items,
        hasMore: t['has_more'] == true,
        nextOffset: int.tryParse('${t['next_offset'] ?? ''}') ?? 0,
      );
    }
    return HgSearchPage.empty;
  }

  static void _addVideo(
      List<Map<String, dynamic>> out, Set<String> seen, Map v) {
    // 综合 tab 是平铺字段（series_id / title / cover / episode_cnt）；
    // 视频 tab 会把剧名嵌进 video_detail，个别卡片再嵌一层 cards。
    final detail = v['video_detail'];
    final d = detail is Map ? detail : null;

    // T134/T138：搜索页会混进 1001 切片（没有 episode_cnt、不是可播正剧）。
    // 1001 不并入搜索结果；content_type=1 且带 episode_cnt 的仍是正剧
    // （T138 韦大人奉旨娶亲就是 content_type=1 / 81 集，真机首帧 PASS），
    // 不能一刀切成只要 1004，否则 6 个演员词全空。
    final ct = '${v['content_type'] ?? d?['content_type'] ?? ''}';
    if (ct == '1001') return;

    var sid = '${v['series_id'] ?? ''}';
    var title = '${v['title'] ?? ''}'.trim();
    var cover = '${v['cover'] ?? ''}';
    var eps = (v['episode_cnt'] as num?)?.toInt() ?? 0;
    var heat = '${v['rec_text'] ?? ''}';

    if ((sid.isEmpty || title.isEmpty) && d != null) {
      sid = '${d['series_id'] ?? ''}';
      title = '${d['title'] ?? ''}'.trim();
      cover = '${d['cover'] ?? d['cover_url'] ?? cover}';
      eps = (d['episode_count'] as num?)?.toInt() ?? eps;
    }
    // 单页只收能解析出 series_id 的条目（非数字 / 0 一律不要）。
    final sidNum = int.tryParse(sid);
    if (sid.isNotEmpty && title.isNotEmpty && sidNum != null && sidNum > 0) {
      if (seen.add(sid)) {
        out.add(_card(
            sid: sid, title: title, cover: cover, episodes: eps, heat: heat));
      }
      return;
    }

    // 上一层没拿到，再看卡片的子列表。
    final cards = d?['cards'];
    if (cards is List) {
      for (final c in cards) {
        if (c is! Map) continue;
        var cid = '${c['series_id_str'] ?? ''}';
        if (cid.isEmpty) cid = '${c['series_id'] ?? ''}';
        final ctitle = '${c['title'] ?? ''}'.trim();
        final cidNum = int.tryParse(cid);
        if (cid.isEmpty || ctitle.isEmpty || cidNum == null || cidNum <= 0) {
          continue;
        }
        final cct = '${c['content_type'] ?? ''}';
        if (cct == '1001') continue;
        if (!seen.add(cid)) continue;
        out.add(_card(
          sid: cid,
          title: ctitle,
          cover: '${c['cover'] ?? ''}',
          episodes: (c['episode_count'] as num?)?.toInt() ?? 0,
          heat: '',
        ));
      }
    }
  }

  /// 从 plan 响应里抽热搜条目。
  ///
  /// `data[].lynx_data` 是字符串；不同 cell_name 结构不同，所以走「递归找
  /// video_data 数组」的宽松解析，拿不到就返回空，不抛。
  static List<Map<String, dynamic>> _parseHot(Map<String, dynamic> js) {
    final out = <Map<int, Map<String, dynamic>>>[];
    final data = js['data'];
    if (data is! List) return const <Map<String, dynamic>>[];

    void collect(dynamic node, int depth) {
      if (depth > 6) return;
      if (node is String) {
        final t = node.trim();
        if (t.startsWith('{') || t.startsWith('[')) {
          try {
            collect(jsonDecode(t), depth + 1);
          } catch (_) {}
        }
        return;
      }
      if (node is List) {
        for (final e in node) {
          collect(e, depth + 1);
        }
        return;
      }
      if (node is! Map) return;
      final vids = node['video_data'];
      if (vids is List && vids.isNotEmpty) {
        final bucket = <int, Map<String, dynamic>>{};
        for (final v in vids) {
          if (v is! Map) continue;
          final sid = '${v['series_id'] ?? ''}';
          final title = '${v['title'] ?? ''}'.trim();
          if (sid.isEmpty || title.isEmpty) continue;
          final id = int.tryParse(sid) ?? 0;
          if (id == 0) continue;
          bucket[id] = _card(
            sid: sid,
            title: title,
            cover: '${v['cover'] ?? ''}',
            episodes: (v['episode_cnt'] as num?)?.toInt() ?? 0,
            heat: '${v['rec_text'] ?? v['card_tips'] ?? ''}',
          );
        }
        if (bucket.isNotEmpty) out.add(bucket);
      }
      for (final v in node.values) {
        collect(v, depth + 1);
      }
    }

    collect(data, 0);
    final merged = <int, Map<String, dynamic>>{};
    for (final bucket in out) {
      merged.addAll(bucket);
    }
    return merged.values.take(20).toList();
  }

  static Map<String, dynamic> _card({
    required String sid,
    required String title,
    required String cover,
    required int episodes,
    required String heat,
  }) {
    return <String, dynamic>{
      'id': int.tryParse(sid) ?? 0,
      'name': title,
      'cover': cover,
      'brief': '',
      'remark': episodes > 0 ? '全$episodes集' : '红果',
      'year': 0,
      'area': '',
      'actor': '',
      'director': '',
      'stars': 0,
      'clazz': '短剧',
      'cate': '短剧',
      'ctype': '短剧',
      'heat': heat,
      'heatNum': 0,
      'like': 0,
      'badge': '',
      'tags': const <String>[],
      'season': '',
      'vertical': true,
      'hg': 1,
      'recFrom': 101,
      'source': '在线',
      'needsFill': false,
    };
  }
}
