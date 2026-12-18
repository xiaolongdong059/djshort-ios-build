/// 网盘首页（沃TV 精选页 1:1 复刻）的**数据装配** —— 2026-12-08 四源阶段 2 首批。
///
/// ## 只能做替身的三块，先说清
///
/// | 模块 | 沃TV 从哪来 | 我们有什么 | 这里怎么处理 |
/// |---|---|---|---|
/// | 每日推荐（7 页轮播） | **人工/规则编排位**（E10 §2.2），没有可拉的源 | 豆瓣 `recentHot/tv`（一次 20 条，取前 7） | **用豆瓣近期热门顶上**（下面第 1 条理由） |
/// | 热门片单（2 列） | 沃TV 自己的「片单」实体（一个片单 = 一组片） | 豆瓣条目列表；**没有「片单」这个实体** | 取豆瓣 `recentHot/movie` 的条目，按「单张 16:9 封面卡」渲染（形态差异见 PLAN 附录 B.5） |
/// | 最近观看 | 沃TV 自己的播放历史 | `HistoryStore.continueWatching()` 现成 | **网盘当前不写历史**，所以恒空；空态文案在页面里，不做留白框 |
///
/// ### 为什么「每日推荐」选「豆瓣热门顶上」而不是「先不显示」
///
/// 1. 沃TV 那一排 7 页是这个页面的**第一视觉重心**，直接不显示 = 首屏只剩
///    「最近观看（空）+ 热门片单」，用户会以为页面没做完；
/// 2. 豆瓣 `recentHot` 是真实数据、每天在变，不是编的；
/// 3. 代价只写在文档里：**这不是编排**，不能对外宣称「每日推荐是人工精选」。
///    要换源（或彻底关掉这一块）只改本文件一个方法。
///
/// ## 缓存为什么单开一个文件
///
/// `xpg/core/home_cache.dart` 写死一份 `home_cache.json`（影视首页快照）。
/// 网盘首页若共用，冷启会把影视首页的数据画到网盘首屏上（PLAN §8.3 / R12）。
/// 这里用 `pan_home_cache.json`，互不覆盖。
///
/// 缓存口径：**只缓存成功且非空的列表**；读的时候允许过期（页面先上屏再刷新，
/// 与 `HomeCache.getStale()` 同一思路）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../../domain/models/history.dart';
import '../../infra/trace.dart';
import '../douban/douban_client.dart';
import '../store/history_store.dart';

/// 网盘首页一屏所需的全部数据。
class PanHomeData {
  const PanHomeData({
    this.banners = const <DoubanItem>[],
    this.playlists = const <DoubanItem>[],
    this.recent = const <HistoryItem>[],
    this.fromCache = false,
  });

  /// 「每日推荐」轮播（沃TV 7 页；这里是豆瓣近期热门的前 7 条）。
  final List<DoubanItem> banners;

  /// 「热门片单」2 列卡（这里是豆瓣近期热门电影的条目）。
  final List<DoubanItem> playlists;

  /// 「最近观看」（当前源 = 网盘的桶；网盘还没写历史，通常为空）。
  final List<HistoryItem> recent;

  /// true = 这一份来自本地快照（页面随后会再刷新一次）。
  final bool fromCache;

  /// 轮播与片单是否至少有一块有数据（全空 = 页面按「加载失败 + 重试」处理）。
  bool get hasFeed => banners.isNotEmpty || playlists.isNotEmpty;
}

class PanHomeFeed {
  PanHomeFeed._();

  /// 轮播页数（沃TV 实测 7 页）。
  static const int bannerCount = 7;

  /// 热门片单条数（2 列 × 6 行）。
  static const int playlistCount = 12;

  /// 最近观看条数（横滑，一屏一张 300dp 卡 + 下一张露头）。
  static const int recentCount = 4;

  static File? _file;

  static Future<void> _ensure() async {
    if (_file != null) return;
    try {
      final d = await getApplicationSupportDirectory();
      _file = File('${d.path}/pan_home_cache.json');
    } catch (_) {
      _file = null;
    }
  }

