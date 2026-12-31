import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_js/flutter_js.dart';
import 'package:shared_preferences/shared_preferences.dart';

import './trace.dart';

/// 取流签名（QuickJS 跑红果 v5 签名器）。
///
/// 为什么这么做：2026-11-25 起上游不再接受我们手工移植的 v5 签名（200 + 空
/// 正文），只有 `thl-sign.js`（THLRedGuo 便携签名器）产出的 x-medusa /
/// x-helios 才有效。把这份 JS 直接放进 App，取流这条线就彻底不需要自有
/// 服务器了。
///
/// 约束：
///  · bundle 651KB，只在启动预热时加载一次，之后复用同一个 runtime；
///  · 签名失败返回 null，调用方回退到服务端，绝不抛；
///  · QuickJS 没有 Web Crypto，必须**先**注入 getRandomValues 再加载 bundle。
class JsSigner {
  JsSigner._();

  static JavascriptRuntime? _rt;
  static bool _ready = false;
  static bool _loading = false;
  static String? _lastError;

  /// bundle 里 quickjs 初始化大约 300ms（PC 实测），首次启动放后台。
  static Future<bool> warmup() async {
    if (_ready) return true;
    if (_loading) {
      // 并发预热：等它落地即可，不重复加载
      for (var i = 0; i < 100 && !_ready && _lastError == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      return _ready;
    }
    _loading = true;
    final t0 = DateTime.now();
    try {
      final rt = getJavascriptRuntime();
      _rt = rt;

      // 1) 先补 Web Crypto（sm-crypto 的模块级检查会用到）
      //
      // 种子由 **Dart 侧** `Random.secure()` 给，JS 里只做 xorshift32 展开。
      // 原来直接 `Math.random()`：QuickJS 的 PRNG 在同一进程里是确定性序列，
      // 每次冷启动生成的第一串字节完全一样 → nonce 可能重复。上游现在没拦
      // （实测 200），但这是个明确的风控点，不能留。
      final int seed = Random.secure().nextInt(0x7fffffff) | 1;
      _eval(rt, '''
if (typeof globalThis.crypto === 'undefined') globalThis.crypto = {};
if (!globalThis.crypto.getRandomValues) {
  var __s = $seed | 1;
  globalThis.crypto.getRandomValues = function (arr) {
    for (var i = 0; i < arr.length; i++) {
      var x = __s;
      x ^= x << 13; x ^= x >>> 17; x ^= x << 5;
      __s = x | 0;
      arr[i] = (x >>> 0) & 0xff;
    }
    return arr;
  };
}
''');

      // 2) 再加载签名器
      final code = await rootBundle.loadString('assets/js/falcon_sign.js');
      final r = rt.evaluate(code);
      if (r.isError) throw StateError('bundle 加载失败: ${r.stringResult}');

      // 3) 自检：buffer/md5/sm3/aes 四个都得通
      final st = rt.evaluate('FalconSign.selfTest()');
      if (st.isError) throw StateError('自检失败: ${st.stringResult}');
      final m = jsonDecode(st.stringResult) as Map<String, dynamic>;
      if (m['all'] != true) throw StateError('自检未全通: ${st.stringResult}');

      _ready = true;
      trace('jssign.ok',
          '${DateTime.now().difference(t0).inMilliseconds}ms '
          'md5=${m['md5']} sm3=${m['sm3']} aes=${m['aes']}');
      return true;
    } catch (e) {
      _lastError = '$e';
      trace('jssign.err', '$e');
      debugPrint('[jssign] 初始化失败: $e');
      _rt?.dispose();
      _rt = null;
      return false;
    } finally {
      _loading = false;
    }
  }

  static bool get ready => _ready;

  /// 上一次失败原因，给调试端点看。
  static String? get lastError => _lastError;

  /// v5 播放签名。成功返回 {url, headers}，失败返回 null（调用方回退）。
  static Map<String, dynamic>? signPlaybackV5({
    required String base,
    required Map<String, dynamic> values,
    required List<int>? body,
    required int nowMs,
  }) {
    final rt = _rt;
    if (!_ready || rt == null) return null;
    try {
      final bodyHex = body == null || body.isEmpty
          ? ''
          : body.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      final code = 'FalconSign.signPlaybackV5(${_jsStr(base)}, '
          '${_jsStr(jsonEncode(values))}, ${_jsStr(bodyHex)}, $nowMs)';
      final r = rt.evaluate(code);
      if (r.isError) {
        trace('jssign.call.err', r.stringResult);
        return null;
      }
      final m = jsonDecode(r.stringResult) as Map<String, dynamic>;
      if (m['ok'] != true) {
        trace('jssign.call.reject', '${m['error']}');
        return null;
      }
      return m;
    } catch (e) {
      trace('jssign.call.err', '$e');
      return null;
    }
  }

  /// 弹幕：构造一条**已签名**的请求（JS 只签名，不发请求）。
  ///
  /// 为什么不是「让 JS 直接把弹幕取回来」：bundle 里的 `so()`
  /// （`falcon_sign.js:8614-8618`）最后一步是 `Pe()`，而 `Pe()` 用的是裸
  /// `fetch`（`:8427`）—— QuickJS 没有 fetch，这个方法在真机上走不完。
  /// 所以拆成「JS 构造签名请求 → Dart 发 HTTP」，与 `signPlaybackV5` 的用法
  /// 同构（`/jssign` 那条路也是这样：签名在 JS，网络在 Dart）。
  ///
  /// [device] 传本机红果匿名身份（`device_id` / `iid` / `cdid`）。JS 侧会先把它
  /// 塞进 `globalThis.__hongguoCachedDevice`，于是 `Ot()` 的快速路径命中、
  /// 不联网注册 —— 不烧设备额度，也不触发上游的注册风控。
  ///
  /// 成功返回 `{url, method, headers, body, device}`；任何异常返回 null。
  static Map<String, dynamic>? buildDanmakuRequest({
    required String seriesId,
    required String videoId,
    required int startMs,
    required int durationMs,
    String cursor = '',
    required Map<String, String> device,
  }) {
    final rt = _rt;
    if (!_ready || rt == null) return null;
    try {
      final args = jsonEncode(<String, dynamic>{
        'seriesId': seriesId,
        'videoId': videoId,
        'startMs': startMs,
        'durationMs': durationMs,
        'cursor': cursor,
        'device': <String, String>{
          'device_id': device['device_id'] ?? '',
          'iid': device['iid'] ?? '',
          'cdid': device['cdid'] ?? '',
        },
      });
      final r = rt.evaluate('FalconSign.buildDanmakuRequest(${_jsStr(args)})');
      if (r.isError) {
        trace('danmu.sign.err', r.stringResult);
        return null;
      }
      final m = jsonDecode(r.stringResult) as Map<String, dynamic>;
      if (m['ok'] != true) {
        trace('danmu.sign.reject', '${m['error']} code=${m['code']}');
        return null;
      }
      return m;
    } catch (e) {
      trace('danmu.sign.err', '$e');
      return null;
    }
  }

  /// 拉一窗弹幕（30 秒窗口）：JS 签名 + Dart 发 HTTP + 解析 JSON。
  ///
  /// 返回原始响应 Map（`{code, data:{data_list, extra, common_list_info}}`）；
  /// 任何异常 / 非 200 / 非 JSON 一律返回 null，**不抛**，让上层降级成空时间轴。
  ///
  /// 注意：**一集 0 条是正常返回值**（T67 §5.3 实测），不是失败 —— 这里照常
  /// 返回 Map，由调用方按 `data_list` 空来判「这一集没下发」。
  static Future<Map<String, dynamic>?> fetchDanmaku({
    required String seriesId,
    required String videoId,
    required int startMs,
    required int durationMs,
    String cursor = '',
  }) async {
    final device = await _danmakuDevice();
    if (device == null) {
      trace('danmu.http.nodev', 'sid=$seriesId');
      return null;
    }
    final req = buildDanmakuRequest(
      seriesId: seriesId,
      videoId: videoId,
      startMs: startMs,
      durationMs: durationMs,
      cursor: cursor,
      device: device,
    );
    if (req == null) return null;
    final url = (req['url'] ?? '').toString();
    final body = (req['body'] ?? '').toString();
    final headers = (req['headers'] as Map?) ?? const <String, dynamic>{};
    if (url.isEmpty) return null;

    final sw = Stopwatch()..start();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final http = await client.postUrl(Uri.parse(url));
      // 只搬 JS 给的业务头：host/content-length 这类由 HttpClient 自己算，
      // 显式设会抛 ArgumentError；空值头也不下发（x-tt-dt 恒为空）。
      headers.forEach((k, v) {
        final key = '$k'.toLowerCase();
        final val = '$v';
        if (val.isEmpty) return;
        if (key == 'host' ||
            key == 'content-length' ||
            key == 'connection' ||
            key == 'transfer-encoding' ||
            key == 'content-encoding') {
          return;
        }
        http.headers.set(k, val);
      });
      http.add(utf8.encode(body));
      final resp = await http.close().timeout(const Duration(seconds: 10));
      final bytes = <int>[];
      await resp.forEach(bytes.addAll);
      final ms = sw.elapsedMilliseconds;
      if (resp.statusCode != 200) {
        trace('danmu.http.status', 'start=$startMs status=${resp.statusCode} $ms ms');
        return null;
      }
      final text = utf8.decode(bytes, allowMalformed: true);
      final j = jsonDecode(text);
      trace('danmu.http.ok',
          'start=$startMs ${bytes.length}B $ms ms code=${(j is Map) ? j['code'] : '-'}');
      return j is Map<String, dynamic> ? j : null;
    } catch (e) {
      trace('danmu.http.err', 'start=$startMs $e');
      return null;
    } finally {
      client.close(force: false);
    }
  }

