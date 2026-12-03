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

  static Future<List<Map<String, dynamic>>> list() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_key);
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
    final cur = List<Map<String, dynamic>>.from(await list());
    cur.removeWhere((e) => (e['id'] is num) && (e['id'] as num).toInt() == id);
    cur.insert(0, <String, dynamic>{
      'id': id,
      'name': '${body['name'] ?? ''}',
      'cover': '${body['cover'] ?? ''}',
      'remark': '${body['remark'] ?? ''}',
      'year': body['year'] is num ? (body['year'] as num).toInt() : 0,
      'area': '${body['area'] ?? ''}',
      'stars': body['stars'] is num ? (body['stars'] as num).toDouble() : 0,
      'addedAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    });
    await _save(cur);
  }

  /// 删收藏。`ids` 是 `'1,2,3'` 这种串（跟后端同一个入参形状）。
  static Future<int> remove(String ids) async {
    final want = ids
        .split(',')
        .map((e) => int.tryParse(e.trim()) ?? 0)
        .where((e) => e > 0)
        .toSet();
    if (want.isEmpty) return 0;
    final cur = List<Map<String, dynamic>>.from(await list());
    final before = cur.length;
    cur.removeWhere((e) => want.contains((e['id'] as num?)?.toInt() ?? 0));
    await _save(cur);
    return before - cur.length;
  }

  static Future<void> _save(List<Map<String, dynamic>> items) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_key, jsonEncode(items));
  }
}
