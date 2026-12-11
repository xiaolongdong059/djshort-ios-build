// 网盘账号（2026-12-03，双通道分流第二步）。
//
// ## 存什么
//
// 只有一样：夸克的 Cookie 串（`__pus=...; __puus=...`）。
// 客户端直连网盘必须自带 Cookie —— 播放器给不了，服务端我们又不要（零服务器），
// 所以只能存在本机。
//
// ## 为什么用 flutter_secure_storage 而不是 SharedPreferences
//
// SharedPreferences 是明文 XML，root 机器 / 备份提取都能直接读走。
// Cookie 等于账号会话，泄露 = 别人能读你网盘。secure_storage 在 Android 走
// Keystore（11.x 默认 AES-GCM + RSA 包钥匙，要求 API 23+，本项目 minSdk 24），
// iOS 走 Keychain。
//
// ## 红线
//
// · Cookie **绝不进 trace / 日志**（代理那边只打头名，这边只打长度）。
// · 只在本进程内存里缓存一份，避免每次起播都读一次 Keystore（~几毫秒）。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../infra/trace.dart';

/// 夸克网盘登录态。
class PanAccount {
  PanAccount._();

  static final PanAccount instance = PanAccount._();

  static const String _kCookie = 'pan.quark.cookie';

  /// 默认选项就是最强的那档（AES-GCM 存值 + Keystore 包钥匙）。
  /// 11.x 已经没有 `encryptedSharedPreferences` 这个参数了，别再按 9.x 写。
  static const FlutterSecureStorage _store = FlutterSecureStorage();

  /// 登录是否失效（2026-12-03）。
  ///
  /// 上游 401 / `code:31001` 时置 true，UI 据此弹「重新登录」。
  /// 保存新 Cookie 后自动复位。
  final ValueNotifier<bool> expired = ValueNotifier<bool>(false);

  /// 标记失效（代理层/接口层都可以调，幂等）。
  void markExpired() {
    if (!expired.value) trace('pan.auth.expired', 'account marked');
    expired.value = true;
    // 顺手把内存里那份作废：下一次 cookie() 会重新读一次 Keystore。
    // 正常播放**不会**走到这里，所以不影响首字节；只有出错后才多一次读。
    _memo = null;
  }

  /// 进程内缓存（null = 还没读过）。
  String? _memo;

  /// 当前 Cookie。没有登录态返回空串（调用方据此提示「先去粘贴 Cookie」）。
  ///
  /// **Keystore 每进程只读一次**（2026-12-03 量过代码路径，真机未计时）：
  /// 第一次走 `_store.read`，之后一律命中 [_memo]，`/pan/` 每个请求都调这里
  /// 也不会再碰 Keystore。只有 [markExpired] 或 [save] 会让它重读。
  Future<String> cookie() async {
    final m = _memo;
    if (m != null) return m;
    try {
      final v = await _store.read(key: _kCookie);
      _memo = v ?? '';
      return _memo!;
    } catch (e) {
      // Keystore 坏掉（换机恢复备份、系统重置密钥最常见）不能崩，也不能
      // 让用户对着「一直转圈」猜。降级路径：清掉读不出来的记录 + 标失效，
      // UI 会直接弹「重新登录」。
      trace('pan.acct.err', 'read $e');
      _memo = '';
      expired.value = true;
      try {
        await _store.delete(key: _kCookie);
      } catch (_) {}
      trace('pan.acct.reset', 'keystore-unreadable → 让用户重新登录');
      return '';
    }
  }

  Future<bool> get hasCookie async => (await cookie()).isNotEmpty;

  /// 保存用户粘贴的 Cookie。
  ///
  /// 容错：允许整段 `Cookie: a=b; c=d`（从浏览器/抓包直接复制），
  /// 只保留 `k=v` 对，去掉 `Cookie:` 前缀与换行。
  /// 返回 false = 里面没有 `__pus` / `__puus`，基本可以断定粘错了。
  Future<bool> save(String raw) async {
    final norm = normalize(raw);
    if (norm.isEmpty) return false;
    _memo = norm;
    try {
      await _store.write(key: _kCookie, value: norm);
    } catch (e) {
      trace('pan.acct.err', 'write $e');
      return false;
    }
    // 新 Cookie 进来就复位「失效」标记（否则 UI 会一直挂着红条）
    expired.value = false;
    // 只打长度，不打内容（红线 5）。
    trace('pan.acct.save', 'len=${norm.length}');
    return true;
  }

  Future<void> clear() async {
    _memo = '';
    expired.value = false;
    try {
      await _store.delete(key: _kCookie);
    } catch (_) {}
    trace('pan.acct.clear', '');
  }

  /// 规范化 Cookie 串（纯函数，可单测）。
  static String normalize(String raw) {
    var s = raw.trim();
    if (s.toLowerCase().startsWith('cookie:')) {
      s = s.substring(7);
    }
    // 多行粘贴（抓包工具常带换行）拼成一行
    s = s.replaceAll(RegExp(r'[\r\n\t]+'), ' ');
    final parts = <String>[];
    for (final seg in s.split(';')) {
      final t = seg.trim();
      if (t.isEmpty) continue;
      final i = t.indexOf('=');
      if (i <= 0) continue;
      final k = t.substring(0, i).trim();
      // 只留真 Cookie 名：抓包整段里常混着 `Host: ...` 之类的头
      if (!RegExp(r'^[A-Za-z0-9_\-\.]+$').hasMatch(k)) continue;
      parts.add('$k=${t.substring(i + 1).trim()}');
    }
    final out = parts.join('; ');
    // 夸克的登录态就靠这两个；都没有等于没登
    if (!out.contains('__pus=') && !out.contains('__puus=')) return '';
    return out;
  }
}
