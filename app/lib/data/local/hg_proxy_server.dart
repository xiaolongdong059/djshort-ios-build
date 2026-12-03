// S1 本机视频代理（2026-11-30；S4 段缓存 2026-12-01；对照沃TV `HongguoVideoProxy`）。
//
// ## 干什么
//
// 播放器不再直连 CDN，而是永远开一条**本机固定形态**的地址：
//
//   mpv → http://127.0.0.1:<port>/v/<id>.mp4
//        └─ 代理按 Range 透传到源站（补 UA），密文流回给 ffmpeg 解密
//
// ## S4 段缓存（2026-12-01）
//
// **写透式**：不清空、不分块拉——上游原样流式回给 mpv 的**同一时刻**
// 追加写进磁盘缓存；下次同一 id 再来（重看/回拖/换实例）直接读盘。
//
// 为什么不分块：实测上游首字节 83~171ms（n=5），把 8MB 拆成 8 个 1MB
// 请求会多付 1 秒级延迟，起播直接变慢——违背 S1 的初衷。
// 写透零额外延迟，命中时又完全不回源。
//
// **id 用 `hg://` 原地址**（不含签名）：红果每次 open 都重新 mint 直链，
// 按 http 地址做键永远 miss；按 sid/集号/清晰度做键才跨签名稳定。
//
// ## 红线
//
//   · 只绑 `InternetAddress.loopbackIPv4`，外部不可达；
//   · 只接受本服务 publish 过的 id，不做任意 URL 开放代理（防 SSRF）；
//   · Range 语义完整透传：命中前缀 + 回源续接，Content-Range 自己算；
//   · 解密 key 不经过这一层（mpv 侧 demuxer-lavf-o 照旧，S2 才接管）；
//   · 缓存有上限（[_kCacheMaxBytes]），超了淘汰最旧的 id，不动正在用的那个。
//
// ## trace 约定
//
//   proxy.listen / publish / open / up / done / err   （S1）
//   proxy.cache.hit    纯缓存命中（不回源）
//   proxy.cache.part   前缀命中、剩余回源续接
//   proxy.cache.miss   未命中，回源 + 写透
//   proxy.cache.write  写透进度（每 4MB 一条，避免刷屏）
//   proxy.cache.evict  淘汰
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../../infra/trace.dart';
import './cenc.dart';

/// S4 缓存开关（编译期）。关掉 = 纯 S1 透传，一行回滚。
const bool kProxyCacheEnabled = true;

/// S2 解密开关（编译期）。关掉 = 回到「mpv 自己用 demuxer-lavf-o 解密」。
const bool kCencDecryptEnabled = true;

/// 单 id 缓存上限 64MB（1080p 短剧单集 8~20MB，够放 3~4 集）。
const int _kCacheMaxBytes = 64 << 20;

/// 写透进度打点粒度。
const int _kWriteTraceStep = 4 << 20;

/// B 路线（2026-12-01 晚）：解析 moov 时拉下来的头部密文，解密后落盘多少。
///
/// 为什么是 192KB：红果实测 moov 在前 160KB 内（`docs/S0-B-cenc-format.md`），
/// mpv 拿到完整 moov 就能建解码器。给 192KB 留 32KB 余量，一次 flush 就能
/// 把 moov 交出去；再多解纯 Dart AES 是白烧主线程（实测解密 CPU 占比 ~2%，
/// 但 1MB 一次解完要几十毫秒，没必要）。
const int _kSeedBytes = 192 << 10;

/// 首块 flush 阈值（B 路线）。
///
/// 原来攒够 1MB 才吐第一口，2.5MB/s 的链路上就是 **400ms 的纯等待**
/// （实测 `proxy.dec.ttfb` 727~1645ms 里占大头）。首块给 192KB 就吐，
/// 之后回落到 1MB 批量——总吞吐不变，起播快一截。
const int _kFirstFlush = 192 << 10;

/// 伪装头：与 `playback_session._mpvHeaders` 保持一致（Pixel 7 UA）。
const Map<String, String> kProxyUpstreamHeaders = <String, String>{
  'User-Agent': 'Mozilla/5.0 (Linux; Android 13; Pixel 7) '
      'AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/120.0.0.0 Mobile Safari/537.36',
};

/// 一个 id 的连续缓存段 `[start, end)`。
///
/// 只维护**一段连续区间**：mpv 的读取天然是「从头顺着来」，
/// 回拖时走的也是区间内部；真跳到区间之前就当作未命中重新开始
/// （把旧段丢掉）——简单模型够用，复杂区间树是过度设计。
class _SegCache {
  _SegCache(this.file);

  final File file;
  int start = 0;
  int end = 0;

  /// 远端总字节数（从 Content-Range 学到的，-1 = 未知）。
  int total = -1;

  /// 有请求正在写这个 id（避免两路并发写同一个文件）。
  bool busy = false;

  bool covers(int pos) => end > start && pos >= start && pos < end;
}

class HgProxyServer {
  HgProxyServer._();

  static final HgProxyServer instance = HgProxyServer._();

  HttpServer? _srv;
  int _port = 0;

  /// id → 上游真实地址。只有 publish 过的 id 能被代理，别的请求 404。
  final Map<String, String> _routes = <String, String>{};

  /// id → 缓存段（LRU 用插入序：`_cacheOrder` 里最前面的最旧）。
  final Map<String, _SegCache> _cache = <String, _SegCache>{};

  /// S2：id → 解密 key（32 hex）。有 key 的 id 才有 `/d/` 路由。
  final Map<String, String> _keys = <String, String>{};

