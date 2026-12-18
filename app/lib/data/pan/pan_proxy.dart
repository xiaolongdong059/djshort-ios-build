// 网盘 → 本机代理的桥（2026-12-03）。
//
// ## 为什么非要这一层
//
// 夸克直链必须带 Cookie + Referer 才能下，mpv 给不了自定义头（它能给，
// 但会把 Cookie 写进播放器状态和日志）。所以固定套路：
//
//   pan://<fid>?q=<档>  →  取直链(带Cookie)  →  127.0.0.1:<port>/pan/<id>.mp4
//
// 播放器只看得到本机地址，Cookie 永远留在 Dart 侧。
//
// ## 过期怎么处理
//
// 直链几十分钟就 403。publish 时把「重新取直链」的回调交给代理，
// 代理在上游 403 / 自己算的过期时间到了时调一次，成功就原地重发。
// **刷新是代理内部的事**，播放器那边就是一条不会断的地址。
library;

import '../local/hg_proxy_server.dart';
import '../net/api_contract.dart';
import '../../infra/trace.dart';
import 'pan_account.dart';
import 'quark_client.dart';

class PanProxy {
  PanProxy._();

  static final PanProxy instance = PanProxy._();

  /// 伪协议 → 本机代理地址。
  ///
  /// 形如 `pan://<fid>?q=<清晰度或文件名>`。播放会话在 `_directUrlOf` 里
  /// 认出 `pan://` 就交给这里，其余源一行不动。
  Future<String> publishFromPseudo(String pseudo) async {
    final raw = pseudo.substring('pan://'.length);
    final qi = raw.indexOf('?');
    final fid = (qi >= 0 ? raw.substring(0, qi) : raw).trim();
    var def = '';
    if (qi >= 0) {
      for (final kv in raw.substring(qi + 1).split('&')) {
        if (kv.startsWith('q=')) {
          def = Uri.decodeComponent(kv.substring(2));
        }
      }
    }
    if (fid.isEmpty) throw ApiException('网盘文件 id 无效');
    return publishFid(fid, definition: def);
  }

  /// 把一个已转存到「我的网盘」的 fid 变成可播地址。
  ///
  /// [definition] 只用于缓存键与打点，不影响播放。
  Future<String> publishFid(String fid, {String definition = ''}) async {
    final cookie = await PanAccount.instance.cookie();
    if (cookie.isEmpty) {
      throw ApiException('还没登录网盘，去「设置 → 网盘」粘贴 Cookie');
    }
    final client = QuarkClient(cookie);
    final sw = Stopwatch()..start();
    // 只用 `download` 直链。
    //
    // 2026-12-06 实测（EXEC §8.15）更正旧说法：`/file/video/preview` **不是**
    // 「12KB 的 m3u8」，它回的是 `Content-Type: image/webp` + `RIFF/WEBP`
    // 的**封面缩略图**（就是详情页悬停小窗那张图），根本不能播。
    // 沃TV 的 logcat 也写得很清楚：`TvboxPlaybackOpen endpoint=dl-pc-zb.drive.quark.cn`
    // —— 它用的就是 download 直链。
    final QuarkLink link;
    try {
      link = await client.download(fid);
    } on QuarkAuthException {
      // 取直链时就被判登录失效：标失效后原样抛，UI 弹「重新登录」
      PanAccount.instance.markExpired();
      rethrow;
    }
    trace('pan.link',
        'fid=$fid '
        'host=${Uri.tryParse(link.url)?.host ?? '?'} '
        'blen=${link.url.length} '
        '+${sw.elapsedMilliseconds}ms');

    await HgProxyServer.instance.ensure();
    // 代理层拿到 401 / code=31001 时回调这里，把账号标成「登录失效」。
    // 幂等：每次 publish 都设一次，避免进程里换过实例后指向旧对象。
    HgProxyServer.instance.onPanAuthExpired = PanAccount.instance.markExpired;

    // 缓存键用 fid + 档位：直链每次都换签名，拿它做键永远 miss（红线同红果）。
    final cacheKey = 'quark://$fid?q=${definition.isEmpty ? 'default' : definition}';
    final id = 'pan${cacheKey.hashCode.toRadixString(16)}';
    // 有效期至少 2 分钟：URL 里抠不到过期时间时给 20 分钟，抠到了就用真的。
    final ttl = link.expireAt.difference(DateTime.now());
    final url = HgProxyServer.instance.publishPan(
      id,
      link.url,
      client.mediaHeaders,
      cacheKey: cacheKey,
      ttl: ttl.inSeconds < 120 ? const Duration(minutes: 2) : ttl,
      // 403 / 过期时重取一次。Cookie 可能在期间被换掉，所以每次重新读账号。
      refresh: () async {
        final ck = await PanAccount.instance.cookie();
        if (ck.isEmpty) return null;
        try {
          final l = await QuarkClient(ck).download(fid);
          return PanLink(l.url, l.expireAt);
        } on QuarkAuthException {
          // Cookie 已经废了：刷不出新直链，标失效让 UI 提示重新登录
          PanAccount.instance.markExpired();
          return null;
        }
      },
      // 412 救援（2026-12-09）：取流撞上 412 说明 Cookie 里 `__puus` 过期了。
      // 这里打一步 `/member`（不带 `__puus`）换新的，写回存储，再把新头表交给代理原地重试。
      // 不需要用户重新扫码；真失败（`__pus` 也过期）才回 null，交给后面的 401 提示。
      refreshSession: () async {
        final ck = await PanAccount.instance.cookie();
        if (ck.isEmpty) return null;
        final fresh = await QuarkClient(ck).refreshSession();
        if (fresh == null) return null;
        // 写回存储；写失败也不影响本次播放 —— save 是先写内存再落盘，
        // 失败只会打一条 pan.acct.err，下一次进程启动再遇到过期会再刷一次。
        await PanAccount.instance.save(fresh);
        return QuarkClient(fresh).mediaHeaders;
      },
    );
    trace('pan.proxy.on', 'id=$id routes=${HgProxyServer.instance.panRouteCount}');
    return url;
  }
}
