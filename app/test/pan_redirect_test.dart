// 302 跳转的回归（2026-12-03）。
//
// 夸克 `file/download` 给的地址经常 302 到 CDN 另一台机器。
// 要证两件事：
//   1. 代理自己跟完跳转（不靠 HttpClient 自动跟随）
//   2. **跨 origin 跳转不带 Cookie**，只留 UA / Referer
// 第 2 条是红线：自动跟随会把整份请求头搬到 CDN，等于把登录态撒出去。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/local/hg_proxy_server.dart';

void main() {
  test('302 到另一台 → 跟随成功且不带 Cookie', () async {
    final body = List<int>.generate(100, (i) => i % 256);

    // CDN：记录它到底收到了什么头
    String cdnCookie = '<unset>';
    String cdnUa = '';
    String cdnReferer = '';
    var cdnHits = 0;
    final cdn = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    cdn.listen((req) async {
      cdnHits++;
      cdnCookie = req.headers.value('cookie') ?? '';
      cdnUa = req.headers.value('user-agent') ?? '';
      cdnReferer = req.headers.value('referer') ?? '';
      final range = req.headers.value('range');
      final m = range == null ? null : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      final a = m == null ? 0 : int.parse(m.group(1)!);
      final rawB = m?.group(2) ?? '';
      final b = rawB.isEmpty ? body.length - 1 : int.parse(rawB);
      req.response.statusCode = m == null ? 200 : 206;
      req.response.headers.set('content-range', 'bytes $a-$b/${body.length}');
      req.response.contentLength = b - a + 1;
      req.response.add(body.sublist(a, b + 1));
      await req.response.close();
    });

    // 入口：回 302，指向另一台（不同端口 = 不同 origin）
    var entryHits = 0;
    final entry = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    entry.listen((req) async {
      entryHits++;
      req.response.statusCode = 302;
      req.response.headers.set(
          'location', 'http://127.0.0.1:${cdn.port}/real.mp4?sign=abc');
      await req.response.close();
    });

    await HgProxyServer.instance.ensure();
    final url = HgProxyServer.instance.publishPan(
      'r1',
      'http://127.0.0.1:${entry.port}/start.mp4',
      const {
        'Cookie': '__puus=SECRET',
        'User-Agent': 'UA-TEST',
        'Referer': 'https://pan.quark.cn/',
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
    expect(entryHits, 1);
    expect(cdnHits, 1, reason: '跳转要由代理自己跟完');
    expect(cdnCookie, '', reason: '跨 origin 绝不能带 Cookie');
    expect(cdnUa, 'UA-TEST');
    // 跨域时 Referer 不能还挂着 pan.quark.cn（有些 CDN 会按归属直接 403）。
    // 默认策略 A：换成目标域名（含端口）。
    expect(cdnReferer, 'http://127.0.0.1:${cdn.port}/');

    await entry.close(force: true);
    await cdn.close(force: true);
  });
}
