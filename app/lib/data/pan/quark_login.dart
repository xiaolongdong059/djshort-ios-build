import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../infra/trace.dart';

/// 夸克扫码登录（2026-12-05）。
///
/// 流程照 `panbridge/app/auth/quark_auth.py` 的实测实现：
///
/// 1. `getTokenForQrcodeLogin` 拿 token；
/// 2. 二维码内容 = `https://su.quark.cn/4_eMHBJ?token=…&client_id=532&ssb=weblogin…`；
/// 3. 轮询 `getServiceTicketByQrcodeToken`：`2000000` = 已确认，回 `service_ticket`；
/// 4. `pan.quark.cn/account/info?st=<ticket>&lw=scan` 用 ticket 换 cookie；
/// 5. 再访问 list / file/sort / member 补 `__puus`（**下载 CDN 认这个**，
///    少了它转存能成、播放会 403）。
class QuarkQrLogin {
  static const String _clientId = '532';

  /// 桌面客户端 UA —— 用手机 UA 换出来的 cookie 不一定带 `__puus`。
  static const String _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) quark-cloud-drive/2.5.56 Chrome/100.0.4896.160 '
      'Electron/18.3.5.12 Safari/537.36 Channel/pckk_other_ch';

  static const String _biz =
      'S:custom|OPT:SAREA@0|OPT:IMMERSIVE@1|OPT:BACK_BTN_STYLE@0';

  static const Map<String, String> _h = {
    'User-Agent': _ua,
    'Referer': 'https://pan.quark.cn/',
    'Origin': 'https://pan.quark.cn',
    'Accept': 'application/json, text/plain, */*',
    'Accept-Language': 'zh-CN,zh;q=0.9',
  };

  /// 开始扫码：返回 `(token, 二维码内容)`。
  static Future<(String, String)> start() async {
    final uri =
        Uri.parse('https://uop.quark.cn/cas/ajax/getTokenForQrcodeLogin')
            .replace(queryParameters: {
      'client_id': _clientId,
      'v': '1.2',
      'request_id': _uuid(),
    });
    final r =
        await http.get(uri, headers: _h).timeout(const Duration(seconds: 15));
    final js = jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true));
    if (js is! Map) throw const QuarkLoginException('二维码响应不是 JSON');
    if (js['status'] != 2000000) {
      throw QuarkLoginException('取二维码失败：${js['message'] ?? js['status']}');
    }
    final members = (js['data'] as Map?)?['members'] as Map?;
    final token = '${members?['token'] ?? ''}';
    if (token.isEmpty) throw const QuarkLoginException('二维码 token 为空');
    final payload = 'https://su.quark.cn/4_eMHBJ'
        '?token=${Uri.encodeComponent(token)}'
        '&client_id=$_clientId'
        '&ssb=weblogin'
        '&uc_param_str='
        '&uc_biz_str=${Uri.encodeComponent(_biz)}';
    trace('quark.qr.start', 'token=${token.length > 6 ? token.substring(0, 6) : token}');
    return (token, payload);
  }

  /// 轮询一次。返回 `(状态, ticket?)`：
  /// · `pending` 等扫码 · `scanned` 已扫未确认 · `ok` 拿到 ticket。
  static Future<(String, String?)> poll(String token) async {
    final uri = Uri.parse(
            'https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken')
        .replace(queryParameters: {
      'client_id': _clientId,
      'v': '1.2',
      'request_id': _uuid(),
      'token': token,
    });
    final r =
        await http.get(uri, headers: _h).timeout(const Duration(seconds: 15));
    final js = jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true));
    if (js is! Map) return ('pending', null);
    final status = js['status'];
    final members = (js['data'] as Map?)?['members'] as Map?;
    final st = '${members?['service_ticket'] ?? ''}';
    if (status == 2000000 && st.isNotEmpty) return ('ok', st);
    // 50004001 等待扫码；50004002 已扫待确认
    if (status == 50004002) return ('scanned', null);
    return ('pending', null);
  }

  /// service_ticket → 完整 cookie。
  static Future<String> exchange(String ticket) async {
    final jar = <String, String>{};
    final client = http.Client();
    try {
      final r = await client
          .get(
              Uri.parse('https://pan.quark.cn/account/info'
                  '?st=${Uri.encodeComponent(ticket)}&lw=scan'),
              headers: _h)
          .timeout(const Duration(seconds: 20));
      _mergeCookies(r.headers, jar);

      // 补 __puus / __pus：不补的话转存能成、播放必 403。
      const enrich = <String>[
        'https://pan.quark.cn/list',
        'https://drive-pc.quark.cn/1/clouddrive/file/sort?pr=ucpro&fr=pc'
            '&uc_param_str=&pdir_fid=0&_page=1&_size=50&_fetch_total=1'
            '&_sort=file_type:asc,updated_at:desc',
        'https://drive.quark.cn/1/clouddrive/member?pr=ucpro&fr=pc'
            '&uc_param_str=&fetch_subscribe=true',
      ];
      for (final u in enrich) {
        final header =
            jar.entries.map((e) => '${e.key}=${e.value}').join('; ');
        if (header.contains('__puus=') && header.contains('__pus=')) break;
        try {
          final rr = await client.get(Uri.parse(u), headers: {
            ..._h,
            if (header.isNotEmpty) 'Cookie': header,
          }).timeout(const Duration(seconds: 15));
          _mergeCookies(rr.headers, jar);
        } catch (e) {
          trace('quark.qr.enrich.err', '$e');
        }
      }
    } finally {
      client.close();
    }
    final cookie = jar.entries.map((e) => '${e.key}=${e.value}').join('; ');
    trace('quark.qr.cookie',
        'len=${cookie.length} puus=${cookie.contains('__puus=')}');
    return cookie;
  }

  /// 用 cookie 读账号信息（昵称/头像/会员），失败返回 null。
  static Future<QuarkAccountInfo?> accountOf(String cookie) async {
    try {
      final r = await http
          .get(
            Uri.parse(
                'https://pan.quark.cn/account/info?fr=pc&platform=pc'),
            headers: {
              'Cookie': cookie,
              'User-Agent': _ua,
              'Referer': 'https://pan.quark.cn/',
              'Origin': 'https://pan.quark.cn',
            },
          )
          .timeout(const Duration(seconds: 15));
      final js = jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true));
      if (js is! Map) return null;
      final d = js['data'];
      if (d is! Map) return null;
      // 2026-12-05 打点：确认头像/会员字段名（真机昵称能显示、头像空）。
      trace('quark.account.keys', d.keys.join(','));
      // 会员状态单独查（`/account/info` 里没有会员字段）——
      // 龙哥这个号本来就是 SVIP，之前没显示是因为根本没查。
      var memberType = '';
      try {
        final mr = await http.get(
          Uri.parse('https://drive.quark.cn/1/clouddrive/member'
              '?pr=ucpro&fr=pc&uc_param_str=&fetch_subscribe=true'),
          headers: {'Cookie': cookie, 'User-Agent': _ua},
        ).timeout(const Duration(seconds: 12));
        final mj = jsonDecode(utf8.decode(mr.bodyBytes, allowMalformed: true));
        if (mj is Map) {
          final md = mj['data'];
          if (md is Map) {
            trace('quark.member.keys', md.keys.join(','));
            memberType = '${md['member_type'] ?? ''}';
            if (memberType.isEmpty && md['member_info'] is Map) {
              memberType =
                  '${(md['member_info'] as Map)['member_type'] ?? ''}';
            }
          }
        }
        trace('quark.member.type', memberType);
      } catch (e) {
        trace('quark.member.err', '$e');
      }
      return QuarkAccountInfo(
        nickname: '${d['nickname'] ?? d['nick_name'] ?? ''}',
        avatar: '${d['avatarUri'] ?? d['avatar_url'] ?? ''}',
        member: memberType,
        vip: d['vip'] == true || d['svip'] == true,
        phone: '',
      );
    } catch (e) {
      trace('quark.account.err', '$e');
      return null;
    }
  }

  static void _mergeCookies(
      Map<String, String> headers, Map<String, String> jar) {
    final raw = headers['set-cookie'];
    if (raw == null || raw.isEmpty) return;
    // 多个 Set-Cookie 被 http 包拼成一行（逗号分隔），按「逗号 + 下一个 key=" 切。
    for (final part in raw.split(RegExp(r',(?=[^;=]+=)'))) {
      final kv = part.split(';').first.trim();
      final i = kv.indexOf('=');
      if (i <= 0) continue;
      jar[kv.substring(0, i)] = kv.substring(i + 1);
    }
  }

  static String _uuid() {
    final seed = DateTime.now().microsecondsSinceEpoch.toRadixString(16);
    final a = seed.padLeft(32, '0').substring(0, 32);
    return '${a.substring(0, 8)}-${a.substring(8, 12)}-4${a.substring(13, 16)}'
        '-a${a.substring(17, 20)}-${a.substring(20, 32)}';
  }
}

/// 夸克账号快照（扫码后 / 已登录时展示）。
class QuarkAccountInfo {
  const QuarkAccountInfo({
    required this.nickname,
    required this.avatar,
    this.member = '',
    this.vip = false,
    this.phone = '',
  });

  final String nickname;
  final String avatar;

  /// 会员类型（`SVIP` / `VIP` / 空）。
  final String member;
  final bool vip;

  /// 手机号（脱敏后展示）。
  final String phone;

  String get maskedPhone {
    if (phone.length < 7) return phone;
    return '${phone.substring(0, 3)}****${phone.substring(phone.length - 4)}';
  }
}

class QuarkLoginException implements Exception {
  const QuarkLoginException(this.msg);
  final String msg;
  @override
  String toString() => msg;
}
