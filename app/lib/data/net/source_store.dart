import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../infra/trace.dart';
import '../../app/edition.dart';

/// 当前播放源（剧集的数据来源）。
///
/// 四源（2026-12-08 加第四源 `pan`）：
///  · `hg`  红果 —— 内置目录 8715 部，完全离线，取流走本地签名（JsSigner）；
///  · `hy`  黄果 —— 在线接口，列表/详情/搜索可用，播放走加密通道；
///  · `cms` 采集源 —— 苹果CMS 公开站（非凡/电影天堂/量子…），纯客户端直连，
///            主打电视剧/电影/综艺/动漫，m3u8 直链，不需要签名；
///  · `pan` 网盘 —— 夸克网盘：客户端直连聚合搜索 → 转存 → 本地代理播放，零服务器。
///
/// 为什么单独一个 store：`LocalSource` 是无状态的静态类，但源是**用户选择**，
/// 必须落盘。放这里而不是塞进 LocalSource，避免"读 local_source 顺带读盘"。
class SourceStore {
  SourceStore._();

  static const String _key = 'drama_source';
  static const String hg = 'hg';
  static const String hy = 'hy';
  static const String cms = 'cms';
  static const String pan = 'pan';
  /// 2026-12-27：第五源「找剧」—— 原找剧 APP（juzhou）整屏网页壳，见 `lib/zj/`。
  static const String zj = 'zj';

  /// 合法源白名单 —— `load()` / `set()` **共用这一份**。
  ///
  /// 为什么收成一处：加第四源时白名单散在 `load()`、`set()` 两处（原来是
  /// `v == hy || v == hg || v == cms` 与 `id != hy && id != hg && id != cms`
  /// 各写一遍），只补一处就会出现「抽屉里能点、点了被静默拒绝」或
  /// 「落盘了但冷启读不回来」的半失效状态。
  // 2026-12-18（2.1.1）：对外隐藏黄果（hy）与网盘（pan），只留红果 / 影视。
  // 2026-12-27（龙哥「把黄果源也加进来」）：**黄果恢复**，网盘仍隐藏。
  // 白名单与 `all` 必须同步改 —— 只补一处会出现「抽屉里能点、点了被静默拒绝」
  // 或「落盘了但冷启读不回来」的半失效状态。
  // 2026-12-27（龙哥「把那个找剧APP当成一个播放源做进来」）：加第五源 `zj` 找剧。
  // 2026-12-29（龙哥定「以后构建分为三种」，见 `app/edition.dart`）：
  //   · `hg`   单红果版（免费版授权）→ 只开放红果；
  //   · `hgzj` 红果源 + 痞帅兔vip（双端）→ 红果 + 找剧(zj)；
  //   · `hy`   单黄果版 → 只开放黄果。
  // 影视(cms) 不再进任何版；白名单与 `all` 同步收窄：旧配置里存着不在
  // 白名单的源，启动时由 load() 回落到本版默认源并写回。
  static const Set<String> _known = kEdition == 'hy'
      ? <String>{hy}
      : (kEdition == 'hgzj' ? <String>{hg, zj} : <String>{hg});

  /// 本版默认源：单黄果版默认黄果，其余默认红果（离线可用，不依赖网络）。
  static String get _defaultSource => kEdition == 'hy' ? hy : hg;

  static String _current = _defaultSource;

  /// 源变更广播（2026-11-26）。
  ///
  /// 为什么需要：切换源发生在首页抽屉里，而**剧场页是 IndexedStack 的常驻子页**，
  /// 它自己的 `_cache` 不会因为首页 setState 而失效 —— 用户切到黄果再点「剧场」，
  /// 看到的还是红果那 9 个榜的旧数据。这里广播一次，各页自己清缓存重拉。
  static final _SourceBus _bus = _SourceBus();
  static Listenable get changes => _bus;

  static String get current => _current;
  static bool get isHy => _current == hy;
  static bool get isCms => _current == cms;
  static bool get isPan => _current == pan;

  static String get currentName => isCms
      ? '影视'
      : (isPan ? '网盘' : (isHy ? '黄果' : (_current == zj ? '痞帅兔vip版' : '红果')));

  static String nameOf(String id) => id == cms
      ? '影视'
      : (id == pan
          ? '网盘'
          : (id == hy ? '黄果' : (id == zj ? '痞帅兔vip版' : '红果')));

  /// 抽屉/播放源弹窗里列出的源（按版别给：单红果=红果；双端版=红果+痞帅兔vip；单黄果=黄果）。
  static List<Map<String, String>> get all {
    if (kEdition == 'hy') return _allHy;
    if (kEdition == 'hgzj') return _allHgZj;
    return _allHg;
  }

  static const Map<String, String> _hgItem = {
    'id': hg,
    'name': '红果',
    'desc': '内置片库 · 离线可用'
  };
  static const Map<String, String> _hyItem = {
    'id': hy,
    'name': '黄果',
    'desc': '在线 · 列表/详情可看'
  };
  static const Map<String, String> _zjItem = {
    'id': zj,
    'name': '痞帅兔vip版',
    'desc': '原找剧界面 · 网页找片/播放'
  };

  static const List<Map<String, String>> _allHg = <Map<String, String>>[_hgItem];
  static const List<Map<String, String>> _allHy = <Map<String, String>>[_hyItem];
  static const List<Map<String, String>> _allHgZj = <Map<String, String>>[
    _hgItem,
    _zjItem,
  ];

  /// 启动时读一次。读失败保持默认，不抛。
  static Future<void> load() async {
    final before = _current;
    try {
      final p = await SharedPreferences.getInstance();
      final v = p.getString(_key);
      if (v != null && _known.contains(v)) {
        _current = v;
      } else if (v != null) {
        // 旧配置存的是本版白名单之外的源（如单红果版里存着 hy/zj、单黄果版里
        // 存着 hg、任何一版里存着已下线的 pan/cms）：回落到本版默认源并写回，
        // 免得每次冷启再判断。
        _current = _defaultSource;
        await p.setString(_key, _defaultSource);
      }
      trace('source.load', 'current=$_current');
    } catch (e) {
      trace('source.load.err', '$e');
    }
    // 2026-12-08（跨源污染）：`load()` 原来不广播，只有 `set()` 广播。
    // 按源分桶的缓存（播放历史 `history_v1_<src>`、本机收藏 `fav_local_<src>`）
    // 是靠这条广播重装的 —— 只要「源在运行期被读到/被改掉」，就必须广播一次，
    // 否则内存里留着旧源的桶，下一次写盘就落错桶。
    // 值没变就不广播：状态没有任何变化，不必让各缓存整桶重装。
    if (_current != before) _bus.notify();
  }

  /// 切换源。落盘失败也生效（本次会话），只记日志。
  static Future<void> set(String id) async {
    if (!_known.contains(id)) return;
    if (id == _current) return;
    _current = id;
    trace('source.set', 'current=$_current');
    _bus.notify();
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_key, id);
    } catch (e) {
      trace('source.set.err', '$e');
    }
  }
}

/// 源变更广播总线。
///
/// 为什么包一层而不是直接用 `ChangeNotifier`：`notifyListeners()` 是 protected，
/// 从外部 `_bus.notifyListeners()` 会触发 `invalid_use_of_protected_member` /
/// `invalid_use_of_visible_for_testing_member` 两条 warning（改前就带着这两条）。
/// 这里只开一个 `notify()` 出口，语义不变、警告归零。
class _SourceBus extends ChangeNotifier {
  void notify() => notifyListeners();
}
