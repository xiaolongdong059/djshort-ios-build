// 海报解析（2026-12-07）：给「观看记录 / 收藏」里没封面的卡片找回图。
//
// ## 现场
//
// 「我的」页观看记录几张卡是**纯灰底**，没有海报。来源不是渲染坏了，
// 是这些片子本身没有 `cover`：
//   · 网盘 / 搜索来的片子（`醒转天师`、`山河秋月`、`肖申克的救赎`、`tool`…）
//     标题不在内置目录 `assets/catalog.json` 里，`HistoryStore` 的
//     「完全同名才补图」规则因此一条都补不上；
//   · 有图的那几部（`肖申克的救赎` 其实是目录里有的同名片才补上）纯属巧合。
//
// ## 做法
//
// 三级回退，全部本地优先、失败才发网络：
//   1. 内置目录**完全同名**（与 `HistoryStore.init` 的规则一致，保持不贴错图）；
//   2. D3 的搜索索引（`pan_index.json`，24h）里任意一条搜索结果，
//      片名**包含关系**且带 `cover` —— 网盘来源的片子基本都能在这儿捞到；
//   3. 豆瓣 `subjectOf()`（最慢、可能被限流），只在 1、2 都空时才发。
//
// 命中后写进 SharedPreferences 的 `poster_v1`（片名 → URL），下次直接命中，
// 不走网络也不走索引扫描。空结果也记（负缓存，进程内），避免反复无效查找。
library;

import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import '../../infra/trace.dart';
import '../douban/douban_client.dart';
import 'catalog_store.dart';
import 'local_source.dart';
import 'pan_index_store.dart';

/// 把片名洗成适合拿去红果搜的形式。
///
/// 现场（2026-12-07 实测）：短剧的标题常常带一堆尾巴 ——
/// `万妖图录传第十四季（202集）AI短剧（2026）`、`万妖就业指南（60集）AI短剧 (2026)`。
/// 这些整串丢给红果搜是搜不到的，去掉括号段与「AI短剧/短剧/漫剧」后缀才行。
String _cleanForHg(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return '';
  // 去掉所有括号段（中英文括号都算）
  s = s.replaceAll(RegExp(r'[（(][^）)]*[）)]'), ' ');
  // 去掉常见体裁后缀
  s = s.replaceAll(RegExp(r'(AI短剧|短剧|漫剧|微短剧|真人剧)\s*$'), ' ');
  // 收尾：多余空白与孤立的「第N季」之外不做处理
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return s;
}

class PosterResolver {
  PosterResolver._();
  static final PosterResolver instance = PosterResolver._();

  static const String _kKey = 'poster_v1';
  static const String _kExpKey = 'poster_exp_v1';
  static const int _kMax = 400;

  /// 片名 → 封面 URL（含空串 = 已知找不到）。
  Map<String, String> _cache = {};

  /// 片名 → 该 URL 的 `x-expires`（epoch 秒）。没有这个参数就不入表。
  ///
  /// 2026-12-07：红果/番茄给的图都带 `x-expires` 签名（本次样本 2027-02-05 到期），
  /// 过期后 CDN 直接 404 —— 之前只在文档里写「未处理」。现在把它当一等公民存下来。
  Map<String, int> _exp = {};
  bool _loaded = false;
  final Map<String, Future<String>> _inflight = {};

