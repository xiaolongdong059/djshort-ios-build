import 'package:flutter/services.dart';

/// 系统级跳转（2026-12-28）：免费版激活弹层的三个动作。
///
/// 为什么走原生通道而不是引第三方插件：
///   · 没有微信开放平台 AppID —— 不能用微信 SDK 分享；但系统级 Intent 完全够用：
///     Android 用 `ACTION_SEND` + `setPackage("com.tencent.mm")` 会直接打开
///     微信的「选择聊天」界面并带上文案（不需要 SDK、不需要审核）；
///   · QQ 群跳转是 URL Scheme（`mqqapi://card/show_pslcard?...`），同样一行代码；
///   · 打开浏览器下新版用 `ACTION_VIEW`，原本项目里也没有 url_launcher 依赖。
///
/// 返回值统一成字符串，Dart 侧只做提示、不抛异常：
///   `shared` / `ok` / `opened` / `noapp` / `fail`
class SocialShare {
  SocialShare._();

  static const MethodChannel _ch = MethodChannel('com.heihei.djshort/social');

  /// 拉起微信「选择聊天」并带上文案。调用前调用方应已把文案写入剪贴板
  /// （原生侧也会再写一次，双保险）。
  static Future<String> shareTextToWechat(String text) async {
    try {
      final r = await _ch.invokeMethod<String>('openWechatShare', {
        'text': text,
      });
      return r ?? 'fail';
    } on MissingPluginException {
      return 'noapp';
    } on PlatformException {
      return 'fail';
    }
  }

  /// 打开 QQ 群卡片（群号藏在跳转链接里，界面不展示）。
  static Future<String> openQqGroup(String uin) async {
    try {
      final r = await _ch.invokeMethod<String>('openQqGroup', {'uin': uin});
      return r ?? 'fail';
    } on MissingPluginException {
      return 'noapp';
    } on PlatformException {
      return 'fail';
    }
  }

  /// 用系统浏览器打开链接（更新弹窗「去夸克网盘下载」）。
  static Future<bool> openUrl(String url) async {
    try {
      final ok = await _ch.invokeMethod<bool>('openUrl', {'url': url});
      return ok == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
