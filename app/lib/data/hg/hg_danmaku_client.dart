// 红果官方弹幕（T69，2026-12-11）。
//
// ## 数据从哪来
//
// 上游 `POST https://reading.snssdk.com/novel/commentapi/comment/list/<vid>/v1/`，
// 按 **30 秒一窗**下发：`business_param.start_offset_time` 给窗起点，
// 响应里的 `data.extra.next_query_danmaku_list_time` 给**下一窗起点**。
//
// T67 在 PC 上把这个接口探穿了（`docs/RESULTS/djshort-T67.md`）：
//   · `x-argus` / `x-ladon` 用 4 字节时间戳**占位**就能过（上游根本不看内容）；
//   · 窗口宽度是 **30 秒**，不是 60；
//   · **一集 0 条是正常返回值**（那集平台没下发放），不能当失败重试；
//   · 匿名身份不带昵称头像，只能拿文本。
//
// ## 谁签名、谁发请求
//
// 签名在 JS（`FalconSign.buildDanmakuRequest` → bundle 的 `Ht()`），HTTP 在 Dart
// （`JsSigner.fetchDanmaku`）。原因见 `js_signer.dart` 的注释：bundle 的 `so()`
// 末尾用裸 `fetch`，QuickJS 没有 fetch。
//
// ## 分页纪律（T69 任务书原文）
//
//   · 起点 0，每窗 30 秒，`count=90`
//   · **下一窗起点取响应里的 `next_query_danmaku_list_time`**，绝不自己 `+60000`
//   · 最多 40 页 / 3000 条
//   · 连续 5 个空窗就停（空窗 ≠ 失败）
//   · 页间隔 120ms
//
// ## 缓存
//
// 成功 5 分钟 / 0 条 5 分钟（空态也是一种「已知答案」）/ 失败 15 秒（失败要
// 快重试，但也不能每次进详情页都打一发）。
library;

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../domain/models/danmu.dart';
import '../../infra/js_signer.dart';
import '../../infra/trace.dart';
import '../local/local_source.dart';
import 'hg_series_client.dart';

/// 一页（一窗）弹幕的取数函数。默认实现是 [HgDanmakuClient._httpPage]；
/// 单测注入假响应，不打真接口。
typedef DanmakuPageFetch = Future<Map<String, dynamic>?> Function({
  required String seriesId,
  required String videoId,
  required int startMs,
  required int durationMs,
  String cursor,
});

/// 解析后的一行 —— 比 [Danmaku] 多一个 `comment_id`，只在分页过程中用来去重。
///
/// 不往 `Danmaku` 上加字段：那个模型的契约是 `{time, text, color}`，
/// `DanmakuLayer` / 设置面板 / 发送链路全依赖它（任务书明确不许动）。
class DanmakuRow {
  const DanmakuRow({required this.id, required this.timeMs, required this.text});

  final String id;
  final int timeMs;
  final String text;

  double get timeSec => timeMs / 1000.0;

  Danmaku toDanmaku() =>
      Danmaku(time: timeSec, text: text, color: Danmaku.fallback);
}

class HgDanmakuClient {
  HgDanmakuClient._();

  /// 分时窗口宽度。T67 §4 实测：`offset_time` 严格落在 `[start, start+30000)`。
  static const int windowMs = 30000;

  /// 每页条数。与 bundle 里 `so()` 的 `count: 90` 一致（JS 侧硬编码，不可调）。
  static const int countPerPage = 90;

  static const int maxPages = 40;
  static const int maxItems = 3000;

  /// 连续多少个空窗就收工。注意：**空窗不是失败** —— 60 秒之后没弹幕是很常见的
  /// （T67 §4：vid ② 在 90000 / 150000 两个起点都是 0 条，`total` 也是 0）。
  static const int maxEmptyRun = 5;

  static const Duration pageGap = Duration(milliseconds: 120);

  /// 成功 / 空态缓存时长：5 分钟。
  static const Duration ttlOk = Duration(minutes: 5);

  /// 空态与成功同待遇 —— 一集没弹幕是「已知答案」，不是「没拿到」。
  static const Duration ttlEmpty = ttlOk;

  /// 失败缓存：15 秒。够挡住「连点两下进详情页」，又不至于卡住排障。
  static const Duration ttlFail = Duration(seconds: 15);

  /// 文本上限：与 bundle 里 `fetchAppDanmakuPage` 的 `slice(0, 180)` 对齐。
  static const int maxTextLen = 180;

  static final Map<String, _CacheEntry> _cache = <String, _CacheEntry>{};

  /// 同一集正在飞的请求（并发去重，见 [fetch]）。
  static final Map<String, Future<List<Danmaku>>> _inflight =
      <String, Future<List<Danmaku>>>{};

  // ── 对外 ────────────────────────────────────────────────────────────────

