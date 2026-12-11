/// 本机收藏（按源分库）—— 2026-11-28（龙哥 A/C 条）。
///
/// ## 为什么要有
///
/// 纯客户端模式下 `/api/j/fav*` 原来是空桩（返回 `{}` / 空列表），
/// 也就是说**收藏根本存不下来**。A 条明确要「只保留收藏和播放历史」，
/// 所以这里补一个落盘实现：SharedPreferences 存 JSON 数组，
/// 键按当前源分开（`fav_local_hg` / `fav_local_hy` / `fav_local_cms`），
/// 三个源互不可见。
///
/// ## 与后端版的差别
///
/// 后端版是「用户资产、跨设备恢复」；本机版就是本地数据，卸载即消失。
/// 不登录，所以不做同步。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../net/source_store.dart';

class LocalFav {
  LocalFav._();

  static String get _key => 'fav_local_${SourceStore.current}';

  static Future<List<Map<String, dynamic>>> list() => _readOf(_key);

  static Future<List<Map<String, dynamic>>> _readOf(String key) async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(key);
      if (raw == null || raw.isEmpty) return const <Map<String, dynamic>>[];
      final v = jsonDecode(raw);
      if (v is! List) return const <Map<String, dynamic>>[];
      return v
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList(growable: false);
    } catch (_) {
      return const <Map<String, dynamic>>[];
    }
  }

  static Future<int> count() async => (await list()).length;

  /// 加收藏。同 id 覆盖（重复点收藏不会出现两条）。
  static Future<void> add(Map<String, dynamic> body) async {
    final id = (body['id'] is num) ? (body['id'] as num).toInt() : 0;
    if (id <= 0) return;
    // 键只取一次：读与写必须同属一个源的桶（2026-12-08 跨源污染）
    final key = _key;
    final cur = List<Map<String, dynamic>>.from(await _readOf(key));
    cur.removeWhere((e) => (e['id'] is num) && (e['id'] as num).toInt() == id);
    final rec = <String, dynamic>{
      'id': id,
      'name': '${body['name'] ?? ''}',
      'cover': '${body['cover'] ?? ''}',
      'remark': '${body['remark'] ?? ''}',
      'year': body['year'] is num ? (body['year'] as num).toInt() : 0,
      'area': '${body['area'] ?? ''}',
      'stars': body['stars'] is num ? (body['stars'] as num).toDouble() : 0,
      'addedAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    };
    // 2026-12-09：网盘那条分享的编号，只存不判等。空串不落键 ⇒ 其它三个源的
    // 收藏 JSON 形状与老数据一字不差（同 `HistoryItem.src` 那套做法）。
    final sid = '${body['shareId'] ?? ''}'.trim();
    if (sid.isNotEmpty) rec['shareId'] = sid;
    cur.insert(0, rec);
    await _writeOf(key, cur);
  }

  /// 删收藏。`ids` 是 `'1,2,3'` 这种串（跟后端同一个入参形状）。
  static Future<int> remove(String ids) async {
    final want = ids
        .split(',')
        .map((e) => int.tryParse(e.trim()) ?? 0)
        .where((e) => e > 0)
        .toSet();
    if (want.isEmpty) return 0;
    final key = _key;
    final cur = List<Map<String, dynamic>>.from(await _readOf(key));
    final before = cur.length;
    cur.removeWhere((e) => want.contains((e['id'] as num?)?.toInt() ?? 0));
    await _writeOf(key, cur);
    return before - cur.length;
  }

  /// 取消收藏，兼容两种入参形状（2026-12-08）。
  ///
  /// · 「我的-收藏」的批量删只发 `{'ids': '1,2,3'}`；
  /// · 卡片/详情/播放页的 `FavStore.toggle` 取消收藏只发 `{'id': 12}`
  ///   （add 与 remove 共用同一个 body）。
  ///
  /// 只认 `ids` 的话，单条取消在磁盘上是空操作：内存缓存删了、切源或重启
  /// 又回来。这里不改 [remove] 本体，采集源那条调用链保持原样。
  static Future<int> removeByBody(Map<String, dynamic> body) {
    final ids = '${body['ids'] ?? ''}'.trim();
    if (ids.isNotEmpty) return remove(ids);
    final raw = body['id'];
    final one = raw is num ? raw.toInt() : (int.tryParse('$raw') ?? 0);
    return one > 0 ? remove('$one') : Future<int>.value(0);
  }

  static Future<void> _writeOf(
      String key, List<Map<String, dynamic>> items) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(key, jsonEncode(items));
  }
}
