import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../search/pan_search_sources.dart';
import '../search/search_aggregator.dart';
import '../../infra/trace.dart';

/// D3（2026-12-06）：搜索结果**落盘**，杀进程不丢。
///
/// ## 为什么
///
/// 原来只有 `SearchAggregator._cache`（`_cacheTtl = 30min`），纯内存：
/// 用户切后台被系统杀掉、或者第二天再搜同一个词，全部作废重来 ——
/// 而一次冷搜的代价是 10~20 秒（要打十几个源）。
///
/// ## 存什么
///
/// 只存**已经聚合好的结果行**（`PanSearchResult`），不存原始响应：
/// 一条 = 片名 + 清晰度 + 若干 `RawShare`（分享链/提取码/来源/封面/verified）。
/// 这些字段都是短字符串，`兰香如故` 那种量级一份 ~40KB，几十个词也就几 MB。
///
/// ## 不存什么
///
/// **不存探活结果**（`_alive`）—— 探活是有时效的，昨天活的今天可能 41020。
/// 打开时照常现场探活，只是列表能秒出。
///
/// ## 一致性
///
/// 写入是「整文件重写 + 临时文件 rename」，不做增量；条目上限 [_kMaxEntries]，
/// 超了按 `ts` 淘汰最旧。TTL [_kSearchTtl]。
class PanIndexStore {
  PanIndexStore._();

  static final PanIndexStore instance = PanIndexStore._();

  /// 搜索索引 TTL：24 小时（PLAN D3）。
  static const Duration _kSearchTtl = Duration(hours: 24);

  /// 最多缓存多少个关键词。
  static const int _kMaxEntries = 80;

  File? _file;
  bool _loaded = false;

  /// kw → (结果, 写入时刻)
  final Map<String, (List<PanSearchResult>, DateTime)> _mem = {};

  /// 写盘节流：最后一次 put 后 2 秒落一次，避免连续搜索结果时反复全量写。
  Timer? _saveTimer;
  bool _saving = false;

  Future<File> _ensureFile() async {
    final f = _file;
    if (f != null) return f;
    final dir = await getApplicationSupportDirectory();
    final file = File('${dir.path}/pan_index.json');
    _file = file;
    return file;
  }

  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final f = await _ensureFile();
      if (!await f.exists()) return;
      final raw = await f.readAsString();
      if (raw.isEmpty) return;
      final map = jsonDecode(raw);
      if (map is! Map) return;
      final now = DateTime.now();
      map.forEach((k, v) {
        if (v is! Map) return;
        final ts = (v['ts'] as num?)?.toInt() ?? 0;
        final at = DateTime.fromMillisecondsSinceEpoch(ts);
        if (now.difference(at) > _kSearchTtl) return;
        final items = _decodeItems(v['items']);
        if (items.isNotEmpty) _mem['$k'] = (items, at);
      });
      trace('pan.index.load', 'n=${_mem.length}');
    } catch (e) {
      trace('pan.index.err', 'load $e');
    }
  }

  static List<PanSearchResult> _decodeItems(Object? raw) {
    final out = <PanSearchResult>[];
    if (raw is! List) return out;
    for (final e in raw) {
      if (e is! Map) continue;
      final groups = <RawShare>[];
      final gs = e['g'];
      if (gs is List) {
        for (final g in gs) {
          if (g is! Map) continue;
          groups.add(RawShare(
            title: '${g['t'] ?? ''}',
            link: '${g['l'] ?? ''}',
            pwd: '${g['p'] ?? ''}',
            updateTime: '${g['u'] ?? ''}',
            source: '${g['s'] ?? ''}',
            cover: '${g['c'] ?? ''}',
            verified: g['v'] == true,
          ));
        }
      }
      if (groups.isEmpty) continue;
      out.add(PanSearchResult(
        title: '${e['t'] ?? ''}',
        quality: '${e['q'] ?? ''}',
        groups: groups,
        posterTitle: '${e['pt'] ?? ''}',
        cover: '${e['c'] ?? ''}',
      ));
    }
    return out;
  }

  static List<Map<String, Object?>> _encodeItems(List<PanSearchResult> items) {
    return items
        .map((r) => <String, Object?>{
              't': r.title,
              'q': r.quality,
              'pt': r.posterTitle,
              'c': r.cover,
              'g': r.groups
                  .map((g) => <String, Object?>{
                        't': g.title,
                        'l': g.link,
                        'p': g.pwd,
                        'u': g.updateTime,
                        's': g.source,
                        'c': g.cover,
                        'v': g.verified,
                      })
                  .toList(),
            })
        .toList();
  }

  /// 2026-12-07（海报修复）：把索引里**所有**关键词的搜索结果摊平。
  ///
  /// 用途：观看记录里那些没有封面的片子（网盘来源），用片名去索引里找同名的
  /// 一条搜索结果，借它的 `cover`。索引本身是 24h 内搜过的词，命中率高且不花网络。
  Future<List<PanSearchResult>> all() async {
    await _ensureLoaded();
    final out = <PanSearchResult>[];
    final now = DateTime.now();
    for (final e in _mem.entries) {
      if (now.difference(e.value.$2) > _kSearchTtl) continue;
      out.addAll(e.value.$1);
    }
    return out;
  }

  /// 读磁盘索引。命中返回结果，未命中/过期/无文件返回 null。
  Future<List<PanSearchResult>?> get(String kw) async {    await _ensureLoaded();
    final hit = _mem[kw];
    if (hit == null) {
      trace('pan.index.miss', 'kw=$kw');
      return null;
    }
    final age = DateTime.now().difference(hit.$2);
    if (age > _kSearchTtl) {
      _mem.remove(kw);
      trace('pan.index.stale', 'kw=$kw age=${age.inMinutes}min');
      return null;
    }
    trace('pan.index.hit',
        'kw=$kw n=${hit.$1.length} age=${age.inMinutes}min');
    return hit.$1;
  }

  /// 写一次（节流落盘）。
  Future<void> put(String kw, List<PanSearchResult> items) async {
    if (kw.isEmpty || items.isEmpty) return;
    await _ensureLoaded();
    _mem[kw] = (items, DateTime.now());
    if (_mem.length > _kMaxEntries) {
      final sorted = _mem.entries.toList()
        ..sort((a, b) => a.value.$2.compareTo(b.value.$2));
      final drop = _mem.length - _kMaxEntries;
      for (var i = 0; i < drop; i++) {
        _mem.remove(sorted[i].key);
      }
    }
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(seconds: 2), () => _flush());
  }

  Future<void> _flush() async {
    if (_saving) return;
    _saving = true;
    try {
      final out = <String, Object?>{};
      _mem.forEach((k, v) {
        out[k] = {
          'ts': v.$2.millisecondsSinceEpoch,
          'items': _encodeItems(v.$1),
        };
      });
      final raw = jsonEncode(out);
      final f = await _ensureFile();
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(raw, flush: true);
      await tmp.rename(f.path);
      trace('pan.index.save', 'kw=${_mem.length} bytes=${raw.length}');
    } catch (e) {
      trace('pan.index.err', 'save $e');
    } finally {
      _saving = false;
    }
  }

  /// 测试/排障用：条目数与最近写入时刻。
  int get entryCount => _mem.length;

  /// 测试用：清空并落盘。
  Future<void> clear() async {
    _mem.clear();
    await _flush();
  }
}