  /// id → 已解析的 CENC 表（懒加载，首个请求时解析 moov）。
  final Map<String, _DecState> _dec = <String, _DecState>{};
  final List<String> _cacheOrder = <String>[];
  Directory? _cacheDir;

  /// 遗留④（2026-12-01）：缓存索引落盘，跨进程复用。
  /// 没有它，重开 App 后所有缓存都被当成不可信垃圾删掉。
  File? _indexFile;
  DateTime _indexSavedAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 起来一次就常驻。幂等，重复调用直接返回。
  Future<void> ensure() async {
    if (_srv != null) return;
    final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _srv = srv;
    _port = srv.port;
    if (kProxyCacheEnabled) {
      try {
        // 2026-12-01 目标④：缓存必须跨进程持久，用 files 目录（getApplicationSupportDirectory），
        // 不能用 getTemporaryDirectory()（= cache 目录，系统可随时清理，实测杀进程后
        // `proxy.cache.index restored=0` 缓存全丢）。files 目录系统不清，由我们自己的
        // 64MB 上限 + LRU 淘汰（_evictIfNeeded）管容量。
        final base = await getApplicationSupportDirectory();
        final d = Directory('${base.path}/hgproxy');
        if (!await d.exists()) await d.create(recursive: true);
        _cacheDir = d;
        _indexFile = File('${d.path}/index.json');
        await _loadIndex();
      } catch (e) {
        trace('proxy.cache.err', 'dir $e');
      }
    }
    trace('proxy.listen', 'port=$_port cache=${_cacheDir != null}');
    unawaited(srv.forEach(_handle).catchError((Object e) {
      trace('proxy.err', 'server-loop $e');
    }));
  }

  /// 登记一条 id → 上游，返回给播放器的本机地址。
  ///
  /// [cacheKey]：缓存键（传 `hg://` 原地址；缺省用真实地址，签名一变就 miss）。
  String publish(String id, String upstream, {String? cacheKey}) {
    assert(_srv != null, 'HgProxyServer.publish before ensure()');
    _routes[id] = upstream;
    if (kProxyCacheEnabled && cacheKey != null) {
      _aliasCacheKey(id, cacheKey);
    }
    trace('proxy.publish', 'id=$id n=${_routes.length}');
    return 'http://127.0.0.1:$_port/v/$id.mp4';
  }

  /// S2：登记一条**解密**路由（`/d/<id>.mp4`，出明文）。
  ///
  /// 和 [publish] 的区别：这里由代理自己解 CENC，播放器**不需要**
  /// `demuxer-lavf-o=decryption_key`。keyHex = play API 下发的 32 hex。
  String publishDecrypt(String id, String upstream, String keyHex) {
    assert(_srv != null, 'HgProxyServer.publishDecrypt before ensure()');
    _routes[id] = upstream;
    _keys[id] = keyHex;
    // 2026-12-01 晚（切剧 1s）：**不再因为换了签名就作废 moov 解析**。
    //
    // 原来是 `_dec.remove(id)`，理由是「上游换了 → 旧表作废」。但红果每次
    // open 都重新 mint 一条带签名的直链，id 是按 `hg://sid/ep?q=档` 算的稳定值
    // —— 签名变了文件没变，moov（sample 表/iv）完全一样。原来那行等于把
    // 预取阶段辛苦解析好的表**每播一次就扔一次**，冷开白付 0.4~1.4s
    // （实测 `proxy.dec.ready +378/+660/+1389ms`）。
    // 现在保留：同 id 同档 = 同一个文件，解析结果可复用。
    _parsedFor[id] = upstream;
    trace('proxy.publish.dec', 'id=$id key=${keyHex.length}');
    return 'http://127.0.0.1:$_port/d/$id.mp4';
  }

  /// `id → 上一次解析 moov 时用的上游`（只做观测，不参与判定）。
  final Map<String, String> _parsedFor = <String, String>{};

  /// 该地址是不是解密路由（会话据此决定要不要给 mpv 下 key）。
  bool isDecryptUrl(String url) => url.contains('/d/');

  /// 已登记的条数（观测泄漏用：换集后应稳定在个位数）。
  int get routeCount => _routes.length;

  void unpublish(String id) {
    _routes.remove(id);
  }

  /// id 换成稳定键：直接把缓存段挂在稳定键下，读的时候按稳定键找。
  ///
  /// 实现上就是「记 id → 稳定键」，避免每次 publish 都换文件。
  final Map<String, String> _stable = <String, String>{};

  void _aliasCacheKey(String id, String key) {
    _stable[id] = key;
  }

  Future<_SegCache?> _cacheOf(String id) async {
    if (!kProxyCacheEnabled || _cacheDir == null) return null;
    final key = _stable[id] ?? id;
    // 稳定键和 id 指向同一份缓存：先按稳定键找，找不到再看 id（重启恢复的条目
    // 是按稳定键存的）。`_stable` 在 publish 时登记，早于任何 cacheOf 调用。
    final hit = _cache[key];
    if (hit != null) {
      // LRU 提升
      _cacheOrder.remove(key);
      _cacheOrder.add(key);
      return hit;
    }
    try {
      final f = File('${_cacheDir!.path}/$key.bin');
      final c = _SegCache(f);
      if (await f.exists()) {
        // 走到这里说明索引里没有这个 key（有的话上面就命中了）——
        // 无元数据的旧文件不可信，清掉重来。
        try {
          await f.delete();
        } catch (_) {}
      }
      _cache[key] = c;
      _cacheOrder.add(key);
      await _evictIfNeeded(keep: key);
      return c;
    } catch (e) {
      trace('proxy.cache.err', 'open $e');
      return null;
    }
  }

