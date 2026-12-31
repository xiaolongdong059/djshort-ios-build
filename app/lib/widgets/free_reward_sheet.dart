import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:font_awesome_flutter/font_awesome_flutter.dart';

import '../app/license.dart';
import '../app/remote_config.dart';
import '../infra/social_share.dart';
import '../infra/trace.dart';

/// 免费版第 6 集「激活领码」底部弹层（2026-12-28，设计稿 v14 定稿）。
///
/// 流程固定三步，一步一个动作：
///   ① 一键转发到群 —— 复制文案到剪贴板 + 拉起微信「选择聊天」（无 AppID 方案）
///   ② 一键加 QQ 群 + 复制设备码 —— 把截图和设备码发给群管
///   ③ 把群管发的 16 位激活码填进来 → 激活
///
/// 为什么单独一个文件：原 `_ActivateDialog` 是会员版的「输码」弹窗（居中
/// Dialog），免费版要走三步引导，两者视觉和流程都不一样，塞一个类里会互相绊。
Future<bool> showFreeRewardSheet(BuildContext context) async {
  final ok = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    elevation: 0,
    barrierColor: const Color(0x9912202E),
    builder: (_) => const FreeRewardSheet(),
  );
  return ok == true;
}

class FreeRewardSheet extends StatefulWidget {
  const FreeRewardSheet({super.key});

  @override
  State<FreeRewardSheet> createState() => _FreeRewardSheetState();
}

class _FreeRewardSheetState extends State<FreeRewardSheet> {
  static const Color _ink = Color(0xFF0F1B2A);
  static const Color _muted = Color(0xFF6E7F90);
  static const Color _dim = Color(0xFF94A3B0);
  static const Color _coral = Color(0xFFFF6B48);
  static const Color _coral2 = Color(0xFFF2492B);
  static const Color _stroke = Color(0x140F1B2A);
  static const Color _fieldFill = Color(0xA8FFFFFF);

  final TextEditingController _ctl = TextEditingController();
  String? _err;
  bool _busy = false;
  bool _sharing = false;
  bool _joining = false;

  /// 弹层自己的浮层提示（不用 SnackBar）。
  /// 2026-12-28 真机踩到：SnackBar 挂在下面的 Scaffold 上，会被这个模态底弹
  /// 整块盖住 —— 点「一键加QQ群」（没装 QQ 走降级）/复制设备码后看着「没反应」。
  String _toastMsg = '';
  Timer? _toastTimer;

  @override
  void initState() {
    super.initState();
    // 弹层里的文案/群号可能来自远程配置：进来时若还没拉过，补拉一次（不阻塞）
    RemoteConfig.ensureLoaded();
  }

  @override
  void dispose() {
    _toastTimer?.cancel();
    _ctl.dispose();
    super.dispose();
  }

  void _toast(String msg) {
    _toastTimer?.cancel();
    setState(() => _toastMsg = msg);
    _toastTimer = Timer(const Duration(milliseconds: 2000), () {
      if (mounted) setState(() => _toastMsg = '');
    });
  }

