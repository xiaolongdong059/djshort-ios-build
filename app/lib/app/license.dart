import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../infra/trace.dart';
import 'edition.dart';
import 'play_gate.dart';

/// 本地激活授权（2026-11-26）。
///
/// 为什么要它：App 已经不发账号体系，但「前 5 集免费、后面要激活」这件事
/// 不能靠服务端（没有服务端），所以做成**离线签名码**：
///
///   · 设备码：native 侧由 androidId / idfv 派生，Dart 只拿到显示用的 10 位串；
///   · 激活码：`devFp(4B) + days(2B) + mac(4B)`，base32 成 16 字符、分 4 组；
///   · mac = HMAC-SHA256(secret, devFp+days) 前 4 字节；
///   · **secret 只在 native**（Kotlin / Swift 各一份，拆段 XOR 拼），
///     Dart 只把码丢给 native 换一个 {ok, days} —— 改 Dart 也伪造不出码；
///   · 本地只存码本身，每次启动重新验一遍，改 prefs 无效。
///
/// 门禁点只有一个语义：`canPlay(epIndex)`。epIndex 是 0-based，
/// 前 [freeEpisodes] 集免费，其余要求已激活。列表/详情/翻页一律不拦。
/// A36（2026-12-09）：日志里设备码只留**前后各 4 位**。
///
/// 原来 `lic.init` / `lic.ok` 这两行把整串设备码（10 位）打进 trace，
/// 而 trace 会通过 `/log`、`/trace` 落到日志文件和测试工具里 —— 等于把可用于
/// 绑定的设备标识明文外泄。改成 `EYZI…GS4` 这种形状后，排障还能对得上，
/// 完整串不再落盘。
String maskDeviceCode(String code) {
  final c = code.trim();
  if (c.isEmpty) return '-';
  if (c.length <= 8) return '${c.substring(0, (c.length / 2).ceil())}…';
  return '${c.substring(0, 4)}…${c.substring(c.length - 4)}';
}

class License {
  License._();

  static const MethodChannel _ch = MethodChannel('com.heihei.djshort/license');

  /// 本地存码的 SharedPreferences 键。
  ///
  /// 2026-12-09：「清除全部数据」原来把这个键一起删掉，清完重启
  /// `activated=false code=` 空，用户得重新输码 —— 而对话框从没说过会清激活。
  /// 现在由 [AppSession.wipeAll] 显式跳过它，两边引用同一个常量，
  /// 免得键名改了白名单还留在旧字符串上。
  static const String prefKey = 'license_code';

  /// 每部剧免费集数（第 1~5 集免费，第 6 集起要激活）。
  /// T133：常量收口到 `play_gate.dart`，门禁判定与 UI 同源。
  static const int freeEpisodes = kFreeEpisodes;

  static bool _activated = false;
  /// 环境自检不过（改包重签 / 注入 hook）→ 授权直接降级为未激活。
  /// 免费集照旧能看：正常用户被误判时体验最差也只是"要重新激活"。
  static bool _tampered = false;
  static String _integrityNote = '';
  static String _code = '';
  static int _days = 0; // 0 = 永久
  static String _deviceCode = '';
  static bool _ready = false;

  static bool get activated => _activated && !_tampered;
  static bool get tampered => _tampered;
  static String get integrityNote => _integrityNote;
  static bool get ready => _ready;
  static String get deviceCode => _deviceCode;
  static String get code => _code;
  static int get days => _days;

  /// 这一集能不能直接播。`epIndex` 0-based。
  /// T133：判定收口到 `play_gate.dart` 的纯函数。
  static bool canPlay(int epIndex) =>
      !shouldBlockPlay(activated: _activated && !_tampered, epIndex: epIndex);

  /// 启动时调一次：拿设备码 + 用本地已存的码重新验一遍。
  static Future<void> init() async {
    try {
      _deviceCode = (await _ch.invokeMethod<String>('deviceCode')) ?? '';
    } catch (e) {
      trace('lic.dev.err', '$e');
    }
    // 环境自检：包名/签名/hook。debug 构建下 debugger 检测不作为判据
    //（本地调试时会被 jdwp 附加，那是我们自己）。
    try {
      final r = await _ch.invokeMapMethod<String, dynamic>('integrity');
      if (r != null) {
        final pkgOk = r['pkg'] != false;
        final signOk = r['sign'] != false;
        final hook = r['hook'] == true;
        final dbg = (r['debugger'] == true) && !kDebugMode;
        final jail = r['jail'] == true;
        if (!pkgOk || !signOk || hook || dbg || jail) {
          _tampered = true;
          _integrityNote = 'pkg=$pkgOk sign=$signOk hook=$hook dbg=$dbg '
              'jail=$jail signGot=${r['signGot'] ?? '-'}';
          trace('lic.tamper', _integrityNote);
        } else {
          trace('lic.integrity', 'ok');
        }
      }
    } catch (e) {
      trace('lic.integrity.err', '$e');
    }
    try {
      final p = await SharedPreferences.getInstance();
      var saved = p.getString(prefKey) ?? '';
      if (saved.isEmpty) {
        // iOS 上 Keychain 会在重装后保留，用它把码找回来（2026-11-26）
        try {
          final back = await _ch.invokeMethod<String>('loadCode');
          if (back != null && back.isNotEmpty) {
            saved = back;
            await p.setString(prefKey, back);
            trace('lic.restore', 'from keychain');
          }
        } catch (_) {}
      }
      if (saved.isNotEmpty) {
        final r = await verify(saved);
        if (r != null && r['ok'] == true) {
          _apply(saved, r);
        } else {
          await p.remove(prefKey);
          trace('lic.stale', 'saved code rejected why=${r?['why']}');
        }
      }
    } catch (e) {
      trace('lic.init.err', '$e');
    }
    _ready = true;
    trace('lic.init',
        'activated=$_activated dev=${maskDeviceCode(_deviceCode)} days=$_days');
  }