  Future<void> _evictIfNeeded({required String keep}) async {
    final int before = _cache.length;
    int total = 0;
    for (final e in _cache.entries) {
      total += e.value.end - e.value.start;
    }
    while (total > _kCacheMaxBytes && _cacheOrder.length > 1) {
      final oldest = _cacheOrder.firstWhere((k) => k != keep,
          orElse: () => '');
      if (oldest.isEmpty) break;
      _cacheOrder.remove(oldest);
      final c = _cache.remove(oldest);
      if (c != null) {
        total -= c.end - c.start;
        try {
          await c.file.delete();
        } catch (_) {}
        trace('proxy.cache.evict', 'key=$oldest');
      }
    }
    // 淘汰过才同步索引（目标④：索引要反映磁盘真实状态，重开才能捡回剩下的）。
    if (_cache.length != before) unawaited(_saveIndex(force: true));
  }

  /// 遗留④：把磁盘上已有的缓存段捡回来。
  ///
  /// 索引格式：`{ "k": [start, end, total], ... }`，文件名为 `<k>.bin`，
  /// 文件长度必须等于 end-start，否则视为不可信（写一半被杀就会这样）。
  Future<void> _loadIndex() async {
    final f = _indexFile;
    if (f == null || !await f.exists()) return;
    try {
      final j = jsonDecode(await f.readAsString());
      if (j is! Map) return;
      var n = 0;
      for (final e in j.entries) {
        final key = '${e.key}';
        final v = e.value;
        if (v is! List || v.length < 3) continue;
        final st = (v[0] as num).toInt();
        final en = (v[1] as num).toInt();
        final tot = (v[2] as num).toInt();
        if (en <= st) continue;
        final bf = File('${_cacheDir!.path}/$key.bin');
        if (!await bf.exists()) continue;
        final len = await bf.length();
        if (len != en - st) continue;
        final c = _SegCache(bf)
          ..start = st
          ..end = en
          ..total = tot;
        _cache[key] = c;
        _cacheOrder.add(key);
        n++;
      }
      trace('proxy.cache.index', 'restored=$n');
    } catch (e) {
      trace('proxy.cache.err', 'index load $e');
    }
  }

  /// 遗留④：索引落盘（节流 2 秒，写透期间不会狂写盘）。
  Future<void> _saveIndex({bool force = false}) async {
    final f = _indexFile;
    if (f == null) return;
    final now = DateTime.now();
    if (!force && now.difference(_indexSavedAt).inMilliseconds < 2000) return;
    _indexSavedAt = now;
    try {
      final m = <String, List<int>>{};
      for (final e in _cache.entries) {
        if (e.value.end > e.value.start) {
          m[e.key] = [e.value.start, e.value.end, e.value.total];
        }
      }
      await f.writeAsString(jsonEncode(m), flush: false);
    } catch (e) {
      trace('proxy.cache.err', 'index save $e');
    }
  }

  /// 遗留⑤（S2）：提前把 moov 解析好，首播不再付那 300+ms。
  ///
  /// 幂等；失败只是没预热，播放时还会再解析一次（不会更差）。
  Future<void> prepareDecrypt(String id) async {
    if (!kCencDecryptEnabled || _dec.containsKey(id)) return;
    if (_decPending.contains(id)) return;
    _decPending.add(id);
    final up = _routes[id];
    final key = _keys[id];
    if (up == null || key == null) return;
    try {
      await _decState(id, up);
    } catch (e) {
      trace('proxy.dec.prep.err', 'id=$id $e');
    } finally {
      _decPending.remove(id);
    }
  }

  /// 正在解析中的 id（防止 prepare 与首个请求并发重复解析）。
  final Set<String> _decPending = <String>{};

  /// 让代理把**文件头部 N 字节（明文）先落进本地缓存**（2026-12-01 晚）。
  ///
  /// 为什么不整集：整集 3~14MB 会把池预热的带宽抢光（实测 `pool.warm.ready`
  /// 8 次 0 次达成）。头部 1.5MB 只够 mpv 起播 + 缓冲十来秒，下完约 0.5~1.5s，
  /// 代价小一个量级；收益是冷开的 `proxy.dec.ttfb`（实测 727~1645ms）变成读盘。
  ///
  /// 做法是**请求自己的代理**而不是另写一套拉流：缓存写透、sample 分片解密、
  /// 边界处理全在 [_serveDecrypt] 里，重复实现只会多一处出错的地方。
  Future<void> prefetchHead(String id, {int bytes = 1500 * 1024}) async {
    if (!kCencDecryptEnabled || bytes <= 0) return;
    final up = _routes[id];
    final key = _keys[id];
    if (up == null || key == null) return;
    // moov 先解析好（幂等）：解析完才知道 sample 表，解密才有依据。
    await prepareDecrypt(id);
    final sw = Stopwatch()..start();
    final client = HttpClient();
    try {
      final req =
          await client.getUrl(Uri.parse('http://127.0.0.1:$_port/d/$id.mp4'));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${bytes - 1}');
      final res = await req.close();
      var got = 0;
      await for (final chunk in res) {
        got += chunk.length;
        if (got >= bytes) break;
      }
      trace('proxy.dec.prefetch',
          'id=$id got=$got +${sw.elapsedMilliseconds}ms');
    } catch (e) {
      // 主动 break 会让服务端写缓存中断，属预期；记录不抛。
      trace('proxy.dec.prefetch.end', 'id=$id +${sw.elapsedMilliseconds}ms $e');
    } finally {
      client.close(force: true);
    }
  }

