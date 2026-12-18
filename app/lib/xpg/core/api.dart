/// 痞帅兔首页那套代码（`lib/xpg/`）的 API 桥接。
///
/// ## 为什么有这个文件
///
/// `lib/xpg/` 是从 `D:\tmp\xpg\app\lib` 原样复制过来的（home_page + 依赖的
/// widgets/models/theme/core），它原来打的是 xpg 自己的 Python 后端。
/// 本项目是纯客户端，数据走自己的拦截层（`LocalSource`）—— 两边**路径与
/// 返回结构本来就一致**（本项目就是照那份后端契约做的），所以这里只需要
/// 把调用转发给 `lib/data/net/api.dart`，不需要改写任何页面代码。
///
/// 唯一要注意的是 `baseUrl`：纯本地模式没有后端，返回空串，页面里
/// 「图片走服务端代理」那条分支会自动退化成直连。
library;

import '../../data/net/api.dart' as ours;
import '../../infra/trace.dart' as t;

/// 页面层认的异常类型（xpg 原版就有，靠 `network` 区分「连不上」和「接口报错」）。
class ApiException implements Exception {
  ApiException(this.message, {this.network = false});
  final String message;
  final bool network;
  @override
  String toString() => message;
}

class Api {
  Api._();

  /// 纯本地模式没有后端地址。
  static String get baseUrl => '';

  /// 「这个包里到底有没有服务端」——直接读主线的编译期判据（`--dart-define=API_BASE`）。
  ///
  /// 页面层需要在纯本机包里藏掉「离线缓存」这类必须走服务端的入口（2026-12-08 体检 A5-2），
  /// 不另造开关：本文件本来就是个纯转发器，这里也只转发。
  static bool get hasServer => ours.Api.hasServer;

  static Future<dynamic> get(String path, [Map<String, String>? query]) async {
    try {
      return await ours.Api.get(path, query);
    } catch (e) {
      final t = '$e';
      throw ApiException(
        t,
        network: t.contains('SocketException') ||
            t.contains('Connection') ||
            t.contains('Timeout') ||
            t.contains('网络'),
      );
    }
  }

  /// POST（评论、弹幕这些写操作）。纯本地模式由 `LocalSource` 兜住。
  static Future<dynamic> post(String path, Map<String, dynamic> body) async {
    try {
      return await ours.Api.post(path, body);
    } catch (e) {
      final t = '$e';
      throw ApiException(
        t,
        network: t.contains('SocketException') ||
            t.contains('Connection') ||
            t.contains('Timeout') ||
            t.contains('网络'),
      );
    }
  }

  /// 播放地址：包1 原本转给后端 `/api/hls?u=` 做分片代理。
  ///
  /// 纯客户端没有那一跳 —— 采集站的 m3u8 直接给播放器，Referer / 中文路径
  /// 由 `LocalHlsServer` 在回环上补（`cms_prefetch` 预热时已 publish）。
  /// 所以这里原样返回。
  static String hls(String url) => url;

  /// 采集源的封面直接给原图地址，**不走本机图片代理**。
  ///
  /// 原因（2026-11-28 实测）：`LocalHlsServer` 的 `/img` 在采集站封面域名上
  /// 会卡死（trace 里只有 `img.req`，永远等不到完成/失败），8 个并发槽占满后，
  /// 整屏海报全空。而采集站的封面本来就是一水儿的 jpg（不像红果 95% 是 HEIC），
  /// Flutter 自己就能解，直连反而最省事。
  ///
  /// 这个文件只服务 `lib/xpg/`（只用于采集源模式），所以无条件直连是安全的。
  static String img(String raw, {String mode = ''}) {
    // 走本机图片代理：证书链不完整时 Dart 直连会握手挂死，代理那边已放宽校验
    // （见 `local_hls_server._downloadAndDecode`），而且能复用磁盘缓存。
    return ours.Api.img(raw, mode: mode);
  }

  static String friendly(Object e) => ours.Api.friendly(e as dynamic);

  /// 详情。xpg 的页面里用于「点卡片直接拿详情」，本项目走同一个拦截层。
  ///
  /// [full]：包1 原来用它在后端要「带全部剧集」的完整详情；纯本地模式由
  /// `LocalSource` 直接给全量，这里只做参数透传，不影响结果。
  static Future<dynamic> getDetail(String id, {bool full = false}) =>
      ours.Api.get('/api/j/detail', <String, String>{
        'id': id,
        if (full) 'full': '1',
      });

  /// 诊断用：把页面自己的关键动作记进本项目的 trace，方便一条时间线串起来。
  static void log(String tag, String msg) => t.trace('xpg.$tag', msg);
}