  /// 让 native 验一枚码。失败返回 null（通道异常），无效返回 {ok:false}。
  static Future<Map<String, dynamic>?> verify(String raw) async {
    final code = normalize(raw);
    if (code.length != 16) return <String, dynamic>{'ok': false};
    try {
      final r = await _ch.invokeMapMethod<String, dynamic>('verify', {
        'code': code,
        // 2026-12-28 协议 v2：按本包版别传 "free"/"vip"，native 侧把版本位拌进 mac。
        // 免费版码和会员版码互不通用；不再绑包版本号，升级新包不用换码。
        'edition': kFreeEdition ? 'free' : 'vip',
      });
      return r == null ? null : Map<String, dynamic>.from(r);
    } catch (e) {
      trace('lic.verify.err', '$e');
      return null;
    }
  }

  /// 激活。成功返回 null，失败返回给用户看的原因。
  static Future<String?> activate(String raw) async {
    final code = normalize(raw);
    if (code.length != 16) return '激活码是 16 位，检查一下有没有漏字符';
    if (_tampered) return '当前 App 环境异常（被修改或注入），无法激活';
    final r = await verify(code);
    if (r == null) return '本机校验模块没响应，重启 App 再试';
    if (r['ok'] != true) {
      final why = '${r['why'] ?? ''}';
      if (why == 'device') return '这枚码是给另一台设备的';
      if (why == 'mac') return '激活码无效（旧码已停用；免费版和会员版的码不通用）';
      if (why == 'expired') return '这枚码已过期';
      return '激活码无效';
    }
    final p = await SharedPreferences.getInstance();
    await p.setString(prefKey, code);
    try {
      await _ch.invokeMethod<String>('saveCode', {'code': code});
    } catch (_) {}
    _apply(code, r);
    return null;
  }

  static void _apply(String code, Map<String, dynamic> r) {
    _activated = true;
    _code = code;
    _days = (r['days'] as num?)?.toInt() ?? 0;
    trace('lic.ok', 'days=$_days dev=${maskDeviceCode(_deviceCode)}');
  }

  /// 只留 A-Z2-7，去掉连字符空格 —— 用户从聊天里复制过来常带全角符号。
  static String normalize(String s) {
    final up = s.toUpperCase().replaceAll('－', '-');
    return up.replaceAll(RegExp(r'[^A-Z2-7]'), '');
  }

  /// 把 16 位码按 4 组展示（XXXX-XXXX-XXXX-XXXX）。
  static String pretty(String code) {
    final c = normalize(code);
    if (c.length != 16) return code;
    return '${c.substring(0, 4)}-${c.substring(4, 8)}-'
        '${c.substring(8, 12)}-${c.substring(12, 16)}';
  }

  /// 「清除全部数据」之后把**内存**授权状态与盘上对齐（2026-12-09）。
  ///
  /// 为什么需要：码现在被白名单保住了（盘上还在），但内存里的
  /// `_activated/_code/_days` 是启动时算出来的一份快照，清数据的整轮操作
  /// （账号态、历史、偏好全被清）之后必须重新以盘上的码为准重算一遍 ——
  /// 否则「内存说已激活、盘上没码」或反过来的组合会在界面上演出
  /// 「刚才还激活、重启就掉」这种看起来像 bug 的状态。
  ///
  /// 和 [init] 的区别：不重新取设备码、不重跑环境自检，只重算授权三元组。
  static Future<void> resync() async {
    try {
      final p = await SharedPreferences.getInstance();
      final saved = normalize(p.getString(prefKey) ?? '');
      if (saved.isEmpty) {
        _activated = false;
        _code = '';
        _days = 0;
        trace('lic.resync', 'no code');
        return;
      }
      final r = await verify(saved);
      if (r != null && r['ok'] == true) {
        _apply(saved, r);
        trace('lic.resync', 'ok days=$_days');
        return;
      }
      // 盘上还挂着但验不过（换了设备码 / 被改过）：保持未激活，但**不删盘**
      // —— 删盘会让用户连「码还在、只是当前环境验不过」这个事实都看不到。
      _activated = false;
      _code = '';
      _days = 0;
      trace('lic.resync', 'rejected why=${r?['why']}');
    } catch (e) {
      trace('lic.resync.err', '$e');
    }
  }

  /// 调试/换机用：清掉本地激活。
  @visibleForTesting
  static Future<void> reset() async {
    final p = await SharedPreferences.getInstance();
    await p.remove(prefKey);
    _activated = false;
    _code = '';
    _days = 0;
  }
}