  /// 解析 `bytes=a-b` / `bytes=a-`。返回 (start, end?)；end 含，null=到末尾。
  static (int, int?) _parseRange(String? header) {
    if (header == null) return (0, null);
    final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(header);
    if (m == null) return (0, null);
    final a = int.tryParse(m.group(1) ?? '') ?? 0;
    final bRaw = m.group(2) ?? '';
    final b = bRaw.isEmpty ? null : int.tryParse(bRaw);
    return (a, b);
  }

  /// 唯一的响应组装点：缓存前缀（可选）+ 上游续接，一个 206 响应发完。
  ///
  /// 为什么不再拆两个方法：`HttpResponse` 只能 close 一次，
  /// 「盘上给一段、网上续一段」必须写在同一个响应里。
  /// 唯一的响应组装点。
  ///
  /// 两种模式，**只有缓存能完整给出时自己写头**：
  ///
  ///   A 透传（无缓存前缀 / 总长未知）：完全照抄上游的 status + Content-Range
  ///     + Content-Length，边回传边写透。这保证冷开与 S1 完全一致——
  ///     自己拼头会错（2026-12-01 事故：冷开时总长未知，拼出
  ///     `content-range: bytes 0-0/*` 且没有 Content-Length，mpv 直接不起播）。
  ///
  ///   B 前缀拼接：缓存能覆盖 [start, 某点]，剩余续接上游。此时总长在
  ///     写入时就学到了（cache.total），头部由我们按缓存事实生成。
  Future<void> _serve(
    HttpRequest req,
    String id,
    String upstream,
    _SegCache? cache,
    int start,
    int? end,
    Stopwatch sw,
  ) async {
    final res = req.response;
    // 只有「缓存覆盖 start 且总长已知」才走前缀模式
    final bool prefixMode =
        cache != null && cache.covers(start) && cache.total > 0;

    var from = start; // 尚未给出、需要回源的第一个字节
    var prefixEnd = start - 1;
    if (prefixMode) {
      final cacheEnd = cache.end; // 不含
      final wantEnd = end ?? cacheEnd - 1;
      prefixEnd = wantEnd < cacheEnd - 1 ? wantEnd : cacheEnd - 1;
      from = prefixEnd + 1;
      final pure = (end != null && prefixEnd >= end) ||
          (end == null && prefixEnd >= cache.total - 1);
      trace(
          pure ? 'proxy.cache.hit' : 'proxy.cache.part',
          'id=$id $start-$prefixEnd/${cache.total} '
          '+${sw.elapsedMilliseconds}ms');
    } else if (cache != null) {
      trace('proxy.cache.miss', 'id=$id $start-');
    }

    final covered = prefixMode &&
        ((end != null && prefixEnd >= end) ||
            (end == null && prefixEnd >= cache.total - 1));

    // ---- B 前缀模式：头部由缓存事实生成，后续续接不覆盖头 ----
    var served = 0;
    if (prefixMode) {
      res.statusCode = HttpStatus.partialContent;
      res.headers.contentType = ContentType('video', 'mp4');
      if (end != null) {
        res.headers.set('content-range', 'bytes $start-$end/${cache.total}');
        res.contentLength = end - start + 1;
      } else {
        res.headers.set(
            'content-range', 'bytes $start-${cache.total - 1}/${cache.total}');
        res.contentLength = cache.total - start;
      }
      try {
        final raf = await cache.file.open();
        try {
          await raf.setPosition(start);
          var left = prefixEnd - start + 1;
          while (left > 0) {
            final chunk = await raf.read(left > 262144 ? 262144 : left);
            if (chunk.isEmpty) break;
            res.add(chunk);
            served += chunk.length;
            left -= chunk.length;
          }
        } finally {
          await raf.close();
        }
      } catch (e) {
        trace('proxy.err', 'disk $e');
      }
      if (covered) {
        await res.flush();
        await res.close();
        trace('proxy.done',
            'id=$id sent=$served +${sw.elapsedMilliseconds}ms (cache)');
        return;
      }
    }

    // ---- 回源（A 模式从 start 起；B 模式从 prefixEnd+1 续接）----
    final canWrite = cache != null && !cache.busy;
    if (canWrite) {
      cache.busy = true;
      if (from < cache.start || from > cache.end) {
        // 回拖到区间前 / 中间有洞：连续模型作废，重开一段
        cache.start = from;
        cache.end = from;
        try {
          if (await cache.file.exists()) await cache.file.delete();
        } catch (_) {}
      }
    }
    RandomAccessFile? raf;
    var writeBytes = 0;
    var nextTraceAt = _kWriteTraceStep;
    final client = HttpClient();
    try {
      if (canWrite) {
        raf = await cache.file.open(mode: FileMode.append);
      }
      final upReq = await client.getUrl(Uri.parse(upstream));
      kProxyUpstreamHeaders.forEach(upReq.headers.set);
      upReq.headers.set(HttpHeaders.rangeHeader,
          end == null ? 'bytes=$from-' : 'bytes=$from-$end');
      upReq.followRedirects = true;
      final upRes = await upReq.close();
      // 学总长（bytes a-b/total）
      if (cache != null) {
        final cr = upRes.headers.value('content-range');
        final m = cr == null ? null : RegExp(r'/(\d+)').firstMatch(cr);
        if (m != null) {
          cache.total = int.tryParse(m.group(1) ?? '') ?? cache.total;
        }
      }
      trace('proxy.up',
          'id=$id status=${upRes.statusCode} from=$from '
          '+${sw.elapsedMilliseconds}ms');

      if (!prefixMode) {
        // A 模式：完全照抄上游（status/Content-Range/Content-Length）
        res.statusCode = upRes.statusCode;
        res.headers.contentType = ContentType('video', 'mp4');
        final cr = upRes.headers.value('content-range');
        if (cr != null) res.headers.set('content-range', cr);
        if (upRes.contentLength >= 0) {
          res.contentLength = upRes.contentLength;
        }
      }

      // 顺序消费：写盘也 await（同一 RAF 并发写会错序），64KB <1ms 无感。
      await for (final chunk in upRes) {
        res.add(chunk);
        served += chunk.length;
        if (raf != null && cache != null) {
          try {
            await raf.writeFrom(chunk);
            cache.end += chunk.length;
            writeBytes += chunk.length;
            if (writeBytes >= nextTraceAt) {
              nextTraceAt += _kWriteTraceStep;
              trace('proxy.cache.write', 'id=$id total=${cache.end}');
            }
          } catch (e) {
            trace('proxy.cache.err', 'write $e');
            try {
              await raf.close();
            } catch (_) {}
            raf = null;
          }
        }
      }
      await res.flush();
      await res.close();
      trace('proxy.done',
          'id=$id sent=$served +${sw.elapsedMilliseconds}ms'
          '${prefixMode ? ' (part)' : ''}');
    } catch (e) {
      trace('proxy.err', 'id=$id $e');
      try {
        await res.close();
      } catch (_) {}
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
      if (canWrite) {
        cache.busy = false;
        unawaited(_saveIndex());
      }
      client.close(force: true);
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final sw = Stopwatch()..start();
    // 只认 /v/<id>.mp4；其余一律 404（不做开放代理）。
    final segs = req.uri.pathSegments;
    final isDec = segs.isNotEmpty && segs[0] == 'd';
    if (req.method != 'GET' ||
        segs.length != 2 ||
        (!isDec && segs[0] != 'v') ||
        !segs[1].endsWith('.mp4')) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final id = segs[1].substring(0, segs[1].length - 4);
    final upstream = _routes[id];
    if (upstream == null) {
      trace('proxy.open', 'id=$id miss');
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final range = req.headers.value(HttpHeaders.rangeHeader);
    final (int start, int? end) = _parseRange(range);
    trace('proxy.open', 'id=$id${isDec ? ' dec' : ''} range=${range ?? '-'}');
    if (isDec) {
      await _serveDecrypt(req, id, upstream, start, end, sw);
      return;
    }
    final cache = await _cacheOf(id);
    await _serve(req, id, upstream, cache, start, end, sw);
  }
  /// 从上游 Range 拉一段（解密路径专用，不走 S4 缓存：缓存里是密文，
  /// 而这条路径需要按 sample 边界随机读，模型不同，混用会把两边都搞复杂）。
  Future<Uint8List> _fetchRange(String upstream, int a, int b) async {
    final client = HttpClient();
    try {
      final r = await client.getUrl(Uri.parse(upstream));
      kProxyUpstreamHeaders.forEach(r.headers.set);
      r.headers.set(HttpHeaders.rangeHeader, 'bytes=$a-$b');
      r.followRedirects = true;
      final res = await r.close();
      if (res.statusCode != 200 && res.statusCode != 206) {
        throw CencException('upstream ${res.statusCode} for $a-$b');
      }
      final out = BytesBuilder(copy: false);
      await for (final c in res) {
        out.add(c);
      }
      return out.takeBytes();
    } finally {
      client.close(force: true);
    }
  }

  /// 懒解析：拉文件头 → 找 moov → 建 CENC 表。
  ///
  /// 并发去重：prepare 与首个播放请求会同时进来，两个都去拉 moov 是白费
  /// （真机 trace 里 `dec.ready` 一条打两次就是这个原因）。
  final Map<String, Future<_DecState>> _decFut = <String, Future<_DecState>>{};

  Future<_DecState> _decState(String id, String upstream) {
    final hit = _dec[id];
    if (hit != null) return Future<_DecState>.value(hit);
    final inflight = _decFut[id];
    if (inflight != null) return inflight;
    final f = _parseDec(id, upstream);
    _decFut[id] = f;
    return f.whenComplete(() => _decFut.remove(id));
  }

  Future<_DecState> _parseDec(String id, String upstream) async {
    final keyHex = _keys[id];
    if (keyHex == null || keyHex.length < 32) {
      throw CencException('no key for id=$id');
    }
    final sw = Stopwatch()..start();
    // 总长探测（0-0）与 moov 拉取**并行**：两者是独立请求，串起来会白付
    // 一次 RTT。大文件 moov 要 2~4 次顺序请求，实测 `dec.ready` 被拖到 8.3s。
    Future<int> probeTotal() async {
      var total = -1;
      try {
        final client = HttpClient();
        final r = await client.getUrl(Uri.parse(upstream));
        kProxyUpstreamHeaders.forEach(r.headers.set);
        r.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
        final res = await r.close();
        final cr = res.headers.value('content-range');
        final m = cr == null ? null : RegExp(r'/(\d+)').firstMatch(cr);
        if (m != null) total = int.tryParse(m.group(1) ?? '') ?? -1;
        else if (res.contentLength == 1) {
          // 服务器忽略了 Range，返回整文件长度
          total = res.contentLength;
        }
        await res.drain<void>();
        client.close(force: true);
      } catch (_) {}
      return total;
    }

    final Future<int> totalFut = probeTotal();
    // 先拉 512KB 探 moov（红果实测 moov 在前 160KB 内；大剧集 senc 表会把
    // moov 撑到 300~500KB，所以给 512KB 留量）。窗口不能贪大：慢网/被 CDN
    // 限速时（实测跌到 0.5MB/s），拉满 1MB 要 2 秒才返回，反而拖慢首帧。
    //
    // 2026-12-01 晚实测：1MB 窗口下 `proxy.dec.ready` 845~1311ms（n=4），
    // 是冷开 ttfb 的最大单块。收到 512KB 后跨境只要 ~200ms，不够再按
    // moov 实际长度补拉一次（本来就有这段逻辑）。
    var buf = await _fetchRange(upstream, 0, (512 << 10) - 1);
    // 顶层 box 走路：moov 可能超出这 4MB（超长剧集）
    var need = 0;
    var p = 0;
    while (p + 8 <= buf.length) {
      final size = ByteData.view(buf.buffer).getUint32(p);
      final type = String.fromCharCodes(buf.sublist(p + 4, p + 8));
      final boxSize = size == 0 ? -1 : size;
      if (boxSize < 0) break;
      if (type == 'moov') {
        need = p + boxSize;
        break;
      }
      p += boxSize;
    }
    if (need > buf.length) {
      buf = await _fetchRange(upstream, 0, need - 1);
    }
    final info = parseCenc(buf);
    if (info == null || !info.ok) {
      throw CencException('not cenc or unparsable (info=${info?.scheme})');
    }
    final int total = await totalFut;
    final key = <int>[];
    for (var i = 0; i + 1 < keyHex.length && key.length < 16; i += 2) {
      key.add(int.parse(keyHex.substring(i, i + 2), radix: 16));
    }
    final st = _DecState(info, AesCtr(key), total);
    _dec[id] = st;
    trace('proxy.dec.ready',
        'id=$id samples=${info.samples.length} iv=${info.ivSize} '
        'total=$total +${sw.elapsedMilliseconds}ms');
    // B 路线（2026-12-01 晚）：这段密文是**为了找 moov 已经付过带宽**拉下来的，
    // 原来解析完就扔，播放请求又从 `bytes=0-` 重下一遍（跨境 2.5MB/s ≈ 400ms）。
    // 现在直接解密写进缓存，冷开从「重下 1MB」变成「读盘 192KB」。
    //
    // 必须 **await** 而不是 unawaited：首个播放请求紧跟着 _decState 进来，
    // 若 seed 还在异步写盘，`cache.covers(0)` 仍是 false，照样回源 from=0，
    // 等于白做（20:36 实测：seed 成功但 `proxy.dec.up from=0` 仍出现）。
    // 代价只有 11~17ms（seed 自身耗时），换掉的是 400ms 的重复下载。
    await _seedHead(id, buf, st);
    return st;
  }

  /// 把解析 moov 时已拉下来的头部密文解密后写进缓存（B 路线）。
  ///
  /// 只做 0 字节起的一段连续前缀，写完 `cache.start=0 / cache.end=n`，
  /// [_serveDecrypt] 的前缀命中路径就能直接读盘，上游只从 n 往后续接。
  /// 失败只当没预热（播放时还会正常回源），不抛。
  Future<void> _seedHead(String id, Uint8List cipher, _DecState st) async {
    if (!kProxyCacheEnabled) return;
    final n0 = cipher.length < _kSeedBytes ? cipher.length : _kSeedBytes;
    if (n0 <= 0) return;
    final cache = await _cacheOf(id);
    if (cache == null || cache.busy) return;
    // 已有从 0 起的更完整段就别覆盖（播放请求可能先写进来了）
    if (cache.end > cache.start && cache.start == 0) return;
    cache.busy = true;
    final sw = Stopwatch()..start();
    RandomAccessFile? raf;
    try {
      final plain = Uint8List(n0);
      final samples = st.info.samples;
      var i = 0;
      while (i < n0) {
        final si = st.indexOf(i);
        if (si < 0) {
          // 明文区（box 头 / padding）：一直抄到下一个 sample 起点
          var lo = 0, hi = samples.length - 1, next = -1;
          while (lo <= hi) {
            final mid = (lo + hi) >> 1;
            if (samples[mid].off > i) {
              next = samples[mid].off;
              hi = mid - 1;
            } else {
              lo = mid + 1;
            }
          }
          var n = (next > i ? next : n0) - i;
          if (n > n0 - i) {
            n = n0 - i;
          }
          if (n <= 0) n = n0 - i; // 兜底防死循环
          plain.setRange(i, i + n, cipher, i);
          i += n;
        } else {
          final s = samples[si];
          var n = s.end - i;
          if (n > n0 - i) n = n0 - i;
          st.ctr.xorRange(cipher, i, i, plain, n, s.iv, i - s.off);
          i += n;
        }
      }
      if (await cache.file.exists()) await cache.file.delete();
      raf = await cache.file.open(mode: FileMode.write);
      await raf.writeFrom(plain);
      cache.start = 0;
      cache.end = n0;
      if (st.total > 0) cache.total = st.total;
      trace('proxy.dec.seed',
          'id=$id bytes=$n0 +${sw.elapsedMilliseconds}ms');
    } catch (e) {
      trace('proxy.dec.seed.err', 'id=$id $e');
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
      cache.busy = false;
      // 索引必须在句柄关掉之后再落盘：否则索引写着 192KB、文件还没落够，
      // 进程被杀后 `_loadIndex` 长度校验不过，白丢一段缓存。
      unawaited(_saveIndex(force: true));
    }
  }

  /// 解密模式：按字节区间流式输出明文。
  ///
  /// 数据面：一条上游连接（`bytes=a-`），边收边按 sample 表分片解密，
  /// **不额外加任何 RTT**（这是 S4 学到的教训：分块拉会被首字节延迟吃掉）。
  /// 落在 sample 之间的字节（box 头、padding）原样透传。
  Future<void> _serveDecrypt(HttpRequest req, String id, String upstream,
      int start, int? end, Stopwatch sw) async {
    final res = req.response;
    _DecState st;
    try {
      st = await _decState(id, upstream);
    } catch (e) {
      trace('proxy.dec.err', 'id=$id $e');
      res.statusCode = HttpStatus.badGateway;
      await res.close();
      return;
    }
    final total = st.total;
    if (total > 0 && start >= total) {
      res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      await res.close();
      return;
    }
    final reqEnd = end ?? (total > 0 ? total - 1 : null);
    // S2×S4 合并：解密路径缓存的是**明文**（同 id 的 _SegCache）。
    // 回看重播直接出盘，不再重解（否则每次回看都要 300ms 解析 + 首帧解码）。
    final cache = await _cacheOf(id);

    // B 路线（2026-12-01 晚）：**前缀命中也要吐出去，再从盘尾续接上游**。
    //
    // 原来只有「缓存覆盖整个请求」才出盘，部分覆盖时直接从 `start` 回源 ——
    // 于是 [_seedHead] 辛辛苦苦解好的 192KB 一次都用不上，冷开照旧重下。
    // 现在拼成同一个 206：先给盘上的 [start, prefixEnd]，再让上游从
    // prefixEnd+1 接着给，头只写一次。
    var fromNet = start;
    var prefixEnd = start - 1;
    var headerDone = false;
    void writeHead(int? endInclusive) {
      if (headerDone) return;
      headerDone = true;
      res.statusCode = HttpStatus.partialContent;
      res.headers.contentType = ContentType('video', 'mp4');
      res.headers.set('content-range',
          'bytes $start-${endInclusive ?? '*'}/${total > 0 ? total : '*'}');
      if (endInclusive != null) {
        res.contentLength = endInclusive - start + 1;
      }
    }

    if (cache != null && cache.covers(start) && cache.end > cache.start) {
      final cacheEnd = cache.end;
      final wantEnd = reqEnd ?? cacheEnd - 1;
      prefixEnd = wantEnd < cacheEnd - 1 ? wantEnd : cacheEnd - 1;
      final pure = prefixEnd >= wantEnd;
      trace(
          pure ? 'proxy.dec.cache.hit' : 'proxy.dec.cache.part',
          'id=$id $start-$prefixEnd/${total > 0 ? total : '?'} '
          '+${sw.elapsedMilliseconds}ms');
      writeHead(reqEnd);
      try {
        final raf = await cache.file.open();
        try {
          await raf.setPosition(start);
          var left = prefixEnd - start + 1;
          while (left > 0) {
            final b = await raf.read(left > 262144 ? 262144 : left);
            if (b.isEmpty) break;
            res.add(b);
            left -= b.length;
          }
        } finally {
          await raf.close();
        }
      } catch (e) {
        trace('proxy.dec.err', 'disk $e');
      }
      await res.flush();
      if (pure) {
        await res.close();
        return;
      }
      fromNet = prefixEnd + 1;
    }
    // 写透：只有从缓存末尾/空文件开始才连续
    final canWrite = cache != null && !cache.busy &&
        (cache.end == fromNet || cache.end == cache.start);
    if (canWrite) {
      cache.busy = true;
      if (cache.end != fromNet) {
        cache.start = fromNet;
        cache.end = fromNet;
        try {
          if (await cache.file.exists()) await cache.file.delete();
        } catch (_) {}
      }
    }
    writeHead(reqEnd);

    // 提升到 try 外：客户端中断（seek 走 / mpv 放弃）时 catch 里也要关掉它，
    // 否则缓存文件句柄泄漏、写了一半的数据不落盘（目标④续播场景实测无 cache.write）。
    RandomAccessFile? wraf0;
    final client = HttpClient();
    try {
      final upReq = await client.getUrl(Uri.parse(upstream));
      kProxyUpstreamHeaders.forEach(upReq.headers.set);
      upReq.headers.set(HttpHeaders.rangeHeader,
          reqEnd == null ? 'bytes=$fromNet-' : 'bytes=$fromNet-$reqEnd');
      upReq.followRedirects = true;
      final upRes = await upReq.close();
      trace('proxy.dec.up',
          'id=$id status=${upRes.statusCode} from=$fromNet '
          '+${sw.elapsedMilliseconds}ms');

      // 滚动的「当前绝对位置」+ 输出块缓冲（按 256KB 聚合解密）
      var abs = fromNet;
      var limit = reqEnd ?? -1;
      final out = BytesBuilder(copy: false);
      var outLen = 0;
      var decBytes = 0;
      var plainBytes = 0;
      // 解密 CPU 累计（精确回答「慢在 AES 还是慢在网络」）
      var decCpuUs = 0;
      final cpuSw = Stopwatch();

      RandomAccessFile? wraf;
      if (canWrite) {
        try {
          wraf = await cache!.file.open(mode: FileMode.append);
        } catch (e) {
          trace('proxy.dec.err', 'open cache $e');
        }
      }
      wraf0 = wraf;
      var wroteBytes = 0;
      var ttfbLogged = false;
      Future<void> flushOut() async {
        if (outLen == 0) return;
        final bytes = out.takeBytes();
        outLen = 0;
        if (wraf0 != null && cache != null) {
          try {
            await wraf0.writeFrom(bytes);
            wroteBytes += bytes.length;
            cache.end += bytes.length;
          } catch (e) {
            trace('proxy.dec.err', 'cache write $e');
            try {
              await wraf0.close();
            } catch (_) {}
          }
        }
        res.add(bytes);
        await res.flush();
        if (!ttfbLogged) {
          ttfbLogged = true;
          trace('proxy.dec.ttfb', 'id=$id +${sw.elapsedMilliseconds}ms');
        }
      }

      await for (final raw in upRes) {
        // 流里给的是 List<int>，统一成 Uint8List 才能零拷贝 sublistView
        final chunk = raw is Uint8List ? raw : Uint8List.fromList(raw);
        var i = 0;
        while (i < chunk.length) {
          if (limit >= 0 && abs > limit) break;
          final remainToLimit = limit >= 0 ? limit - abs + 1 : 1 << 30;
          final si = st.indexOf(abs);
          if (si < 0) {
            // 明文区：一直到下一个 sample 起点（或本块结束）
            var n = chunk.length - i;
            final samples = st.info.samples;
            // 找下一个 sample 的起点
            var lo = 0, hi = samples.length - 1, next = -1;
            while (lo <= hi) {
              final mid = (lo + hi) >> 1;
              if (samples[mid].off > abs) {
                next = samples[mid].off;
                hi = mid - 1;
              } else {
                lo = mid + 1;
              }
            }
            var room = next > 0 ? next - abs : 1 << 30;
            if (n > room) n = room;
            if (n > remainToLimit) n = remainToLimit;
            if (n <= 0) n = chunk.length - i; // 兜底防死循环
            out.add(Uint8List.sublistView(chunk, i, i + n));
            outLen += n;
            plainBytes += n;
            i += n;
            abs += n;
          } else {
            final s = st.info.samples[si];
            var n = s.end - abs;
            if (n > chunk.length - i) n = chunk.length - i;
            if (n > remainToLimit) n = remainToLimit;
            final src = Uint8List.sublistView(chunk, i, i + n);
            final dst = Uint8List(n);
            cpuSw
              ..reset()
              ..start();
            st.ctr.xorRange(src, 0, 0, dst, n, s.iv, abs - s.off);
            cpuSw.stop();
            decCpuUs += cpuSw.elapsedMicroseconds;
            out.add(dst);
            outLen += n;
            decBytes += n;
            i += n;
            abs += n;
          }
          // 2026-12-01：256KB 一刷 + 每刷一次写盘，实测把链路压到 1~3MB/s；
          // 放大到 1MB，写盘与 flush 次数降到 1/4。
          // B 路线：**首块例外**，给到 [_kFirstFlush] 就吐 —— 原来攒满 1MB
          // 才出第一口，2.5MB/s 上就是 400ms 的纯等待（`proxy.dec.ttfb` 大头）。
          if (outLen >= (ttfbLogged ? (1 << 20) : _kFirstFlush)) {
            await flushOut();
          }
        }
        if (limit >= 0 && abs > limit) break;
      }
      await flushOut();
      if (wraf0 != null && cache != null) {
        try {
          await wraf0.close();
        } catch (_) {}
        if (total > 0) cache.total = total;
        trace('proxy.dec.cache.write', 'id=$id bytes=$wroteBytes end=${cache.end}');
        // 写透一完成就立即落盘索引（force），别等 2s 节流 —— 用户看完随手划走
        // 再回来时进程可能已重建，索引必须在数据落盘后同步持久化（目标④）。
        unawaited(_saveIndex(force: true));
      }
      await res.close();
      final int el = sw.elapsedMilliseconds;
      final double mbps = el > 0 ? (servedMbps(decBytes + plainBytes, el)) : 0;
      final int cpuMs = decCpuUs ~/ 1000;
      final double cpuShare = el > 0 ? cpuMs * 100 / el : 0;
      trace('proxy.dec.done',
          'id=$id dec=$decBytes plain=$plainBytes total=${abs - start} '
          '+${el}ms ${mbps.toStringAsFixed(1)}MB/s cpu=${cpuMs}ms'
          '(${cpuShare.toStringAsFixed(0)}%)');
    } catch (e) {
      trace('proxy.dec.err', 'id=$id $e');
      try {
        await res.close();
      } catch (_) {}
      // 客户端中断（seek / mpv 放弃）也把写了一半的缓存收尾：
      // 关句柄 + 落盘索引，下次回看能命中已写入的前缀段（目标④续播场景）。
      try {
        if (wraf0 != null) await wraf0.close();
      } catch (_) {}
      if (cache != null && cache.end > cache.start) {
        unawaited(_saveIndex(force: true));
      }
    } finally {
      if (canWrite) cache?.busy = false;
      client.close(force: true);
    }
  }
}

/// 吞吐换算（MB/s，仅用于打点）。
double servedMbps(int bytes, int ms) =>
    ms <= 0 ? 0 : (bytes / 1048576) * 1000 / ms;

/// S2 解密状态（2026-12-01）：一个 id 的 CENC 表 + AES-CTR。
class _DecState {
  _DecState(this.info, this.ctr, this.total);
  final CencInfo info;
  final AesCtr ctr;
  int total;

  /// 二分找覆盖 [pos] 的 sample（返回下标；不在 sample 内返回 -1）。
  int indexOf(int pos) {
    final s = info.samples;
    var lo = 0, hi = s.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      final x = s[mid];
      if (pos < x.off) {
        hi = mid - 1;
      } else if (pos >= x.end) {
        lo = mid + 1;
      } else {
        return mid;
      }
    }
    return -1;
  }
}
