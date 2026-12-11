import 'dart:async';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../data/pan/pan_account.dart';
import '../data/pan/quark_login.dart';
import '../infra/trace.dart';
import '../theme/app_theme.dart';

/// 「我的」页的夸克账号卡（2026-12-05）。
///
/// 沃TV 的「我的」就是一张账号卡：头像 + 昵称 + 会员标识，未登录时给扫码入口。
/// 我们原来自家的 `_Header` 显示的是 AppSession（邮箱账号），跟网盘没关系 ——
/// 真正决定「能不能转存/播放」的是**夸克登录态**，所以单独加这一张。
class QuarkAccountCard extends StatefulWidget {
  const QuarkAccountCard({super.key});

  @override
  State<QuarkAccountCard> createState() => _QuarkAccountCardState();
}

class _QuarkAccountCardState extends State<QuarkAccountCard> {
  QuarkAccountInfo? _info;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final cookie = await PanAccount.instance.cookie();
    if (cookie.isEmpty) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    final info = await QuarkQrLogin.accountOf(cookie);
    if (!mounted) return;
    setState(() {
      _info = info;
      _loading = false;
    });
  }

  Future<void> _login() async {
    final ok = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => const QuarkQrSheet(),
    );
    if (ok == true) {
      setState(() => _loading = true);
      await _load();
    }
  }

  Future<void> _logout() async {
    await PanAccount.instance.clear();
    if (!mounted) return;
    setState(() => _info = null);
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    final logged = info != null;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 22, 0),
      padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
      decoration: BoxDecoration(
        color: AppTheme.spec.isDark ? AppTheme.card : Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.cardBorder),
      ),
      child: Row(
        children: [
          _avatar(info),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        _loading
                            ? '读取夸克账号…'
                            : logged
                                ? (info.nickname.isEmpty
                                    ? '夸克网盘已登录'
                                    : info.nickname)
                                : '未登录夸克网盘',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 15, fontWeight: FontWeight.w700),
                      ),
                    ),
                    if (logged && (info.vip || info.member.isNotEmpty)) ...[
                      const SizedBox(width: 6),
                      // 2026-12-05：按龙哥发来的官方截图重画 ——
                      // 金色渐变 + SVIP 斜体白字（官方没有 logo 图标）。
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 5, vertical: 1.5),
                        decoration: BoxDecoration(
                          gradient: const LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [Color(0xFFF8E2A8), Color(0xFFD9A047)],
                          ),
                          borderRadius: BorderRadius.circular(3),
                        ),
                        child: Text(
                          (() {
                              final m = info.member.toUpperCase();
                              return (m.contains('SUPER') || m.contains('SVIP'))
                                  ? 'SVIP'
                                  : (m.isEmpty ? 'VIP' : m);
                            })(),
                          style: const TextStyle(
                            fontSize: 9.5,
                            height: 1.1,
                            fontWeight: FontWeight.w900,
                            fontStyle: FontStyle.italic,
                            letterSpacing: 0.4,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  logged
                      ? (info.maskedPhone.isEmpty
                          ? '转存与播放使用这个账号'
                          : '${info.maskedPhone} · 转存与播放使用这个账号')
                      : '登录后搜索到的资源才能转存、播放',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: AppTheme.textSub),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (_loading)
            const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 1.6))
          else if (logged)
            GestureDetector(
              onTap: _logout,
              behavior: HitTestBehavior.opaque,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Text('退出',
                    style:
                        TextStyle(fontSize: 12, color: AppTheme.textSub)),
              ),
            )
          else
            GestureDetector(
              onTap: _login,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                decoration: BoxDecoration(
                  color: AppTheme.textMain,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: const Text('扫码登录',
                    style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: Colors.white)),
              ),
            ),
        ],
      ),
    );
  }

  Widget _avatar(QuarkAccountInfo? info) {
    final url = info?.avatar ?? '';
    return Container(
      width: 44,
      height: 44,
      decoration: BoxDecoration(
        color: AppTheme.card,
        shape: BoxShape.circle,
        border: Border.all(color: AppTheme.cardBorder),
      ),
      clipBehavior: Clip.antiAlias,
      child: url.isEmpty
          ? Icon(Icons.person, size: 24, color: AppTheme.textSub)
          : Image.network(url, fit: BoxFit.cover,
              errorBuilder: (ctx, err, st) =>
                  Icon(Icons.person, size: 24, color: AppTheme.textSub)),
    );
  }
}

