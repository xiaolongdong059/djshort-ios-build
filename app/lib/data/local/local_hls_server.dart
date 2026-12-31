// localhost HLS 服务（PREFETCH P2，2026-11-02；P2.6 修分片协议，2026-11-08）。
//
// ## 协议白名单的真相（2026-11-08 真机取证）
//
// 曾以为「mpv 不能播本地 playlist + 远程分片，但能播 http playlist + file:// 分片」
// —— 前半句对，**后半句错**。真机日志：
//
//   error/ffmpeg file: Protocol 'file' not on whitelist
//     'http,https,tls,rtp,tcp,udp,crypto,httpproxy,data'!
//   warn/ffmpeg/demuxer hls: Failed to open segment 0 of playlist 0
//   warn/ffmpeg/demuxer hls: Segment 0 of playlist 0 failed too many times, skipping
//
// 即 media_kit 的 ffmpeg 编译时**没有开 file 协议**。于是预取明明命中
// （`prefetch.hit arc=1,2,3`）、分片也确实在盘上，播放器却一片都读不到，
// 逐片跳过 —— 缓存等于完全空转。
//
// ## 现在的链路
//
//   mpv → http://127.0.0.1:<port>/h/<key>.m3u8
//        └─ 服务端**在发送时**把 `file://` 行改写成 `/s/<key>/sN.ts`
//   mpv → http://127.0.0.1:<port>/s/<key>/sN.ts   ← 分片也走 http
//
// 为什么在服务端改写而不是落盘时就写 http：落盘发生在预取阶段，那时
// HttpServer 可能还没起、端口未知；而 mpv 每次开播都会重新拉 playlist，
// 改写放在发送时刻永远是当前端口。磁盘格式保持不变，旧缓存直接兼容。
//
// 只绑 `InternetAddress.loopbackIPv4`，外部不可达。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import './img_codec.dart';
import '../../app/telemetry/probe.dart';
import '../../infra/trace.dart';

/// 分片 MIME：mp2t 是 HLS 的 .ts 标准类型；给 application/octet-stream
/// 也能播，但 mpv 会走更多探测，实测首帧略慢，所以显式给对。
const _mimeTs = 'video/mp2t';

class LocalHlsServer {
  LocalHlsServer._();

  static final LocalHlsServer instance = LocalHlsServer._();

  HttpServer? _srv;

  /// key → 本地 playlist 绝对路径
  final Map<String, String> _routes = <String, String>{};

  /// key → 缓存目录（分片在这里）。separate from _routes 是为了
  /// playlist 被删掉、但内存里还留着分片目录的那一瞬间不至于越界。
  final Map<String, String> _dirs = <String, String>{};

  /// key → 源站 playlist 地址（**远程代理模式**，2026-11-28）。
  ///
  /// 为什么需要：预热只是「提前下前 20 片」，弱网实测一部剧要 37 秒才够，
  /// 用户 0.5 秒就点播了 —— 预热永远赶不上。赶不上时原来直接把源站 m3u8
  /// 丢给 mpv，mpv 直连 CDN 拉分片**不带 Referer/UA**，采集站全拒，
  /// 表现就是 `player.stall.zero reopen` 每 8 秒一次、画面 0 帧。
  ///
  /// 现在改成：拿不到预热产物就把源站地址登记在这里，mpv 仍然连本机，
  /// 由本机现拉 playlist + 逐个代拉分片（补 UA、放宽证书、失败四级 Referer）。
  final Map<String, String> _remote = <String, String>{};

  /// key → 该 playlist 的分片绝对地址表（远程代理模式下，下标 = sN 的 N-1）。
  final Map<String, List<String>> _segUrls = <String, List<String>>{};

  /// key → 上一次拉到的远程 playlist 文本 + 时间（mpv 会反复重载，别每次都回源）。
  final Map<String, _RemotePl> _remotePl = <String, _RemotePl>{};

  /// 远程 playlist 的内存缓存时长。mpv 首次开播会连拉 2~3 次
  /// （master → 解析 → 重载），2 秒足够覆盖这一段，又不会让「新更新的集」拿旧表。
  static const Duration _remoteTtl = Duration(seconds: 2);

  /// 连续失败次数：端口/权限出问题时干脆放弃预取，别每次播放都试一遍
  int _fails = 0;

  /// 服务端记账：被 mpv 真正取走的 playlist / 分片数量。
  ///
  /// 为什么要在服务端数，而不是去翻 mpv 日志：mpv 日志是环形缓冲，
  /// 用「出现次数做差」会在缓冲回绕时得到负数或 0 —— 属于典型假阴性
  /// （AI经验案例 7）。服务端计数只增不减，是行为证据。
  int _plServed = 0;
  int _segServed = 0;
  int _segMiss = 0;

  /// 服务是否已就绪（供调用方判断要不要等）
  bool get ready => _srv != null;

  /// 当前端口（未起来返回 0）
  int get port => _srv?.port ?? 0;

  /// 提前把服务绑起来（本机模式的图片路由要用端口，见 `Api.img`）。
  ///
  /// 为什么单独开一个入口：原来只有 `publish()` 会 bind，而 publish 只在
  /// 「有可预取的 playlist」时才被调用 —— 首屏 20 张海报不可能等它。
  /// 启动流程里 await 一次（实测几毫秒），之后 `port` 恒大于 0。
  Future<void> warmup() async {
    await _ensureServer();
  }

  /// 绑定 loopback 随机端口（幂等；失败计数到 2 就彻底放弃）。
  Future<HttpServer?> _ensureServer() async {
    final cur = _srv;
    if (cur != null) return cur;
    if (_fails >= 2) return null;
    try {
      // 端口 0 = 内核分配空闲端口，不会跟别的 App 抢
      final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      s.listen((req) {
        unawaited(_handle(req));
      });
      _srv = s;
      trace('prefetch.srv.ok', 'port=${s.port}');
      return s;
    } catch (e) {
      _fails++;
      trace('prefetch.srv.err', '$e fails=$_fails');
      return null;
    }
  }

  /// 发布一份 playlist，返回 mpv 该用的地址。失败返回 null（调用方走原路）。
  Future<String?> publish(String key, String playlistPath) async {
    _routes[key] = playlistPath;
    _dirs[key] = File(playlistPath).parent.path;
    _plBase.remove(key); // 目录可能变了，Referer 缓存必须失效
    final s = await _ensureServer();
    if (s == null) return null;
    // 2026-11-28：运行时日志里 mpv 拿到的地址少了端口，先把发布值记下来。
    trace('hls.publish', 'key=$key port=${s.port}');
    return 'http://127.0.0.1:${s.port}/h/$key.m3u8';
  }

