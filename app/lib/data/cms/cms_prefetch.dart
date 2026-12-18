/// 采集源的 m3u8 预热（2026-11-28）。
///
/// ## 为什么需要
///
/// 采集站的播放链路是「master.m3u8 → 二级 index.m3u8 → 分片」三层，
/// 手机到这些 CDN 的 RTT 往往 200~400ms。直连时播放器要串行做完：
/// 拉 master、拉二级、拉首片、再解码 —— 真机实测**首帧 9~15 秒**。
///
/// 而详情页打开到用户点播放之间，通常有 2~5 秒的空档（看简介、选集）。
/// 这段时间足够把 m3u8 和前几片拉到本机，播放时走 `127.0.0.1` 就是毫秒级。
/// 红果源一直是这么做的（`prefetch_store` + `HLS_HEAD_RELAY`），这里给采集源
/// 做同一件事，只是不自带鉴权、不用分片窗口，逻辑简单很多。
///
/// ## 落盘格式（必须与 `LocalHlsServer._rewrite` 对齐）
///
/// ```
/// <dir>/pl.m3u8      ← 分片行写成 file://<dir>/sN.ts
/// <dir>/pl.src.m3u8  ← 原始 playlist（文件被淘汰时按序号回退到源站地址）
/// <dir>/s1.ts s2.ts …
/// ```
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../../infra/trace.dart';
import '../local/local_hls_server.dart';

class CmsPrefetch {
  CmsPrefetch._();

  /// 预热前几片。3 片 ≈ 3~4 秒的画面，够播放器起播并继续往后拉。
  static const int _segs = 20;

  static const Map<String, String> _headers = <String, String>{
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/122.0.0.0 Mobile Safari/537.36',
    'Accept': '*/*',
  };

  /// key → 本机地址（命中即用）
  static final Map<String, String> _ready = <String, String>{};

  /// 同一集只预热一次
  static final Map<String, Future<String?>> _busy = <String, Future<String?>>{};

  static String _key(String gid, int ep) => 'cms_${gid}_$ep';

  /// 已经预热好的本机地址，没有则 null。
  static String? recall(String gid, int ep) => _ready[_key(gid, ep)];

  /// 如果在预热中，最多等 [ms] 毫秒拿结果（用户点得比预热快时用）。
  static Future<String?> pending(String gid, int ep,
      {int ms = 2500}) {
    final k = _key(gid, ep);
    final hit = _ready[k];
    if (hit != null) return Future<String?>.value(hit);
    final b = _busy[k];
    if (b == null) return Future<String?>.value(null);
    return b.timeout(Duration(milliseconds: ms), onTimeout: () => null);
  }

  /// 预热一集的播放列表 + 前 [_segs] 片。
  ///
  /// 幂等：并发调用共用同一个 Future；失败返回 null（调用方回落源站地址）。
  static Future<String?> warm(String gid, int ep, String m3u8) {
    final k = _key(gid, ep);
    final hit = _ready[k];
    if (hit != null) return Future<String?>.value(hit);
    final busy = _busy[k];
    if (busy != null) return busy;
    final f = _run(k, m3u8).whenComplete(() => _busy.remove(k));
    _busy[k] = f;
    return f;
  }

