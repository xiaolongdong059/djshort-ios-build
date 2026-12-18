// 验证「IPv4 直连 + SNI 仍是域名」这套机制在 Dart 里成立
import 'dart:io';

Future<void> main() async {
  final host = 'log5-applog-lf.fqnovel.com';
  final ip = InternetAddress.tryParse('101.73.99.101')!;
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  c.connectionFactory = (uri, ph, pp) async {
    // 坑（与 hg_reg.dart:249-266 同一个，DJ-T33/T34）：connectionFactory 返回的
    // socket 会被 HttpClient 当**明文**连接用 —— http_impl.dart 造
    // _HttpClientConnection(…, false, …) 时 isSecure 恒为 false，直连
    // （proxy.isDirect）不走 SecureSocket.startConnect，也补不上 TLS。
    // ⇒ TLS 自己握；`host` 必须是域名（=SNI=证书 CN），写 IP 会 HandshakeException。
    final s = await Socket.connect(ip, 443, timeout: const Duration(seconds: 6));
    print('connected ${ip.address} sni=$host');
    final secure = await SecureSocket.secure(s, host: host)
        .timeout(const Duration(seconds: 10));
    final proto = secure.selectedProtocol ?? '';
    print('tls=${proto.isEmpty ? "n/a" : proto} subj=${secure.peerCertificate?.subject ?? "?"}');
    return ConnectionTask.fromSocket<Socket>(
      Future<Socket>.value(secure),
      () => secure.destroy(),
    );
  };
  try {
    final req = await c.getUrl(Uri.parse('https://log5-applog-lf.fqnovel.com/'));
    final resp = await req.close();
    print('status=${resp.statusCode}');
    await resp.drain<void>();
  } catch (e) {
    print('ERR ${e.runtimeType}: $e');
  } finally {
    c.close(force: true);
  }
}