  /// 弹幕用的设备身份：读本机已落盘的 `hg_device`（与 `/jssign`、`LocalSource`
  /// 同一个 prefs key）。**这里不注册新身份** —— 注册统一由 `LocalSource` 负责，
  /// 免得两条路各注册一次、白白撞上游的风控。
  static Future<Map<String, String>?> _danmakuDevice() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString('hg_device');
      if (raw == null || raw.isEmpty) return null;
      final j = jsonDecode(raw);
      if (j is! Map) return null;
      final deviceId = '${j['device_id'] ?? ''}';
      final iid = '${j['iid'] ?? ''}';
      if (deviceId.isEmpty || iid.isEmpty) return null;
      return <String, String>{
        'device_id': deviceId,
        'iid': iid,
        'cdid': '${j['cdid'] ?? ''}',
      };
    } catch (e) {
      trace('danmu.dev.err', '$e');
      return null;
    }
  }

  /// 纯签名（六个头全出），用于排查签名器是否正常。
  static Map<String, dynamic>? signAll({
    required String url,
    required List<int>? body,
    required int nowSec,
    required Map<String, dynamic> device,
  }) {
    final rt = _rt;
    if (!_ready || rt == null) return null;
    try {
      final bodyHex = body == null || body.isEmpty
          ? ''
          : body.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      final code = 'FalconSign.signAll(${_jsStr(url)}, ${_jsStr(bodyHex)}, '
          '$nowSec, ${_jsStr(jsonEncode(device))})';
      final r = rt.evaluate(code);
      if (r.isError) return null;
      return jsonDecode(r.stringResult) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  /// JS 字符串字面量：jsonEncode 的转义规则与 JS 兼容（含 \u 与引号）。
  static String _jsStr(String s) => jsonEncode(s);

  static void _eval(JavascriptRuntime rt, String code) {
    final r = rt.evaluate(code);
    if (r.isError) throw StateError(r.stringResult);
  }
}
