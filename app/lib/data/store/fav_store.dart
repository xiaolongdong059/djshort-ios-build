import 'package:flutter/foundation.dart';

import '../net/api.dart';
import '../net/source_store.dart';
import '../../app/ui_switches.dart';

/// 收藏项（后端存一份，前端缓存一份供 UI 秒读）
class FavItem {
  final int id;
  final String name;
  final String cover;
  final String remark;
  final int year;
  final String area;
  final double stars;
  final int addedAt;

  /// 网盘那条分享的分享编号（2026-12-09）——**只存不用**。
  ///
  /// 网盘收藏的 id 已经改成「按剧名算」，分享编号不再参与判等；留着它是给
  /// 「以后从收藏直接回跳到那条分享」用。其它三个源不传 ⇒ 空串，JSON 里
  /// 不落这个键（`LocalFav.add` 非空才写）。
  final String shareId;

  FavItem({
    required this.id,
    required this.name,
    this.cover = '',
    this.remark = '',
    this.year = 0,
    this.area = '',
    this.stars = 0,
    this.addedAt = 0,
    this.shareId = '',
  });

  factory FavItem.fromJson(Map<String, dynamic> j) => FavItem(
        id: (j['id'] as num?)?.toInt() ?? 0,
        name: (j['name'] ?? '').toString(),
        cover: (j['cover'] ?? '').toString(),
        remark: (j['remark'] ?? '').toString(),
        year: (j['year'] as num?)?.toInt() ?? 0,
        area: (j['area'] ?? '').toString(),
        stars: (j['stars'] as num?)?.toDouble() ?? 0,
        addedAt: (j['addedAt'] as num?)?.toInt() ?? 0,
        shareId: (j['shareId'] ?? '').toString(),
      );
}

/// 收藏：列表缓存在内存，写操作直连后端并回写缓存。
/// 与 HistoryStore 的区别：收藏是「用户资产」，必须跨设备可恢复，所以存后端。
class FavStore {
  static List<FavItem> _cache = const [];
  static bool _loaded = false;
  static bool _listening = false;

  /// 数据版本号，UI 用 ValueListenableBuilder 监听自动刷新
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static List<FavItem> get cached => _cache;

  static bool isFaved(int id) => _cache.any((e) => e.id == id);

  /// A27（2026-12-09）：加载失败要能被界面看见。
  /// 原来这里只有一句 `debugPrint`，用户侧表现是「收藏突然空了」，没有任何提示。
  /// 现在失败时把原因写进这个 notifier（FavPage 监听它显示一条可重试的提示条），
  /// 成功时清空。缓存不动（沿用「显示上次内容总比空白好」的既有取舍）。
  static final ValueNotifier<String?> lastError = ValueNotifier<String?>(null);

  static Future<void> load() async {
    try {
      if (debugForceFavLoadFail) {
        throw StateError('测试开关：强制收藏加载失败');
      }
      final data = await Api.get('/api/j/fav/list');
      // 服务端 2026-11-19 起回的是 **List**（fav_store 一直按 List 解析）。
      // 老版本/中间态回的是 {'items': [...]} —— 两种都吃，别让一次字段漂移
      // 把用户已有收藏整片抹成空列表。
      final raw = data is List
          ? data
          : (data is Map && data['items'] is List
              ? data['items'] as List
              : const []);
      _cache = raw
          .whereType<Map>()
          .map((e) => FavItem.fromJson(Map<String, dynamic>.from(e)))
          .toList();
      _loaded = true;
      lastError.value = null;
      revision.value++;
    } catch (e) {
      debugPrint('[fav] load failed: $e');
      // 加载失败不清缓存，UI 显示上次的内容总比空白好
      lastError.value = '$e';
      revision.value++;
    }
  }

  /// 源切换后重读（2026-11-28 C 条：三份收藏互不可见）。
  static void _onSourceChanged() {
    _cache = const [];
    _loaded = false;
    revision.value++;
    load();
  }

  static Future<void> ensureLoaded() async {
    if (!_loaded) await load();
    if (!_listening) {
      _listening = true;
      SourceStore.changes.addListener(_onSourceChanged);
    }
  }

  /// 批量取消收藏（「我的收藏」页「编辑 → 多选删除」）。
  ///
  /// 服务端 `/api/j/fav/remove` 同一个入口吃 `ids=1,2,3`；返回真正删掉的条数。
  /// 本地缓存按同一份 id 直接剪掉，不再等一次 list 往返（列表立刻少那几张卡）。
  static Future<int> removeMany(List<int> ids) async {
    final want = ids.where((e) => e > 0).toSet();
    if (want.isEmpty) return 0;
    final r = await Api.post('/api/j/fav/remove', {'ids': want.join(',')});
    var removed = want.length;
    if (r is Map && r['removed'] is num) {
      removed = (r['removed'] as num).toInt();
    }
    _cache = _cache.where((e) => !want.contains(e.id)).toList();
    revision.value++;
    return removed;
  }

  /// 切换收藏状态，返回切换后的状态
  static Future<bool> toggle({
    required int id,
    required String name,
    String cover = '',
    String remark = '',
    int year = 0,
    String area = '',
    double stars = 0,
    String shareId = '',
  }) async {
    final faved = isFaved(id);
    final path = faved ? '/api/j/fav/remove' : '/api/j/fav/add';
    await Api.post(path, {
      'id': id,
      'name': name,
      'cover': cover,
      'remark': remark,
      'year': year,
      'area': area,
      'stars': stars,
      // 2026-12-09：网盘那条分享的编号，只存不判等（其它源不传，空串不落键）。
      'shareId': shareId,
    });
    if (faved) {
      _cache = _cache.where((e) => e.id != id).toList();
    } else {
      _cache = [
        FavItem(
            id: id,
            name: name,
            cover: cover,
            remark: remark,
            year: year,
            area: area,
            stars: stars,
            addedAt: DateTime.now().millisecondsSinceEpoch,
            shareId: shareId),
        ..._cache,
      ];
    }
    revision.value++;
    return !faved;
  }
}