  /// 拉一整集的弹幕时间轴。
  ///
  /// [ep0] 是**0 基**集号（`detail_page._epIndex` 就是 0 基，别 +1 传进来）。
  /// [totalMs] 是整集时长（毫秒）；未知给 0 —— 窗口边界以服务端为准，这里只用来
  /// 判断「走没走过片尾」。
  ///
  /// 任何失败都返回**空列表**：弹幕是锦上添花，不能阻塞 UI、不能弹错误。
  static Future<List<Danmaku>> fetch({
    required String sid,
    required int ep0,
    required int totalMs,
    DanmakuPageFetch? page,
    int? nowMs,
  }) async {
    if (sid.isEmpty || ep0 < 0) return const <Danmaku>[];
    final sw = Stopwatch()..start();
    final at = nowMs ?? DateTime.now().millisecondsSinceEpoch;

    final vid = await _vidOf(sid, ep0);
    if (vid == null) {
      trace('danmu.fetch.fail', 'sid=$sid ep=$ep0 err=no_vid');
      return const <Danmaku>[];
    }

    final hit = _cache[vid];
    if (hit != null && at - hit.atMs < hit.ttl.inMilliseconds) {
      trace('danmu.cache.hit', 'vid=$vid n=${hit.items.length} '
          'age=${at - hit.atMs}ms');
      return hit.items;
    }

    // 同一集并发去重：进页瞬间 `_resetDanmu()` 与「时长首次上报」会各触发一次
    // `_loadDanmu`，两次都会落到这里（缓存还没写），第一版实测**真的打了双份**
    // （/trace 里两条 `danmu.fetch.start` 相隔 24ms）。挂 in-flight 后第二次直接
    // 复用第一次的 Future，网络量减半。
    final running = _inflight[vid];
    if (running != null) {
      trace('danmu.inflight.join', 'vid=$vid');
      return running;
    }

    trace('danmu.fetch.start', 'sid=$sid vid=$vid dur=$totalMs');
    final pageFn = page ?? _httpPage;
    final fut = drain(
      sid: sid,
      vid: vid,
      totalMs: totalMs,
      page: pageFn,
      nowMs: at,
      log: (tag, msg) => trace(tag, msg),
    );
    _inflight[vid] = fut;
    List<Danmaku> items;
    try {
      items = await fut;
    } finally {
      _inflight.remove(vid);
    }
    final ms = sw.elapsedMilliseconds;

    // 空态也缓存 5 分钟：一集 0 条是正常返回值（T67 §5.3），反复请求没有意义。
    final ttl = ttlEmpty;
    _remember(vid, items, ttl, at);
    trace('danmu.fetch.done', 'n=${items.length} ms=$ms');
    return items;
  }

  /// 单测入口：跑完分页循环，不碰缓存、不碰设备。
  @visibleForTesting
  static Future<List<Danmaku>> drain({
    required String sid,
    required String vid,
    required int totalMs,
    required DanmakuPageFetch page,
    Duration gap = pageGap,
    int? nowMs,
    void Function(String tag, String msg)? log,
  }) async {
    final rows = <DanmakuRow>[];
    final seen = <String>{};
    var start = 0;
    var pages = 0;
    var emptyRun = 0;
    final sw = Stopwatch()..start();

    while (pages < maxPages && rows.length < maxItems) {
      pages++;
      Map<String, dynamic>? resp;
      try {
        resp = await page(
          seriesId: sid,
          videoId: vid,
          startMs: start,
          durationMs: totalMs,
          cursor: '',
        );
      } catch (e) {
        log?.call('danmu.fetch.fail', 'page=$pages err=$e');
        break;
      }
      if (resp == null) {
        log?.call('danmu.fetch.fail', 'page=$pages err=null_resp');
        break;
      }
      final code = resp['code'];
      if (code != null && code != 0 && '$code' != '0') {
        log?.call('danmu.fetch.fail',
            'page=$pages err=code_$code msg=${resp['message']}');
        break;
      }
      final data = _asMap(resp['data']);
      if (data == null) {
        log?.call('danmu.fetch.fail', 'page=$pages err=no_data');
        break;
      }
      final raw = data['data_list'];
      final list = raw is List ? raw : const <Object?>[];

      var added = 0;
      for (final r in parseRows(list, vid: vid)) {
        if (rows.length >= maxItems) break;
        if (!seen.add(r.id)) continue;
        rows.add(r);
        added++;
      }
      log?.call('danmu.fetch.win',
          'start=$start n=$added total=${rows.length}');

      // 停：连续空窗（空窗本身不是失败）
      if (list.isEmpty) {
        emptyRun++;
        if (emptyRun >= maxEmptyRun) {
          log?.call('danmu.fetch.empty5', 'start=$start pages=$pages');
          break;
        }
      } else {
        emptyRun = 0;
      }

      // 下一窗起点**只认服务端**（T69 关键约束 2）：不自己 +30000/+60000。
      final next = _asInt(_asMap(data['extra'])?['next_query_danmaku_list_time']);
      if (next == null) {
        log?.call('danmu.fetch.nonext', 'start=$start');
        break;
      }
      if (next <= start) {
        log?.call('danmu.fetch.nonext', 'start=$start next=$next');
        break;
      }
      if (totalMs > 0 && next >= totalMs) {
        log?.call('danmu.fetch.end', 'next=$next dur=$totalMs');
        break;
      }
      start = next;
      if (pages < maxPages) await Future<void>.delayed(gap);
    }

    rows.sort((a, b) => a.timeMs.compareTo(b.timeMs));
    log?.call('danmu.fetch.span',
        'pages=$pages n=${rows.length} ${sw.elapsedMilliseconds}ms');
    return rows.map((e) => e.toDanmaku()).toList(growable: false);
  }

