// 401 分支的回归（2026-12-03）。
//
// 夸克 Cookie 过期回的是 `{"status":401,"code":31001}`，不是 403。
// 这两种必须分开走：403 = 直链签名过期（重取一次就好），
// 401 = 登录废了（重取多少次都一样，只会让用户看一直转圈）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/local/hg_proxy_server.dart';

final _json = ContentType('application', 'json', charset: 'utf-8');

void main() {
  test('上游 HTTP 401 → 立即 401、不 refresh、触发失效回调', () async {
    final up = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var hits = 0;
    up.listen((req) async {
      hits++;
      req.response.statusCode = 401;
      req.response.headers.contentType = _json;
      req.response.write(
          '{"status":401,"code":31001,"message":"require login [guest]"}');
      await req.response.close();
    });

    var refreshes = 0;
    var expired = 0;
    await HgProxyServer.instance.ensure();
    HgProxyServer.instance.onPanAuthExpired = () => expired++;
    final url = HgProxyServer.instance.publishPan(
      'a1',
      'http://127.0.0.1:${up.port}/f.mp4',
      const {'Cookie': '__puus=secret'},
      refresh: () async {
        refreshes++;
        return null;
      },
    );

    final client = HttpClient();
    final req = await client.getUrl(Uri.parse(url));
    req.headers.set('range', 'bytes=0-9');
    final res = await req.close();
    await res.drain<void>();
    client.close(force: true);

    expect(res.statusCode, 401, reason: '播放器要能一眼看出是「登录过期」');
    expect(hits, 1, reason: '401 不该重发');
    expect(refreshes, 0, reason: '401 重取直链没有意义');
    expect(expired, 1, reason: '必须触发 onAuthExpired，UI 才知道要弹重新登录');

    HgProxyServer.instance.onPanAuthExpired = null;
    await up.close(force: true);
  });

  test('HTTP 400 但体里带 code=31001 → 同样按登录失效处理', () async {
    final up = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var hits = 0;
    up.listen((req) async {
      hits++;
      req.response.statusCode = 400;
      req.response.headers.contentType = _json;
      req.response.write('{"status":400,"code":31001,"message":"require login"}');
      await req.response.close();
    });

    var expired = 0;
    await HgProxyServer.instance.ensure();
    HgProxyServer.instance.onPanAuthExpired = () => expired++;
    final url = HgProxyServer.instance.publishPan(
      'a2',
      'http://127.0.0.1:${up.port}/f.mp4',
      const {'Cookie': '__puus=secret'},
    );

    final client = HttpClient();
    final res = await (await client.getUrl(Uri.parse(url))).close();
    await res.drain<void>();
    client.close(force: true);

    expect(res.statusCode, 401);
    expect(hits, 1);
    expect(expired, 1);

    HgProxyServer.instance.onPanAuthExpired = null;
    await up.close(force: true);
  });
  test('HTTP 200 但 body 是 status:401 的 JSON → 同样判失效', () async {
    // 这是最容易漏的一种：HTTP 码正常，body 才是错误。只判 HTTP 码的代理
    // 会把这段 JSON 当视频喂给播放器，用户最后看到「解析不出视频」。
    final up = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var hits = 0;
    up.listen((req) async {
      hits++;
      req.response.statusCode = 200;
      req.response.headers.contentType = _json;
      req.response.write(
          '{"status":401,"code":31001,"message":"require login [guest]"}');
      await req.response.close();
    });

    var expired = 0;
    await HgProxyServer.instance.ensure();
    HgProxyServer.instance.onPanAuthExpired = () => expired++;
    final url = HgProxyServer.instance.publishPan(
      'a3',
      'http://127.0.0.1:${up.port}/f.mp4',
      const {'Cookie': '__puus=secret'},
    );

    final client = HttpClient();
    final res = await (await client.getUrl(Uri.parse(url))).close();
    await res.drain<void>();
    client.close(force: true);

    expect(res.statusCode, 401, reason: '200 + 错误 JSON 必须翻成 401');
    expect(hits, 1);
    expect(expired, 1);

    HgProxyServer.instance.onPanAuthExpired = null;
    await up.close(force: true);
  });

}
