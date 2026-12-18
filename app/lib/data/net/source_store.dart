import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../infra/trace.dart';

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

  /// 合法源白名单 —— `load()` / `set()` **共用这一份**。
  ///
  /// 为什么收成一处：加第四源时白名单散在 `load()`、`set()` 两处（原来是
  /// `v == hy || v == hg || v == cms` 与 `id != hy && id != hg && id != cms`
  /// 各写一遍），只补一处就会出现「抽屉里能点、点了被静默拒绝」或
  /// 「落盘了但冷启读不回来」的半失效状态。
  // 2026-12-18（2.1.1）：对外只开放红果 / 影视两个源，黄果（hy）与网盘（pan）
  // 入口隐藏 —— 白名单里去掉它们，设置/加载都会被拦住（旧配置回落红果）。
  static const Set<String> _known = <String>{hg, cms};

  /// 默认红果（离线可用，不依赖网络）。
  static String _current = hg;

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

  static String get currentName =>
      isCms ? '影视' : (isPan ? '网盘' : (isHy ? '黄果' : '红果'));

  static String nameOf(String id) => id == cms
      ? '影视'
      : (id == pan ? '网盘' : (id == hy ? '黄果' : '红果'));

  static const List<Map<String, String>> all = <Map<String, String>>[
    <String, String>{'id': hg, 'name': '红果', 'desc': '内置片库 · 离线可用'},
    <String, String>{
      'id': cms,
      'name': '影视',
      'desc': '剧集/电影/综艺/动漫 · 多源自动选快'
    },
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
        // 2.1.1：黄果 / 网盘已隐藏，旧版本保存的 hy/pan 回落红果并写回。
        _current = hg;
        await p.setString(_key, hg);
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
