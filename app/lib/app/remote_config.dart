import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../infra/trace.dart';

/// 在线配置（2026-12-28）。
///
/// 仓库：`xiaolongdong059/djshort-config` 的 `config.json`。
/// 变化频繁、不想为它发版的东西全放这里：分享文案、夸克链接、QQ 群号、
/// 最新版本号 / 更新日志 / 下载链接。
///
/// 拉取策略照搬「找剧」那套已经跑稳的做法：
///   · 5 个镜像并行拉（jsdelivr 两个 + 两个 gh 代理 + raw），谁先回谁新用谁；
///   · 取 JSON 里 `version` 最大的那份，旧缓存镜像自动被压掉；
///   · 拉到过的存本地缓存，下次没网先用缓存；
///   · 拉不到一律用包里写死的默认值，**绝不因为配置拉不到影响弹窗/播放**。
///
/// 字段校验同样照抄：`quark_url` 只认 `https://pan.quark.cn/...`，
/// 配错（或被人改了仓库）也不会把用户带到别的站。
class RemoteConfig {
  RemoteConfig._();

  /// 打包默认：分享文案（2026-12-28 龙哥给的原文）。
  static const String defaultShareText = '🎁 完全免费 · 无广告 ｜ 🐰 痞帅兔安卓新版上线\n'
      '更新日志：\n'
      '🔧 修复取播地址返回空结果\n'
      '💬 新增弹幕功能，边看边聊\n'
      '🔍 搜索优化：同系列作品优先展示\n'
      '📺 剧场优化：自动同步红果官方榜单\n'
      '📚 我的页面新增同系列合集，找剧更顺\n'
      '📲 下载链接\n'
      'https://pan.quark.cn/s/353a13dd3c2d';

  /// 打包默认：夸克网盘下载链接。
  static const String defaultQuarkUrl =
      'https://pan.quark.cn/s/353a13dd3c2d';

  /// 打包默认：QQ 群号（「一键加QQ群」跳这个群）。
  static const String defaultQqGroup = '1071293875';

  /// 多镜像（与找剧一致；CDN 有缓存延迟，靠 version 取最新）。
  static const List<String> mirrors = <String>[
    // GitHub API（实时，不走 CDN 缓存；2026-12-28 真机实测：改完仓库立刻能拉到）
    'https://api.github.com/repos/xiaolongdong059/djshort-config/contents/config.json',
    'https://fastly.jsdelivr.net/gh/xiaolongdong059/djshort-config@main/config.json',
    'https://cdn.jsdelivr.net/gh/xiaolongdong059/djshort-config@main/config.json',
    'https://ghproxy.net/https://raw.githubusercontent.com/xiaolongdong059/djshort-config/main/config.json',
    'https://gh-proxy.com/https://raw.githubusercontent.com/xiaolongdong059/djshort-config/main/config.json',
    'https://raw.githubusercontent.com/xiaolongdong059/djshort-config/main/config.json',
  ];

  // ---------- 生效中的值（默认值兜底） ----------
  static int version = 0;
  static String shareText = defaultShareText;
  static String quarkUrl = defaultQuarkUrl;
  static String qqGroup = defaultQqGroup;
  static int latestVersionCode = 0;
  static String latestVersionName = '';
  static List<String> updateLog = const <String>[];
  static String updateUrl = '';
  static bool forceUpdate = false;

  /// 哪些版别检查更新：`free` / `vip`。空列表按「都查」处理。
  static List<String> updateEditions = const <String>['free', 'vip'];

  static bool _loaded = false;
  static Future<void>? _inflight;

  /// 更新弹窗里用的下载链接：优先 `update_url`，没配就退回 `quark_url`。
  static String get effectiveUpdateUrl =>
      updateUrl.isNotEmpty ? updateUrl : quarkUrl;

  /// 确保配置已加载：先读本地缓存，再尝试联网刷新（非强制，失败静默）。
  static Future<void> ensureLoaded({
    bool force = false,
    Duration timeout = const Duration(seconds: 8),
  }) {
    if (_loaded && !force) return Future<void>.value();
    return _inflight ??= _loadOnce(force: force, timeout: timeout)
        .whenComplete(() => _inflight = null);
  }

  static Future<void> _loadOnce({
    required bool force,
    required Duration timeout,
  }) async {
    if (!_loaded) await _loadCache();
    try {
      await refresh(timeout: timeout);
    } catch (e) {
      trace('cfg.remote.err', '$e');
    } finally {
      _loaded = true;
    }
  }