  /// 读本地快照（**允许过期**）。没有 / 坏了 / 空壳都返回 null。
  static Future<PanHomeData?> cached() async {
    try {
      await _ensure();
      final f = _file;
      if (f == null || !f.existsSync()) return null;
      final obj = jsonDecode(f.readAsStringSync());
      if (obj is! Map) return null;
      final banners = _decodeList(obj['banners']);
      final playlists = _decodeList(obj['playlists']);
      if (banners.isEmpty && playlists.isEmpty) return null;
      return PanHomeData(
        banners: banners,
        playlists: playlists,
        recent: _recent(),
        fromCache: true,
      );
    } catch (_) {
      return null;
    }
  }

  /// 拉一次网络（两块并行、互不株连），成功后写快照。
  ///
  /// 两块都空 → 抛 [StateError]，由页面显示「加载失败 + 重试」；
  /// 只空一块 → 正常返回，页面把那一块收成一行简短提示（不是留白框）。
  static Future<PanHomeData> fetch() async {
    final got = await Future.wait<List<DoubanItem>>(<Future<List<DoubanItem>>>[
      // tv 恰好是豆瓣合法标签：显式传 filter，URL 与修复前逐字节一致（216 条不变）。
      DoubanClient.recentHot('tv', filter: 'tv', limit: bannerCount)
          .catchError((Object _) => const <DoubanItem>[]),
      // movie 不是合法标签：不传 filter → 一个 tag 参数都不拼（total=332，取 12 条）。
      DoubanClient.recentHot('movie', limit: playlistCount)
          .catchError((Object _) => const <DoubanItem>[]),
    ]);
    final banners = got[0].take(bannerCount).toList();
    final playlists = got[1].take(playlistCount).toList();
    if (banners.isEmpty && playlists.isEmpty) {
      trace('pan.home', 'empty');
      throw StateError('pan home feed empty');
    }
    trace('pan.home',
        'banners=${banners.length} playlists=${playlists.length}');
    await _write(banners: banners, playlists: playlists);
    return PanHomeData(
      banners: banners,
      playlists: playlists,
      recent: _recent(),
    );
  }

  static List<HistoryItem> _recent() =>
      HistoryStore.continueWatching(limit: recentCount);

  // ── 本地快照 ────────────────────────────────────────────────────

  static Future<void> _write({
    required List<DoubanItem> banners,
    required List<DoubanItem> playlists,
  }) async {
    if (banners.isEmpty && playlists.isEmpty) return;
    try {
      await _ensure();
      final f = _file;
      if (f == null) return;
      f.writeAsStringSync(jsonEncode(<String, dynamic>{
        'ts': DateTime.now().millisecondsSinceEpoch,
        'banners': banners.map(_toJson).toList(),
        'playlists': playlists.map(_toJson).toList(),
      }));
    } catch (_) {
      // 磁盘满 / 权限异常：缓存失败不影响功能
    }
  }

  /// 只落页面要用的七个字段（`DoubanItem` 没有 toJson，也不想为缓存改它）。
  static Map<String, dynamic> _toJson(DoubanItem i) => <String, dynamic>{
        'id': i.id,
        'title': i.title,
        'kind': i.kind,
        'year': i.year,
        'poster': i.poster,
        'rate': i.rate,
        'subtitle': i.subtitle,
      };

  static List<DoubanItem> _decodeList(Object? raw) {
    if (raw is! List) return const <DoubanItem>[];
    final out = <DoubanItem>[];
    for (final e in raw) {
      if (e is! Map) continue;
      final id = '${e['id'] ?? ''}';
      final title = '${e['title'] ?? ''}';
      if (id.isEmpty || title.isEmpty) continue;
      out.add(DoubanItem(
        id: id,
        title: title,
        kind: '${e['kind'] ?? 'movie'}',
        year: (e['year'] as num?)?.toInt() ?? 0,
        poster: '${e['poster'] ?? ''}',
        rate: (e['rate'] as num?)?.toDouble() ?? 0,
        subtitle: '${e['subtitle'] ?? ''}',
      ));
    }
    return out;
  }
}