  /// 第 1 步：复制文案 → 拉起微信选群。
  Future<void> _shareToWechat() async {
    if (_sharing) return;
    _sharing = true;
    final text = RemoteConfig.shareText;
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } catch (_) {}
    final r = await SocialShare.shareTextToWechat(text);
    trace('free.share', 'wechat r=$r');
    _sharing = false;
    if (!mounted) return;
    if (r == 'shared') {
      _toast('文案已复制，在微信里选个群发送');
    } else if (r == 'opened') {
      _toast('文案已复制，在微信里粘贴给好友或群');
    } else {
      _toast('文案已复制，请打开微信粘贴到群里');
    }
  }

  /// 第 2 步：一键拉起 QQ 群卡片（群号在跳转链接里）。
  Future<void> _joinQq() async {
    if (_joining) return;
    _joining = true;
    final qq = RemoteConfig.qqGroup;
    final r = await SocialShare.openQqGroup(qq);
    trace('free.qq', 'r=$r');
    _joining = false;
    if (!mounted) return;
    if (r == 'ok' || r == 'opened') return;
    try {
      await Clipboard.setData(ClipboardData(text: qq));
    } catch (_) {}
    _toast('没装 QQ，群号 $qq 已复制');
  }

  Future<void> _copyDevice() async {
    final d = License.deviceCode;
    if (d.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: d));
    _toast('设备码已复制，连同转发截图一起发到群里');
  }

  /// 第 3 步：校验激活码。
  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _err = null;
    });
    final e = await License.activate(_ctl.text);
    if (!mounted) return;
    if (e == null) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _busy = false;
      _err = e;
    });
  }

  @override
  Widget build(BuildContext context) {
    final dev = License.deviceCode;
    final viewInset = MediaQuery.viewInsetsOf(context).bottom;
    return Stack(
      children: [
        _sheetBody(dev, viewInset),
        if (_toastMsg.isNotEmpty)
          Positioned(
            left: 24,
            right: 24,
            bottom: 54,
            child: IgnorePointer(
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 9,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xDD0F1B2A),
                    borderRadius: BorderRadius.circular(12),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x40000000),
                        blurRadius: 16,
                        offset: Offset(0, 6),
                      ),
                    ],
                  ),
                  child: Text(
                    _toastMsg,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: Colors.white,
                      height: 1.35,
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _sheetBody(String dev, double viewInset) {
    return ClipRRect(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(30)),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 30, sigmaY: 30),
        child: Container(
          decoration: const BoxDecoration(
            color: Color(0xCCFFFFFF),
            borderRadius: BorderRadius.vertical(top: Radius.circular(30)),
            border: Border(top: BorderSide(color: Color(0xF2FFFFFF))),
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: EdgeInsets.only(bottom: viewInset),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(18, 10, 18, 14),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                      child: Container(
                        width: 36,
                        height: 4,
                        decoration: BoxDecoration(
                          color: const Color(0x240F1B2A),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    const SizedBox(height: 11),
                    _header(),
                    _step(1, '转发给好友或微信群', [
                      _bigButton(),
                      const SizedBox(height: 6),
                      const Center(
                        child: Text(
                          '点一下，自动复制文案并打开微信，选个群发送',
                          style: TextStyle(
                            fontSize: 11,
                            color: _dim,
                            height: 1.4,
                          ),
                        ),
                      ),
                    ]),
                    _step(2, '进 QQ 群，发「截图 + 设备码」', [
                      _qqButton(),
                      const SizedBox(height: 7),
                      _deviceRow(dev),
                    ]),
                    _step(3, '收到激活码后填在这里', [
                      _inputRow(),
                      if (_err != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 6, left: 2),
                          child: Text(
                            _err!,
                            style: const TextStyle(
                              fontSize: 12,
                              color: Color(0xFFD9432B),
                            ),
                          ),
                        ),
                    ]),
                    const SizedBox(height: 9),
                    Center(
                      child: TextButton(
                        onPressed: () => Navigator.of(context).pop(false),
                        style: TextButton.styleFrom(
                          foregroundColor: _muted,
                          minimumSize: const Size(0, 34),
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          textStyle: const TextStyle(fontSize: 12.5),
                        ),
                        child: const Text('稍后再说'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _header() {
    return Row(
      children: [
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(13),
            border: Border.all(color: Colors.white, width: 2),
            boxShadow: const [
              BoxShadow(
                color: Color(0x590F1B2A),
                blurRadius: 18,
                offset: Offset(0, 8),
                spreadRadius: -8,
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(11),
            child: Image.asset(
              'assets/brand/heihei_logo.png',
              fit: BoxFit.cover,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '3 步免费领永久激活码',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: _ink,
                  height: 1.25,
                ),
              ),
              const SizedBox(height: 2),
              Text.rich(
                const TextSpan(
                  style: TextStyle(fontSize: 12, color: _muted),
                  children: [
                    TextSpan(text: '免费看全集，'),
                    TextSpan(
                      text: '永久免费！',
                      style: TextStyle(
                        color: _coral2,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _step(int n, String title, List<Widget> children) {
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 20,
                height: 20,
                alignment: Alignment.center,
                decoration: const BoxDecoration(
                  color: _coral,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: Color(0x80F2492B),
                      blurRadius: 10,
                      offset: Offset(0, 4),
                      spreadRadius: -3,
                    ),
                  ],
                ),
                child: Text(
                  '$n',
                  style: const TextStyle(
                    fontFamily: 'DouYin',
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                    height: 1,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: _ink,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          ...children,
        ],
      ),
    );
  }

  Widget _bigButton() {
    return GestureDetector(
      onTap: _sharing ? null : _shareToWechat,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 48,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          gradient: const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFFFF7B55), _coral2],
          ),
          boxShadow: const [
            BoxShadow(
              color: Color(0x8CF2492B),
              blurRadius: 24,
              offset: Offset(0, 12),
              spreadRadius: -10,
            ),
          ],
        ),
        child: const Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            FaIcon(FontAwesomeIcons.weixin, size: 18, color: Colors.white),
            SizedBox(width: 8),
            Text(
              '一键转发到群',
              style: TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.w500,
                color: Colors.white,
                letterSpacing: 0.3,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _qqButton() {
    return GestureDetector(
      onTap: _joining ? null : _joinQq,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 48,
        padding: const EdgeInsets.only(left: 11, right: 13),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          gradient: const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFFF4E9DC), Color(0xFFE8D8C5)],
          ),
          border: Border.all(color: const Color(0x0F0F1B2A)),
          boxShadow: const [
            BoxShadow(
              color: Color(0x66785032),
              blurRadius: 18,
              offset: Offset(0, 8),
              spreadRadius: -12,
            ),
          ],
        ),
        child: Row(
          children: [
            Container(
              width: 23,
              height: 23,
              alignment: Alignment.center,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFF3FD0FF), Color(0xFF0D9FE0)],
                ),
              ),
              child: Image.asset(
                'assets/brand/qq.png',
                width: 13,
                height: 13,
              ),
            ),
            const SizedBox(width: 9),
            const Expanded(
              child: Text(
                '一键加QQ群',
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w500,
                  color: _ink,
                  letterSpacing: 0.3,
                ),
              ),
            ),
            const Icon(
              Icons.chevron_right,
              size: 20,
              color: Color(0x8C0F1B2A),
            ),
          ],
        ),
      ),
    );
  }

  Widget _deviceRow(String dev) {
    return Container(
      height: 42,
      padding: const EdgeInsets.symmetric(horizontal: 11),
      decoration: BoxDecoration(
        color: const Color(0xA8FFFFFF),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: _stroke),
      ),
      child: Row(
        children: [
          const Text(
            '设备码',
            style: TextStyle(fontSize: 11.5, color: _muted),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              dev.isEmpty ? '读取中…' : dev,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 14,
                fontWeight: FontWeight.w600,
                letterSpacing: 1.4,
                color: _ink,
              ),
            ),
          ),
          GestureDetector(
            onTap: _copyDevice,
            behavior: HitTestBehavior.opaque,
            child: Container(
              height: 28,
              padding: const EdgeInsets.symmetric(horizontal: 11),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: const Color(0x1AFF6B48),
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: const Color(0x4DFF6B48)),
              ),
              child: const Text(
                '复制',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: _coral2,
                  height: 1,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _inputRow() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: SizedBox(
            height: 44,
            child: TextField(
              controller: _ctl,
              textCapitalization: TextCapitalization.characters,
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[A-Za-z0-9\-－ ]')),
                LengthLimitingTextInputFormatter(24),
              ],
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 14,
                letterSpacing: 1.8,
                color: _ink,
              ),
              decoration: InputDecoration(
                hintText: '粘贴或输入 16 位激活码',
                hintStyle: const TextStyle(
                  fontSize: 13,
                  color: Color(0xFF9FAEBB),
                  letterSpacing: 0.2,
                  fontWeight: FontWeight.w400,
                ),
                filled: true,
                fillColor: _fieldFill,
                isDense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: _stroke),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(
                    color: Color(0x66FF6B48),
                    width: 1.2,
                  ),
                ),
              ),
              onSubmitted: (_) => _submit(),
            ),
          ),
        ),
        const SizedBox(width: 7),
        GestureDetector(
          onTap: _busy ? null : _submit,
          behavior: HitTestBehavior.opaque,
          child: Container(
            width: 82,
            height: 44,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              gradient: const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0xFFFF7B55), _coral2],
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x8CF2492B),
                  blurRadius: 18,
                  offset: Offset(0, 8),
                  spreadRadius: -8,
                ),
              ],
            ),
            child: _busy
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                    ),
                  )
                : const Text(
                    '激活',
                    style: TextStyle(
                      fontFamily: 'DouYin',
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                      letterSpacing: 1,
                    ),
                  ),
          ),
        ),
      ],
    );
  }
}
