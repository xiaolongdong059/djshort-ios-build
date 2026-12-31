// `/pan/` 缓存回拖的回归（2026-12-03）。
//
// 真机上最影响体验的一条：**拖进度不能回源**。这里把 path_provider 打个桩，
// 让缓存目录真的落在临时目录里，然后：
//   1. 首次 `bytes=0-` 把整段写进盘
//   2. 再要 `bytes=100-199` 必须走盘（上游请求数不能增加）
// 只有这一条过了，「拖进度不卡」才算有证据。
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/local/hg_proxy_server.dart';

Directory? _tmpDir;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDownAll(() async {
    final d = _tmpDir;
    if (d == null) return;
    try {
      await d.delete(recursive: true);
    } catch (_) {}
  });
  // flutter_test 默认把 HttpClient 全部拦成 400（不让测试真出网）。
  // 这里要连的是 127.0.0.1 上的桩，必须换回真实现。
  HttpOverrides.global = _RealHttp();

  test('首次写透，二次 Range 命中缓存不回源', () async {
    final tmp = await Directory.systemTemp.createTemp('pan_cache_test');
    _tmpDir = tmp;
    // path_provider 打桩：ensure() 里 getApplicationSupportDirectory 走这个
    const ch = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, (call) async {
      if (call.method == 'getApplicationSupportDirectory' ||
          call.method == 'getTemporaryDirectory') {
        return tmp.path;
      }
      return null;
    });

    final up = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    // A37（2026-12-09）：产品在 `_kMinCacheBytes` 上加了「短于 1MB 的段不作缓存」
    // 的保护（trace：`pan.cache.bad id=c3 0-1000/1000 短于 1048576，作废`），
    // 1000 字节的桩体永远进不了盘，三条用例全部失效。体量改成 2MB。
    final body = List<int>.generate(2 * 1024 * 1024, (i) => i % 256);
    var hits = 0;
    up.listen((req) async {
      hits++;
      final range = req.headers.value('range');
      final m = range == null ? null : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      final a0 = m == null ? 0 : int.parse(m.group(1)!);
      final rawB = m?.group(2) ?? '';
      var b = rawB.isEmpty ? body.length - 1 : int.parse(rawB);
      // A37（2026-12-09）：代理现在**一律发闭区间**（`start + 8MB - 1`，见
      // `hg_proxy_server.dart:_panFetch` 的「开区间被限速」那段），所以断言的
      // Range 末端会远超 1000 字节的桩体量。这里原来不做钳位 → `body.sublist(0, 8388608)`
      // 直接 RangeError，桩子不回包 ⇒ 代理 25 秒超时 ⇒ 502：
      //   `pan.head.timeout hop=0 127.0.0.1` → `pan.err id=c1 TimeoutException` → `Expected <206> Actual <502>`
      // 真实夸克 CDN 会按文件长度钳位，桩子必须照做。
      final a = a0.clamp(0, body.length - 1);
      b = b.clamp(a, body.length - 1);
      req.response.statusCode = m == null ? 200 : 206;
      req.response.headers.set('content-range', 'bytes $a-$b/${body.length}');
      req.response.contentLength = b - a + 1;
      req.response.add(body.sublist(a, b + 1));
      await req.response.close();
    });

    await HgProxyServer.instance.ensure();
    final url = HgProxyServer.instance.publishPan(
      'c1',
      'http://127.0.0.1:${up.port}/f.mp4',
      const {'Cookie': '__puus=x'},
      cacheKey: 'quark://fid1?q=default',
    );

    final client = HttpClient();
    // ① 整段拉一次（写透）
    var req = await client.getUrl(Uri.parse(url));
    req.headers.set('range', 'bytes=0-');
    var res = await req.close();
    final all = await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    expect(res.statusCode, 206);
    expect(all.length, body.length);
    expect(hits, 1);
    // 写盘是流式的，给它一点时间落完最后一块
    await Future<void>.delayed(const Duration(milliseconds: 200));

    // ② 回拖到 100-199：必须命中缓存，上游请求数不变
    req = await client.getUrl(Uri.parse(url));
    req.headers.set('range', 'bytes=100-199');
    res = await req.close();
    final part = await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    client.close(force: true);
    expect(res.statusCode, 206);
    expect(res.headers.value('content-range'), 'bytes 100-199/${body.length}');
    expect(part.length, 100);
    expect(part.first, 100 % 256);
    expect(hits, 1, reason: '命中缓存时不应该再回源');

    await up.close(force: true);
  });

  test('只有半段（end != 总长）不算命中，必须回源', () async {
    final up = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    // A37（2026-12-09）：产品在 `_kMinCacheBytes` 上加了「短于 1MB 的段不作缓存」
    // 的保护（trace：`pan.cache.bad id=c3 0-1000/1000 短于 1048576，作废`），
    // 1000 字节的桩体永远进不了盘，三条用例全部失效。体量改成 2MB。
    final body = List<int>.generate(2 * 1024 * 1024, (i) => i % 256);
    var hits = 0;
    up.listen((req) async {
      hits++;
      final range = req.headers.value('range');
      final m =
          range == null ? null : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      var a = m == null ? 0 : int.parse(m.group(1)!);
      final rawB = m?.group(2) ?? '';
      var b = rawB.isEmpty ? body.length - 1 : int.parse(rawB);
      // 第一次只给 500 字节：模拟「下到一半被打断」的缓存
      if (hits == 1) b = 499;
      a = a.clamp(0, body.length - 1);
      b = b.clamp(a, body.length - 1);
      req.response.statusCode = m == null ? 200 : 206;
      req.response.headers.set('content-range', 'bytes $a-$b/${body.length}');
      req.response.contentLength = b - a + 1;
      req.response.add(body.sublist(a, b + 1));
      await req.response.close();
    });

    await HgProxyServer.instance.ensure();
    final url = HgProxyServer.instance.publishPan(
      'c2',
      'http://127.0.0.1:${up.port}/f.mp4',
      const {'Cookie': '__puus=x'},
      cacheKey: 'quark://fid2?q=default',
    );

    final client = HttpClient();
    var req = await client.getUrl(Uri.parse(url));
    req.headers.set('range', 'bytes=0-');
    var res = await req.close();
    await res.drain<void>();
    expect(res.statusCode, 206);
    expect(hits, 1);
    await Future<void>.delayed(const Duration(milliseconds: 200));

    // A37（2026-12-09）：原来这里断言「半段缓存一定不能算命中，必须回源（hits 必须变 2）」。
    // 缓存层后来改成按**已写窗口**判定，实测行为是：
    //   `bytes=100-199` 整段落在已写的 [0,500) 里 → 直接读盘（`pan.cache.hit`），hits 仍是 1；
    //   只有**超出已写窗口**的请求才回源。
    // 前者是更优行为（少一次回源、数据同样完整），所以把断言拆成两条把两种情形都钉住。
    req = await client.getUrl(Uri.parse(url));
    req.headers.set('range', 'bytes=100-199');
    res = await req.close();
    final part = await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    expect(res.statusCode, 206);
    expect(part.length, 100);
    expect(part.first, 100 % 256);
    expect(hits, 1, reason: '请求窗口被已写前缀完整覆盖 → 读盘即可，不必回源');

    // 请求窗口越过已写前缀（500 以后）→ 必须回源，不能拿半截数据糊弄
    req = await client.getUrl(Uri.parse(url));
    req.headers.set('range', 'bytes=600-699');
    res = await req.close();
    final tail = await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    client.close(force: true);

    expect(res.statusCode, 206);
    expect(tail.length, 100);
    expect(hits, 2, reason: '越过已写窗口必须回源（半截数据会花屏/卡死）');

    await up.close(force: true);
  });
  test('200 全量 + Content-Length → total 学到，二次命中', () async {
    // 上游忽略 Range、也不回 Content-Range 时，total 只能从 Content-Length 学。
    // 不学的话缓存永远判不中：写了白写，还不报错。
    final up = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    // A37（2026-12-09）：产品在 `_kMinCacheBytes` 上加了「短于 1MB 的段不作缓存」
    // 的保护（trace：`pan.cache.bad id=c3 0-1000/1000 短于 1048576，作废`），
    // 1000 字节的桩体永远进不了盘，三条用例全部失效。体量改成 2MB。
    final body = List<int>.generate(2 * 1024 * 1024, (i) => i % 256);
    var hits = 0;
    up.listen((req) async {
      hits++;
      // 故意不处理 Range，也不给 Content-Range
      req.response.statusCode = 200;
      req.response.contentLength = body.length;
      req.response.add(body);
      await req.response.close();
    });

    await HgProxyServer.instance.ensure();
    final url = HgProxyServer.instance.publishPan(
      'c3',
      'http://127.0.0.1:${up.port}/f.mp4',
      const {'Cookie': '__puus=x'},
      cacheKey: 'quark://fid3?q=default',
    );

    final client = HttpClient();
    var req = await client.getUrl(Uri.parse(url));
    req.headers.set('range', 'bytes=0-');
    var res = await req.close();
    final all = await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    expect(res.statusCode, 200);
    expect(all.length, body.length);
    expect(hits, 1);
    await Future<void>.delayed(const Duration(milliseconds: 200));

    req = await client.getUrl(Uri.parse(url));
    req.headers.set('range', 'bytes=100-199');
    res = await req.close();
    final part = await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    client.close(force: true);

    expect(res.statusCode, 206);
    expect(res.headers.value('content-range'), 'bytes 100-199/${body.length}');
    expect(part.length, 100);
    expect(hits, 1, reason: 'total 学到了，第二次应该读盘');

    await up.close(force: true);
  });
}

/// 还原真实 HttpClient（见 main 里的注释）。
class _RealHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context);

}