/// 扫码登录弹层：二维码 + 状态 + 3 分钟倒计时。
class QuarkQrSheet extends StatefulWidget {
  const QuarkQrSheet({super.key});

  @override
  State<QuarkQrSheet> createState() => _QuarkQrSheetState();
}

class _QuarkQrSheetState extends State<QuarkQrSheet> {
  String _qr = '';
  String _token = '';
  String _msg = '正在获取二维码…';
  bool _done = false;
  bool _err = false;
  Timer? _timer;
  int _left = 180;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _start() async {
    try {
      final (token, payload) = await QuarkQrLogin.start();
      if (!mounted) return;
      setState(() {
        _token = token;
        _qr = payload;
        _msg = '打开夸克 App → 扫一扫';
      });
      _timer?.cancel();
      _timer = Timer.periodic(const Duration(seconds: 2), (_) => _tick());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _err = true;
        _msg = '$e';
      });
    }
  }

  Future<void> _tick() async {
    if (_done || _token.isEmpty) return;
    if (_left <= 0) {
      _timer?.cancel();
      if (mounted) {
        setState(() {
          _err = true;
          _msg = '二维码已过期，点这里刷新';
        });
      }
      return;
    }
    setState(() => _left -= 2);
    try {
      final (status, ticket) = await QuarkQrLogin.poll(_token);
      if (!mounted || _done) return;
      if (status == 'scanned') {
        setState(() => _msg = '已扫码，请在手机上确认登录');
      } else if (status == 'ok' && ticket != null) {
        _done = true;
        _timer?.cancel();
        setState(() => _msg = '登录成功，正在保存…');
        final cookie = await QuarkQrLogin.exchange(ticket);
        if (cookie.isEmpty) throw const QuarkLoginException('没拿到 cookie');
        final ok = await PanAccount.instance.save(cookie);
        if (!mounted) return;
        if (!ok) throw const QuarkLoginException('cookie 保存失败');
        trace('quark.qr.done', 'len=${cookie.length}');
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      trace('quark.qr.poll.err', '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final h = MediaQuery.of(context).size.height;
    return Container(
      height: h * 0.62,
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 10, 4),
            child: Row(
              children: [
                const Text('扫码登录夸克网盘',
                    style: TextStyle(
                        fontSize: 17, fontWeight: FontWeight.w600)),
                const Spacer(),
                GestureDetector(
                  onTap: () => Navigator.of(context).pop(false),
                  behavior: HitTestBehavior.opaque,
                  child: Padding(
                    padding: const EdgeInsets.all(6),
                    child: Icon(Icons.close,
                        size: 20, color: AppTheme.textSub),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Container(
            width: 208,
            height: 208,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AppTheme.cardBorder),
            ),
            alignment: Alignment.center,
            child: _qr.isEmpty
                ? (_err
                    ? GestureDetector(
                        onTap: () {
                          setState(() {
                            _err = false;
                            _left = 180;
                            _msg = '正在获取二维码…';
                          });
                          _start();
                        },
                        child: Text(_msg,
                            style: TextStyle(
                                fontSize: 12, color: AppTheme.textSub)),
                      )
                    : const SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(strokeWidth: 2)))
                : QrImageView(
                    data: _qr,
                    size: 196,
                    backgroundColor: Colors.white,
                    padding: EdgeInsets.zero,
                  ),
          ),
          const SizedBox(height: 14),
          Text(_msg,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: AppTheme.textMain)),
          const SizedBox(height: 6),
          Text('夸克 App → 右上角「+」→ 扫一扫',
              style: TextStyle(fontSize: 11.5, color: AppTheme.textSub)),
          const Spacer(),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 18),
            child: Text(
              '登录态只存在本机 Keystore 里，用于把搜索结果转存到你自己的网盘再播放。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11, color: AppTheme.textSub),
            ),
          ),
        ],
      ),
    );
  }
}

/// 打开扫码登录弹层；成功返回 true（已写入 PanAccount）。
Future<bool?> showQuarkLogin(BuildContext context) {
  return showModalBottomSheet<bool>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (_) => const QuarkQrSheet(),
  );
}