  static Future<String?> _run(String key, String m3u8) async {
    final sw = Stopwatch()..start();
    Directory? dir;
    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 6)
        ..idleTimeout = const Duration(seconds: 3);
      try {
        // ① master → 二级
        var base = m3u8.substring(0, m3u8.lastIndexOf('/') + 1);
        var pl = await _text(client, m3u8);
        if (pl == null || pl.isEmpty) return null;
        if (pl.contains('#EXT-X-STREAM-INF')) {
          final v = _firstLine(pl);
          if (v == null) return null;
          final vUrl = v.startsWith('http') ? v : '$base$v';
          final pl2 = await _text(client, vUrl);
          if (pl2 == null || pl2.isEmpty) return null;
          pl = pl2;
          base = vUrl.substring(0, vUrl.lastIndexOf('/') + 1);
        }
        // ② 分片绝对地址
        final segs = <String>[];
        for (final raw in const LineSplitter().convert(pl)) {
          final l = raw.trim();
          if (l.isEmpty || l.startsWith('#')) continue;
          segs.add(l.startsWith('http') ? l : '$base$l');
        }
        if (segs.isEmpty) return null;

        final root = await _rootDir();
        dir = Directory('${root.path}/$key');
        if (dir.existsSync()) dir.deleteSync(recursive: true);
        dir.createSync(recursive: true);

        // ③ 写两份清单：pl.m3u8 的分片行换成 file://，pl.src.m3u8 换成**绝对地址**
        //
        // 2026-11-28 修：原来 pl.src.m3u8 直接写 `pl` 原文，而 `pl` 里的分片行
        // 经常是相对路径（`seg0.ts`）。`LocalHlsServer._srcUrlOf` 读到它以后
        // 拿去当代拉地址 → `Uri.parse('seg0.ts')` 没有 host → 代拉必然失败 →
        // 302 到一个相对 Location → mpv 直接报错。这就是「80 秒后失败」里
        // 除了 Referer 之外的第二颗地雷。
        // 现在按行序把分片行逐个替换成 segs 里算好的绝对地址，行序不变，
        // `_srcUrlOf` 按下标取回来的一定是能直接请求的 URL。
        final want = segs.length < _segs ? segs.length : _segs;
        final out = <String>[];
        final srcOut = <String>[];
        var idx = 0;
        for (final raw in const LineSplitter().convert(pl)) {
          final t = raw.trim();
          if (t.isEmpty) {
            out.add(t);
            srcOut.add(t);
            continue;
          }
          if (t.startsWith('#')) {
            out.add(t);
            srcOut.add(t);
            continue;
          }
          idx++;
          out.add('file://${dir.path}/s$idx.ts');
          // idx 是 1-based，segs 是 0-based；理论上不会越界（同一个 pl 解析两遍），
          // 越界就退回原行，宁可让代拉自己失败也不要写坏文件。
          srcOut.add(idx <= segs.length ? segs[idx - 1] : t);
        }
        File('${dir.path}/pl.m3u8').writeAsStringSync(out.join('\n'));
        File('${dir.path}/pl.src.m3u8').writeAsStringSync(srcOut.join('\n'));
        // 记下二级 playlist 的真实地址：分片代拉要做 Referer 兜底时，
        // 「整条 m3u8 的地址」比「host 根路径」更像采集站会白名单的东西。
        try {
          File('${dir.path}/meta.txt').writeAsStringSync(base);
        } catch (_) {}

        // ④ 下载前 N 片
        var got = 0;
        for (var i = 0; i < want; i++) {
          final ok = await _download(client, segs[i], '${dir.path}/s${i + 1}.ts');
          if (!ok) break;
          got++;
        }
        if (got == 0) return null;

        // ⑤ 发布到本机服务
        final url =
            await LocalHlsServer.instance.publish(key, '${dir.path}/pl.m3u8');
        if (url == null) return null;
        _ready[key] = url;
        trace('cms.warm.ok', 'key=$key segs=$got/$want ${sw.elapsedMilliseconds}ms');
        return url;
      } finally {
        client.close(force: true);
      }
    } catch (e) {
      trace('cms.warm.err', '$e');
      try {
        if (dir != null && dir.existsSync()) dir.deleteSync(recursive: true);
      } catch (_) {}
      return null;
    }
  }

  static Future<Directory> _rootDir() async {
    final tmp = await getTemporaryDirectory();
    final d = Directory('${tmp.path}/cms_hls');
    if (!d.existsSync()) d.createSync(recursive: true);
    return d;
  }

  static Future<String?> _text(HttpClient c, String url) async {
    try {
      final req = await c.getUrl(_uri(url)).timeout(const Duration(seconds: 8));
      _headers.forEach(req.headers.set);
      final res = await req.close().timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) return null;
      return await res.transform(utf8.decoder).join().timeout(
            const Duration(seconds: 8),
          );
    } catch (_) {
      return null;
    }
  }

  static Future<bool> _download(HttpClient c, String url, String path) async {
    try {
      final req = await c.getUrl(_uri(url)).timeout(const Duration(seconds: 10));
      _headers.forEach(req.headers.set);
      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) return false;
      final f = File(path);
      final sink = f.openWrite();
      await for (final chunk in res.timeout(const Duration(seconds: 10))) {
        sink.add(chunk);
      }
      await sink.close();
      return f.lengthSync() > 0;
    } catch (_) {
      return false;
    }
  }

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

  static String? _firstLine(String playlist) {
    for (final raw in const LineSplitter().convert(playlist)) {
      final l = raw.trim();
      if (l.isEmpty || l.startsWith('#')) continue;
      return l;
    }
    return null;
  }
}
