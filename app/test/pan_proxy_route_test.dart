// `/pan/` 路由的回归（2026-12-03）：不看代码"应该对"，直接起一条真 HTTP。
//
// 覆盖三件在真机上最难复现、也最容易写错的事：
//   1. Range 透传后回 **206 + Content-Range**（拖进度靠它）
//   2. 上游 403 → 回调 refresh → **自动重发**一次（直链过期靠它）
//   3. 没 publish 过的 id **一律 404**（不做开放代理）
// 另外顺手证明 Cookie 真的带到了上游（否则网盘直链根本下不动）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/local/hg_proxy_server.dart';

void main() {
  test('publishPan：透传 Range 回 206，且 Cookie 真带到上游', () async {
    final up = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final body = List<int>.generate(1000, (i) => i % 256);
    var gotCookie = '';
    var gotReferer = '';
    up.listen((req) async {
      gotCookie = req.headers.value('cookie') ?? '';
      gotReferer = req.headers.value('referer') ?? '';
      final range = req.headers.value('range');
      final m = range == null ? null : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      if (m == null) {
        req.response.statusCode = 200;
        req.response.contentLength = body.length;
        req.response.add(body);
      } else {
        final a = int.parse(m.group(1)!);
        final rawB = m.group(2)!;
        final b = rawB.isEmpty ? body.length - 1 : int.parse(rawB);
        req.response.statusCode = 206;
        req.response.headers.set('content-range', 'bytes $a-$b/${body.length}');
        req.response.contentLength = b - a + 1;
        req.response.add(body.sublist(a, b + 1));
      }
      await req.response.close();
    });

    await HgProxyServer.instance.ensure();
    final url = HgProxyServer.instance.publishPan(
      't1',
      'http://127.0.0.1:${up.port}/f.mp4',
      const {'Cookie': '__puus=x', 'Referer': 'https://pan.quark.cn/'},
      cacheKey: 'quark://abc?q=default',
    );

    final client = HttpClient();
    final req = await client.getUrl(Uri.parse(url));
    req.headers.set('range', 'bytes=100-199');
    final res = await req.close();
    final bytes = await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    client.close(force: true);

    expect(res.statusCode, 206);
    expect(res.headers.value('content-range'), 'bytes 100-199/1000');
    expect(bytes.length, 100);
    expect(bytes.first, 100 % 256);
    expect(gotCookie, '__puus=x');
    expect(gotReferer, 'https://pan.quark.cn/');

    await up.close(force: true);
  });

  test('上游 403 → refresh 一次 → 重发成功回 206', () async {
    final up = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var calls = 0;
    var refreshes = 0;
    up.listen((req) async {
      calls++;
      if (calls == 1) {
        // 第一次：模拟直链签名过期
        req.response.statusCode = 403;
        await req.response.close();
        return;
      }
      req.response.statusCode = 206;
      req.response.headers.set('content-range', 'bytes 0-9/100');
      req.response.contentLength = 10;
      req.response.add(List<int>.filled(10, 7));
      await req.response.close();
    });

    await HgProxyServer.instance.ensure();
    final url = HgProxyServer.instance.publishPan(
      't2',
      'http://127.0.0.1:${up.port}/f.mp4',
      const {'Cookie': '__puus=x'},
      refresh: () async {
        refreshes++;
        // 刷新后仍然指向同一个桩（真机上这里会是一串新签名）
        return PanLink('http://127.0.0.1:${up.port}/f.mp4?sign=2',
            DateTime.now().add(const Duration(minutes: 20)));
      },
    );

    final client = HttpClient();
    final req = await client.getUrl(Uri.parse(url));
    req.headers.set('range', 'bytes=0-9');
    final res = await req.close();
    final bytes = await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    client.close(force: true);

    expect(res.statusCode, 206);
    expect(bytes.length, 10);
    expect(refreshes, 1, reason: '403 只该触发一次重取');
    expect(calls, 2, reason: '应该是「403 → 重取 → 重发」两次上游请求');

    await up.close(force: true);
  });

  test('没 publish 过的 id 一律 404（不做开放代理）', () async {
    await HgProxyServer.instance.ensure();
    final probe = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final url = HgProxyServer.instance
        .publishPan('probe', 'http://127.0.0.1:${probe.port}/x.mp4', const {});
    final port = Uri.parse(url).port;
    await probe.close(force: true);

    final client = HttpClient();
    final req = await client
        .getUrl(Uri.parse('http://127.0.0.1:$port/pan/notpublished.mp4'));
    final res = await req.close();
    await res.drain<void>();
    client.close(force: true);
    expect(res.statusCode, 404);
  });
  test('body 大于嗅探窗口（2KB）也完整转发', () async {
    // 200/206 会先嗅前 2KB 判「是不是 401 JSON」，之后必须原样续传。
    // 这段 pause/resume 的路径最容易把数据吞掉，所以专门用 10KB 测一次。
    final up = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final body = List<int>.generate(10000, (i) => i % 251);
    up.listen((req) async {
      req.response.statusCode = 200;
      req.response.contentLength = body.length;
      req.response.add(body);
      await req.response.close();
    });

    await HgProxyServer.instance.ensure();
    final url = HgProxyServer.instance.publishPan(
      'big1',
      'http://127.0.0.1:${up.port}/f.mp4',
      const {'Cookie': '__puus=x'},
    );

    final client = HttpClient();
    final res = await (await client.getUrl(Uri.parse(url))).close();
    final got = await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    client.close(force: true);

    expect(res.statusCode, 200);
    expect(got.length, 10000, reason: '嗅探后的续传不能少字节');
    expect(got.first, 0);
    expect(got.last, (9999) % 251);

    await up.close(force: true);
  });

}