  /// 从 URL 上抠 `x-expires`（epoch 秒）；没有或解析不了返回 0。
  static int expiryOf(String url) {
    if (url.isEmpty) return 0;
    final m = RegExp(r'[?&]x-expires=(\d+)').firstMatch(url);
    if (m == null) return 0;
    return int.tryParse(m.group(1) ?? '') ?? 0;
  }

  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_kKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final m = jsonDecode(raw);
        if (m is Map) {
          _cache = m.map((k, v) => MapEntry('$k', '${v ?? ''}'));
        }
      } catch (e) {
        trace('poster.load.err', '$e');
      }
    }
    final rawExp = p.getString(_kExpKey);
    if (rawExp != null && rawExp.isNotEmpty) {
      try {
        final m = jsonDecode(rawExp);
        if (m is Map) {
          final parsed = m.map((k, v) => MapEntry('$k', int.tryParse('$v') ?? 0));
          parsed.removeWhere((_, v) => v <= 0);
          _exp = parsed;
        }
      } catch (e) {
        trace('poster.exp.load.err', '$e');
      }
    }
    _loaded = true;
    trace('poster.load', 'n=${_cache.length} exp=${_exp.length}');
  }

  Future<void> _flush() async {
    if (_cache.length > _kMax) {
      final keys = _cache.keys.take(_cache.length - _kMax).toList();
      for (final k in keys) {
        _cache.remove(k);
        _exp.remove(k);
      }
    }
    final p = await SharedPreferences.getInstance();
    await p.setString(_kKey, jsonEncode(_cache));
    await p.setString(_kExpKey, jsonEncode(_exp));
  }

  /// 同步命中缓存（UI 首帧就能拿到，不用等异步）。
  ///
  /// **已过期的不返回**：签名失效的图直接给空串，让 UI 走占位，
  /// 同时后台的 `resolve()` 会重新解析出新鲜 URL。
  String peek(String title) {
    final t = title.trim();
    final url = _cache[t] ?? '';
    if (url.isEmpty) return '';
    final exp = _exp[t] ?? expiryOf(url);
    if (exp > 0 && exp <= DateTime.now().millisecondsSinceEpoch ~/ 1000) {
      return '';
    }
    return url;
  }

  /// 解析片名对应的封面。找不到返回空串（不会抛）。
  ///
  /// [force] = true 时忽略缓存重新走一遍（给过期重解析用）。
  Future<String> resolve(String title, {String known = '', bool force = false}) {
    final t = title.trim();
    if (known.trim().isNotEmpty && !force) return Future.value(known.trim());
    if (t.isEmpty) return Future.value('');
    if (!force) {
      final hit = _cache[t];
      if (hit != null && hit.isNotEmpty && !_isExpired(t)) {
        return Future.value(hit);
      }
    }
    final flying = _inflight[t];
    if (flying != null) return flying;
    final f = _resolveImpl(t);
    _inflight[t] = f;
    return f.whenComplete(() => _inflight.remove(t));
  }

  /// 这条缓存（或这个 URL）是否已经过期。
  bool _isExpired(String t, [String? url]) {
    final u = url ?? _cache[t] ?? '';
    final exp = _exp[t] ?? expiryOf(u);
    if (exp <= 0) return false;
    return exp <= DateTime.now().millisecondsSinceEpoch ~/ 1000;
  }

  /// 巡检缓存里所有 URL：快过期的（[withinDays] 天内到期）和已过期的，重新解析一遍。
  ///
  /// 沃TV 只有「缺图修补」，没有「过期刷新」——这一步比它多。
  /// 返回 `(检查数, 重解析数, 其中成功数)`。
  Future<(int, int, int)> audit({int withinDays = 7, bool forceAll = false}) async {
    await _ensureLoaded();
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final window = withinDays * 86400;
    var checked = 0;
    var retried = 0;
    var fixed = 0;
    final names = _cache.keys.toList();
    for (final t in names) {
      final url = _cache[t] ?? '';
      if (url.isEmpty) continue;
      final exp = _exp[t] ?? expiryOf(url);
      checked++;
      final due = forceAll
          ? true
          : (exp > 0 && exp - nowSec <= window);
      if (!due) continue;
      retried++;
      final fresh = await resolve(t, force: true);
      if (fresh.isNotEmpty && fresh != url) fixed++;
      if (retried >= 40) break; // 单次巡检最多重解析 40 条，别把启动拖住
    }
    trace('poster.audit',
        'checked=$checked retried=$retried fixed=$fixed window=${withinDays}d');
    return (checked, retried, fixed);
  }

  /// 某条缓存 URL 的到期时间（epoch 秒，0 = 无签名）。
  int expiryFor(String title) {
    final t = title.trim();
    return _exp[t] ?? expiryOf(_cache[t] ?? '');
  }

  /// 丢掉某条缓存（**加载失败时用**：链接没签名、静态判断不出死活，
  /// 只有真加载 404 了才知道，这时把缓存清掉，下一次 `resolve` 会重新找）。
  Future<void> invalidate(String title) async {
    final t = title.trim();
    if (t.isEmpty) return;
    final had = _cache.remove(t) != null;
    _exp.remove(t);
    trace('poster.invalidate', 't="$t" had=$had');
    if (had) await _flush();
  }

  /// 探一下这个 URL 还活着没：**返回 HTTP 状态码，0 = 连不上/超时**。
  ///
  /// 为什么需要它：本机图片代理（`local_hls_server` 的 `/img?u=`）的硬约束是
  /// 「不许 500、不许抛」，源站 404 时它会返回 **HTTP 200 + 占位 PNG**
  /// （实测 trace `img.http status=404 …` → `img.fallback`）。
  /// 结果就是 UI 的 `errorWidget` **永远不会触发** —— 死链在界面上表现为
  /// 一块占位色，而不是加载失败。所以只能在数据层主动探活。
  ///
  /// 先 HEAD（省流量）；405/403 时退化为 GET 只读 1 字节（有的 CDN 不支持 HEAD）。
  static Future<int> probeStatus(String url) async {
    if (url.isEmpty) return 0;
    final u = Uri.tryParse(url);
    if (u == null || u.host.isEmpty) return 0;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..idleTimeout = const Duration(seconds: 6);
    try {
      Future<int> once(String method) async {
        final req = await client.openUrl(method, u).timeout(
              const Duration(seconds: 8),
            );
        req.headers.set('Referer', '${u.scheme}://${u.host}/');
        if (method == 'GET') {
          req.headers.set('Range', 'bytes=0-0');
        }
        final resp = await req.close().timeout(const Duration(seconds: 8));
        final code = resp.statusCode;
        try {
          await resp.drain<void>().timeout(const Duration(seconds: 3));
        } catch (_) {}
        return code;
      }

      var code = await once('HEAD');
      if (code == 405 || code == 403 || code == 400 || code == 501) {
        code = await once('GET');
      }
      return code;
    } catch (e) {
      trace('poster.probe.err', '${_tail(u.toString())} $e');
      return 0;
    } finally {
      client.close(force: true);
    }
  }

  static String _tail(String u) => u.length > 48 ? u.substring(u.length - 48) : u;

  Future<String> _resolveImpl(String t) async {
    await _ensureLoaded();

    // 1. 内置目录：只认**完全同名**（宁可空着，不贴错图）
    try {
      await CatalogStore.instance.ensureLoaded();
      for (final h in CatalogStore.instance.search(t, limit: 12)) {
        if (h.title.trim() == t && h.cover.trim().isNotEmpty) {
          _cache[t] = h.cover.trim();
          final e0 = expiryOf(h.cover.trim());
          if (e0 > 0) {
            _exp[t] = e0;
          } else {
            _exp.remove(t);
          }
          trace('poster.hit', 'src=catalog t="$t"');
          await _flush();
          return _cache[t]!;
        }
      }
    } catch (e) {
      trace('poster.catalog.err', '$e');
    }

    // 2. 搜索索引：片名互相包含即可（那是搜索结果自带的真封面）
    try {
      final items = await PanIndexStore.instance.all();
      String best = '';
      for (final r in items) {
        if (r.cover.trim().isEmpty) continue;
        final name = r.posterTitle.trim().isEmpty ? r.title.trim() : r.posterTitle.trim();
        if (name == t) return _save(t, r.cover.trim(), 'index');
        if (best.isEmpty && (name.contains(t) || t.contains(name))) {
          best = r.cover.trim();
        }
      }
      if (best.isNotEmpty) return _save(t, best, 'index~');
    } catch (e) {
      trace('poster.index.err', '$e');
    }

    // 3. 红果（**短剧的封面在这里**，不在豆瓣）
    //
    // 2026-12-07 龙哥指出：「短剧走的不是豆瓣，走的是红果」。
    // 实测确认：`万妖图录传第十四季（202集）AI短剧（2026）` 这类在豆瓣必 miss，
    // 但红果搜索能直接命中同名短剧并带 `cover`（`HgSearchClient._card` 里的 `cover`）。
    // 查询前先把片名洗干净（去掉「（202集）」「AI短剧」「(2026)」这些尾巴）。
    try {
      final q = _cleanForHg(t);
      if (q.isNotEmpty) {
        final cover = await LocalSource.hgCoverOf(q);
        if (cover.isNotEmpty) return _save(t, cover, 'hongguo');
        if (q != t) {
          final cover2 = await LocalSource.hgCoverOf(t);
          if (cover2.isNotEmpty) return _save(t, cover2, 'hongguo~');
        }
      }
    } catch (e) {
      trace('poster.hg.err', '$e');
    }

    // 4. 豆瓣（最慢，可能 403）
    try {
      final s = await DoubanClient.subjectOf(t);
      final cover = s?.poster.trim() ?? '';
      if (cover.isNotEmpty) return _save(t, cover, 'douban');
    } catch (e) {
      trace('poster.douban.err', '$e');
    }

    trace('poster.miss', 't="$t"');
    return '';
  }

  Future<String> _save(String t, String url, String src) async {
    _cache[t] = url;
    final exp = expiryOf(url);
    if (exp > 0) {
      _exp[t] = exp;
    } else {
      _exp.remove(t);
    }
    final expNote = exp > 0
        ? ' exp=${DateTime.fromMillisecondsSinceEpoch(exp * 1000).toIso8601String().substring(0, 10)}'
        : '';
    trace('poster.hit', 'src=$src t="$t"$expNote');
    await _flush();
    return url;
  }
}