  /// 解析一页 `data_list`。
  ///
  /// 取值路径（T67 §3.1 实测）：
  ///   时间（毫秒） `comment.expand.offset_time`
  ///   文本        `comment.common.content.text`
  ///   id          `comment.comment_id`
  @visibleForTesting
  static List<DanmakuRow> parseRows(List raw, {String vid = ''}) {
    final out = <DanmakuRow>[];
    final seen = <String>{};
    for (final it in raw) {
      final item = _asMap(it);
      if (item == null) continue;
      final comment = _asMap(item['comment']);
      if (comment == null) continue;
      // 只收这一集的：group_id 有就必须一致（与 bundle 的 lo() 同款过滤）
      final common = _asMap(comment['common']);
      final gid = '${common?['group_id'] ?? ''}';
      if (vid.isNotEmpty && gid.isNotEmpty && gid != vid) continue;

      final id = '${comment['comment_id'] ?? ''}'.trim();
      if (id.isEmpty || id.length > 120) continue;
      if (!seen.add(id)) continue;

      final timeMs = _asInt(_asMap(comment['expand'])?['offset_time']);
      if (timeMs == null || timeMs < 0) continue;

      final text = _cleanText('${_asMap(common?['content'])?['text'] ?? ''}');
      if (text.isEmpty) continue;

      out.add(DanmakuRow(id: id, timeMs: timeMs, text: text));
    }
    return out;
  }

  /// 排障口：缓存表大小。
  @visibleForTesting
  static int get cachedEpisodes => _cache.length;

  /// 排障口：清缓存（换源 / 换剧时不需要，纯测试用）。
  @visibleForTesting
  static void clearCache() => _cache.clear();

  // ── 内部 ────────────────────────────────────────────────────────────────

  /// 集号 → 19 位 vid。走 [`HgSeriesClient`] 的二级缓存（内存 + 盘），
  /// 与取流同源（`local_source._hgPlayInner` 用的是同一份），所以正常命中 0 网络。
  static Future<String?> _vidOf(String sid, int ep0) async {
    try {
      final dev = await LocalSource.device();
      final vids = await HgSeriesClient.vids(sid, dev: dev);
      if (vids == null || vids.isEmpty) {
        trace('danmu.vid.miss', 'sid=$sid n=0');
        return null;
      }
      if (ep0 >= vids.length) {
        trace('danmu.vid.range', 'sid=$sid ep=$ep0 n=${vids.length}');
        return null;
      }
      return vids[ep0];
    } catch (e) {
      trace('danmu.vid.err', 'sid=$sid $e');
      return null;
    }
  }

  /// 默认取数：JS 签名 + Dart 发 HTTP。
  static Future<Map<String, dynamic>?> _httpPage({
    required String seriesId,
    required String videoId,
    required int startMs,
    required int durationMs,
    String cursor = '',
  }) =>
      JsSigner.fetchDanmaku(
        seriesId: seriesId,
        videoId: videoId,
        startMs: startMs,
        durationMs: durationMs,
        cursor: cursor,
      );

  static void _remember(String vid, List<Danmaku> items, Duration ttl, int at) {
    _cache[vid] = _CacheEntry(items: items, ttl: ttl, atMs: at);
    if (_cache.length > 200) {
      // 简单粗暴：超过 200 部就清掉最早的一半，不做 LRU 记账。
      final keys = _cache.keys.take(_cache.length - 100).toList();
      for (final k in keys) {
        _cache.remove(k);
      }
    }
  }

  /// 控制字符换成空格 —— 与 bundle 的 `lo()` 同一个正则面。
  static String _cleanText(String s) {
    final cleaned = s.replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f\u2028\u2029]'), ' ');
    final trimmed = cleaned.trim();
    if (trimmed.length <= maxTextLen) return trimmed;
    // 按 rune 截，别把 emoji 劈成两半
    return String.fromCharCodes(trimmed.runes.take(maxTextLen));
  }

  static Map<dynamic, dynamic>? _asMap(Object? v) => v is Map ? v : null;

  static int? _asInt(Object? v) {
    if (v is int) return v;
    if (v is double) return v.toInt();
    if (v is String) return int.tryParse(v.trim());
    return null;
  }
}

class _CacheEntry {
  const _CacheEntry({required this.items, required this.ttl, required this.atMs});

  final List<Danmaku> items;
  final Duration ttl;
  final int atMs;
}