  /// 发布一份**远程** playlist（源站在线，本地只做代理）。
  ///
  /// 与 [publish] 的区别：`publish` 指向磁盘上已落好的 playlist（预热产物），
  /// 这里只登记源站 URL，playlist 在 mpv 请求时现拉。两者共用同一个 key 空间，
  /// 查表顺序永远是「本地优先，远程兜底」—— 预热后来赶上了就自动升级。
  ///
  /// 返回 mpv 该用的地址；服务起不来返回 null（调用方回退源站地址）。
  Future<String?> publishRemote(String key, String m3u8Url) async {
    final s = await _ensureServer();
    if (s == null) return null;
    final old = _remote[key];
    if (old != m3u8Url) {
      // 换源（切线路/换集）：清掉旧的分片表，否则会拿上一条线路的地址
      _segUrls.remove(key);
      _remotePl.remove(key);
    }
    _remote[key] = m3u8Url;
    trace('hls.remote', 'key=$key url=${_tailUrl(m3u8Url)}');
    return 'http://127.0.0.1:${s.port}/h/$key.m3u8';
  }

  /// 撤掉一份路由（缓存被删/淘汰时调用，避免 404 循环）
  void retract(String key) {
    _routes.remove(key);
    _dirs.remove(key);
    _plBase.remove(key);
    _remote.remove(key);
    _segUrls.remove(key);
    _remotePl.remove(key);
  }

  /// 把 playlist 里的 `file://` 分片行改写成走本服务的 http 地址。
  ///
  /// ## 2026-11-28 第二次改：**全量改写**，不再看磁盘有没有
  ///
  /// 上一版只改写「此刻确实存在的文件」，其余行原样保留 `file://` 或回退源站
  /// 地址。两个后果：
  ///
  /// 1. 保留 `file://` → mpv 的 ffmpeg 没编 file 协议（见文件头注释），
  ///    一片都读不到；
  /// 2. 回退源站地址 → **mpv 直连 CDN 时不带 Referer/UA**，采集站校验不过，
  ///    用户看到的就是「播到 80 秒左右就失败」（80 秒 ≈ 预热的 20 片）。
  ///
  /// 全量改写后，`/s/` 路由成为唯一出口，磁盘没有的分片由服务端**按需代拉**
  /// （补 UA/Referer、放宽证书、落盘缓存），代拉也失败才 302 回源 —— 也就是
  /// 把原来「mpv 裸奔直连」这一层，换成「本地代理先试一次」。
  String _rewrite(String text, String key) {
    final p = _srv?.port ?? 0;
    if (p <= 0) return text;
    if (!_dirs.containsKey(key)) return text;
    final out = <String>[];
    for (final line in const LineSplitterX().split(text)) {
      final t = line.trim();
      if (t.startsWith('file://')) {
        final name = t.substring(t.lastIndexOf('/') + 1);
        if (name.isNotEmpty) {
          out.add('http://127.0.0.1:$p/s/$key/$name');
          continue;
        }
      }
      out.add(line);
    }
    return out.join(_nl);
  }

  /// 从 `pl.src.m3u8` 里按分片序号取回源站绝对地址。
  ///
  /// `pl.src.m3u8` 是预取落盘时保存的**原始 playlist**（未改写），
  /// 序号与 pl.m3u8 一一对应，所以 `s12.ts` → 第 12 个非注释行。
  String? _srcUrlOf(String key, String name) {
    final dir = _dirs[key];
    if (dir == null) return null;
    final m = RegExp(r'^s(\d+)\.ts$').firstMatch(name);
    if (m == null) return null;
    final idx = int.tryParse(m.group(1) ?? '');
    if (idx == null || idx <= 0) return null;
    try {
      final f = File('$dir/pl.src.m3u8');
      if (!f.existsSync()) return null;
      final lines = const LineSplitterX().split(f.readAsStringSync());
      var n = 0;
      for (final l in lines) {
        final t = l.trim();
        if (t.isEmpty || t.startsWith('#')) continue;
        n++;
        if (n == idx) return t;
      }
    } catch (_) {}
    return null;
  }

  // ── 分片按需代理（2026-11-28）────────────────────────────────────────

  /// 紧急通道（mpv 正在等的那一片）名额。
  ///
  /// 2026-11-28 第三轮实测的账：
  ///   · 单流 83KB/s → 差 20%，播到 5 分钟必卡（分片 9.2s vs 片长 4s）
  ///   · 6 条并行时单片 45KB/s，但**总吞吐 270KB/s**（2.2Mbps，比 800kbps 码率富余）
  ///
  /// 也就是说这条链路不是「总量被限」，而是「单条流跑不满」。
  /// 之前并发 6 之所以更差，是因为预读和 mpv 共用一条通道 ——
  /// mpv 要的片排在预读后面。现在拆成两条独立通道，互不占位。
  static const int _proxyConcurrent = 3;
  _Sem? _proxySem;

  /// 预读通道名额（4 条并行把总吞吐拉起来）
  static const int _aheadConcurrent = 4;
  _Sem? _aheadSem;

  /// 正在拉的请求（`key/file` → Future）。mpv 会对同一片重试，去重后只发一次。
  final Map<String, Future<Uint8List?>> _proxyInflight =
      <String, Future<Uint8List?>>{};

  int _segProxyOk = 0;
  int _segProxyFail = 0;

  // ── 预读（2026-11-28 第二次修卡顿）──────────────────────────────────
  //
  // ## 为什么必须预读（真机数据）
  //
  // 日志实测（21:26 那一串）：
  //   s43 573KB/2799ms  s44 165KB/3605ms  s45 228KB/3693ms
  //   s46 335KB/3470ms  s47 321KB/2213ms  s48 337KB/3447ms
  // 相邻两片的**完成间隔** 5.2~5.9 秒，而一片只播 4 秒 —— 每片净亏 1~2 秒，
  // 累积起来就是用户说的「播 1 秒卡 3 秒」。
  //
  // 根因有两个，缺一不可：
  //   1. **没有任何预读**：mpv 请求一片才拉一片，永远是「拉到才播」；
  //   2. **单连接跑不满带宽**：RTT 400ms + 慢启动，一条流约 100KB/s，
  //      而 4 条并行能把 RTT 隐藏掉，同样的总带宽下每片耗时降到 1 秒级。
  //
  // 所以预读窗口按「mpv 刚请求的那一片」往后推 [_aheadCount] 片，
  // 并行拉，落盘后 mpv 再要就直接命中磁盘（毫秒级）。
  /// 预读窗口（片）。
  ///
  /// 2026-11-28 第三轮定值。判断依据不是感觉，是两条曲线：
  ///   · 播放消耗 ≈ 100KB/s（800kbps 码率）
  ///   · 预读 4 条并行总吞吐 ≈ 180~270KB/s
  /// 净增 80~170KB/s，所以「预读能追上播放，只是慢」。
  /// 窗口 8 片 ≈ 32 秒内容 ≈ 4MB，在 180KB/s 下约 22 秒建满 ——
  /// 起播 20 秒后就该有明显缓冲余量。
  ///
  /// 之前把它设成 0 是因为实现有两个错（预读只有 1 个名额、和 mpv 抢同一条
  /// 通道），把「预读慢」误判成「预读有害」。数据见文件头 2026-11-28 段落。
  static const int _aheadCount = 8;

