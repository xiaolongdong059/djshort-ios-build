import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/edition.dart';
import '../app/license.dart';
import '../app/play_gate.dart';
import '../app/remote_config.dart';
import '../infra/social_share.dart';
import '../infra/trace.dart';
import 'free_reward_sheet.dart';

/// 激活弹窗（2026-11-26）。
///
/// 触发条件只有一个：`License.canPlay(epIndex) == false`，也就是每部剧的
/// 第 6 集起、且本机还没激活。列表 / 详情 / 翻页都不拦 —— 用户可以先
/// 随便逛，想接着看才需要码。
///
/// 返回 true = 这一次激活成功（调用方可以继续加载这一集）。
///
/// 2026-12-29：会员版也改成底部弹层（和免费版 `free_reward_sheet.dart` 同款
/// 白底玻璃，配色对齐 APP 默认主题：白底 + 红 #FF1C1C + 灰字）。
/// 设计稿见 `design/member-popup/`。会员流程两步：
///   ① 进 QQ 群 + 设备码 —— 把「截图 + 设备码」发给群管，换一枚会员激活码
///   ② 收到会员激活码后填进来 → 激活
Future<bool> showActivateDialog(
  BuildContext context, {
  String reason = '',
}) async {
  // 免费版（单红果版）：走「3 步领永久激活码」底部弹层（转发→加群→填码）。
  if (kFreeEdition) {
    return showFreeRewardSheet(context);
  }
  final ok = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    elevation: 0,
    barrierColor: const Color(0x9912202E),
    builder: (_) => MemberActivateSheet(reason: reason),
  );
  return ok == true;
}

/// 页面层唯一门禁入口（T133）：该拦就弹激活页。
///
/// 判据只有一个纯函数 [shouldBlockPlay]（已激活 / 免费 / 无集号都放行）。
/// 返回 true = 可以继续（本来免费、已激活，或用户当场激活成功）。
/// 各页面只调这一处，不再自己写 `License.canPlay + showActivateDialog`。
Future<bool> ensurePlayAllowed(BuildContext context, int? epIndex) async {
  if (!shouldBlockPlay(activated: License.activated, epIndex: epIndex)) {
    return true;
  }
  trace('lic.block', 'ep=$epIndex');
  final ok = await showActivateDialog(context);
  return ok && License.activated;
}

/// 会员版激活底部弹层（2026-12-29，设计稿 `design/member-popup/` 定稿）。
class MemberActivateSheet extends StatefulWidget {
  const MemberActivateSheet({super.key, this.reason = ''});
  final String reason;

  @override
  State<MemberActivateSheet> createState() => _MemberActivateSheetState();
}

class _MemberActivateSheetState extends State<MemberActivateSheet> {
  // APP 默认主题实测色板（`skin.dart` defaults）：白底 + 红 #FF1C1C + 灰字。
  static const Color _ink = Color(0xFF333333);
  static const Color _ink2 = Color(0xFF4D4D4D);
  static const Color _muted = Color(0xFF666666);
  static const Color _dim = Color(0xFF999999);
  static const Color _red = Color(0xFFFF1C1C);
  static const Color _stroke = Color(0xFFE1E1E1);
  static const Color _errRed = Color(0xFFD91414);
  static const Color _btnGray = Color(0xFFF7F7F7);

  final TextEditingController _ctl = TextEditingController();
  String? _err;
  bool _busy = false;
  bool _joining = false;

  /// 弹层自己的浮层提示（不用 SnackBar，会被模态底弹整块盖住 —— 同免费版）。
  String _toastMsg = '';
  Timer? _toastTimer;

  @override
  void initState() {
    super.initState();
    // 群号来自远程配置：进来时若还没拉过，补拉一次（不阻塞）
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

  /// 第 1 步：一键拉起 QQ 群卡片（群号在跳转链接里）。
  Future<void> _joinQq() async {
    if (_joining) return;
    _joining = true;
    final qq = RemoteConfig.qqGroup;
    final r = await SocialShare.openQqGroup(qq);
    trace('member.qq', 'r=$r');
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
    _toast('设备码已复制，发给群管换会员激活码');
  }

  /// 第 2 步：校验激活码。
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
            color: Color(0xEBFFFFFF),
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
                    _desc(),
                    _step(1, '进 QQ 群，发「截图 + 设备码」', [
                      _qqButton(),
                      const SizedBox(height: 7),
                      _deviceRow(dev),
                      const SizedBox(height: 6),
                      const Padding(
                        padding: EdgeInsets.only(left: 2),
                        child: Text(
                          '把设备码发给群管，换一枚会员激活码（和免费版的码不通用）',
                          style: TextStyle(
                            fontSize: 11,
                            color: _dim,
                            height: 1.45,
                          ),
                        ),
                      ),
                    ]),
                    _step(2, '收到会员激活码后填在这里', [
                      if (_err != null)
                        Padding(
                          padding: const EdgeInsets.only(left: 2, bottom: 4),
                          child: Text(
                            _err!,
                            style: const TextStyle(
                              fontSize: 12,
                              color: _errRed,
                            ),
                          ),
                        ),
                      _inputRow(),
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
                '激活会员版',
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
                    TextSpan(text: '会员专享全集 · '),
                    TextSpan(
                      text: '升级新包不用换码',
                      style: TextStyle(
                        color: _ink2,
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

  Widget _desc() {
    if (widget.reason.isNotEmpty) {
      return Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Text(
          widget.reason,
          style: const TextStyle(fontSize: 12, height: 1.5, color: _muted),
        ),
      );
    }
    return const Padding(
      padding: EdgeInsets.only(top: 12),
      child: Text.rich(
        TextSpan(
          style: TextStyle(fontSize: 12, height: 1.5, color: _muted),
          children: [
            TextSpan(text: '前 5 集免费试看，'),
            TextSpan(
              text: '第 6 集起需要会员激活码',
              style: TextStyle(color: _ink, fontWeight: FontWeight.w500),
            ),
            TextSpan(text: '。'),
          ],
        ),
      ),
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
                  color: Color(0x1AFF1C1C),
                  shape: BoxShape.circle,
                ),
                child: Text(
                  '$n',
                  style: const TextStyle(
                    fontFamily: 'DouYin',
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: _red,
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

  Widget _qqButton() {
    return GestureDetector(
      onTap: _joining ? null : _joinQq,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 48,
        padding: const EdgeInsets.only(left: 11, right: 13),
        decoration: BoxDecoration(
          color: _btnGray,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: _stroke),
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
        color: Colors.white,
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
                color: _btnGray,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: _stroke),
              ),
              child: const Text(
                '复制',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: _ink,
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
    final Color borderColor =
        _err != null ? const Color(0x8CFF1C1C) : _stroke;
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
                fillColor: Colors.white,
                isDense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: borderColor),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(
                    color: const Color(0x99FF1C1C),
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
                colors: [Color(0xFFFF4438), _red],
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x73FF1C1C),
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
