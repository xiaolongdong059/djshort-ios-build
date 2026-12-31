import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app/app_update.dart';
import '../app/edition.dart';
import '../app/remote_config.dart';
import '../infra/app_info.dart';
import '../infra/social_share.dart';
import '../infra/trace.dart';

/// 远程配置驱动的「新版本」底弹（2026-12-28，设计稿 v14 定稿）。
///
/// 和 `app_update.dart` 里那套旧自更新（自有后端 `/api/app/version` + 应用内
/// 下载 APK + 调系统安装器）是两条线：这条线只做「提醒 + 跳夸克网盘下载」，
/// 版本号 / 更新日志 / 下载链接全部来自 `djshort-config` 仓库的 `config.json`，
/// 改完保存就生效，不用发版。
class RemoteUpdateSheet extends StatelessWidget {
  const RemoteUpdateSheet({super.key});

  static const Color _ink = Color(0xFF0F1B2A);
  static const Color _ink2 = Color(0xFF3A4C5E);
  static const Color _dim = Color(0xFF94A3B0);
  static const Color _coral = Color(0xFFFF6B48);
  static const Color _coral2 = Color(0xFFF2492B);

  Future<void> _download(BuildContext context) async {
    final url = RemoteConfig.effectiveUpdateUrl;
    final ok = await SocialShare.openUrl(url);
    trace('upd.remote.open', 'ok=$ok');
    if (ok) return;
    try {
      await Clipboard.setData(ClipboardData(text: url));
    } catch (_) {}
    if (!context.mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(
        content: Text('打不开浏览器，下载链接已复制，去浏览器粘贴打开'),
        duration: Duration(milliseconds: 2200),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final force = RemoteConfig.forceUpdate;
    final log = RemoteConfig.updateLog.isNotEmpty
        ? RemoteConfig.updateLog
        : const <String>['优化体验，修复已知问题'];
    final ver = RemoteConfig.latestVersionName;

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
                  Center(
                    child: Container(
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
                  ),
                  const SizedBox(height: 10),
                  const Center(
                    child: Text(
                      '更新好了，\n来看看新东西',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontFamily: 'SmileySans',
                        fontSize: 28,
                        color: _ink,
                        height: 1.12,
                      ),
                    ),
                  ),
                  const SizedBox(height: 9),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: _ink,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          ver.isEmpty ? '新版本' : 'V$ver',
                          style: const TextStyle(
                            fontFamily: 'DouYin',
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                            letterSpacing: 0.5,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      const Text(
                        '发现新版本',
                        style: TextStyle(fontSize: 12, color: _dim),
                      ),
                    ],
                  ),
                  const SizedBox(height: 13),
                  Container(
                    margin: const EdgeInsets.symmetric(horizontal: 2),
                    padding: const EdgeInsets.only(top: 12, bottom: 4),
                    decoration: const BoxDecoration(
                      border: Border(
                        top: BorderSide(color: Color(0x140F1B2A)),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final line in log)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Container(
                                  width: 5,
                                  height: 5,
                                  margin: const EdgeInsets.only(top: 7),
                                  decoration: const BoxDecoration(
                                    color: _coral,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 9),
                                Expanded(
                                  child: Text(
                                    line,
                                    style: const TextStyle(
                                      fontSize: 12.5,
                                      color: _ink2,
                                      height: 1.5,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 3),
                  const Center(
                    child: Text(
                      '覆盖安装即可，已激活的不用重新激活',
                      style: TextStyle(fontSize: 11, color: _dim),
                    ),
                  ),
                  const SizedBox(height: 11),
                  GestureDetector(
                    onTap: () => _download(context),
                    behavior: HitTestBehavior.opaque,
                    child: Container(
                      height: 46,
                      alignment: Alignment.center,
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
                            blurRadius: 22,
                            offset: Offset(0, 10),
                            spreadRadius: -8,
                          ),
                        ],
                      ),
                      child: const Text(
                        '去夸克网盘下载',
                        style: TextStyle(
                          fontFamily: 'DouYin',
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                          letterSpacing: 0.6,
                        ),
                      ),
                    ),
                  ),
                  if (!force)
                    Center(
                      child: TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        style: TextButton.styleFrom(
                          foregroundColor: _dim,
                          minimumSize: const Size(0, 36),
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
    );
  }
}

/// 弹远程更新弹层（设置页手动检查也能用）。
Future<void> showRemoteUpdateSheet(
  BuildContext context, {
  bool respectForce = true,
}) {
  final force = respectForce && RemoteConfig.forceUpdate;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    elevation: 0,
    isDismissible: !force,
    enableDrag: !force,
    barrierColor: const Color(0x9912202E),
    builder: (_) => const RemoteUpdateSheet(),
  );
}

/// 启动后检查一次远程配置里的版本号，有新版本就弹底弹。
///
/// 规矩：
///   · 延迟 3 秒，不挡启动；
///   · 只有 `latest_version_code > 当前 build` 才弹，拿不到当前 build 不弹；
///   · `update_editions` 不包含当前版别不弹（本次 2.1.23 只发免费版，
///     会员版 2.1.22 不会被提醒去装一个不存在的会员包）；
///   · 同版本一天只弹一次（用户点了稍后，今天不再烦）。
Future<void> checkRemoteUpdateAfterLaunch(BuildContext context) async {
  await Future<void>.delayed(const Duration(seconds: 3));
  if (!context.mounted) return;
  await _checkAndMaybeShow(context);
}

/// 设置页「检查更新」用：返回一句人话结果。
Future<String> checkRemoteUpdateManual() async {
  final has = await _prepareUpdate(forceRefresh: true);
  if (!has) {
    final v = AppInfo.versionName;
    return v.isEmpty ? '已是最新版本' : '已是最新版本（v$v）';
  }
  return '发现新版本 V${RemoteConfig.latestVersionName}';
}

/// 设置页手动检查命中后调用：直接弹（不受「一天一次」限制）。
Future<void> showRemoteUpdateManual(BuildContext context) async {
  final code = RemoteConfig.latestVersionCode;
  if (code <= 0) return;
  if (RemoteConfig.latestVersionCode > await _currentBuild()) {
    if (!context.mounted) return;
    await showRemoteUpdateSheet(context);
  }
}

Future<void> _checkAndMaybeShow(BuildContext context) async {
  final has = await _prepareUpdate(forceRefresh: false);
  if (!has || !context.mounted) return;
  final code = RemoteConfig.latestVersionCode;
  // 同版本一天只弹一次
  final now = DateTime.now();
  String two(int n) => n.toString().padLeft(2, '0');
  final day = '${now.year}${two(now.month)}${two(now.day)}';
  final key = 'remote_upd_seen_${code}_$day';
  try {
    final sp = await SharedPreferences.getInstance();
    if (sp.getBool(key) == true) return;
    await sp.setBool(key, true);
  } catch (_) {}
  if (!context.mounted) return;
  await showRemoteUpdateSheet(context);
}

/// 判定有没有新版本；有就返回 true（并已确保 RemoteConfig 加载完）。
Future<bool> _prepareUpdate({required bool forceRefresh}) async {
  try {
    await RemoteConfig.ensureLoaded(
      force: forceRefresh,
      timeout: const Duration(seconds: 8),
    );
  } catch (_) {}
  final edition = kFreeEdition ? 'free' : 'vip';
  if (!RemoteConfig.updateAppliesTo(edition)) return false;
  final latest = RemoteConfig.latestVersionCode;
  if (latest <= 0) return false;
  final cur = await _currentBuild();
  if (cur <= 0) return false; // 拿不到本机版本号宁可不弹，免得永远弹
  trace('upd.remote.chk', 'cur=$cur latest=$latest edition=$edition');
  return latest > cur;
}

Future<int> _currentBuild() async {
  final v = AppInfo.versionCode;
  if (v > 0) return v;
  try {
    final info = await AppUpdate.appInfo();
    return (info['versionCode'] as num?)?.toInt() ?? 0;
  } catch (_) {
    return 0;
  }
}