  /// key → 最近一次被 mpv 请求的分片序号（预读锚点）
  final Map<String, int> _anchor = <String, int>{};

  /// key → 最近一次请求时间。用户暂停/退出后不该继续空拉。
  final Map<String, DateTime> _anchorAt = <String, DateTime>{};

  /// 锚点失效时间：超过这么久没有新请求，就不再做预读。
  static const Duration _aheadIdle = Duration(seconds: 20);

  /// 记下 mpv 请求到哪一片了，然后往后预读。
  void _noteSeg(String key, String file) {
    final m = RegExp(r'^s(\d+)\.ts$').firstMatch(file);
    if (m == null) return;
    final n = int.tryParse(m.group(1) ?? '') ?? 0;
    if (n <= 0) return;
    _anchorAt[key] = DateTime.now();
    final cur = _anchor[key] ?? 0;
    // 只前推不后退：mpv 会重试旧片，不能因此把锚点拉回去
    if (n <= cur) return;
    _anchor[key] = n;
    unawaited(_kickAhead(key));
  }

  /// 从当前锚点往后拉 [_aheadCount] 片（已经在磁盘/在途的跳过）。
  Future<void> _kickAhead(String key) async {
    final at = _anchorAt[key];
    if (at == null) return;
    if (DateTime.now().difference(at) > _aheadIdle) return;
    final anchor = _anchor[key] ?? 0;
    final total = _segUrls[key]?.length;
    for (var i = 1; i <= _aheadCount; i++) {
      final n = anchor + i;
      if (total != null && n > total) break;
      final file = 's$n.ts';
      final inflightKey = '$key/$file';
      if (_proxyInflight.containsKey(inflightKey)) continue;
      final src = _segSrcOf(key, n);
      if (src == null) continue;
      final f = await _cacheFileOf(key, file);
      if (f == null || f.existsSync()) continue;
      unawaited(_proxyFetch(key, file, src, f));
    }
  }

  /// 按序号取分片源地址：远程代理模式查 `_segUrls`，预热模式查 `pl.src.m3u8`。
  String? _segSrcOf(String key, int n) {
    final list = _segUrls[key];
    if (list != null) {
      if (n <= 0 || n > list.length) return null;
      return list[n - 1];
    }
    return _srcUrlOf(key, 's$n.ts');
  }

  /// 采集站分片代拉的 UA。**必须与 `CmsPrefetch._headers` 一致** ——
  /// 预热能用这个 UA 拿到分片，就证明它是被 CDN 放行的那个。
  static const String _segUa =
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/122.0.0.0 Mobile Safari/537.36';

