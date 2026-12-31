/// 采集源线路测速选快（2026-11-28）。
///
/// ## 从哪来的
///
/// 照搬 `D:\tmp\xpg\app\lib\core\source_probe.dart`（痞帅兔的客户端测速，
/// 242 行）—— 那边测的是「同一部剧的多条 m3u8 线路谁先出声」，这里测的是
/// 「同一集的多个源谁先出声」，场景换了，判据一样。
///
/// ## 为什么测首字节（TTFB）而不是下载速度
///
/// 痞帅兔那边踩过：第一版量「拉完 16KB 的时间」，真机全超时、误判成
/// 「测速无判别力」并熔断。原因是首帧只要收到第一块数据就能解码，
/// 而 16KB 在慢速链路上要等好几个 RTT。所以正确的量是**首字节时间**，
/// 它直接对应「多久能起播」。
///
/// ## 为什么默认线路先跑
///
/// 实测第一条（源站给的第一个线路）在多数情况下就是最快的。等所有线路
/// 都测完再取最小，纯属白等 0.5~1.5 秒。规则：
///   · 第一条拿到首字节 → 立刻用它；
///   · 第一条超过 [headStart] 还没回 → 谁先回用谁。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../infra/trace.dart';

class CmsProbe {
  CmsProbe._();

  static const Map<String, String> _headers = <String, String>{
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/122.0.0.0 Mobile Safari/537.36',
    'Accept': '*/*',
  };

  static const int failMs = 1 << 30;

  /// 选过的线路（key = 剧 id + 集号），下次直接复用，省一次 0.5~1.5s 的测速。
  static final Map<String, String> _picked = <String, String>{};

  /// 连续全灭计数：两次才熔断（一次就关会误伤，痞帅兔 2026-11-02 踩过）。
  static int _failStreak = 0;
  static const int _failLimit = 2;

  static bool get disabled => _failStreak >= _failLimit;

  static String? recall(String key) => _picked[key];

  /// 从候选地址里挑最快的一个。全部失败返回第一个（让播放器自己报错）。
  ///
  /// 只测 http(s)；`/share/` 那种播放页不参与测速（它是 HTML 不是流）。
  static Future<String> pick(
    String key,
    List<String> urls, {
    Duration timeout = const Duration(milliseconds: 1600),
    Duration headStart = const Duration(milliseconds: 350),
  }) async {
    final list = urls.where((u) => u.startsWith('http')).toList();
    if (list.isEmpty) return urls.isEmpty ? '' : urls.first;
    if (list.length == 1) return list.first;

    final hit = _picked[key];
    if (hit != null && list.contains(hit)) return hit;
    if (disabled) return list.first;

    final done = Completer<String>();
    var resolved = false;
    void finish(String url, int ms) {
      if (resolved) return;
      resolved = true;
      _failStreak = 0;
      _picked[key] = url;
      if (_picked.length > 200) _picked.remove(_picked.keys.first);
      trace('cms.probe.pick', 'key=$key ms=$ms lines=${list.length}');
      if (!done.isCompleted) done.complete(url);
    }

    final futs = <int, Future<int>>{};
    for (var i = 0; i < list.length; i++) {
      futs[i] = _score(list[i], timeout);
    }
    // ① 第一条：拿到首字节立刻定
    futs[0]!.then((ms) {
      if (ms < failMs) finish(list[0], ms);
    }).catchError((Object _) {});
    // ② 其余：让第一条先跑 headStart，之后谁先回谁抢
    for (var i = 1; i < list.length; i++) {
      final idx = i;
      futs[idx]!.then((ms) async {
        if (ms >= failMs) return;
        await Future<void>.delayed(headStart);
        if (resolved) return;
        finish(list[idx], ms + headStart.inMilliseconds);
      }).catchError((Object _) {});
    }
    // ③ 兜底：全灭
    Future<void>.delayed(timeout + const Duration(milliseconds: 300), () {
      if (resolved) return;
      _failStreak++;
      trace('cms.probe.fail', 'key=$key streak=$_failStreak');
      resolved = true;
      if (!done.isCompleted) done.complete(list.first);
    });
    return done.future;
  }

  /// 一条线路计分：拉 m3u8 → 取第一个绝对分片 → 量首字节。
  static Future<int> _score(String playlistUrl, Duration timeout) async {
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..idleTimeout = const Duration(seconds: 2);
    try {
      var pl = await _text(client, playlistUrl, timeout);
      if (pl == null || pl.isEmpty) return failMs;
      var seg = _firstSegment(pl);
      // master playlist：里面只有 variant，没有分片 —— 再展开一层。
      if (seg == null) {
        final v = _firstLine(pl);
        if (v == null) return failMs;
        final vUrl = v.startsWith('http')
            ? v
            : '${playlistUrl.substring(0, playlistUrl.lastIndexOf('/'))}/$v';
        pl = await _text(client, vUrl, timeout);
        if (pl == null || pl.isEmpty) return failMs;
        seg = _firstSegment(pl, base: vUrl);
        if (seg == null) return failMs;
      }
      return await _ttfb(client, seg, timeout);
    } catch (_) {
      return failMs;
    } finally {
      client.close(force: true);
    }
  }

  static Future<String?> _text(
      HttpClient c, String url, Duration timeout) async {
    try {
      final req = await c.getUrl(_uri(url)).timeout(timeout);
      _headers.forEach(req.headers.set);
      final res = await req.close().timeout(timeout);
      if (res.statusCode != 200) return null;
      return await res.transform(utf8.decoder).join().timeout(timeout);
    } catch (_) {
      return null;
    }
  }

  static Future<int> _ttfb(
      HttpClient c, String url, Duration timeout) async {
    final sw = Stopwatch()..start();
    try {
      final req = await c.getUrl(_uri(url)).timeout(timeout);
      _headers.forEach(req.headers.set);
      req.headers.set('Range', 'bytes=0-65535');
      final res = await req.close().timeout(timeout);
      if (res.statusCode < 200 || res.statusCode >= 400) return failMs;
      await for (final chunk in res.timeout(timeout)) {
        if (chunk.isNotEmpty) return sw.elapsedMilliseconds;
      }
      return failMs;
    } catch (_) {
      return failMs;
    }
  }

  /// 分片里的中文路径要先转义（采集站常见 `.../第01集/x.ts`）。
  static Uri _uri(String url) {
    var ascii = true;
    for (final c in url.codeUnits) {
      if (c > 127) {
        ascii = false;
        break;
      }
    }
    return Uri.parse(ascii ? url : Uri.encodeFull(url));
  }

  /// media playlist 的第一条**绝对地址**分片；是 master 则返回 null。
  static String? _firstSegment(String playlist, {String? base}) {
    if (playlist.contains('#EXT-X-STREAM-INF')) return null;
    for (final raw in const LineSplitter().convert(playlist)) {
      final l = raw.trim();
      if (l.isEmpty || l.startsWith('#')) continue;
      if (l.startsWith('http')) return l;
      if (base != null) {
        return '${base.substring(0, base.lastIndexOf('/'))}/$l';
      }
      return null;
    }
    return null;
  }

  static String? _firstLine(String playlist) {
    for (final raw in const LineSplitter().convert(playlist)) {
      final l = raw.trim();
      if (l.isEmpty || l.startsWith('#')) continue;
      return l;
    }
    return null;
  }
}
