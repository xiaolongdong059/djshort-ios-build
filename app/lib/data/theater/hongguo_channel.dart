/// 红果短剧频道数据层（剧场页「短剧」tab 三档，2026-12-03 步骤 4）。
///
/// ## 三档 = 同一个接口换参数
///
/// ```
/// GET /api/j/list  参数：id=<tagId>  type=<typeKey>  vodOrderBy=hot
/// 返回：data.sections[0].items[] → 每条 VodCard.fromJson
/// ```
///
/// 参数来源：`lib/pages/rank_page.dart` 的 `_hgRankTabs`（tagId）与
/// `_typeKeys`（type 合法值 all/series/comic/human/ai/actor），该链路
/// 在线上一直跑着（12-03 任务书 §3.1 拍板）。
///
/// ## 为什么单独一个文件
///
/// theater_page 已经 270 行，三档参数 + 缓存 + 热度换算塞进去会盖住 UI；
/// 这里只做「取数据 + 说人话的热度文案」，不 import 任何 Widget，
/// 页面负责把 [VodCard] 转成 `PosterEntry`。
///
/// ## 分页
///
/// `/api/j/list` 没有分页参数（rank_page 就是一次拉一整榜），所以没有
/// `start/limit`，也没有「加载更多」。
///
/// ## 缓存
///
/// 按档位（`hongguoTab`）缓存整榜，切 chip 再切回来不重打；同一档的并发
/// 请求合并成一个（[_inflight]），快速来回点不会打出两轮。
/// 不做 30 分钟过期 —— 剧场页是 IndexedStack 常驻子页，内存缓存的生命周期
/// 就是一次 App 运行，够用。
library;

import '../../domain/models/vod.dart';
import '../net/api.dart';
import '../../infra/trace.dart';

/// 一个档位的接口参数。
class HongguoTabSpec {
  const HongguoTabSpec({
    required this.label,
    required this.tagId,
    required this.typeKey,
  });

  /// chip 文案（真人剧 / 漫剧 / 排行榜）。
  final String label;

  /// 后端 TAG_MAP 的榜单 id：111 = 推荐榜，108 = 热播榜。
  final int tagId;

  /// 后端 type 参数：human / comic / all。
  final String typeKey;
}

/// 三档参数表，下标与 `ChipSpec.hongguoTab` 一一对应（0/1/2）。
///
/// | chip | tagId | typeKey |
/// |---|---|---|
/// | 真人剧 | 111（推荐榜） | human |
/// | 漫剧 | 111（推荐榜） | comic |
/// | 排行榜 | 108（热播榜） | all（按热度排序） |
const List<HongguoTabSpec> kHongguoTabs = <HongguoTabSpec>[
  HongguoTabSpec(label: '真人剧', tagId: 111, typeKey: 'human'),
  HongguoTabSpec(label: '漫剧', tagId: 111, typeKey: 'comic'),
  HongguoTabSpec(label: '排行榜', tagId: 108, typeKey: 'all'),
];

class HongguoChannel {
  HongguoChannel._();

  /// 档位 → 整榜。空列表也缓存（接口正常返回 0 条属于数据事实，不是错误）。
  static final Map<int, List<VodCard>> _cache = <int, List<VodCard>>{};

  /// 档位 → 在飞的请求，合并同档并发调用。
  static final Map<int, Future<List<VodCard>>> _inflight =
      <int, Future<List<VodCard>>>{};

  static HongguoTabSpec specOf(int tab) =>
      kHongguoTabs[tab >= 0 && tab < kHongguoTabs.length ? tab : 0];

  /// 已缓存的整榜；null = 没拉过。
  static List<VodCard>? cached(int tab) => _cache[tab];

  /// 拉一档（有缓存直接给缓存，不重打）。
  static Future<List<VodCard>> load(int tab) {
    final hit = _cache[tab];
    if (hit != null) return Future<List<VodCard>>.value(hit);
    final pending = _inflight[tab];
    if (pending != null) return pending;
    final f = _fetch(tab);
    _inflight[tab] = f;
    return f;
  }

  static Future<List<VodCard>> _fetch(int tab) async {
    final spec = specOf(tab);
    try {
      final data = await Api.get('/api/j/list', <String, String>{
        'id': '${spec.tagId}',
        'type': spec.typeKey,
        'vodOrderBy': 'hot',
      });
      final secs = (data is Map ? data['sections'] : null) as List? ?? const [];
      final raw = secs.isEmpty
          ? const []
          : ((secs.first as Map)['items'] as List? ?? const []);
      final list = raw
          .map((e) => VodCard.fromJson(e as Map<String, dynamic>))
          .toList();
      _cache[tab] = list;
      return list;
    } finally {
      _inflight.remove(tab);
    }
  }

  /// 丢掉某一档的缓存（页面上点「重新加载」时用）。
  static void invalidate(int tab) {
    _cache.remove(tab);
    trace('theater.hg.invalidate', 'tab=$tab');
  }

  /// 丢掉全部（切源等场景留的出口，本步骤没有调用方）。
  static void invalidateAll() {
    _cache.clear();
    _inflight.clear();
  }

  /// 热度文案 —— **照抄 `rank_page._RankItem._heatCapsule` 的三段换算**：
  ///
  /// · ≥ 1 亿 → 「1.2亿热度」（1 位小数）
  /// · ≥ 1 万 → 「6359万热度」（四舍五入到整数万）
  /// · 其余   → 「935热度」（个位原样）
  ///
  /// `heatNum` 为 0（后端没给 series.heat）时退回 `vod.heat` 原文
  /// （形如「222万收藏」的榜单 score 文案），原文也为空则返回空串、
  /// 卡片不渲染热度行。
  static String heatTextOf(VodCard vod) {
    final n = vod.heatNum;
    if (n > 0) {
      if (n >= 100000000) return '${(n / 100000000).toStringAsFixed(1)}亿热度';
      if (n >= 10000) return '${(n / 10000).round()}万热度';
      return '$n热度';
    }
    return vod.heat.trim();
  }
}