  /// 边下边发：从源站拉分片的同时，把收到的块立刻转给 mpv，并同时落盘。
  ///
  /// ## 为什么要这么做（真机数据）
  ///
  /// 老实现是 `consolidateHttpClientResponseBytes` —— 等整片下完才写响应。
  /// 实测单片 300~800KB 要 **3 秒**（RTT 400ms + 1.4Mbps 链路），
  /// mpv 这 3 秒一个字节都拿不到，所以「播 1 秒卡 3 秒」。
  ///
  /// 改成流式后，源站回第一个块（几百 ms）mpv 就能开始解码。
  /// 后续块以链路速度持续到达，只要平均速度 ≥ 码率，播放就不会停。
  ///
  /// ## 落盘策略
  ///
  /// 写 `<file>.part`，**收完才 rename**。原因：中途失败/被 mpv 提前断开时，
  /// 一个残缺的 `.ts` 留在原地，下次会当成「已缓存」直接发出去 ——
  /// 播放器解到一半没数据，比 404 还难查。
  ///
  /// 返回 true = 响应已经写出去（调用方直接 return）；false = 还没写头，
  /// 调用方可以走 302 兜底。
  Future<bool> _proxyStream(
      HttpRequest req, String file, String src, File dst) async {
    Uri? u;
    try {
      u = _uriOf(src);
    } catch (_) {
      return false;
    }
    final sw = Stopwatch()..start();
    // 紧急通道：mpv 正在等的片，不等预读排队
    _proxySem ??= _Sem(_proxyConcurrent);
    await _proxySem!.acquire();
    HttpClient? cli;
    IOSink? sink;
    File? tmp;
    var wrote = false;
    var done = false;
    try {
      cli = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8)
        ..idleTimeout = const Duration(seconds: 8)
        ..badCertificateCallback = (cert, host, port) => true;
      final rq = await cli.getUrl(u).timeout(const Duration(seconds: 10));
      rq.headers.set('User-Agent', _segUa);
      rq.headers.set('Accept', '*/*');
      final rs = await rq.close().timeout(const Duration(seconds: 10));
      if (rs.statusCode != 200 && rs.statusCode != 206) {
        trace('seg.stream.http', 'f=$file code=${rs.statusCode}');
        return false;
      }
      // 到这里才开始写响应头，失败还能走 302
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentType = ContentType.parse(_mimeTs);
      final len = rs.contentLength;
      if (len > 0) req.response.headers.contentLength = len;
      // 关掉服务端缓冲：每块 add 后立刻推出去，别攒着
      req.response.bufferOutput = false;
      wrote = true;

      tmp = File('${dst.path}.part');
      try {
        dst.parent.createSync(recursive: true);
        sink = tmp.openWrite();
      } catch (e) {
        trace('seg.stream.sink.err', '$e');
        sink = null;
      }

      var total = 0;
      var firstMs = -1;
      await for (final chunk in rs.timeout(const Duration(seconds: 15))) {
        if (firstMs < 0) firstMs = sw.elapsedMilliseconds;
        total += chunk.length;
        try {
          sink?.add(chunk);
        } catch (_) {}
        req.response.add(chunk);
        // 每块都 flush：延迟比吞吐重要（mpv 拿到就能解码）
        try {
          await req.response.flush();
        } catch (_) {
          // mpv 提前断开（seek/切集），正常现象
          break;
        }
      }
      done = true;
      _segProxyOk++;
      trace('seg.stream.ok',
          'f=$file ${total}B t=${sw.elapsedMilliseconds}ms'
          ' first=${firstMs}ms ok=$_segProxyOk');
      return true;
    } catch (e) {
      trace('seg.stream.err', 'f=$file ${sw.elapsedMilliseconds}ms $e');
      return wrote;
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
      // 只有「完整收完」才把 .part 转正。中途失败/被断开的残片必须删掉 ——
      // 否则下次会被当成已缓存直接发出去，播放器解到一半没数据。
      try {
        if (tmp != null && tmp.existsSync()) {
          if (done && tmp.lengthSync() > 0) {
            try {
              if (dst.existsSync()) dst.deleteSync();
            } catch (_) {}
            tmp.renameSync(dst.path);
          } else {
            tmp.deleteSync();
          }
        }
      } catch (_) {}
      try {
        await req.response.close();
      } catch (_) {}
      cli?.close(force: true);
      _proxySem!.release();
    }
  }

  /// 代拉一片。成功返回字节（同时落盘），失败返回 null（调用方 302）。
  ///
  /// ## Referer 的三级策略（不是拍脑袋，是被三次 403 打出来的）
  ///
  /// 证据：`CmsPrefetch._download` 和 `CmsProbe._ttfb` 都**只带 UA、不带
  /// Referer**，而预热确实拿到了前 20 片。所以第一个尝试必须是不带 Referer。
  ///
  /// 上一版反过来先带 `Referer: https://host/`（根路径），很可能正是
  /// 「预热成功、按需失败」的分水岭 —— 有些 CDN 的白名单里根路径不在其中，
  /// 带错 Referer 比不带更容易被拒。
  ///
  /// 三级顺序：无 → `origin/` → 分片父目录。每级都记 HTTP 状态码，
  /// 日志里 `seg.proxy` 一行就是完整证据链，不用再猜。
  Future<Uint8List?> _proxyFetch(
      String key, String file, String src, File dst) {
    final k = '$key/$file';
    final busy = _proxyInflight[k];
    if (busy != null) return busy;
    final f = _proxyFetchInner(key, file, src, dst)
        .whenComplete(() => _proxyInflight.remove(k));
    _proxyInflight[k] = f;
    return f;
  }

  Future<Uint8List?> _proxyFetchInner(
      String key, String file, String src, File dst) async {
    final sw = Stopwatch()..start();
    Uri? u;
    try {
      // 采集站常见中文路径（`.../第01集/x.ts`），Uri.parse 会直接抛。
      u = _uriOf(src);
    } catch (_) {
      u = null;
    }
    if (u == null) {
      trace('seg.proxy.badurl', _tailUrl(src));
      return null;
    }
    final parent = u.path.contains('/')
        ? '${u.scheme}://${u.host}${u.path.substring(0, u.path.lastIndexOf('/') + 1)}'
        : '${u.scheme}://${u.host}/';
    // 四级（去重后通常 3~4 个）：无 / host 根 / 分片父目录 / playlist 所在目录
    final refs = <String>['', '${u.scheme}://${u.host}/', parent];
    final plBase = _plBaseOf(key);
    if (plBase != null && plBase.isNotEmpty && !refs.contains(plBase)) {
      refs.add(plBase);
    }

    // 预读走**低优先级通道**：名额比紧急通道更小，宁可少预读，
    // 也不跟 mpv 正在等的那一片抢带宽（2026-11-28 实测：并发 6 时
    // 单片从 3 秒劣化到 12 秒，就是预读把紧急片挤没了）。
    _aheadSem ??= _Sem(_aheadConcurrent);
    await _aheadSem!.acquire();
    try {
      HttpClient? cli;
      try {
        // 采集站的证书链经常不完整（缺中间证书）：Dart 的 BoringSSL 会一直
        // 握手到超时，表现成「既不成功也不报错」。图片那条路早就放宽了，
        // 分片这里原来没有 —— 属于同一类坑的第二处。
        cli = HttpClient()
          ..connectionTimeout = const Duration(seconds: 8)
          ..idleTimeout = const Duration(seconds: 5)
          ..badCertificateCallback = (cert, host, port) => true;
        for (var i = 0; i < refs.length; i++) {
          final ref = refs[i];
          try {
            final rq = await cli.getUrl(u).timeout(const Duration(seconds: 10));
            rq.headers.set('User-Agent', _segUa);
            rq.headers.set('Accept', '*/*');
            if (ref.isNotEmpty) rq.headers.set('Referer', ref);
            final rs = await rq.close().timeout(const Duration(seconds: 10));
            final code = rs.statusCode;
            if (code == 200 || code == 206) {
              final bytes = await consolidateHttpClientResponseBytes(rs)
                  .timeout(const Duration(seconds: 20));
              if (bytes.isEmpty) {
                trace('seg.proxy.empty',
                    'f=$file ref=$i ms=${sw.elapsedMilliseconds}');
                continue;
              }
              try {
                dst.parent.createSync(recursive: true);
                dst.writeAsBytesSync(bytes, flush: false);
              } catch (e) {
                trace('seg.proxy.write.err', '$e');
              }
              _segProxyOk++;
              trace('seg.proxy.ok',
                  'f=$file ref=$i code=$code ${bytes.length}B '
                  '${sw.elapsedMilliseconds}ms ok=$_segProxyOk');
              return bytes;
            }
            // 关键证据：哪一级、什么状态码。查现场只看这一行。
            trace('seg.proxy.http',
                'f=$file ref=$i code=$code ${sw.elapsedMilliseconds}ms');
          } catch (e) {
            trace('seg.proxy.err',
                'f=$file ref=$i ms=${sw.elapsedMilliseconds} $e');
          }
        }
      } finally {
        cli?.close(force: true);
      }
    } finally {
      _aheadSem!.release();
    }
    _segProxyFail++;
    trace('seg.proxy.fail',
        'f=$file ms=${sw.elapsedMilliseconds} fail=$_segProxyFail');
    return null;
  }

  /// 读 `meta.txt`（预取时记下的 playlist 所在目录），给 Referer 兜底用。
  /// 缓存住：一片分片可能重试好几次，别每次都读盘。
  final Map<String, String?> _plBase = <String, String?>{};

  String? _plBaseOf(String key) {
    if (_plBase.containsKey(key)) return _plBase[key];
    String? v;
    try {
      final dir = _dirs[key];
      if (dir != null) {
        final f = File('$dir/meta.txt');
        if (f.existsSync()) {
          v = f.readAsStringSync().trim();
          if (v.isEmpty) v = null;
        }
      }
    } catch (_) {}
    _plBase[key] = v;
    return v;
  }

  // ── 远程 playlist 代理（2026-11-28）──────────────────────────────────

  /// 现拉源站 playlist，把分片行改写成 `http://127.0.0.1:<port>/s/<key>/sN.ts`。
  ///
  /// 两条硬要求：
  /// 1. **相对路径必须转绝对** —— 采集站二级 playlist 里常见裸 `seg0.ts`，
  ///    直接当地址请求会因为「没有 host」失败（这也是预热那条路的同一个雷）。
  /// 2. **master 要再展开一层** —— 否则 mpv 拿到的是只有一条 variant 的清单，
  ///    分片表根本没落到本地。
  Future<void> _serveRemotePl(
      HttpRequest req, String key, String url) async {
    try {
      var text = _remotePl[key]?.fresh(_remoteTtl);
      if (text == null) {
        text = await _loadRemotePl(key, url);
      }
      if (text == null) return await _notFound(req);
      final bytes = text.codeUnits;
      _plServed++;
      trace('hls.remote.pl',
          'key=$key segs=${_segUrls[key]?.length ?? 0} n=$_plServed');
      req.response.headers.contentType =
          ContentType('application', 'vnd.apple.mpegurl');
      req.response.headers.set('Content-Length', '${bytes.length}');
      req.response.add(bytes);
      await req.response.close();
    } catch (e) {
      trace('hls.remote.err', '$e');
      await _notFound(req);
    }
  }

  Future<String?> _loadRemotePl(String key, String url) async {
    final sw = Stopwatch()..start();
    HttpClient? cli;
    try {
      cli = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8)
        // 采集站证书链经常不完整，不放宽就握手到超时（与图片/分片同源问题）
        ..badCertificateCallback = (cert, host, port) => true;
      var src = url;
      var pl = await _fetchText(cli, src);
      if (pl == null) {
        trace('hls.remote.pl.fail', 'key=$key stage=master');
        return null;
      }
      if (pl.contains('#EXT-X-STREAM-INF')) {
        final v = _firstUrlLine(pl);
        if (v == null) return null;
        src = v.startsWith('http') ? v : _absOf(src, v);
        pl = await _fetchText(cli, src);
        if (pl == null) {
          trace('hls.remote.pl.fail', 'key=$key stage=variant');
          return null;
        }
      }
      final segs = <String>[];
      final out = <String>[];
      for (final line in const LineSplitterX().split(pl)) {
        final t = line.trim();
        if (t.isEmpty) {
          out.add(t);
          continue;
        }
        if (t.startsWith('#')) {
          // 加密流的 KEY 地址也要能取到；暂不改写，先留一行证据
          if (t.startsWith('#EXT-X-KEY') && !t.contains('URI="http')) {
            trace('hls.remote.keytag', key);
          }
          out.add(t);
          continue;
        }
        final abs = t.startsWith('http') ? t : _absOf(src, t);
        segs.add(abs);
        out.add('http://127.0.0.1:${_srv!.port}/s/$key/s${segs.length}.ts');
      }
      if (segs.isEmpty) return null;
      _segUrls[key] = segs;
      final text = out.join(_nl);
      _remotePl[key] = _RemotePl(text, DateTime.now());
      trace('hls.remote.load',
          'key=$key segs=${segs.length} ${sw.elapsedMilliseconds}ms');
      // playlist 一拿到就先把前 6 片拉起来，别等 mpv 来要。
      // 这一步直接决定「点播放到出画面」要等几秒：mpv 拿 playlist 时
      // s1 已经在下载了，等它请求 s1 时往往已经落盘。
      _anchor[key] = 0;
      _anchorAt[key] = DateTime.now();
      unawaited(_kickAhead(key));
      return text;
    } catch (e) {
      trace('hls.remote.load.err', '$e');
      return null;
    } finally {
      cli?.close(force: true);
    }
  }

  Future<String?> _fetchText(HttpClient c, String url) async {
    try {
      final rq = await c.getUrl(_uriOf(url)).timeout(const Duration(seconds: 8));
      rq.headers.set('User-Agent', _segUa);
      rq.headers.set('Accept', '*/*');
      final rs = await rq.close().timeout(const Duration(seconds: 8));
      if (rs.statusCode != 200) {
        trace('hls.remote.http', 'code=${rs.statusCode} ${_tailUrl(url)}');
        return null;
      }
      return await rs.transform(utf8.decoder).join()
          .timeout(const Duration(seconds: 8));
    } catch (e) {
      trace('hls.remote.text.err', '${_tailUrl(url)} $e');
      return null;
    }
  }

  /// 相对地址 → 绝对（以 [base] 为基准）。
  static String _absOf(String base, String rel) {
    try {
      return Uri.parse(base).resolve(rel).toString();
    } catch (_) {
      return rel;
    }
  }

  /// playlist 里第一条非注释行的地址（master 的 variant）。
  static String? _firstUrlLine(String pl) {
    for (final line in const LineSplitterX().split(pl)) {
      final t = line.trim();
      if (t.isEmpty || t.startsWith('#')) continue;
      return t;
    }
    return null;
  }

  /// 远程代理模式的分片落盘目录（`<tmp>/cms_rt/<key>`）。
  ///
  /// 与预热的 `cms_hls/<key>` 分开放：预热目录归 `CmsPrefetch` 管（每次预热
  /// 会 `deleteSync(recursive: true)`），代拉产物混进去会被清掉。
  Directory? _rtRoot;

  Future<File?> _cacheFileOf(String key, String file) async {
    final dir = _dirs[key];
    if (dir != null) return File('$dir/$file');
    try {
      var root = _rtRoot;
      if (root == null) {
        final tmp = await getTemporaryDirectory();
        root = Directory('${tmp.path}/cms_rt');
        if (!root.existsSync()) root.createSync(recursive: true);
        _rtRoot = root;
      }
      final d = Directory('${root.path}/$key');
      if (!d.existsSync()) d.createSync(recursive: true);
      return File('${d.path}/$file');
    } catch (e) {
      trace('seg.cachefile.err', '$e');
      return null;
    }
  }

  /// 远程代理模式下按分片序号取源站绝对地址（`s12.ts` → 第 12 个）。
  String? _segUrlOf(String key, String file) {
    final list = _segUrls[key];
    if (list == null) return null;
    final m = RegExp(r'^s(\d+)\.ts$').firstMatch(file);
    if (m == null) return null;
    final idx = int.tryParse(m.group(1) ?? '');
    if (idx == null || idx <= 0 || idx > list.length) return null;
    return list[idx - 1];
  }

  /// 非 ASCII 路径要先整体转义，否则 `Uri.parse` 抛 `Invalid argument`。
  static Uri _uriOf(String url) {
    for (var i = 0; i < url.length; i++) {
      if (url.codeUnitAt(i) > 127) return Uri.parse(Uri.encodeFull(url));
    }
    return Uri.parse(url);
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      final p = req.uri.path;
      // 本机图片路由（2026-11-25）：/img?u=<源图地址>
      //
      // 走这里而不是让 `Image.network` 直连源站的原因：95.3% 的封面是 HEIC，
      // Flutter 解不了。这里下 HEIC → 转 JPEG → 落磁盘缓存，同 URL 只转一次。
      if (p == '/img') {
        return await _serveImg(req);
      }
      // 视频透传（2026-11-25）：/vid?u=<源片地址>
      //
      // 官网 360p 直链（hongguoduanju.com/video/public/…/360p.mp4）是热链
      // 保护的：带 Referer 的请求 206，不带 Referer 的分段请求直接 404
      // （真机实测 `hgpf.norange … status=404`，表现是起播卡住）。
      // mpv 不会替我们带 Referer，所以在 loopback 上加一层透传：
      // 把 Range 原样转发，补齐 Referer/UA，再把 200/206 与 Content-Range
      // 原样吐回去。只白名单本域，别把它变成开放代理。
      if (p == '/vid') {
        return await _serveVid(req);
      }
      // /h/<key>.m3u8  或  /s/<key>/s1.ts
      if (p.startsWith('/h/')) {
        var name = p.substring(p.lastIndexOf('/') + 1);
        if (name.endsWith('.m3u8')) {
          name = name.substring(0, name.length - 5);
        }
        final path = _routes[name];
        if (path != null) {
          final f = File(path);
          if (f.existsSync()) {
            final raw = await f.readAsString();
            final bytes = _rewrite(raw, name).codeUnits;
            _plServed++;
            trace('prefetch.srv.pl', 'key=$name port=${_srv?.port} pl=$_plServed'
                ' seg=$_segServed miss=$_segMiss');
            req.response.headers.contentType =
                ContentType('application', 'vnd.apple.mpegurl');
            req.response.headers.set('Content-Length', '${bytes.length}');
            req.response.add(bytes);
            await req.response.close();
            return;
          }
        }
        // 本地没有（预热没赶上/被淘汰）→ 远程代理兜底
        final remote = _remote[name];
        if (remote != null) {
          return await _serveRemotePl(req, name, remote);
        }
        return await _notFound(req);
      }
      if (p.startsWith('/s/')) {
        // /s/<key>/<file>
        final seg = p.split('/');
        // ['', 's', key, file]
        if (seg.length < 4) return await _notFound(req);
        final key = seg[2];
        final file = seg[3];
        // 只允许本服务登记过的 key + 纯文件名，杜绝 ../ 穿越
        if (file.contains('/') || file.contains('..')) return await _notFound(req);
        // 两种模式都要能服务：
        //   · 预热模式：`_dirs[key]` 指向磁盘目录，命中直接发；
        //   · 远程代理模式（2026-11-28）：`_dirs` 可能为空，地址从 `_segUrls` 取，
        //     落盘到一个独立的 `cms_rt/<key>`，下次同片直接命中。
        if (!_dirs.containsKey(key) && !_remote.containsKey(key)) {
          return await _notFound(req);
        }
        // 预读锚点：mpv 要了第 N 片，就顺手往后拉 N+1..N+6。
        // 放在这里而不是「代拉成功之后」：磁盘命中的片也要推锚点，
        // 否则播到「已预读到的最后一片」就断档（那一片命中，但后面没人在拉）。
        _noteSeg(key, file);
        final f = await _cacheFileOf(key, file);
        if (f == null) return await _notFound(req);
        if (!f.existsSync()) {
          _segMiss++;
          // 分片按需代理（2026-11-28 改造核心）：磁盘没有就**本地代拉**。
          final src = _segUrlOf(key, file) ?? _srcUrlOf(key, file);
          trace('prefetch.seg.miss', 'key=$key f=$file miss=$_segMiss'
              ' fallback=${src != null}');
          if (src != null) {
            // **边下边发**（2026-11-28 第三次修卡顿）：
            // 原来要等整片下完（实测 3 秒）才吐给 mpv —— 这就是「播 1 秒卡 3 秒」。
            // 改成边收边转发：源站回第一个块，mpv 就开始解码，首帧从 3 秒压到 0.3 秒。
            // 同时落盘（写 .part，收完才 rename），下次同片直接命中。
            final sent = await _proxyStream(req, file, src, f);
            if (sent) return;
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set('Location', src);
            await req.response.close();
            return;
          }
          return await _notFound(req);
        }
        _segServed++;
        // 每个分片都记一行：只在 playlist 请求时汇报统计会漏掉
        // 「playlist 之后才拉分片」这一段，读日志的人会误判成 seg=0。
        trace('prefetch.srv.seg', 'key=$key f=$file n=$_segServed');
        final len = f.lengthSync();
        req.response.headers.contentType = ContentType.parse(_mimeTs);
        req.response.headers.set('Content-Length', '$len');
        req.response.headers.set('Accept-Ranges', 'bytes');
        await req.response.addStream(f.openRead());
        await req.response.close();
        return;
      }
      return await _notFound(req);
    } catch (e) {
      trace('prefetch.srv.req.err', '$e');
      try {
        await req.response.close();
      } catch (_) {}
    }
  }

  Future<void> _notFound(HttpRequest req) async {
    try {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    } catch (_) {}
  }

  // ── 图片路由（本机模式）──────────────────────────────────────────────

  /// 解码并发上限：首屏 20 张同时来，不限流会把 CPU 和内存打满
  /// （HEIC 解码是原生位图解码，一张 4000px 的图能吃到几十 MB）。
  static const int _imgConcurrent = 8;

  /// 磁盘缓存上限：1000 张 / 96MB，超了按 mtime 删最旧。
  static const int _imgMaxFiles = 1000;
  static const int _imgMaxBytes = 96 * 1024 * 1024;

  Directory? _imgDirCache;
  _Sem? _imgSem;
  int _imgReq = 0;
  int _imgHit = 0;
  int _imgMiss = 0;
  int _imgFail = 0;

  /// 验收口径用：成功转出 / 走占位图 的次数。
  int get imgConverted => _imgMiss;
  int get imgFailed => _imgFail;
  int get imgCacheHits => _imgHit;

  Future<Directory?> _imgDir() async {
    final c = _imgDirCache;
    if (c != null) return c;
    try {
      final base = await getTemporaryDirectory();
      final d = Directory('${base.path}/imgc');
      if (!d.existsSync()) d.createSync(recursive: true);
      _imgDirCache = d;
      return d;
    } catch (e) {
      trace('img.dir.err', '$e');
      return null;
    }
  }

  Future<void> _serveImg(HttpRequest req) async {
    // 探针（2026-11-29 第十轮）：图片转码是「首次打开某部剧冻结 580ms」的头号
    // 嫌疑 —— HEIC→JPEG 走平台通道（主线程）、AES 解密走本 isolate（也是主
    // 线程），两者都在关键路径上。这里把每个请求的全链路记进 `Probe`，并且
    // **不再截断**（原来是 `_imgReq <= 6` 只记前 6 次，所以冻结窗口里一条
    // `img.*` 都看不到，把我带偏过一轮）。
    final t0 = Probe.nowMs();
    _imgReq++;
    Probe.imgServed++;
    Probe.imgInflight++;
    final u0 = req.uri.queryParameters['u'] ?? '';
    Probe.img('req', 'n=$_imgReq inflight=${Probe.imgInflight} ${_tailUrl(u0)}');
    try {
      await _serveImgInner(req, t0);
    } finally {
      Probe.imgInflight--;
    }
  }

  Future<void> _serveImgInner(HttpRequest req, int t0) async {
    final u = req.uri.queryParameters['u'] ?? '';
    if (u.isEmpty) {
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
      return;
    }
    final dir = await _imgDir();
    if (dir == null) {
      await _sendPlaceholder(req, 'nodir');
      return;
    }
    final key = sha1.convert(utf8.encode(u)).toString();
    final jpg = File('${dir.path}/$key.jpg');

    if (await jpg.exists()) {
      _imgHit++;
      Probe.imgCacheHit++;
      Probe.img('hit', '${Probe.nowMs() - t0}ms inflight=${Probe.imgInflight} '
          '${_tailUrl(u)}');
      if (_imgHit % 40 == 0) {
        trace('img.stat', 'req=$_imgReq hit=$_imgHit conv=$_imgMiss fail=$_imgFail');
      }
      await _sendFile(req, jpg);
      return;
    }

    _imgSem ??= _Sem(_imgConcurrent);
    await _imgSem!.acquire();
    try {
      // 排队期间可能已被别的请求转好（同一张海报会有两张卡请求）
      if (await jpg.exists()) {
        _imgHit++;
        Probe.imgCacheHit++;
        await _sendFile(req, jpg);
        return;
      }
      Probe.imgCacheMiss++;
      final bytes = await _downloadAndDecode(u, dir, key);
      if (bytes == null) {
        _imgFail++;
        Probe.imgFail++;
        Probe.img('fail', '${Probe.nowMs() - t0}ms ${_tailUrl(u)}');
        await _sendPlaceholder(req, u);
        return;
      }
      Probe.img('conv', '${bytes.length}B ${Probe.nowMs() - t0}ms '
          'inflight=${Probe.imgInflight} ${_tailUrl(u)}');
      try {
        await jpg.writeAsBytes(bytes, flush: false);
      } catch (e) {
        trace('img.write.err', '$e');
      }
      _imgMiss++;
      await _sendBytes(req, bytes);
      if (_imgMiss % 20 == 0) unawaited(_evict(dir));
    } finally {
      _imgSem!.release();
    }
  }

  /// 下载 → 解码 → JPEG 字节。任何一步失败返回 null（调用方给占位图）。
  Future<Uint8List?> _downloadAndDecode(
      String url, Directory dir, String key) async {
    final sw = Stopwatch()..start();
    final src = File('${dir.path}/$key.src');
    HttpClient? client;
    try {
      client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8)
        // 采集站封面的证书链经常不完整（缺中间证书）：PC 上 curl 会因为
        // 系统信任库自动补链而 200，Dart 的 BoringSSL 却一直握手到超时
        // —— 表现就是「请求既不成功也不报错」，占位图永远转。
        // 这里只对**图片下载**放宽（数据是公开海报，没有敏感信息）。
        ..badCertificateCallback = (cert, host, port) => true;
      // **必须给 getUrl 也加 timeout**（2026-11-28 实测）：
      // `connectionTimeout` 只管 TCP 建连，DNS 解析阶段挂起时它是无效的。
      // 采集站的封面域名偶发解析卡死，一个卡住的请求会永久占住一个并发槽，
      // 8 个槽占满之后整屏图片全灰、连失败回调都不触发（trace 里一条都没有）。
      final req = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 8));
      req.headers.set('User-Agent',
          'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 Chrome/122.0 Mobile Safari/537.36');
      // 采集站封面 CDN 有防盗链：不带 Referer 时直接断连
      // （实测 `Connection closed before full header was received`）。
      // 用图片自己的 origin 当 Referer —— 对这些站是通行做法。
      final u0 = Uri.tryParse(url);
      if (u0 != null && u0.host.isNotEmpty) {
        req.headers.set('Referer', '${u0.scheme}://${u0.host}/');
      }
      final resp = await req.close().timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) {
        trace('img.http', 'status=${resp.statusCode} ${_tailUrl(url)}');
        return null;
      }
      final sink = src.openWrite();
      var total = 0;
      await for (final chunk in resp.timeout(const Duration(seconds: 10))) {
        total += chunk.length;
        if (total > 8 * 1024 * 1024) break; // 8MB 上限：海报不该这么大
        sink.add(chunk);
      }
      await sink.close();
      if (total == 0) {
        trace('img.http.empty', _tailUrl(url));
        return null;
      }
      // 已经是 JPEG → 直接透传，别重编码。
      // 采集站（量子/非凡/电影天堂）的封面本来就是 jpg，重编码只是白烧
      // CPU（实测 25KB 转成 68KB，还更糊）。红果的 HEIC 走下面的转换。
      final head = await src.openRead(0, 3).first;
      if (head.length >= 3 &&
          head[0] == 0xFF &&
          head[1] == 0xD8 &&
          head[2] == 0xFF) {
        final bytes = await Probe.seg(
            'img.readPassthru', () => src.readAsBytes(),
            slowMs: 4);
        Probe.imgPassthru++;
        trace('img.passthru', '${total}B ${sw.elapsedMilliseconds}ms');
        return bytes;
      }
      Probe.imgConvert++;
      final out = await Probe.seg('img.toJpeg', () => ImgCodec.toJpeg(src.path));
      final ms = sw.elapsedMilliseconds;
      if (out == null) {
        trace('img.conv.fail', '${total}B ${ms}ms ${_tailUrl(url)}');
        return null;
      }
      trace('img.conv.ok', '${total}B->${out.length}B ${ms}ms');
      return out;
    } catch (e) {
      trace('img.dl.err', '${_tailUrl(url)} $e');
      return null;
    } finally {
      client?.close(force: true);
      try {
        if (await src.exists()) await src.delete();
      } catch (_) {}
    }
  }

  String _tailUrl(String u) => u.length > 64 ? u.substring(u.length - 64) : u;

  Future<void> _sendFile(HttpRequest req, File f) async {
    try {
      final len = await f.length();
      req.response.headers.contentType = ContentType('image', 'jpeg');
      req.response.headers.set('Content-Length', '$len');
      req.response.headers.set('Cache-Control', 'public, max-age=604800');
      await req.response.addStream(f.openRead());
      await req.response.close();
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
  }

  Future<void> _sendBytes(HttpRequest req, List<int> bytes,
      {String mime = 'image/jpeg'}) async {
    try {
      req.response.headers.contentType = ContentType.parse(mime);
      req.response.headers.set('Content-Length', '${bytes.length}');
      req.response.headers.set('Cache-Control', 'public, max-age=604800');
      req.response.add(bytes);
      await req.response.close();
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
  }

  /// 降级：**HTTP 200 + 占位图**（硬约束 7：不许 500、不许抛）。
  ///
  /// 不写进磁盘缓存 —— 一张图这次失败不代表下次也失败（源站限流/抖动很常见），
  /// 缓存了占位图就等于永久毁掉这张海报。
  Future<void> _sendPlaceholder(HttpRequest req, String why) async {
    trace('img.fallback', _tailUrl(why));
    await _sendBytes(req, ImgCodec.placeholder, mime: 'image/png');
  }

  // ── 视频透传（本机模式）─────────────────────────────────────────────

  /// 把源片地址包成 loopback 地址（带 Referer 的透传）。
  ///
  /// 端口没起来时返回原地址 —— 会让 mpv 直接打源站（热链会 404），
  /// 但至少不会卡在本地这一层。
  String vidProxy(String raw) {
    final p = port;
    if (p <= 0) return raw;
    return 'http://127.0.0.1:$p/vid?u=${Uri.encodeComponent(raw)}';
  }

  /// 只允许透传这两个域（防开放代理）。
  static const List<String> _vidHosts = <String>[
    'hongguoduanju.com',
    'qznovelvod.com',
    'fqnovelvod.com',
  ];

  Future<void> _serveVid(HttpRequest req) async {
    final raw = req.uri.queryParameters['u'] ?? '';
    Uri? target;
    try {
      target = Uri.parse(raw);
    } catch (_) {}
    if (target == null || target.host.isEmpty) {
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
      return;
    }
    final hostOk = _vidHosts.any((h) =>
        target!.host == h || target.host.endsWith('.$h'));
    if (!hostOk || (target.scheme != 'https' && target.scheme != 'http')) {
      trace('vid.deny', target.host);
      req.response.statusCode = HttpStatus.forbidden;
      await req.response.close();
      return;
    }

    HttpClient? c;
    try {
      c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      final up = await c.getUrl(target);
      final range = req.headers.value('range');
      if (range != null && range.isNotEmpty) up.headers.set('Range', range);
      up.headers.set('User-Agent',
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36');
      up.headers.set('Referer', 'https://hongguoduanju.com/');
      final resp = await up.close().timeout(const Duration(seconds: 12));

      req.response.statusCode = resp.statusCode;
      for (final k in const <String>[
        'content-type',
        'content-length',
        'content-range',
        'accept-ranges',
      ]) {
        final v = resp.headers.value(k);
        if (v != null && v.isNotEmpty) req.response.headers.set(k, v);
      }
      if (req.response.headers.value('content-type') == null) {
        req.response.headers.contentType = ContentType('video', 'mp4');
      }
      await req.response.addStream(resp.timeout(const Duration(seconds: 30)));
      await req.response.close();
    } catch (e) {
      trace('vid.err', '${target.host} $e');
      try {
        if (req.response.headers.contentType == null) {
          req.response.statusCode = HttpStatus.badGateway;
        }
        await req.response.close();
      } catch (_) {}
    } finally {
      c?.close(force: true);
    }
  }

  /// 磁盘淘汰：条数或总字节超限就按 mtime 从旧到新删。
  Future<void> _evict(Directory dir) async {
    try {
      final files = dir.listSync().whereType<File>().toList();
      var total = 0;
      final items = <MapEntry<File, DateTime>>[];
      for (final f in files) {
        try {
          final st = f.statSync();
          total += st.size;
          items.add(MapEntry(f, st.modified));
        } catch (_) {}
      }
      if (items.length <= _imgMaxFiles && total <= _imgMaxBytes) return;
      items.sort((a, b) => a.value.compareTo(b.value));
      var n = 0;
      var size = total;
      for (final e in items) {
        if (n >= items.length - _imgMaxFiles && size <= _imgMaxBytes) break;
        try {
          final s = e.key.statSync().size;
          e.key.deleteSync();
          size -= s;
          n++;
        } catch (_) {}
      }
      trace('img.evict', 'del=$n left=${items.length - n} bytes=$size');
    } catch (e) {
      trace('img.evict.err', '$e');
    }
  }
}

/// 远程 playlist 的内存缓存条目。
///
/// mpv 一次起播会连拉 2~3 次 playlist（master → 解析 variant → 播放中重载），
/// 每次都回源站就是白烧 2~3 个 RTT。缓存 [_remoteTtl] 秒刚好覆盖这一段。
class _RemotePl {
  _RemotePl(this.text, this.at);

  final String text;
  final DateTime at;

  /// 还在有效期内就返回文本，否则 null（调用方重新拉）。
  String? fresh(Duration ttl) {
    if (DateTime.now().difference(at) > ttl) return null;
    return text;
  }
}

/// 极简按行切分：不引入额外 import，也不依赖 `\n` 字面量
/// （本工程历史上脚本把 `\n` 吃成真换行改坏过代码，见 prefetch_store 注释）。
class LineSplitterX {
  const LineSplitterX();

  List<String> split(String s) {
    final out = <String>[];
    var start = 0;
    for (var i = 0; i < s.length; i++) {
      if (s.codeUnitAt(i) == 10) {
        out.add(s.substring(start, i));
        start = i + 1;
      }
    }
    if (start <= s.length) out.add(s.substring(start));
    return out;
  }
}

/// 换行符（原因同上：避免脚本处理字面量时出问题）
const _nl = '\n';

/// 极简信号量：限并发用（图片解码）。
///
/// 不用 `Pool`/`Semaphore` 类包 —— 只为一处功能加依赖不值。
class _Sem {
  _Sem(this.max);

  final int max;
  int _cur = 0;
  final List<Completer<void>> _wait = <Completer<void>>[];

  Future<void> acquire() async {
    if (_cur < max) {
      _cur++;
      return;
    }
    final c = Completer<void>();
    _wait.add(c);
    await c.future;
  }

  void release() {
    if (_wait.isNotEmpty) {
      // 名额直接转交给排队者，_cur 不变
      _wait.removeAt(0).complete();
      return;
    }
    if (_cur > 0) _cur--;
  }
}