  /// 多镜像并行拉一次，取 version 最大的可用结果。
  ///
  /// 返回是否真的应用了新配置。超时由每个镜像自己的 [timeout] 控制，
  /// 全部失败不会抛异常（调用方拿到 false）。
  static Future<bool> refresh({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final results = await Future.wait(
      mirrors.map((u) => _getText(u, timeout)),
    );
    Map<String, dynamic>? best;
    var bestVer = -1;
    for (final txt in results) {
      if (txt == null || txt.trim().isEmpty) continue;
      try {
        final j = jsonDecode(txt);
        if (j is! Map) continue;
        final m = j.cast<String, dynamic>();
        final ver = (m['version'] is num) ? (m['version'] as num).toInt() : 0;
        if (ver > bestVer) {
          bestVer = ver;
          best = m;
        }
      } catch (_) {
        continue;
      }
    }
    if (best == null) return false;
    if (bestVer < version) return false;
    _apply(best);
    trace('cfg.remote.ok', 'v=$bestVer');
    unawaited(_saveCache());
    return true;
  }

  /// 把一份 JSON 合并进来（字段级校验，坏字段保留旧值/默认值）。
  static void _apply(Map<String, dynamic> m) {
    final ver = (m['version'] is num) ? (m['version'] as num).toInt() : 0;
    version = ver;

    final st = (m['share_text'] ?? '').toString().trim();
    if (st.isNotEmpty) shareText = st;

    final q = (m['quark_url'] ?? '').toString().trim();
    if (_isQuarkUrl(q)) quarkUrl = q;

    final qq = (m['qq_group'] ?? '').toString().trim();
    if (RegExp(r'^\d{5,15}$').hasMatch(qq)) qqGroup = qq;

    final vc = m['latest_version_code'];
    if (vc is num && vc >= 0) latestVersionCode = vc.toInt();
    final vn = (m['latest_version_name'] ?? '').toString().trim();
    if (vn.isNotEmpty) latestVersionName = vn;

    final ul = m['update_log'];
    if (ul is List) {
      updateLog = ul
          .map((e) => e.toString().trim())
          .where((e) => e.isNotEmpty)
          .toList(growable: false);
    }

    final uu = (m['update_url'] ?? '').toString().trim();
    if (_isQuarkUrl(uu) || uu.startsWith('https://')) updateUrl = uu;

    forceUpdate = m['force_update'] == true;

    final ed = m['update_editions'];
    if (ed is List) {
      updateEditions = ed
          .map((e) => e.toString().trim().toLowerCase())
          .where((e) => e == 'free' || e == 'vip')
          .toList(growable: false);
    }
  }

  static bool _isQuarkUrl(String s) {
    if (s.isEmpty) return false;
    final u = Uri.tryParse(s);
    return u != null &&
        u.scheme == 'https' &&
        u.host == 'pan.quark.cn' &&
        u.path.length > 1;
  }

  /// 这一版别要不要检查更新。
  static bool updateAppliesTo(String edition) {
    if (updateEditions.isEmpty) return true;
    return updateEditions.contains(edition);
  }

  // ---------------- 缓存 / 网络 ----------------

  static Future<File?> _cacheFile() async {
    try {
      final dir = await getApplicationSupportDirectory();
      return File('${dir.path}/remote_config.json');
    } catch (_) {
      return null;
    }
  }

  static Future<void> _loadCache() async {
    try {
      final f = await _cacheFile();
      if (f == null || !await f.exists()) return;
      final j = jsonDecode(await f.readAsString());
      if (j is Map) _apply(j.cast<String, dynamic>());
    } catch (_) {
      // 缓存坏了就当没有：继续走默认值 + 联网拉取
    }
  }

  static Future<void> _saveCache() async {
    try {
      final f = await _cacheFile();
      if (f == null) return;
      await f.writeAsString(jsonEncode(<String, dynamic>{
        'version': version,
        'share_text': shareText,
        'quark_url': quarkUrl,
        'qq_group': qqGroup,
        'latest_version_code': latestVersionCode,
        'latest_version_name': latestVersionName,
        'update_log': updateLog,
        'update_url': updateUrl,
        'force_update': forceUpdate,
        'update_editions': updateEditions,
      }));
    } catch (_) {}
  }

  static Future<String?> _getText(String url, Duration timeout) async {
    final host = Uri.tryParse(url)?.host ?? url;
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await client.getUrl(Uri.parse(url)).timeout(timeout);
      req.headers.set('Cache-Control', 'no-cache');
      // GitHub API 要 raw 媒体类型才直接回文件正文（否则回带 base64 的 JSON）
      if (url.contains('api.github.com')) {
        req.headers.set('Accept', 'application/vnd.github.raw');
        req.headers.set('User-Agent', 'heihei-djshort');
      }
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != 200) {
        trace('cfg.m.fail', '$host http=${resp.statusCode}');
        resp.drain<void>();
        return null;
      }
      final body = await resp.transform(utf8.decoder).join().timeout(timeout);
      trace('cfg.m.ok', '$host len=${body.length}');
      return body;
    } catch (e) {
      trace('cfg.m.fail', '$host ${e.runtimeType}');
      return null;
    } finally {
      client.close(force: true);
    }
  }
}
