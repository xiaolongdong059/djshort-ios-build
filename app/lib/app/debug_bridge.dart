import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart' as hgcrypto;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' show MaterialPageRoute;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_volume_controller/flutter_volume_controller.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/pan/pan_proxy.dart';
import '../data/pan/starve_pick.dart';
import '../data/pan/episode_merge.dart';
import '../data/pan/episode_name.dart';
import '../data/pan/share_collect.dart';
import '../data/local/poster_resolver.dart';
import '../data/store/history_store.dart';
import '../data/store/fav_store.dart';
import '../data/pan/pan_account.dart';
import '../data/pan/pan_token_probe.dart';
import '../data/pan/quark_client.dart';
import '../data/local/hg_proxy_server.dart';
import '../data/net/api.dart';
import '../data/search/search_aggregator.dart';
import './license.dart';
import './ui_switches.dart';
import '../data/hg/hg_play_client.dart';
import '../data/hg/hg_reg.dart';
import '../infra/js_signer.dart';
import '../data/net/source_store.dart';
import '../infra/playback_diagnostics.dart';
import './session/playback_session.dart';
import '../pages/search_page_v2.dart';
import '../pages/player_page.dart';
import '../widgets/danmu_layer.dart';
import '../domain/models/danmu.dart';
import '../infra/link_capacity.dart';
import '../infra/trace.dart';
import './telemetry/probe.dart';

/// 调试桥：让桌面端通过 USB 直接给 App 注入触摸事件。
///
/// ## 为什么需要它
///
/// 要在 iPhone 上自动翻页做 UI 比对，常规方案是 WebDriverAgent。但 WDA 是
/// XCTest runner，**不是普通 App**：装了也点不开，必须由 `testmanagerd`
/// 把它拉起来，而调用 testmanagerd 只有两条路——
///   1. macOS 上 `xcodebuild test-without-building`（我们没有 Mac）
///   2. `go-ios` 的 `runwda`（第三方逆向实现，iOS 26 上新协议没保障）
///
/// 而 `pymobiledevice3 developer wda` 里只有 tap/swipe/type/screenshot，
/// 全是「连上已运行的 WDA」的能力，**没有启动**。我实测过，`wda status`
/// 就是 `Connection refused`。
///
/// 绕开这台机器上所有 Apple 的中间层：App 自己开一个本地端口收指令，
/// 用 `GestureBinding.handlePointerEvent` 注入原生指针事件。这和
/// `WidgetTester` 底层走的是同一条路，hit test、手势识别、长按/拖拽
/// 全部照常，不是「伪造点击」那种 hack。
///
/// 桌面侧用 `pymobiledevice3 usbmux forward 19090 19090` 把手机端口
/// 映射到本机，USB 线就是传输层，不需要装任何额外的 App、不需要签名。
///
/// ## 开关
///
/// - debug 包：默认开
/// - release 包（iOS 的 IPA 就是 release）：必须显式
///   `--dart-define=DEBUG_BRIDGE=1`，否则这段代码整个不生效。
///
/// **正式发布版不要带这个 define**——它能让任何拿到数据线的人操作界面。
class DebugBridge {
  DebugBridge._();

  /// 开关取值。
  ///
  /// 用 String 而不是 `bool.fromEnvironment`：后者**只把 `"true"` 当真**，
  /// 传 `--dart-define=DEBUG_BRIDGE=1` 会得到 `false`（踩过）。
  static const String _flag = String.fromEnvironment('DEBUG_BRIDGE');

  /// **默认开**，只有显式写 `off / false / 0` 才关。
  ///
  /// 为什么不默认关：`--dart-define` 这条链路太容易静默失效 —— 失效的表现
  /// 是「CI 全绿、装到手机上端口才不通」，而每次验证要么重签一次 IPA，
  /// 要么白跑一轮三分钟的构建。默认开就没有这个失败模式。
  ///
  /// 这个仓库的 CI 只产出自签测试包，不进 App Store，所以默认开是安全的。
  /// 将来做正式发布，构建命令里加 `--dart-define=DEBUG_BRIDGE=off` 即可。
  static bool get enabled {
    final v = _flag.trim().toLowerCase();
    return v != 'off' && v != 'false' && v != '0';
  }
  static const int defaultPort = 19090;

  /// 监听范围开关（2026-12-08）：**默认只听本机回环**，显式才放开局域网。
  ///
  /// 为什么要改：原来 `bind(anyIPv4)` 让同一 Wi-Fi 下任何人都能读读类端点，
  /// `curl http://<手机IP>:19090/lic` 直接拿到设备码 + 激活码明文。
  /// 为什么不是把桥关掉：注入 / `/log` / `/state` / `/setsize` / `/player` /
  /// `/probe` 全挂在 [start] 里，而 release 包 `debugPrint` 不进 logcat、
  /// trace 环是唯一业务日志出口 —— 关桥等于把验收和排障一起关死。
  ///
  /// 取值：`on` / `true` / `1`（不区分大小写）= 恢复原来的 `0.0.0.0` 监听；
  /// 其余（含不传）= 只 bind `127.0.0.1`（并尽力再听一条 `::1`）。
  static const String _lanFlag = String.fromEnvironment('BRIDGE_LAN');

  static bool get lanOpen {
    final v = _lanFlag.trim().toLowerCase();
    return v == 'on' || v == 'true' || v == '1';
  }

  /// 危险端点（注入点击 / 注入文本 / 改源 / 直接激活）**只在 debug 构建**开放。
  ///
  /// 2026-11-26 自己踩的坑：release 包里 `/lic?set=<码>` 能直接激活，
  /// 任何人 adb 转发 19090 就白嫖了。所以读类端点（state/trace/player/probe）
  /// 照旧可用，写类一律 403，除非构建时给 `--dart-define=BRIDGE_CONTROL=on`。
  static const String _ctrlFlag = String.fromEnvironment('BRIDGE_CONTROL');
  static bool get controlAllowed =>
      kDebugMode || _ctrlFlag.trim().toLowerCase() == 'on';

  /// 逐请求判定「能不能走危险端点」。
  ///
  /// 2026-11-29：真机验收需要我自己注入点击/滑动（iOS 26 上
  /// `pymobiledevice3 universal-hid-service` 用不了，报
  /// 「Screen streaming needs iOS 27.0 or later」），而 release 包里
  /// 这些端点一律 403，等于只能等人的手指头。
  ///
  /// 这里补一条**回环例外**：`pymobiledevice3 usbmux forward 19090 19090`
  /// 转进来的请求，对端地址永远是 127.0.0.1/::1；局域网直连（`adb forward`
  /// 的 wifi 设备、同网段扫端口）仍然是 403。这样既拿到了自动化能力，
  /// 又没把 `/lic?set=` 之类的写端点摊到局域网上去。
  static bool _ctrlOk(HttpRequest req) {
    if (controlAllowed) return true;
    return _isLoopback(req);
  }

  /// 请求是不是从**本机**进来的。
  ///
  /// `adb forward tcp:19091 tcp:19090` 是 adbd **在手机本地**连
  /// `127.0.0.1:19090`，`pymobiledevice3 usbmux forward` 同理 —— 转进来的
  /// 对端地址永远是回环，所以 USB / usbmux 验收链不受监听范围影响。
  static bool _isLoopback(HttpRequest req) {
    final String ip = req.connectionInfo?.remoteAddress.address ?? '';
    return ip == '127.0.0.1' || ip == '::1' || ip == '::ffff:127.0.0.1';
  }

  /// 运行时标记：启动日志里会打出来，用来确认这个包确实带上了调试桥。
  ///
  /// 别指望在产物的二进制里 grep 它 —— Dart AOT 的字符串池不是明文，
  /// release 包里连 `/state`、`/swipe` 这些路径都搜不到（2026-11-02 实测，
  /// 一度误判成「没编进去」，白跑一轮构建）。只能看 syslog。
  static const String buildMarker = 'XPG_DEBUG_BRIDGE_ON_2026';

  /// 主监听（本机模式下是 `127.0.0.1`；`BRIDGE_LAN=on` 时是 `0.0.0.0`）。
  static HttpServer? _server;

  /// 额外的 IPv6 回环监听（尽力而为，只在本机模式下尝试）。
  static final List<HttpServer> _extraServers = <HttpServer>[];

  /// 逻辑尺寸注入（多尺寸适配真机验证）。
  ///
  /// `/setsize?w=375&h=667` 把整棵树的逻辑尺寸换成目标机型（SE=375x667、
  /// Pro Max=430x932、安卓常见=360x640/412x915），`/setsize?reset=1` 还原。
  /// main.dart 的 MaterialApp.builder 监听这个 notifier：把渲染树重排到注入
  /// 尺寸并左上对齐，让这一台真机等价于任意机型做布局验证。
  static final ValueNotifier<Size?> overrideLogical =
      ValueNotifier<Size?>(null);

  /// `/setsize?w=&h=&pt=&pb=` 里可选的**安全区模拟**（pt=顶部、pb=底部）。
  ///
  /// 默认 null = **保留真机安全区**，只改逻辑尺寸。
  /// 为什么必须默认保留：注入时把 `padding/viewPadding` 清零，底栏会跟着掉
  /// 34dp（2026-11-25 iOS 实测：注入态底栏 842.5 / 原生 808.5），量出来的
  /// 底栏数据全是假的。要模拟 SE（inset 0）这类差异，用 `&pt=20&pb=0` 显式给。
  static final ValueNotifier<EdgeInsets?> overridePad =
      ValueNotifier<EdgeInsets?>(null);

  /// 首页**当前这一屏**的画面带几何，由 `feed_page._buildItem` 在 build 时发布，
  /// `/band` 端点读它。
  ///
  /// 为什么需要：`/widgets` 只采集 `Text`，**画面带是个 Box，读不到矩形**。
  /// 2026-11-25 安卓 406.7×904 上只能靠像素反推带上下沿，而源片自带黑边，
  /// 「带」和「画面」分不开 —— 当时算出两种解释（间隙 38 或 65），两者都比
  /// 理论值低 8.6dp，钉不下来。有了这个端点，横屏带就是**读数**不是推断。
  ///
  /// `null` = 还没有横屏 item 进过屏（App 没进首页 / 全是竖屏片）。
  static Map<String, dynamic>? feedBand;

  /// 指针 id 从 1000 起，避开真实触摸用的 0~9，便于在日志里区分。
  static int _seq = 1000;

  /// `/perf` 的帧率换算基准：上一次采样时的解码事件数与时刻。
  static int _lastVdec = 0;
  static DateTime? _lastVdecAt;

  /// 事件时间戳必须单调递增，否则 velocity tracker 算不出甩动速度，
  /// 快速滑动会被识别成「慢拖」而不是「惯性滚动」。
  static Duration _clock = Duration.zero;


  /// 指针事件全局日志（诊断「点击无效、拖动有效」用）。
  ///
  /// 只记 down / up / cancel / signal：move 每秒几十条会把 `/trace` 冲掉。
  /// 每条都带 pointer id 和窗口坐标，判定口径：
  ///   · 有 down 无 up        ⇒ 系统层丢了 up（注入侧问题）
  ///   · down+up 都有但 onTap 不打 ⇒ 手势竞技场里 tap 被抢 / recognizer 被 dispose
  static bool _ptrTraceOn = false;
  static void _installPointerTrace() {
    if (_ptrTraceOn) return;
    _ptrTraceOn = true;
    GestureBinding.instance.pointerRouter.addGlobalRoute((PointerEvent e) {
      if (e is PointerMoveEvent) return;
      final name = switch (e) {
        PointerDownEvent() => 'down',
        PointerUpEvent() => 'up',
        PointerCancelEvent() => 'cancel',
        _ => e.runtimeType.toString(),
      };
      trace(
          'ptr',
          '$name #${e.pointer} ${e.position.dx.toStringAsFixed(1)},'
              '${e.position.dy.toStringAsFixed(1)} kind=${e.kind.name}');
    });
    trace('ptr.install', 'global route on');
  }

  /// 路由栈观察者（2026-12-10）。
  ///
  /// 起因：真机上详情页「点了没反应」，而同一时刻 `/texts` 与 `/gtree` 给的都是**剧场首页**
  /// 的内容 —— 怀疑详情页 route 早就被 pop 了、屏幕上只是没刷新的旧画面。
  /// `NavigatorState` 不暴露栈，只能自己挂一个 observer 记 push/pop/replace。
  static final RouteStackObserver routeStackObserver = RouteStackObserver();

  /// 路由栈观察者（溯源用）。
  static String _routeName(Route<dynamic> r) {
    final n = r.settings.name;
    return (n == null || n.isEmpty) ? r.runtimeType.toString() : n;
  }

  static Future<void> start({int port = defaultPort}) async {
    if (!enabled) {
      debugPrint('[bridge] 未启用（release 包需要 --dart-define=DEBUG_BRIDGE=1）');
      return;
    }
    if (_server != null) return;
    final lan = lanOpen;
    try {
      // 2026-12-08：默认只听回环。原来的 `anyIPv4` 让同 Wi-Fi 直接读 `/lic`。
      final bindAddr =
          lan ? InternetAddress.anyIPv4 : InternetAddress.loopbackIPv4;
      final s = await HttpServer.bind(bindAddr, port);
      _server = s;
      _perfInit();
      // 2026-12-10：真机上同一屏「拖动有效、点击无效」（搜索页 swipe 能滚 7→15 行，
      // 同坐标 input tap / touchscreen tap / 原地按 120ms 全部无反应）。
      // 要分清是系统层把 up 丢了，还是 Flutter 手势竞技场里 tap 被拖拽 recognizer 抢走，
      // 只能看指针事件本身。只在带 DEBUG_BRIDGE 的包里挂，正式包不加。
      _installPointerTrace();
      // 一次性探针（心跳 / 分段 / 帧拆项 / 图片管线全链路），见 telemetry/probe.dart
      Probe.init();
      debugPrint('[bridge] listening ${bindAddr.address}:$port lan=$lan  '
          'dpr=$_dpr  XPG_DEBUG_BRIDGE_ON_2026');
      s.listen(
        _guarded,
        onError: (Object e) => debugPrint('[bridge] stream error: $e'),
      );
      if (!lan) {
        // 再尽力听一条 IPv6 回环：有的系统 / 工具把 `localhost` 先解析成 ::1，
        // 只听 127.0.0.1 时它们会先吃一次 refused 再回落（adb 会回落，但没必要
        // 让验收链赌这个）。端口被别的进程占 / 没有 IPv6 栈时静默跳过。
        try {
          final s6 = await HttpServer.bind(InternetAddress.loopbackIPv6, port);
          _extraServers.add(s6);
          s6.listen(
            _guarded,
            onError: (Object e) => debugPrint('[bridge] v6 error: $e'),
          );
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('[bridge] 启动失败（端口 $port 被占？）: $e');
    }
  }

  static Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    for (final s in _extraServers) {
      await s.close(force: true);
    }
    _extraServers.clear();
  }

  // ── 视图参数 ────────────────────────────────────────────────────────────

  static ui.FlutterView get _view => PlatformDispatcher.instance.views.first;
  static double get _dpr => _view.devicePixelRatio;
  static int get _viewId => _view.viewId;

  /// 截图像素 → Flutter 逻辑像素。
  ///
  /// 截图（`dvt screenshot`）给的是物理像素，iPhone 上是逻辑尺寸的 3 倍
  /// （1206×2622 这类）。所有接口默认按截图像素收参，省得我每次手工除。
  static Offset _toLogical(double x, double y, {bool alreadyDp = false}) {
    final d = alreadyDp ? 1.0 : _dpr;
    return Offset(x / d, y / d);
  }

  static Duration _tick(int ms) {
    _clock += Duration(milliseconds: ms);
    return _clock;
  }

  // ── HTTP ───────────────────────────────────────────────────────────────

  /// T95（2026-12-11）：**硬超时外壳**，别让任何一条请求把连接吊死。
  ///
  /// 现场：黑屏那一轮 `curl -m 8 /player` 直接超时；`netstat` 上是
  /// `LISTEN` + 两条 `CLOSE_WAIT`、接收队列压着 89 字节 —— 端口在听、连接被
  /// accept、**一个字节都不回**。桥一哑，`/player` `/trace` `/errors` 全取不到，
  /// 排障链当场断掉（那一轮只能靠 logcat 猜）。
  ///
  /// 修法：处理器扔进 3 秒的 `timeout`，到点先用 500 回一条明确的
  /// `bridge timeout: <path>`（有响应就能继续排障），再吞掉迟到的结果。
  /// 注意不能只加在个别端点上：谁挂的现在就不知道，只能整体兜。
  static Future<void> _guarded(HttpRequest req) async {
    final String path = req.uri.path;
    final Stopwatch sw = Stopwatch()..start();
    final Future<void> work = _handle(req);
    try {
      await work.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      trace('bridge.timeout', 'path=$path wait=${sw.elapsedMilliseconds}ms');
      try {
        req.response.statusCode = HttpStatus.internalServerError;
        req.response.headers.contentType =
            ContentType('text', 'plain', charset: 'utf-8');
        req.response.write('bridge timeout: $path '
            '(${sw.elapsedMilliseconds}ms)\n');
        await req.response.close();
      } catch (_) {}
      // 迟到的写入/关闭会在这里冒出来，吞掉并留一条痕（别污染 zone 错误）。
      unawaited(work.then((_) {}, onError: (Object e) {
        trace('bridge.late', 'path=$path err=$e');
      }));
    } catch (e) {
      trace('bridge.err', 'path=$path err=$e');
      try {
        req.response.statusCode = HttpStatus.internalServerError;
        req.response.write('bridge error: $e\n');
        await req.response.close();
      } catch (_) {}
    }
  }

  static Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    res.headers.contentType =
        ContentType('text', 'plain', charset: 'utf-8');
    final q = req.uri.queryParameters;
    final path = req.uri.path;
    double num(String k, [double fallback = 0]) =>
        double.tryParse(q[k] ?? '') ?? fallback;
    final dp = q['unit'] == 'dp';

    try {
      // 2026-12-08：非回环来源一律拒绝 —— 读类端点（`/lic` `/state` `/log`
      // `/player` `/trace` `/jssign` …）原来**一个都不判**，同 Wi-Fi 的
      // `curl /lic` 就能读到设备码 + 激活码明文。
      // 第一道闸是 bind 只听回环；这里是第二道：万一哪天 bind 被改回 0.0.0.0，
      // 也不会重新摊到局域网上去。显式 `--dart-define=BRIDGE_LAN=on` 才放开。
      if (!lanOpen && !_isLoopback(req)) {
        res.statusCode = HttpStatus.forbidden;
        res.write('loopback only（本包未开 BRIDGE_LAN）\n');
        return;
      }
      switch (path) {
        case '/clip':
          // 2026-12-05：往系统剪贴板写一段文本。
          //
          // 真机验收唯一的痛点是**中文输入**：`adb shell input text` 只吃
          // ASCII（中文直接抛 KeyCharacterMap NPE），而输入法在 Flutter
          // TextField 上不给拼音候选。有了这条，验收时直接在搜索框长按 →
          // 粘贴就行，不用再折腾 IME。
          //
          // 用法：`/clip?text=<urlencoded>`，例如
          //   curl "http://127.0.0.1:19090/clip?text=%E5%85%B0%E9%A6%99%E5%A6%82%E6%95%85"
          final text = q['text'] ?? '';
          await Clipboard.setData(ClipboardData(text: text));
          res.write('clip ok len=${text.length}\n');
          break;

        case '/texts':
          // 2026-12-05：页面上所有可见文字 + 逻辑坐标（tab 分隔）。
          //
          // 验收时靠截图估坐标总点偏（踩过：切 tab 点偏一格），
          // 这里直接把 Flutter 元素树的读数打出来，精度 0.1dp。
          for (final t in _collectTexts()) {
            res.write('${t['t']}\t${t['x']}\t${t['y']}'
                '\t${t['w']}\t${t['h']}\n');
          }
          break;

        case '/search':
          // 2026-12-05：带关键词直接开搜索页（autoSearch=true）。
          //
          // 真机上中文输入这条路全堵死：`adb shell input text` 只吃 ASCII
          // （中文直接 NPE）、输入法在 Flutter TextField 上不给拼音候选、
          // 长按选择菜单也不弹。验收要搜中文关键词，只能靠这条。
          //
          // 用法：/search?kw=<urlencoded>
          final kw = (q['kw'] ?? '').trim();
          if (kw.isEmpty) {
            res.write('need kw\n');
            break;
          }
          final nav = _navigator();
          if (nav == null) {
            res.write('no navigator\n');
            break;
          }
          nav.push(PageRouteBuilder(
            pageBuilder: (_, __, ___) =>
                SearchPageV2(initialQuery: kw, autoSearch: true),
          ));
          res.write('search push kw=$kw\n');
          break;

        case '/starvepick':
          // O5b 验证：把「换档挑候选」的规则用合成数据在真机上跑一遍。
          // 规则在 `data/pan/starve_pick.dart`，页面调的是同一个函数。
          {
            const a = 'shareA';
            const b = 'shareB';
            final tv = <PickItem>[
              const PickItem(fid: 'a1', name: '01-4K.mkv', size: 2000, share: a, ep: 1),
              const PickItem(fid: 'a2', name: '01-1080p.mkv', size: 1000, share: a, ep: 1),
              const PickItem(fid: 'a3', name: '01-720p.mkv', size: 500, share: a, ep: 1),
              const PickItem(fid: 'a4', name: '02-1080p.mkv', size: 400, share: a, ep: 2),
              // 跨分享的更小同集文件：**不许**被选中（否则会换到别的片）
              const PickItem(fid: 'b1', name: '01-360p.mkv', size: 100, share: b, ep: 1),
            ];
            final tvCur = tv[0];
            final r1 = pickDowngrade(all: tv, cur: tvCur, isTv: true);
            final r2 = pickDowngrade(all: tv, cur: tv[3], isTv: true);
            final movie = <PickItem>[
              const PickItem(fid: 'm1', name: '4K原盘REMUX', size: 74240, share: a, ep: 0),
              const PickItem(fid: 'm2', name: '60帧', size: 19968, share: a, ep: 0),
              const PickItem(fid: 'm3', name: '4K高码', size: 10860, share: a, ep: 0),
            ];
            final r3 = pickDowngrade(all: movie, cur: movie[0], isTv: false);
            final ratio = <PickItem>[
              const PickItem(fid: 'r1', name: 'x1', size: 1000, share: a, ep: 1),
              const PickItem(fid: 'r2', name: 'x2', size: 850, share: a, ep: 1),
            ];
            final r4 = pickDowngrade(all: ratio, cur: ratio[0], isTv: true);
            res.write('case1 同分享同集选最大小档: ${r1?.name ?? 'null'} '
                '${r1?.name == '01-1080p.mkv' ? 'PASS' : 'FAIL'}\n');
            res.write('case2 只有跨分享更小: ${r2?.name ?? 'null'} '
                '${r2 == null ? 'PASS' : 'FAIL'}\n');
            res.write('case3 电影版本列表不自动换档: ${r3?.name ?? 'null'} '
                '${r3 == null ? 'PASS' : 'FAIL'}\n');
            res.write('case4 85% 不算换档: ${r4?.name ?? 'null'} '
                '${r4 == null ? 'PASS' : 'FAIL'}\n');
          }
          break;
        case '/panstall':
          // O4 验证用：让每次网盘回源静默停 N 毫秒，制造「TCP 活着但不出数据」。
          // 断 Wi-Fi 是 RST（走 pan.abort），验不到 8s 超时那条路径。
          final ms = int.tryParse(q['ms'] ?? '0') ?? 0;
          HgProxyServer.debugStallMs = ms;
          res.write('debugStallMs=${HgProxyServer.debugStallMs}\n');
          break;
        case '/panprev':
          // 2026-12-06 诊断：`/file/video/preview` 对同一个 fid 到底回什么。
          // 代码里 `videoPreview()` 一直没接进播放链路，先确认它给的是 302
          // 还是 200+m3u8；只回 host/path/键名，不回签名值。
          try {
            final fid = (q['fid'] ?? '').trim();
            if (fid.isEmpty) {
              res.write('need fid=\n');
              break;
            }
            final ck = await PanAccount.instance.cookie();
            if (ck.isEmpty) {
              res.write('cookie empty\n');
              break;
            }
            final url = await QuarkClient(ck).videoPreview(fid);
            if (url == null) {
              res.write('preview none\n');
            } else {
              final u = Uri.tryParse(url);
              final keys = (u?.queryParametersAll.keys.toList() ?? <String>[])
                ..sort();
              res.write('preview ok host=${u?.host} path=${u?.path} '
                  'ulen=${url.length} qkeys=${keys.join('|')}\n');
            }
            trace('tool.panprev', 'fid=$fid');
          } catch (e) {
            res.write('ERROR ${e.runtimeType}\n$e\n');
          }
          break;

        case '/panbench':
          // 2026-12-06（D10 前置）：同一条 CDN 直链上开 n 条并发 Range，
          // 看聚合吞吐是否随 n 线性上涨。只读——不写缓存、不动路由。
          // 判据：n=4 的 agg 明显大于 n=1 ⇒ 并行 Range 值得做；持平 ⇒ 不值得。
          try {
            final fid = (q['fid'] ?? '').trim();
            final n = int.tryParse(q['n'] ?? '1') ?? 1;
            final mb = int.tryParse(q['mb'] ?? '8') ?? 8;
            final seq = (q['seq'] ?? '0') == '1';
            final ck = await PanAccount.instance.cookie();
            if (fid.isEmpty || ck.isEmpty) {
              res.write('need fid= and login\n');
              break;
            }
            final link = await QuarkClient(ck).download(fid);
            final url = link.url;
            final hdr = <String, String>{
              'Cookie': ck,
              'Referer': 'https://pan.quark.cn/',
              'User-Agent': QuarkClient.ua,
            };
            const unit = 1024 * 1024;
            Future<String> one(int i) async {
              final off = i * mb * unit;
              final c = HttpClient()
                ..connectionTimeout = const Duration(seconds: 10);
              final sw = Stopwatch()..start();
              try {
                final rq = await c.getUrl(Uri.parse(url));
                rq.headers.set('Range', 'bytes=$off-${off + mb * unit - 1}');
                hdr.forEach(rq.headers.set);
                final rp = await rq.close();
                var got = 0;
                await for (final chunk in rp) {
                  got += chunk.length;
                }
                sw.stop();
                final mbps = got / unit / (sw.elapsedMilliseconds / 1000);
                return 'i=$i st=${rp.statusCode} bytes=$got '
                    'ms=${sw.elapsedMilliseconds} MBps=${mbps.toStringAsFixed(2)}';
              } catch (e) {
                return 'i=$i ERR ${e.runtimeType}';
              } finally {
                c.close(force: true);
              }
            }

            final swAll = Stopwatch()..start();
            final lines = <String>[];
            if (seq) {
              for (var i = 0; i < n; i++) {
                lines.add(await one(i));
              }
            } else {
              lines.addAll(await Future.wait(
                  <Future<String>>[for (var i = 0; i < n; i++) one(i)]));
            }
            swAll.stop();
            var totalBytes = 0;
            for (final l in lines) {
              final m = RegExp(r'bytes=(\d+)').firstMatch(l);
              if (m != null) totalBytes += int.parse(m.group(1)!);
            }
            final agg =
                totalBytes / unit / (swAll.elapsedMilliseconds / 1000);
            res.write('n=$n mb=$mb seq=$seq host=${Uri.parse(url).host}\n');
            for (final l in lines) {
              res.write('$l\n');
            }
            res.write('agg=${agg.toStringAsFixed(2)} MBps '
                'wall=${swAll.elapsedMilliseconds}ms\n');
            trace('tool.panbench', 'n=$n seq=$seq agg=${agg.toStringAsFixed(2)}');
          } catch (e) {
            res.write('ERROR ${e.runtimeType} $e\n');
          }
          break;

        case '/panopen':
          // 2026-12-06（D 轨量测工装）：给一个 fid 直接建播放路由并返回 id，
          // 不必经过「搜索 → 点卡片 → 点播放」三连（那条路在 #21 里会随机失效）。
          // 返回 `pan://<id>?q=<name>`，直接喂给 `/play?u=`。
          try {
            final fid = (q['fid'] ?? '').trim();
            if (fid.isEmpty) {
              res.write('need fid=\n');
              break;
            }
            final def = (q['q'] ?? '01.mp4');
            final pseudo = 'pan://$fid?q=$def';
            final url = await PanProxy.instance.publishFromPseudo(pseudo);
            trace('tool.panopen', 'fid=$fid id=${Uri.parse(url).host}');
            res.write('url=$url\n');
          } catch (e) {
            res.write('ERROR ${e.runtimeType} $e\n');
          }
          break;

        case '/bright':
          // 2026-12-09：读**应用级**亮度（`screen_brightness` 插件的
          // `application`，即播放器竖滑调的那一档）。
          //
          // 为什么要它：红线②要证「右半屏竖滑只改音量、左半屏竖滑只改亮度」，
          // 但应用级亮度**不落** `settings system screen_brightness`（那是系统档），
          // `dumpsys power` / `dumpsys window` 在本机（MIUI）都读不到
          // `screenBrightnessOverride`。三种外部读法实测全部拿不到数值，
          // 只能让 App 自己把插件的当前值吐出来。
          try {
            final v = await ScreenBrightness.instance.application;
            res.write('app=${(v * 100).toStringAsFixed(1)}\n');
          } catch (e) {
            res.write('ERROR ${e.runtimeType} $e\n');
          }
          break;

        case '/panplay':
          // 2026-12-09：把 `pan://<fid>?q=<name>` 直接推进**全屏播放页**（PlayerPage）。
          //
          // 为什么要它：红线②（网盘全屏「右滑只改音量 / 左横滑只改亮度」）与 A24
          // （全屏键热区）都必须真正进一次网盘全屏。目前收起态下走 UI 进不去，
          // 所以这条直接推路由。
          //
          // 详情页内联播放器上那颗 ⛶ **是我们自己的 Flutter 控件**
          // （video_player_view.dart:5971-5982，IconButton 44×44）。
          // 它点不动不是因为"不是 Flutter 画的"，而是因为它挂在一条
          // 5 秒自动收起的控制条里：chrome==false 时 `if (chrome) _buildBottomBar()`
          // 整条不建，⛶ 随之从树上消失，此时点同一坐标只命中画面手势层
          // 的 onTap（_toggleControls），所以 /trace 里只有 ui.bar show=true、
          // 没有 fs.btn.tap。
          //
          // 这条只推路由、不改任何播放语义（取流仍走
          // `PanProxy.publishFromPseudo`，与详情页全屏页同一条链）。
          //
          // 2026-12-10 修正（原结论"片源自带的广告画面图形"只对 A05 那次 4K 广告
          // 片头成立，被误推广了）。详见 docs/AUDIT-DJ-T18-内联播放器全屏入口-只读诊断-20261210.md
          //
          // 用法：`/panplay?fid=<fid>&q=01.mp4&title=xxx`
          if (!_ctrlOk(req)) {
            res.statusCode = HttpStatus.forbidden;
            res.write('control disabled in release build\n');
            break;
          }
          try {
            final fid = (q['fid'] ?? '').trim();
            if (fid.isEmpty) {
              res.write('need fid=\n');
              break;
            }
            final def = q['q'] ?? '01.mp4';
            // T133：调试桥也是播放入口。文件名认得出第 N 集就按集号过门禁。
            final epNo = episodeOfFile(def);
            final pseudo = 'pan://$fid?q=$def';
            final url = await PanProxy.instance.publishFromPseudo(pseudo);
            final nav3 = _navigator();
            if (nav3 == null) {
              res.write('no navigator\n');
              break;
            }
            nav3.push(MaterialPageRoute(
              builder: (_) => PlayerPage(
                // 2026-12-11（T91 · 首页黑卡 2 行 a）：这个 id 是**时间戳**，不是剧 id。
                //
                // 旧写法只给了 `DateTime.now().millisecondsSinceEpoch`（13 位），
                // 于是这条记录带着 13 位 id 进了 **hg 桶**（当前源是 hg）⇒ 冷启时
                // 首页续播链 `_applyResume` 把它当成红果记录、插到第一张卡；
                // `LocalSource.cardForSid('<13位>')` 又查不到目录卡 ⇒ 一屏纯黑没声音。
                //
                // 现在盖章：`histSrc: SourceStore.pan` 让 `HistoryStore` 按 src 分桶
                // 写盘（它 12-08 就有这个能力），首页只读 hg 桶，永远看不到这条。
                // id 保持时间戳不动 —— 它是一个「每条 /panplay 一条记录」的稳定唯一键，
                // 换成 0 会让所有网盘试播共用同一条历史。
                //
                // `hist=hg` 是**排障复现开关**：故意按旧行为写进 hg 桶，用来验证
                // 「19 位阈值 + 来源闸」两道关真的挡得住（T91 验收 7）。
                vodId: DateTime.now().millisecondsSinceEpoch,
                histSrc: (q['hist'] ?? '').trim() == 'hg'
                    ? SourceStore.hg
                    : SourceStore.pan,
                title: q['title'] ?? def,
                // T133：无集号（认不出）传 null；第 6 集起由 PlayerPage 弹激活页。
                epIndex: epNo == null ? 0 : epNo - 1,
                localUrl: url,
              ),
            ));
            trace('tool.panplay',
                'fid=$fid id=${Uri.parse(url).host} q=$def');
            res.write('panplay u=$url\n');
          } catch (e) {
            res.write('ERROR ${e.runtimeType} $e\n');
          }
          break;

        case '/dirtree':
          // 2026-12-07（D7）：用**假 transport** 跑真实的 `collectShareVideos`，
          // 验证「多目录分享被 stopAt=24 截断 / stopAt=0 才能收全」这个前提。
          // 不碰网络，可重复。
          //   dirs=5  每层 5 个目录    eps=10  每个目录 10 集  stop=24 首屏上限
          final dirs = int.tryParse(q['dirs'] ?? '5') ?? 5;
          final eps = int.tryParse(q['eps'] ?? '10') ?? 10;
          final stop = int.tryParse(q['stop'] ?? '24') ?? 24;
          final fake = _FakeQuark(dirs: dirs, eps: eps);
          final t1 = DateTime.now();
          final first = await collectShareVideos(
              fake, 'pwd', 'stoken', '0', stopAt: stop);
          final ms1 = DateTime.now().difference(t1).inMilliseconds;
          final t2 = DateTime.now();
          final full = await collectShareVideos(
              _FakeQuark(dirs: dirs, eps: eps), 'pwd', 'stoken', '0');
          final ms2 = DateTime.now().difference(t2).inMilliseconds;
          final line =
              'dirs=$dirs eps=$eps stopAt=$stop firstPaint=${first.length} ${ms1}ms '
              '| full=${full.length} ${ms2}ms calls=${full.length > 0 ? fake.calls : 0}';
          trace('tool.dirtree', line);
          res.write('$line\n');
          break;

        case '/favtoggle':
          // 2026-12-09（A26/A27）：测试专用 —— 直接切一条收藏，用来造
          // 「收藏区有卡片」的布局现场（A26 1.3 档量的就是这块），
          // 以及「加载失败 + 上次内容同时在屏」的现场（A27 剩下的那支）。
          final fid = int.tryParse(q['id'] ?? '');
          final fname = q['name'] ?? '';
          if (fid == null || fname.isEmpty) {
            res.write('need id & name\n');
            break;
          }
          final nowFaved = await FavStore.toggle(
            id: fid,
            name: fname,
            cover: q['cover'] ?? '',
            remark: q['remark'] ?? '',
          );
          res.write('id=$fid name="$fname" faved=$nowFaved '
              'n=${FavStore.cached.length}\n');
          break;

        case '/histsetcover':
          // 2026-12-07：测试专用 —— 把一条记录的封面改成指定 URL（用来造「已过期」的现场）。
          final nm = q['name'] ?? '';
          final cv = q['cover'] ?? '';
          final ok = await HistoryStore.forceCoverForTest(nm, cv);
          res.write('name="$nm" set=$ok cover="$cv"\n');
          break;

        case '/posteraudit':
          // 2026-12-07：巡检封面缓存里的签名到期时间；days=0 视为「全量强制重解析」。
          final days = int.tryParse(q['days'] ?? '7') ?? 7;
          final force = (q['force'] ?? '') == '1' || days == 0;
          final r = await PosterResolver.instance
              .audit(withinDays: days == 0 ? 7 : days, forceAll: force);
          res.write('checked=${r.$1} retried=${r.$2} fixed=${r.$3} force=$force\n');
          break;

        case '/histprobe':
          // 2026-12-07：探活 —— 对无签名链接发 HEAD/GET，非 200 就重解析。
          final pl = int.tryParse(q['limit'] ?? '12') ?? 12;
          final rp = await HistoryStore.refreshExpiredCovers(
              withinDays: 7, probeUnsigned: true, probeLimit: pl);
          res.write(
              'checked=${rp.$1} retried=${rp.$2} fixed=${rp.$3} probeLimit=$pl\n');
          break;

        case '/histrefresh':
          // 2026-12-07：按历史记录巡检过期封面；days=0 强制全量。
          final d2 = int.tryParse(q['days'] ?? '7') ?? 7;
          final f2 = (q['force'] ?? '') == '1' || d2 == 0;
          final r2 = await HistoryStore.refreshExpiredCovers(
              withinDays: d2 == 0 ? 7 : d2, forceAll: f2);
          res.write(
              'checked=${r2.$1} retried=${r2.$2} fixed=${r2.$3} force=$f2\n');
          break;

        case '/posterexp':
          // 2026-12-07：查一条缓存 / 记录封面的到期日。
          final t1 = q['t'] ?? '';
          final e1 = PosterResolver.instance.expiryFor(t1);
          res.write('t="$t1"\n');
          res.write('peek="${PosterResolver.instance.peek(t1)}"\n');
          res.write(e1 == 0
              ? 'expires=none\n'
              : 'expires=${DateTime.fromMillisecondsSinceEpoch(e1 * 1000).toIso8601String()}\n');
          break;

        case '/histrepair':
          // 2026-12-07：手动跑一遍数据层封面修补（启动时也会自跑一次）。
          final lim = int.tryParse(q['limit'] ?? '30') ?? 30;
          final n = await HistoryStore.repairMissingCovers(limit: lim);
          res.write('patched=$n\n');
          break;

        case '/histprune':
          // 2026-12-07：删掉指定片名的历史（压测假片名用）。
          final names = (q['names'] ?? '')
              .split(',')
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty)
              .toSet();
          final rm = await HistoryStore.removeByNames(names);
          res.write('names=${names.length} removed=$rm\n');
          break;

        case '/hist':
          // 2026-12-07（海报修复验证）：列出观看记录的 name/cover，看哪些是空封面。
          final hs = await HistoryStore.getAll();
          final lim = int.tryParse(q['n'] ?? '12') ?? 12;
          for (var i = 0; i < hs.length && i < lim; i++) {
            final h = hs[i];
            res.write('#$i name="${h.name}" cover="${h.cover}" id=${h.id} ep=${h.epIndex}\n');
          }
          res.write('total=${hs.length}\n');
          break;

        case '/poster':
          // 2026-12-07：单独验海报解析链（目录 → 搜索索引 → 豆瓣）。
          final title = q['t'] ?? '';
          final url = await PosterResolver.instance.resolve(title);
          trace('tool.poster', 't="$title" url=${url.isEmpty ? "MISS" : url}');
          res.write('t="$title"\n');
          res.write('peek="${PosterResolver.instance.peek(title)}"\n');
          res.write('resolve="${url}"\n');
          break;
        case '/merge':
          // 2026-12-07（D6）：用构造用例验证跨分享集号合并，不依赖网络。
          // spec=A:1-20,B:21-47   （每段 name:fid前缀:起-止[:大小倍数]）
          final spec = q['spec'] ?? 'A:1-20,B:21-47';
          final sources = <ShareFiles>[];
          for (final part in spec.split(',')) {
            final bits = part.split(':');
            if (bits.length != 2) continue;
            final shareId = bits[0];
            final range = bits[1].split('-');
            final a = int.tryParse(range.first) ?? 0;
            final b = int.tryParse(range.last) ?? a;
            final files = <QuarkEntry>[];
            for (var i = a; i <= b; i++) {
              files.add(QuarkEntry(
                fid: '$shareId-$i',
                name: '${shareId}_第${i}集.mp4',
                // 大小错开：让「大的赢」这条规则可观测
                size: 1000 + i,
                isDir: false,
              ));
            }
            sources.add(ShareFiles(shareId: shareId, files: files));
          }
          final merged = mergeEpisodes(sources);
          final summary = mergeSummary(merged, expectedEps: 0);
          trace('tool.merge', 'spec=$spec $summary');
          res.write('spec=$spec\n');
          res.write('$summary\n');
          res.write('sample='
              '${merged.take(3).map((e) => 'ep${e.no}@${e.shareId}').join(' ')} ... '
              '${merged.skip(merged.length - 2).map((e) => 'ep${e.no}@${e.shareId}').join(' ')}\n');
          break;

        case '/rank':
          // 2026-12-06（D11）：直接看档位排序结果，不依赖搜索源是否可用。
          // labels=4K,2K,1080P,720P,高清,标清
          final raw = (q['labels'] ?? '4K,2K,1080P,720P,高清,标清');
          final labels = raw
              .split(',')
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty)
              .toList();
          final sorted = sortLabelsByQuality(labels);
          res.write('cap=${LinkCapacity.mbps.toStringAsFixed(2)}Mbps '
              'allows4k=${LinkCapacity.allows4k}\n');
          res.write('order=${sorted.join(' > ')}\n');
          trace('tool.rank', 'allows4k=${LinkCapacity.allows4k} order=${sorted.join(",")}');
          break;

        case '/cap':
          // 2026-12-06（D11）：手工设置「链路容量」用于验证选档，0 = 清空。
          final v = double.tryParse(q['mbps'] ?? '') ?? -1;
          if (v < 0 || v > 1000) {
            res.write('need mbps=0..1000 (now=${LinkCapacity.mbps.toStringAsFixed(2)})\n');
            break;
          }
          LinkCapacity.setMbps(v);
          trace('tool.cap', 'mbps=${LinkCapacity.mbps.toStringAsFixed(2)} allows4k=${LinkCapacity.allows4k}');
          res.write('mbps=${LinkCapacity.mbps.toStringAsFixed(2)} '
              'allows4k=${LinkCapacity.allows4k}\n');
          break;

        case '/panslice':
          // 2026-12-06（D9）：上游分片长度运行时开关，1..32 MB。默认 8。
          final mb = int.tryParse(q['mb'] ?? '') ?? -1;
          if (mb < 1 || mb > 32) {
            res.write('need mb=1..32 (now=${HgProxyServer.sliceMb})\n');
            break;
          }
          HgProxyServer.sliceMb = mb;
          trace('tool.panslice', 'mb=$mb');
          res.write('sliceMb=${HgProxyServer.sliceMb}\n');
          break;

        case '/panprefetch':
          // 2026-12-06（D10）：运行时开关。1 = 关（默认，行为与改造前一致）。
          // 只在内存里改，重启 App 自动回到 1 —— 测完不需要手动复位。
          final n = int.tryParse(q['n'] ?? '') ?? -1;
          if (n < 1 || n > 8) {
            res.write('need n=1..8 (now=${HgProxyServer.prefetchN})\n');
            break;
          }
          HgProxyServer.prefetchN = n;
          trace('tool.panprefetch', 'n=$n');
          res.write('prefetchN=${HgProxyServer.prefetchN}\n');
          break;

        case '/pandl':
          // 2026-12-06：不靠沃TV 也能试出来的实验——把「取直链」这步换三种
          // 客户端身份各发一次，每次拿到 URL 就地打一枪 CDN，看哪条能 206。
          // 加一段 preview 原始回应，搞清 `preview none` 到底是 404 还是业务码。
          try {
            final fid = (q['fid'] ?? '').trim();
            final ck = await PanAccount.instance.cookie();
            if (fid.isEmpty || ck.isEmpty) {
              res.write('need fid= and login\n');
              break;
            }
            const ua = QuarkClient.ua;
            final hdrs = <String, String>{
              'Cookie': ck,
              'Referer': 'https://pan.quark.cn/',
              'Origin': 'https://pan.quark.cn',
              'User-Agent': ua,
              'Content-Type': 'application/json',
            };
            final variants = <List<String>>[
              <String>[
                'pc',
                'https://drive-pc.quark.cn/1/clouddrive/file/download?pr=ucpro&fr=pc'
              ],
              <String>[
                'pc+sys',
                'https://drive-pc.quark.cn/1/clouddrive/file/download'
                    '?pr=ucpro&fr=pc&sys=pc&ve=2'
              ],
              <String>[
                'android',
                'https://drive.quark.cn/1/clouddrive/file/download'
                    '?pr=ucpro&fr=android&pf=android&ve=2'
              ],
            ];
            final out = StringBuffer();
            for (final v in variants) {
              final c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
              try {
                final req = await c.postUrl(Uri.parse(v[1]));
                hdrs.forEach(req.headers.set);
                req.write(jsonEncode(<String, dynamic>{
                  'fids': <String>[fid]
                }));
                final r = await req.close().timeout(const Duration(seconds: 15));
                final body = await r.transform(utf8.decoder).join();
                String? url;
                try {
                  final j = jsonDecode(body);
                  var raw = j is Map ? (j['raw'] ?? j['data'] ?? j) : j;
                  if (raw is List && raw.isNotEmpty && raw.first is Map) {
                    url = '${(raw.first as Map)['download_url'] ?? ''}';
                  } else if (raw is Map && raw['download_url'] != null) {
                    url = '${raw['download_url']}';
                  }
                  if (url != null && url.isEmpty) url = null;
                } catch (_) {}
                out.write('${v[0]} api=${r.statusCode} '
                    'url=${url == null ? '-' : Uri.parse(url).host} ');
                if (url == null) {
                  out.writeln('body=${body.length > 160 ? body.substring(0, 160) : body}');
                  continue;
                }
                final c2 = HttpClient()
                  ..connectionTimeout = const Duration(seconds: 8);
                try {
                  final rq = await c2.getUrl(Uri.parse(url));
                  rq.followRedirects = false;
                  rq.headers.set('Cookie', ck);
                  rq.headers.set('Referer', 'https://pan.quark.cn/');
                  rq.headers.set('User-Agent', ua);
                  rq.headers.set('Range', 'bytes=0-1023');
                  final rp = await rq.close().timeout(const Duration(seconds: 15));
                  out.writeln('cdn=${rp.statusCode}');
                  try {
                    await rp.drain<void>().timeout(const Duration(seconds: 3));
                  } catch (_) {}
                } catch (e) {
                  out.writeln('cdn=ERR ${e.runtimeType}');
                } finally {
                  c2.close(force: true);
                }
              } catch (e) {
                out.writeln('${v[0]} ERR ${e.runtimeType}');
              } finally {
                c.close(force: true);
              }
            }
            // preview 原始回应：状态码 + body 前 200
            final c3 = HttpClient()..connectionTimeout = const Duration(seconds: 8);
            try {
              final rq = await c3.getUrl(Uri.parse(
                  'https://drive-pc.quark.cn/1/clouddrive/file/video/preview'
                  '?pr=ucpro&fr=pc&fid=$fid'));
              rq.followRedirects = false;
              hdrs.forEach(rq.headers.set);
              final rp = await rq.close().timeout(const Duration(seconds: 15));
              final b = await rp.transform(utf8.decoder).join();
              out.writeln('preview st=${rp.statusCode} loc=${rp.headers.value('location') ?? '-'}');
              out.writeln('preview body=${b.length > 200 ? b.substring(0, 200) : b}');
            } catch (e) {
              out.writeln('preview ERR ${e.runtimeType}');
            } finally {
              c3.close(force: true);
            }
            res.write(out.toString());
            trace('tool.pandl', 'fid=$fid');
          } catch (e) {
            res.write('ERROR ${e.runtimeType}\n$e\n');
          }
          break;

        case '/pantok':
          // 2026-12-09（41020「转存文件token校验异常」· 只读定因探针）：
          // 只打 `sharepage/token` 与 `sharepage/detail`，**绝不调 save/mkdir**，
          // 不往用户网盘写任何东西；输出只带票的长度 + 8 位哈希。
          //   /pantok?link=https://pan.quark.cn/s/xxxx&pwd=abcd
          //   /pantok?id=xxxx
          //   /pantok?kw=两京十五日&q=4K&n=3      ← 走网盘搜索再逐条探
          try {
            res.write(await PanTokenProbe.run(
              link: q['link'] ?? '',
              id: q['id'] ?? '',
              pwd: q['pwd'] ?? '',
              kw: q['kw'] ?? '',
              quality: q['q'] ?? '',
              n: int.tryParse(q['n'] ?? '3') ?? 3,
            ));
          } catch (e) {
            res.write('ERROR ${e.runtimeType}\n$e\n');
          }
          break;

        case '/panprobe':
          // 2026-12-06 诊断：把「夸克直链 412」拆成请求头矩阵。
          // 只读：不写文件、不改状态，可随时调用。
          // `&raw=1` 额外把**原文 URL**吐出来（不含 Cookie，只有有时效的签名参数），
          // 用来在 PC 侧用 curl 复核「是不是 Dart 的 Uri 归一化把签名改坏了」。
          try {
            final id = (q['id'] ?? '').trim();
            final out = await HgProxyServer.instance.probePanHeaders(id);
            final extra = (q['raw'] ?? '') == '1'
                ? 'raw=${HgProxyServer.instance.rawPanUrl(id)}\n'
                : '';
            res.write('$extra$out');
            trace('tool.panprobe', 'id=$id lines=${out.split('\n').length}');
          } catch (e) {
            res.write('ERROR ${e.runtimeType}\n$e\n');
          }
          break;

        case '/play':
          // 2026-12-06 测量工装（T-G1）：给播放器一条任意 URL，不经过页面点击。
          //
          // 为什么要它：D0 要把「解码」和「传输」解耦。网盘 4K 分享的存活率
          // 不可控（本轮实测多个分享 `code=41012 好友已取消了分享`），而
          // `hwdec-current` 只需要一段 10bit HEVC 喂给同一个 mpv 就能读出来。
          // 于是本机造 4K10bit/4K8bit/1080P 三段样本，走 adb reverse 起本机
          // HTTP，直接用这条推到播放页，读 `mpv.stats`。
          //
          // 开关：只有 `--dart-define=TOOL_PLAY=true` 的**测量包**带这条路由；
          // 正式包不带（返回 404，行为与改前一致）。
          if (!const bool.fromEnvironment('TOOL_PLAY')) {
            res.statusCode = HttpStatus.notFound;
            res.write('tool /play disabled (build without TOOL_PLAY)\n');
            break;
          }
          final pu = (q['u'] ?? '').trim();
          if (pu.isEmpty) {
            res.write('need u=\n');
            break;
          }
          final nav2 = _navigator();
          if (nav2 == null) {
            res.write('no navigator\n');
            break;
          }
          trace('tool.play',
              'title=${q['title'] ?? '-'} u=${pu.length > 140 ? pu.substring(0, 140) : pu}');
          nav2.push(MaterialPageRoute(
            builder: (_) => PlayerPage(
              vodId: DateTime.now().millisecondsSinceEpoch,
              title: q['title'] ?? 'tool',
              localUrl: pu,
            ),
          ));
          res.write('play push u=$pu\n');
          break;

        case '/state':
          res.write('ok\n');
          res.write('dpr=${_dpr.toStringAsFixed(3)}\n');
          res.write('logical=${_view.physicalSize.width / _dpr}'
              'x${_view.physicalSize.height / _dpr}\n');
          res.write('physical=${_view.physicalSize.width.toInt()}'
              'x${_view.physicalSize.height.toInt()}\n');
          final ov = overrideLogical.value;
          res.write('override=${ov == null ? 'none' : '${ov.width}x${ov.height}'}\n');
          res.write('enabled=$enabled\n');
          break;

        case '/band':
          // 首页当前这一屏的画面带几何（`feed_page` 发布，见 `feedBand`）。
          // 横屏卡的带上下沿从此是读数，不再是像素反推的两种解释。
          final fb = feedBand;
          if (fb == null) {
            res.write('null\n');
          } else {
            res.write('${jsonEncode(fb)}\n');
          }
          break;

        case '/dns':
          // 2026-11-26：直接看设备侧解析结果（iOS 上那个注册域名解析坏掉，
          // 但报错只说 Connection refused，看不到解析到了什么 IP）。
          // 用法：/dns?h=log5-applog-lf.fqnovel.com
          try {
            final h = q['h'] ?? 'log5-applog-lf.fqnovel.com';
            final v4 = await InternetAddress.lookup(h,
                type: InternetAddressType.IPv4);
            res.write('host=$h v4=${v4.map((a) => a.address).join(',')}\n');
            try {
              final v6 = await InternetAddress.lookup(h,
                  type: InternetAddressType.IPv6);
              res.write('v6=${v6.map((a) => a.address).join(',')}\n');
            } catch (e) {
              res.write('v6 err $e\n');
            }
          } catch (e) {
            res.write('lookup err $e\n');
          }
          break;

        case '/lic':
          // 本地激活授权（2026-11-26）：GET /lic 查状态，?set=<码> 直接激活。
          try {
            final bool write = (q['reset'] == '1') || ((q['set'] ?? '').isNotEmpty);
            if (write && !_ctrlOk(req)) {
              res.statusCode = HttpStatus.forbidden;
              res.write('control disabled in release build\n');
              break;
            }
            if (q['reset'] == '1') {
              await License.reset();
              res.write('reset ok\n');
            }
            final c = q['set'] ?? '';
            if (c.isNotEmpty) {
              final e = await License.activate(c);
              res.write(e == null
                  ? 'activate ok days=${License.days}\n'
                  : 'activate err: $e\n');
            }
            res.write('activated=${License.activated} dev=${License.deviceCode} '
                'days=${License.days} code=${License.code}\n');
          } catch (e) {
            res.write('lic err $e\n');
          }
          break;

        case '/reg':
          if (!_ctrlOk(req)) {
            res.statusCode = HttpStatus.forbidden;
            res.write('control disabled in release build\n');
            break;
          }
          // 2026-11-20：在**手机本地**注册一台红果匿名设备。
          // 目的：源站按出口 IP 风控，服务器那台 IP 注册出来的身份一律判空。
          // 这里用手机自己的网络注册，拿到身份后再决定「交给服务端取流」还是
          // 「本机取流」（后者要移植 hash_f13）。
          // 成功后落盘，供取流链路复用；同时原样吐出，方便 adb 抓走做实验。
          try {
            final dev = await HgReg.register();
            if (dev == null) {
              res.statusCode = HttpStatus.badGateway;
              res.write('reg failed: ${HgReg.lastError}\n');
            } else {
              final json = jsonEncode(dev.toJson());
              final prefs = await SharedPreferences.getInstance();
              await prefs.setString('hg_device', json);
              res.write('reg ok\n');
              res.write(json + '\n');
            }
          } catch (e) {
            res.statusCode = HttpStatus.internalServerError;
            res.write('reg error $e\n');
          }
          break;

        case '/v5play':
          // 用本机注册的身份、从本机网络取流（服务器那条路已被 IP 级风控判死）。
          final ep = q['ep'] ?? '';
          final prefs0 = await SharedPreferences.getInstance();
          final rawDev = prefs0.getString('hg_device');
          if (rawDev == null) {
            res.statusCode = HttpStatus.conflict;
            res.write('no device; GET /reg first\n');
            break;
          }
          final jd = jsonDecode(rawDev) as Map<String, dynamic>;
          final dev = HgDevice(
            deviceId: (jd['device_id'] ?? '').toString(),
            iid: (jd['iid'] ?? '').toString(),
            cdid: (jd['cdid'] ?? '').toString(),
          );
          final pr = await HgPlayClient.playback(dev, ep);
          res.write(jsonEncode(pr) + '\n');
          break;

        case '/hytest':
          // 黄果连通性直测：绕开 HySource 的封装，看真实状态码/耗时/异常。
          try {
            final host = q['u'] ?? 'https://h9k34.aqkmowihz.cc';
            final sw = Stopwatch()..start();
            final r = await http.get(Uri.parse('$host/api/home'),
                headers: <String, String>{
                  'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
                      'AppleWebKit/537.36 (KHTML, like Gecko) '
                      'Chrome/131.0.0.0 Safari/537.36',
                  'Referer': '$host/',
                }).timeout(const Duration(seconds: 15));
            res.write('http=${r.statusCode} len=${r.bodyBytes.length} '
                '${sw.elapsedMilliseconds}ms\n');
            final body =
                utf8.decode(r.bodyBytes, allowMalformed: true);
            res.write(body.length > 240 ? body.substring(0, 240) : body);
            res.write('\n');
          } catch (e) {
            res.statusCode = HttpStatus.badGateway;
            res.write('hytest ERR $e\n');
          }
          break;

        case '/source':
          if (!_ctrlOk(req)) {
            res.statusCode = HttpStatus.forbidden;
            res.write('control disabled in release build\n');
            break;
          }
          // 播放源读写（2026-11-26）：GET /source 查，GET /source?set=hy 切。
          // 加它是为了能远程精确验证「切源后各页是否自动刷新」——
          // 点 UI 那套坐标换算太容易落错地方（已经点歪进过几次详情页）。
          try {
            final to = (q['set'] ?? '').trim();
            if (to.isNotEmpty) {
              await SourceStore.set(to);
              res.writeln('set=' + to);
            }
            res.writeln('current=' + SourceStore.current);
            res.writeln('name=' + SourceStore.currentName);
          } catch (e) {
            res.statusCode = HttpStatus.internalServerError;
            res.writeln('source err ' + e.toString());
          }
          break;

        case '/testsw':
          // 2026-12-09：仅测试用两个开关的**运行期**开关口。
          //
          // 为什么要它：`ui_switches.kTestForce*` 原来是编译期常量，装好的包里
          // 打不开 —— 验「8 秒整体超时」和「失败提示胶囊」各要单独出一个包，
          // 上一包（sha256 `7b1651cb…`）两项因此都判「无法验证」。
          // 改成运行期可写后，同一个包两条都能验。
          //
          // 用法（GET）：
          //   /testsw                                      读当前值
          //   /testsw?blackhole=1                          开黑洞取流（地址用默认）
          //   /testsw?blackhole=1&url=https://10.255.255.1:81/hole   开黑洞并换地址
          //   /testsw?transferfail=1                       开强制转存失败
          //   /testsw?reset=1                              全部复位（= 默认关）
          // 取值：`1/on/true` = 开，`0/off/false` = 关，其余忽略（不改）。
          //
          // **不落盘**：只改内存变量，进程重启回到默认关。
          // **写类端点**：与 `/source` 同一道闸（`_ctrlOk`），非回环来源或
          // release 包未开 `BRIDGE_CONTROL` 时 403。监听范围本身没动。
          if (!_ctrlOk(req)) {
            res.statusCode = HttpStatus.forbidden;
            res.write('control disabled in release build\n');
            break;
          }
          bool? swFlag(String k) {
            final v = (q[k] ?? '').trim().toLowerCase();
            if (v == '1' || v == 'on' || v == 'true') return true;
            if (v == '0' || v == 'off' || v == 'false') return false;
            return null;
          }
          if (swFlag('reset') == true) resetTestSwitches();
          final bh = swFlag('blackhole');
          if (bh != null) debugTestForceStreamBlackhole = bh;
          final url = (q['url'] ?? '').trim();
          if (url.isNotEmpty) debugTestForceStreamBlackholeUrl = url;
          final tf = swFlag('transferfail');
          if (tf != null) debugTestForceTransferFail = tf;
          // 2026-12-09（A05 分因）：网盘「热池预热」运行期开关。
          // `/testsw?panpool=1` 强开、`=0` 关回常量默认；默认 false 与现网等价。
          final pp = swFlag('panpool');
          if (pp != null) debugForcePanPoolWarm = pp;
          // 2026-12-09（批C）：mpv demuxer-lavf-probesize 覆盖，`/testsw?probesize=65536`
          final int? ps = int.tryParse(q['probesize'] ?? '');
          if (ps != null && ps > 0) debugProbeSizeOverride = ps;
          if (q['probesize'] == '0') debugProbeSizeOverride = null;
          // 2026-12-09（批C）：hwdec 模式覆盖，`/testsw?hwdec=mediacodec|auto-copy-safe|no`
          final String? hw = q['hwdec'];
          if (hw != null && hw.isNotEmpty) {
            debugHwdecOverride = (hw == 'default' || hw == '0') ? null : hw;
          }
          res.writeln('blackhole=$debugTestForceStreamBlackhole');
          res.writeln('blackhole_url=$debugTestForceStreamBlackholeUrl');
          res.writeln('transferfail=$debugTestForceTransferFail');
          res.writeln('probesize=${debugProbeSizeOverride ?? '-'}');
          res.writeln('hwdec=${debugHwdecOverride ?? '-'}');
          // 2026-12-09（A27）：强制收藏加载失败，验「失败时界面有提示」
          final fv = swFlag('favfail');
          if (fv != null) debugForceFavLoadFail = fv;
          res.writeln('favfail=$debugForceFavLoadFail');
          // 2026-12-09（A11/A16/A43）：强制所有搜索源失败
          final sf = swFlag('searchfail');
          if (sf != null) debugForceSearchAllFail = sf;
          res.writeln('searchfail=$debugForceSearchAllFail');
          // 2026-12-09（A06）：只让前 N 次转存失败，造「首条被拒、后条成功」样本
          final int? fo = int.tryParse(q['failonce'] ?? '');
          if (fo != null && fo >= 0) debugFailTransfersOnce = fo;
          res.writeln('failonce=$debugFailTransfersOnce');
          res.writeln('panpool=${panPoolWarm}'
              ' (const=${kPanPoolWarmEnabled ? 1 : 0} '
              'force=${debugForcePanPoolWarm ? 1 : 0})');
          break;

        case '/jssign':
          // QuickJS 跑 thl-sign（THLRedGuo 便携签名器）-> 新接口 video_model。
          // 目的：验证「取流不需要自有服务器」是否成立。
          // 与 /v5play 的区别：那条走旧接口 + 自研签名（上游已不认）。
          try {
            final ep = q['ep'] ?? '';
            if (ep.isEmpty) {
              res.statusCode = HttpStatus.badRequest;
              res.write('need ep\n');
              break;
            }
            if (!await JsSigner.warmup()) {
              res.statusCode = HttpStatus.internalServerError;
              res.write('warmup failed: ${JsSigner.lastError}\n');
              break;
            }
            final prefs0 = await SharedPreferences.getInstance();
            final rawDev = prefs0.getString('hg_device');
            if (rawDev == null) {
              res.statusCode = HttpStatus.conflict;
              res.write('no device; GET /reg first\n');
              break;
            }
            final jd = jsonDecode(rawDev) as Map<String, dynamic>;
            final deviceId = (jd['device_id'] ?? '').toString();
            final iid = (jd['iid'] ?? '').toString();
            final cdid = (jd['cdid'] ?? '').toString();

            const base =
                'https://reading.snssdk.com/novel/player/video_model/v1/';
            final now = DateTime.now().millisecondsSinceEpoch;
            final values = <String, dynamic>{
              'ac': 'wifi',
              'channel': 'update_64',
              'aid': '8662',
              'app_name': 'novelread',
              'version_code': '73932',
              'version_name': '7.3.9.32',
              'device_platform': 'android',
              'os': 'android',
              'ssmix': 'a',
              'device_type': '25053RT47C',
              'device_brand': 'Redmi',
              'language': 'zh',
              'os_api': '36',
              'os_version': '16',
              'manifest_version_code': '73932',
              'resolution': '1280*2772',
              'dpi': '520',
              'update_version_code': '73932',
              'host_abi': 'arm64-v8a',
              'dragon_device_type': 'phone',
              'pv_player': '73932',
              'compliance_status': '0',
              'need_personal_recommend': '1',
              'player_so_load': '1',
              'is_android_pad_screen': '0',
              'iid': iid,
              'cdid': cdid,
              'device_id': deviceId,
              'ts': (now ~/ 1000).toString(),
            };
            final bodyJson = jsonEncode({
              'video_id': ep,
              'content_type': 1,
              'biz_param': {
                'detail_page_version': 0,
                // 2026-12-02 BVC2 对照实验：档位可由 ?level=N 覆盖，**默认仍是 3**，
                // 生产行为一个字没变。3 → 上游全给 bytevc2；4 / 1 → 全给 bytevc1(HEVC)。
                'device_level': int.tryParse(q['level'] ?? '') ?? 3,
                'disable_digg_stat': false,
                'need_all_video_definition': true,
                'need_mp4_align': false,
                'use_os_player': false,
                'use_server_dns': false,
                'video_platform': 1024,
              },
            });
            final body = utf8.encode(bodyJson);

            final t0 = DateTime.now();
            final signed = JsSigner.signPlaybackV5(
              base: base,
              values: values,
              body: body,
              nowMs: now,
            );
            if (signed == null) {
              res.statusCode = HttpStatus.internalServerError;
              res.write('sign null\n');
              break;
            }
            // 2026-12-02：多打一行 host+path —— 判断片源是 `.mp4` 还是 `.m3u8`。
            // 这决定 CENC 解密走哪条路：
            //   mp4  → avformat 的 `decryption_key`
            //   m3u8 → HLS 自己的 AES-128（`hls_key` 那一套），完全不同
            // 只打 scheme/host/path，**不打 query**（里面是签名和时效令牌）。
            final String fullUrl = signed['url'] as String;
            String brief;
            try {
              final pu = Uri.parse(fullUrl);
              brief = '${pu.scheme}://${pu.host}${pu.path}';
            } catch (_) {
              brief = fullUrl.length > 80 ? fullUrl.substring(0, 80) : fullUrl;
            }
            res.write('sign=${DateTime.now().difference(t0).inMilliseconds}ms '
                'urlLen=${fullUrl.length}\nuri=$brief\n');

            final headers = <String, String>{
              'User-Agent': 'com.phoenix.read/71332 (Linux; U; Android 16; '
                  'zh_CN; 25053RT47C; Build/BP2A.250605.031.A3; '
                  'Cronet/TTNetVersion:04657795 2026-01-23 '
                  'QuicVersion:c67e9834 2025-09-08)',
              'Accept': 'application/json; charset=utf-8,application/x-protobuf',
              'Content-Type': 'application/json; charset=UTF-8',
              'x-xs-from-web': '0',
              'x-ss-req-ticket': '$now',
              'x-tt-request-tag': 't=0;n=0',
              'sdk-version': '2',
              'passport-sdk-version': '50561',
              'x-vc-bdturing-sdk-version': '3.7.2.cn',
              'x-ss-stub':
                  hgcrypto.md5.convert(body).toString().toUpperCase(),
              'x-tt-dt': '',
            };
            for (final e in (signed['headers'] as Map).entries) {
              headers[e.key.toString()] = e.value.toString();
            }

            final client = HttpClient()
              ..connectionTimeout = const Duration(seconds: 20);
            final uri = Uri.parse(signed['url'] as String);
            final req2 = await client.openUrl('POST', uri);
            headers.forEach(req2.headers.set);
            req2.add(body);
            final resp2 = await req2.close();
            final raw = await resp2.fold<List<int>>(
                <int>[], (a, b) => a..addAll(b));
            client.close(force: true);

            res.write('http=${resp2.statusCode} bytes=${raw.length}\n');
            if (raw.isEmpty) {
              res.write('EMPTY\n');
              break;
            }
            final j =
                jsonDecode(utf8.decode(raw, allowMalformed: true)) as Map;
            res.write('code=${j['code']}\n');
            final dataMap = j['data'] is Map ? j['data'] as Map : null;
            final modelRaw = dataMap == null ? null : dataMap['video_model'];
            if (modelRaw == null) {
              res.write('no model\n');
              break;
            }
            final model = jsonDecode(modelRaw.toString()) as Map;
            res.write('duration=${model['video_duration']}\n');
            final list = (model['video_list'] as List?) ?? const [];
            res.write('gears=${list.length}\n');
            for (final g in list) {
              final gm = g as Map;
              final m = (gm['video_meta'] as Map?) ?? const {};
              final ei = (gm['encrypt_info'] as Map?) ?? const {};
              final spade = (ei['spade_a'] ?? '').toString();
              res.write('  ${m['definition']} ${m['codec_type']} '
                  '${m['bitrate']}b size=${m['size']} '
                  'spade=${spade.length > 10 ? spade.substring(0, 10) : spade}\n');
            }
          } catch (e) {
            res.statusCode = HttpStatus.internalServerError;
            res.write('jssign err $e\n');
          }
          break;

        case '/reg_state':
          final prefs = await SharedPreferences.getInstance();
          res.write(prefs.getString('hg_device') ?? 'none');
          res.write('\n');
          break;

        case '/trace':
          // 2026-11-07：只读吐出 `trace()` 环形缓冲（最近 400 条）。
          //
          // 为什么需要：`trace()` 在 release 下只进内存、不落 logcat，
          // 装到用户手机上就是黑盒。预取命中/失败这类「只在真机才暴露」的
          // 路径，没有出口就只能靠猜。只读、不含任何凭据。
          final n = int.tryParse(q['n'] ?? '') ?? 80;
          final lines = recentTrace;
          final from = lines.length > n ? lines.length - n : 0;
          final sb = StringBuffer();
          sb.writeln('total=${lines.length}');
          for (var i = from; i < lines.length; i++) {
            sb.writeln(lines[i]);
          }
          res.write(sb.toString());
          break;

        case '/tap':
          if (!_ctrlOk(req)) {
            res.statusCode = HttpStatus.forbidden;
            res.write('control disabled in release build\n');
            break;
          }
          final p = _toLogical(num('x'), num('y'), alreadyDp: dp);
          _tap(p);
          res.write('tap ${p.dx.toStringAsFixed(1)},'
              '${p.dy.toStringAsFixed(1)}\n');
          break;

        case '/long':
          final p = _toLogical(num('x'), num('y'), alreadyDp: dp);
          final ms = num('ms', 700).toInt();
          await _press(p, ms);
          res.write('long ${p.dx.toStringAsFixed(1)},'
              '${p.dy.toStringAsFixed(1)} ${ms}ms\n');
          break;

        case '/swipe':
          if (!_ctrlOk(req)) {
            res.statusCode = HttpStatus.forbidden;
            res.write('control disabled in release build\n');
            break;
          }
          final a = _toLogical(num('x1'), num('y1'), alreadyDp: dp);
          final b = _toLogical(num('x2'), num('y2'), alreadyDp: dp);
          final ms = num('ms', 300).toInt();
          final steps = num('steps', 12).toInt();
          await _swipe(a, b, ms, steps);
          res.write('swipe ${a.dx.toInt()},${a.dy.toInt()} -> '
              '${b.dx.toInt()},${b.dy.toInt()} ${ms}ms/$steps\n');
          break;

        case '/mpv':
          // libmpv 自己的日志（warn 以上）。播放卡住时先看这个。
          final n2 = int.tryParse(q['n'] ?? '') ?? 80;
          final ml = PlaybackSession.recentMpvLog;
          if (ml.isEmpty) {
            res.write('(empty)\n');
            break;
          }
          final from2 = ml.length > n2 ? ml.length - n2 : 0;
          for (var i = from2; i < ml.length; i++) {
            res.write('${ml[i]}\n');
          }
          break;

        case '/seek':
          // 精确定位播放位置。复现「4 秒/7 秒卡住」时直接 seek 到那一秒，
          // 不用手动拖进度条（拖的落点本来也不准）。
          final ps = PlaybackSession.current;
          final ms = int.tryParse(q['ms'] ?? '');
          if (ps == null || ms == null) {
            res.statusCode = HttpStatus.badRequest;
            res.write('need ms=\n');
            break;
          }
          await ps.seek(Duration(milliseconds: ms));
          res.write('seek $ms\n');
          break;

        case '/warmpark':
          // T131 实验工装：把一条地址暖进待机槽并**挂住** holdMs（默认 90 秒），
          // 用来复验「冻结态停放很久再扶正」会不会卡。
          // 为什么需要：首页推荐流里待机在 ready 后 1.2 秒就被 swap 用掉，
          // 「停放 90 秒」的自然场景不存在（见 docs/RESULTS/djshort-T131.md §5.4）。
          // 用法：/warmpark?u=hg://<sid>/<ep>?q=1080P&ms=90000
          //   u 省略 ⇒ 用当前活跃地址（只用来读打点，切不过去，谨慎）
          // 注意：本请求会**阻塞 holdMs**，前端要能等；超时按 20 秒判未就绪。
          final wp = PlaybackSession.current;
          final String wpu = (q['u'] ?? '').trim();
          final int wpms =
              int.tryParse(q['ms'] ?? '') ?? 90000;
          if (wp == null) {
            res.statusCode = HttpStatus.notFound;
            res.write('no-session\n');
            break;
          }
          if (wpu.isEmpty) {
            res.statusCode = HttpStatus.badRequest;
            res.write('need u=\n');
            break;
          }
          trace('tool.warmpark',
              'ms=$wpms u=${wpu.length > 60 ? wpu.substring(0, 60) : wpu}');
          // 桥自己的单请求超时只有 3 秒（实测回 `bridge timeout: /warmpark (3001ms)`），
          // 所以**不能 await**：丢到后台跑，立刻回一句，挂满之后看 trace
          // `warmpark.ready` / `warmpark.held` 两条打点。
          final int wpHold = wpms.clamp(1000, 300000);
          unawaited(() async {
            try {
              final String out = await wp.warmParkProbe(wpu, wpHold);
              trace('warmpark.done', out);
            } catch (e) {
              trace('warmpark.err', '$e');
            }
          }());
          res.write('parking ms=$wpHold (async; watch warmpark.ready/held)\n');
          break;

        case '/playpause':
          final pp = PlaybackSession.current;
          if (pp == null) {
            res.statusCode = HttpStatus.notFound;
            res.write('no-session\n');
            break;
          }
          final was = pp.playing;
          pp.playOrPause();
          res.write('was-playing=$was now=${!was}\n');
          break;

        case '/volume':
          // 系统音量 + 播放器音量。/volume?set=50 可直接设定（0~100）。
          final set = q['set'];
          if (set != null) {
            final v = double.tryParse(set);
            if (v != null) {
              await FlutterVolumeController.setVolume(
                  (v / 100).clamp(0.0, 1.0));
            }
          }
          final sys = await FlutterVolumeController.getVolume();
          final ps = PlaybackSession.current;
          res.write('system=${sys == null ? '-' : (sys * 100).toStringAsFixed(0)}\n');
          res.write('player=${ps == null ? '-' : ps.volume.toStringAsFixed(1)}\n');
          break;

        case '/player':
          // 播放器实时状态。测「4s/7s 卡住」「全屏切换」时必须能看到
          // 位置、缓冲、视频尺寸 —— 光看画面判断不了是解码停还是网络停。
          final s = PlaybackSession.current;
          if (s == null) {
            res.statusCode = HttpStatus.notFound;
            res.write('no-session\n');
            break;
          }
          res.write('url=${s.url}\n');
          res.write('playing=${s.playing} buffering=${s.buffering} '
              'stalled=${s.isStalled} disposed=${s.disposed}\n');
          res.write('pos=${s.position.inMilliseconds} '
              'dur=${s.duration.inMilliseconds}\n');
          final vs = s.videoSize;
          res.write('video=${vs == null ? '-' : '${vs.width.toInt()}x${vs.height.toInt()}'}\n');
          res.write('volume=${s.volume.toStringAsFixed(1)}\n');
          // P0-3：错误态的对外可观测信号。errorText 就是用户屏幕上那行字，
          // errorOut 是遮罩开关 —— 两者都为空才算「真的在正常播」。
          res.write('errOut=${s.errorOut.value} '
              'firstFrame=${s.firstFrame} '
              'error=${s.error ?? '-'}\n');
          res.write('errorText=${s.errorText ?? '-'}\n');
          break;

        case '/log':
          // 最近的 trace 打点（release 也有，见 trace.dart）
          final n = int.tryParse(q['n'] ?? '') ?? 60;
          final list = recentTrace;
          if (list.isEmpty) {
            res.write('(empty)\n');
            break;
          }
          final from = list.length > n ? list.length - n : 0;
          for (var i = from; i < list.length; i++) {
            res.write('${list[i]}\n');
          }
          break;

        case '/diag':
          // 播放自诊断汇总：plays / degrades / 原因分布 / 首帧 p50,p90。
          // 真机复现卡顿时先打这个，比翻 512KB 的 jsonl 快。
          res.write('${jsonEncode(PlaybackDiag.I.summary())}\n');
          break;

        case '/back':
          final nav = _navigator();
          if (nav == null) {
            res.statusCode = HttpStatus.conflict;
            res.write('no navigator\n');
          } else if (!nav.canPop()) {
            res.statusCode = HttpStatus.conflict;
            res.write('at root\n');
          } else {
            nav.pop();
            res.write('popped\n');
          }
          break;

        case '/rotate':
          // 强制屏幕方向。测「全屏切竖屏卡不卡」时用，免得每次手工转手机。
          final o = (q['o'] ?? 'auto').toLowerCase();
          if (o == 'landscape') {
            await SystemChrome.setPreferredOrientations(const [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]);
          } else if (o == 'portrait') {
            await SystemChrome.setPreferredOrientations(const [
              DeviceOrientation.portraitUp,
            ]);
          } else {
            await SystemChrome.setPreferredOrientations(const []);
          }
          res.write('rotate $o\n');
          break;

        case '/perf':
          // 帧耗时统计。卡顿是「体感」词，得先有数字。
          final f = List<int>.from(_frames);
          if (f.isEmpty) {
            res.write('no frames yet\n');
            break;
          }
          final sorted = List<int>.from(f)..sort();
          int pct(double p) => sorted[((sorted.length - 1) * p).round()];
          res.write('frames=${sorted.length} p50=${pct(0.5)}ms '
              'p95=${pct(0.95)}ms max=${sorted.last}ms\n');
          res.write('last20='
              '${f.length > 20 ? f.sublist(f.length - 20) : f}\n');
          // 拆项版摘要：build / raster / vsync 分开统计，才能区分
          //   ① Dart 建树慢（build95 大）
          //   ② 光栅慢（raster95 大）
          //   ③ 主线程在帧之间被别的东西占着（vsync95 大、totalSpan 不大）
          res.write('${Probe.perfLine()}\n');
          // 2026-12-03：内核侧事件计数（只有 MDK 有）。
          // 掉帧排查：Flutter 的 p95 只能证明 UI 线程不卡，视频解码这一层
          // 原来没有任何指标。`decoder.video` 如果 ≈ 每秒 25~30 次，说明它
          // 是「一帧一次」，直接当帧率用；如果只有几次，说明是解码器初始化。
          final Map<String, int>? ev = PlaybackSession.current?.backendEventStats;
          if (ev != null && ev.isNotEmpty) {
            final int v = ev['decoder.video'] ?? 0;
            final DateTime now = DateTime.now();
            double? fps;
            if (_lastVdecAt != null) {
              final int ms = now.difference(_lastVdecAt!).inMilliseconds;
              if (ms > 0) fps = (v - _lastVdec) * 1000 / ms;
            }
            _lastVdec = v;
            _lastVdecAt = now;
            final String cats = ev.entries
                .map((MapEntry<String, int> e) => '${e.key}:${e.value}')
                .join(',');
            res.write('vdec=$v'
                '${fps == null ? '' : ' fps=${fps.toStringAsFixed(1)}'}'
                ' cats=$cats\n');
          }
          break;

        case '/timing':
          // 第十轮的一次性探针总出口：心跳缺口 / 慢帧 / 分段计时 /
          // 图片管线全链路 / 事件标记 + 原生主线程停顿与栈采样。
          try {
            res.write(await probeReport());
            res.write('\n');
          } catch (e) {
            res.write('timing error: $e\n');
          }
          break;

        case '/arm':
          // 在可疑动作前后开原生采样窗：/arm?ms=5000&why=enter
          try {
            final ms = int.tryParse(q['ms'] ?? '') ?? 4000;
            await Probe.arm(q['why'] ?? 'manual', ms: ms);
            res.write('armed ${ms}ms why=${q['why'] ?? 'manual'}\n');
          } catch (e) {
            res.write('arm error: $e\n');
          }
          break;

        case '/clear':
          try {
            await Probe.clear();
            res.write('probe cleared\n');
          } catch (e) {
            res.write('clear error: $e\n');
          }
          break;

        case '/stalls':
          // 播到一半卡住的现场快照（PlaybackSession._recordMidStall 落的盘）。
          // 用户不用复现、不用盯着屏幕，卡过就有记录。
          try {
            final dir = await getApplicationSupportDirectory();
            final file = File('${dir.path}/stall.log');
            if (!await file.exists()) {
              res.write('(no stall.log — 还没卡过)\n');
              break;
            }
            final txt = await file.readAsString();
            res.write(txt.length > 8000 ? txt.substring(0, 8000) : txt);
          } catch (e) {
            res.write('read error: $e\n');
          }
          break;

        case '/errors':
          try {
            final dir = await getApplicationSupportDirectory();
            final file = File('${dir.path}/crash.log');
            if (!await file.exists()) {
              res.write('(no crash.log)\n');
              break;
            }
            final txt = await file.readAsString();
            res.write(txt.length > 4000 ? txt.substring(0, 4000) : txt);
          } catch (e) {
            res.write('read error: $e\n');
          }
          break;

        case '/probe':
          // 让 App 自己发一次 GET，把「到底卡在哪层」原样吐回来。
          // 界面上只有一句友好文案（SocketException 被映射成「连不上服务器」），
          // 真正的 errno / 证书错误全被吃掉了。排查网络问题时必须看到原文。
          // 不再内置任何自有域名（2026-11-26）：必须显式 ?u= 传目标。
          final u = q['u'] ?? '';
          if (u.isEmpty) {
            res.write('missing ?u=<url>');
            break;
          }
          try {
            final sw = Stopwatch()..start();
            final client = HttpClient();
            final req = await client.getUrl(Uri.parse(u));
            final r = await req.close();
            final body = await r.transform(utf8.decoder).join();
            sw.stop();
            res.write('status=${r.statusCode} '
                'time=${sw.elapsedMilliseconds}ms len=${body.length}\n');
            res.write(body.length > 400 ? body.substring(0, 400) : body);
            client.close(force: true);
          } catch (e) {
            res.write('ERROR ${e.runtimeType}\n$e\n');
          }
          break;

        case '/text':
          if (!_ctrlOk(req)) {
            res.statusCode = HttpStatus.forbidden;
            res.write('control disabled in release build\n');
            break;
          }
          // 往当前获得焦点的输入框写整段文字（先 /tap 输入框让它聚焦）。
          final s = q['s'] ?? '';
          final ok = _setText(s);
          // 先定状态码再写 body：HttpResponse 一旦写出去了就锁头，
          // 之后再改 statusCode 会抛 `Bad state: Header already sent`。
          if (!ok) res.statusCode = HttpStatus.conflict;
          res.write(ok ? 'text ok len=${s.length}\n' : 'no focused input\n');
          break;

        case '/widgets':
          // 当前页面所有可见文字 + 它们的屏幕位置（逻辑坐标）。
          res.headers.contentType =
              ContentType('application', 'json', charset: 'utf-8');
          res.write(jsonEncode(_collectTexts()));
          break;

        case '/routes':
          // 2026-12-10：Navigator 栈现状。判「详情页点不动」是不是因为页早被 pop 了。
          res.headers.contentType =
              ContentType('text', 'plain', charset: 'utf-8');
          final st = routeStackObserver.stack;
          final rb = StringBuffer('depth=${st.length}\n');
          for (var i = 0; i < st.length; i++) {
            final r = st[i];
            final n = r.settings.name;
            rb.writeln('$i ${(n == null || n.isEmpty) ? r.runtimeType : n} '
                'type=${r.runtimeType} current=${r.isCurrent} '
                'active=${r.isActive}');
          }
          res.write(rb.toString());
          break;

        case '/scroll':
          // 2026-12-10：每个 Scrollable 的可视状态 + 当前动画活动。
          // 起因：详情页/搜索页「拖动能滚、点击无反应」，而 `Scrollable` 会用
          // `IgnorePointer(ignoring: _shouldIgnorePointer)`（scrollable.dart:1036）
          // 罩住整片内容，值来自 `activity.shouldIgnorePointer`（scroll_position.dart:343）。
          // 只要活动停在惯性/驱动/保持态，整片点击就被吞 —— 这条端点用来验证它。
          res.headers.contentType =
              ContentType('text', 'plain', charset: 'utf-8');
          final sb = StringBuffer();
          void visitScroll(Element e) {
            if (e is StatefulElement && e.state is ScrollableState) {
              final st = e.state as ScrollableState;
              final p = st.position;
              final ro = e.renderObject;
              final off = ro is RenderBox && ro.attached
                  ? ro.localToGlobal(Offset.zero)
                  : Offset.zero;
              sb.writeln('scroll axis=${st.widget.axis.name} '
                  'at=${off.dx.toStringAsFixed(1)},${off.dy.toStringAsFixed(1)} '
                  'px=${p.pixels.toStringAsFixed(1)}/'
                  '${p.maxScrollExtent.toStringAsFixed(1)} '
                  'act=${p.activity.runtimeType} '
                  'ignore=\ '
                  'scrolling=${p.isScrollingNotifier.value}');
            }
            e.visitChildren(visitScroll);
          }

          WidgetsBinding.instance.rootElement?.visitChildren(visitScroll);
          res.write(sb.isEmpty ? 'no scrollable\n' : sb.toString());
          break;

        case '/gtree':
          // 元素树几何 dump：按 widget 类型名过滤，给 `类型 x y w h`（逻辑坐标）。
          // `/texts` 只给 Text，量「块高 / 热区 / 定高常量」时不够用（A17/A24/A26）。
          // 只读，不改任何状态；默认按面积倒序，便于先看大块。
          res.headers.contentType =
              ContentType('text', 'plain', charset: 'utf-8');
          // 2026-12-09：`&tap=x,y&dp=1` —— 先注入一次点击、等 160ms 再 dump。
          // 为什么要原子：播放器控制层约 3s 自动隐藏，分两条请求「先点后拍」，
          // 拍到的经常是「已经隐藏」的树（A24 全屏钮热区/红线②就卡在这）。
          final tapAt = (q['tap'] ?? '').trim();
          if (tapAt.contains(',')) {
            if (!_ctrlOk(req)) {
              res.statusCode = HttpStatus.forbidden;
              res.write('control disabled in release build\n');
              break;
            }
            final xy = tapAt.split(',');
            final tp = _toLogical(double.parse(xy[0].trim()),
                double.parse(xy[1].trim()), alreadyDp: dp);
            _tap(tp);
            await Future<void>.delayed(const Duration(milliseconds: 160));
            res.write('tapped ${tp.dx.toStringAsFixed(1)},'
                '${tp.dy.toStringAsFixed(1)}\n');
          }
          // 2026-12-10：`&at=x,y&dp=1` —— 只列覆盖该点的控件，按面积升序（最内层先出）。
          // 查「点了没反应」时就靠它：默认按面积倒序，前 300 个名额全被整屏盒子占满，
          // 真正压在上面的那层/被压的格子永远看不见（本轮之前还误判成「dump 不含压栈路由」）。
          Offset? atPt;
          final atRaw = (q['at'] ?? '').trim();
          if (atRaw.contains(',')) {
            final ab = atRaw.split(',');
            atPt = _toLogical(double.parse(ab[0].trim()),
                double.parse(ab[1].trim()), alreadyDp: dp);
          }
          res.write(atPt == null
              ? _dumpGeometry(q['k'] ?? '', num('max', 300).toInt())
              : _dumpGeometryAt(q['k'] ?? '', num('max', 300).toInt(), atPt));
          break;

        case '/danmupreview':
          var injected = 0;
          final text = q['text'] ?? '[笑哭][送花][捂脸]';
          void visitDanmaku(Element element) {
            if (element is StatefulElement &&
                element.state is DanmakuLayerState &&
                element.widget is DanmakuLayer &&
                (element.widget as DanmakuLayer).enabled &&
                injected == 0) {
              (element.state as DanmakuLayerState).inject(Danmaku(
                time: 0,
                text: text,
                color: Danmaku.fallback,
              ));
              injected++;
            }
            element.visitChildren(visitDanmaku);
          }
          WidgetsBinding.instance.rootElement?.visitChildren(visitDanmaku);
          res.write('preview injected=$injected text=$text\n');
          break;

        case '/searchbench':
          // 本机搜索计时（验收第 5 条）：拿目录里的真实剧名当关键词，
          // 走 `Api.get('/api/j/search')` 全链路（含拦截层），逐条计时。
          //
          // 为什么放调试桥：搜索页的输入框没法从外部稳定驱动（中文输入法、
          // 焦点、键盘都会干扰），而这条要的是「本地 LIKE 到底几毫秒」，
          // 不是「点得准不准」。n 取 20，覆盖单字/双字/长词。
          try {
            final cat = await Api.get('/api/v1/catalog');
            final items = ((cat as Map)['items'] as List?) ?? const [];
            final kws = <String>[];
            for (final e in items.take(40)) {
              final t = '${(e as Map)['title'] ?? ''}'.trim();
              if (t.length >= 3) kws.add(t.substring(0, t.length >= 6 ? 4 : 2));
              if (kws.length >= 20) break;
            }
            res.write('n=${kws.length}\n');
            var total = 0;
            var maxMs = 0;
            var hits = 0;
            for (final k in kws) {
              final sw1 = Stopwatch()..start();
              final r = await Api.get('/api/j/search', {'kw': k});
              sw1.stop();
              final n = (r is List) ? r.length : -1;
              hits += n > 0 ? 1 : 0;
              total += sw1.elapsedMilliseconds;
              if (sw1.elapsedMilliseconds > maxMs) maxMs = sw1.elapsedMilliseconds;
              res.write('$k\t${n}\t${sw1.elapsedMilliseconds}ms\n');
            }
            res.write('avg=${(total / (kws.isEmpty ? 1 : kws.length))
                .toStringAsFixed(2)}ms max=${maxMs}ms '
                'hit=${hits}/${kws.length}\n');
          } catch (e) {
            res.write('ERROR $e\n');
          }
          break;

        case '/click_text':
          // 按文字点击，等于人工「找到这几个字然后点它」。
          final needle = q['s'] ?? '';
          final hit = _findText(needle);
          if (hit == null) {
            res.statusCode = HttpStatus.notFound;
            res.write('not found: $needle\n');
          } else {
            _tap(hit);
            res.write('click ${hit.dx.toStringAsFixed(1)},'
                '${hit.dy.toStringAsFixed(1)}\n');
          }
          break;

        case '/setsize':
          // 逻辑尺寸注入：/setsize?w=375&h=667 或 /setsize?reset=1。
          // 可选 &pt=&pb= 显式模拟目标机型的安全区（模拟 SE 的 inset 0 就
          // &pt=20&pb=0）；不传则**保留真机安全区**，只改尺寸 —— 见
          // `overridePad` 的注释：清零会让底栏掉 34dp。
          final sw = num('w', -1);
          final sh = num('h', -1);
          final spt = num('pt', -1);
          final spb = num('pb', -1);
          if (q['reset'] == '1') {
            overrideLogical.value = null;
            overridePad.value = null;
            res.write('setsize reset\n');
          } else if (sw > 0 && sh > 0) {
            overrideLogical.value = Size(sw, sh);
            overridePad.value = (spt >= 0 || spb >= 0)
                ? EdgeInsets.only(
                    top: spt < 0 ? 0 : spt,
                    bottom: spb < 0 ? 0 : spb,
                  )
                : null;
            final EdgeInsets? op = overridePad.value;
            res.write('setsize ${sw.toStringAsFixed(1)}x'
                '${sh.toStringAsFixed(1)} '
                'pad=${op == null ? 'real' : '${op.top}x${op.bottom}'}\n');
          } else {
            final ov = overrideLogical.value;
            final EdgeInsets? op = overridePad.value;
            res.write('setsize '
                '${ov == null ? 'none' : '${ov.width}x${ov.height}'} '
                'pad=${op == null ? 'real' : '${op.top}x${op.bottom}'}\n');
          }
          break;

        default:
          res.statusCode = HttpStatus.notFound;
          res.write('未知路径 $path\n'
              '可用：/state /tap?x=&y= /long?x=&y=&ms= '
              '/swipe?x1=&y1=&x2=&y2=&ms= /setsize?w=&h=&reset=1 '
              '（加 &unit=dp 表示逻辑像素）\n');
      }
    } catch (e, st) {
      res.statusCode = HttpStatus.internalServerError;
      res.write('ERROR $e\n$st\n');
    } finally {
      await res.close();
    }
  }

  // ── 帧耗时 / 导航 ───────────────────────────────────────────────────────

  /// 最近帧的耗时（毫秒），环形保留 300 帧。
  static final List<int> _frames = <int>[];

  static void _perfInit() {
    try {
      SchedulerBinding.instance.addTimingsCallback((List<FrameTiming> ts) {
        for (final t in ts) {
          _frames.add(t.totalSpan.inMicroseconds ~/ 1000);
          if (_frames.length > 300) _frames.removeAt(0);
        }
      });
    } catch (_) {}
  }

  /// 从元素树里找 NavigatorState。
  ///
  /// 没有全局 navigatorKey，也不想为了调试去改 `MaterialApp` ——
  /// 遍历一次比在主入口加钩子风险小。
  static NavigatorState? _navigator() {
    NavigatorState? nav;

    void visit(Element e) {
      if (nav != null) return;
      final st = e is StatefulElement ? e.state : null;
      if (st is NavigatorState) {
        nav = st;
        return;
      }
      e.visitChildren(visit);
    }

    WidgetsBinding.instance.rootElement?.visitChildren(visit);
    return nav;
  }

  // ── 元素树 ──────────────────────────────────────────────────────────────

  /// 当前页面上所有**可见文字**及其屏幕位置（逻辑坐标）。
  ///
  /// 为什么需要：靠截图量坐标既慢又容易点到缝里（踩过：切 tab 时点偏
  /// 一格，切到了隔壁分类）。这里直接读 Flutter 元素树，文字和它的
  /// RenderBox 位置都是现成的，精度到 0.1dp。
  static List<Map<String, Object>> _collectTexts() {
    final out = <Map<String, Object>>[];

    void visit(Element e) {
      final w = e.widget;
      final ro = e.renderObject;
      if (w is Text && ro is RenderBox && ro.attached && ro.hasSize) {
        final data = w.data;
        if (data != null &&
            data.trim().isNotEmpty &&
            ro.size.width > 0 &&
            ro.size.height > 0) {
          final p = ro.localToGlobal(Offset.zero);
          out.add({
            't': data,
            'x': double.parse(p.dx.toStringAsFixed(1)),
            'y': double.parse(p.dy.toStringAsFixed(1)),
            'w': double.parse(ro.size.width.toStringAsFixed(1)),
            'h': double.parse(ro.size.height.toStringAsFixed(1)),
          });
        }
      }
      e.visitChildren(visit);
    }

    WidgetsBinding.instance.rootElement?.visitChildren(visit);
    return out;
  }

  /// 元素树几何 dump（`/gtree`）。
  ///
  /// 为什么要它：`/texts` 只吐 `Text`，而验收要量的是**非文字**几何——
  /// 空态块的定高（A17 `_kFavBlockH = 160.3`）、全屏钮热区（A24）、
  /// 卡片定高常量（A26）。靠截图量像素既慢，又容易把「字形墨迹高」当成「行盒高」。
  /// 这里直接读 `RenderBox`：`类型 \t x \t y \t w \t h`（逻辑 dp），
  /// 命中 `pattern`（空 = 全部）按面积倒序，最多 `max` 行。只读。
  static String _dumpGeometry(String pattern, int max) {
    return _dumpGeometryAt(pattern, max, null);
  }

  /// `at != null` ⇒ 只留**覆盖该点**的控件，并按面积**从小到大**排（最内层/最上面先出）。
  ///
  /// 为什么要这个：默认按面积倒序取前 300，整屏盒子（406.7×904）会把名额占满，
  /// 于是「点不动的那个格子」「压在上面的那层」永远进不了 dump —— 2026-12-10
  /// 查「详情页点不动」时就被这个排法坑过一轮（当时误判成 `/gtree` 不含压栈路由）。
  static String _dumpGeometryAt(String pattern, int max, Offset? at) {
    if (max <= 0) max = 300;
    final re = pattern.isEmpty ? null : RegExp(pattern);
    final rows = <Map<String, Object>>[];
    void visit(Element e) {
      final ro = e.renderObject;
      final t = e.widget.runtimeType.toString();
      if (ro is RenderBox && ro.attached && ro.hasSize) {
        final sz = ro.size;
        if (sz.width >= 4 && sz.height >= 4) {
          if (re == null || re.hasMatch(t)) {
            final p = ro.localToGlobal(Offset.zero);
            final w = e.widget;
            // 2026-12-10：把「拦不拦手势」这个开关也打出来。之前只能看到
            // `IgnorePointer 0.0 212.3 406.7 691.7` 占着整片可滚区，却不知道它
            // 当时是 true 还是 false —— 那正是「点了没反应」卡住的地方。
            final flag = switch (w) {
              IgnorePointer() => 'ignoring=${w.ignoring}',
              AbsorbPointer() => 'absorbing=${w.absorbing}',
              _ => '',
            };
            rows.add({
              't': t,
              'x': double.parse(p.dx.toStringAsFixed(1)),
              'y': double.parse(p.dy.toStringAsFixed(1)),
              'w': double.parse(sz.width.toStringAsFixed(1)),
              'h': double.parse(sz.height.toStringAsFixed(1)),
              'a': sz.width * sz.height,
              'f': flag,
            });
          }
        }
      }
      e.visitChildren(visit);
    }

    WidgetsBinding.instance.rootElement?.visitChildren(visit);
    var out = rows;
    if (at != null) {
      out = rows.where((r) {
        final x = r['x'] as double, y = r['y'] as double;
        final w = r['w'] as double, h = r['h'] as double;
        return at.dx >= x && at.dx <= x + w && at.dy >= y && at.dy <= y + h;
      }).toList()
        ..sort((a, b) => (a['a'] as double).compareTo(b['a'] as double));
    } else {
      out.sort((a, b) => (b['a'] as double).compareTo(a['a'] as double));
    }
    final b = StringBuffer(
        'n=${out.length} k=${pattern.isEmpty ? '*' : pattern}'
        '${at == null ? '' : ' at=${at.dx.toStringAsFixed(1)},${at.dy.toStringAsFixed(1)}'}\n');
    for (final r in out.take(max)) {
      final f = (r['f'] as String?) ?? '';
      b.writeln('${r['t']}\t${r['x']}\t${r['y']}\t${r['w']}\t${r['h']}'
          '${f.isEmpty ? '' : '\t$f'}');
    }
    return b.toString();
  }

  /// 按文字找第一个匹配元素的中心点。
  static Offset? _findText(String needle) {
    if (needle.isEmpty) return null;
    for (final m in _collectTexts()) {
      if ((m['t'] as String).contains(needle)) {
        return Offset(
          (m['x'] as double) + (m['w'] as double) / 2,
          (m['y'] as double) + (m['h'] as double) / 2,
        );
      }
    }
    return null;
  }

  /// 往当前焦点所在的输入框写文字。
  ///
  /// 直接调 `EditableTextState.updateEditingValue` —— 和输入法走的是同一个
  /// 入口，`onChanged`、字数统计、清空按钮都会跟着动，不是只改显示。
  static bool _setText(String s) {
    EditableTextState? target;

    void visit(Element e) {
      if (target != null) return;
      final st = e is StatefulElement ? e.state : null;
      if (st is EditableTextState && st.widget.focusNode.hasFocus) {
        target = st;
        return;
      }
      e.visitChildren(visit);
    }

    WidgetsBinding.instance.rootElement?.visitChildren(visit);
    final t = target;
    if (t == null) return false;
    t.updateEditingValue(TextEditingValue(
      text: s,
      selection: TextSelection.collapsed(offset: s.length),
    ));
    return true;
  }

  // ── 事件注入 ────────────────────────────────────────────────────────────

  static void _down(int pointer, Offset p) {
    GestureBinding.instance.handlePointerEvent(PointerDownEvent(
      pointer: pointer,
      position: p,
      kind: PointerDeviceKind.touch,
      buttons: kPrimaryButton,
      timeStamp: _tick(0),
      viewId: _viewId,
    ));
  }

  static void _up(int pointer, Offset p) {
    GestureBinding.instance.handlePointerEvent(PointerUpEvent(
      pointer: pointer,
      position: p,
      kind: PointerDeviceKind.touch,
      timeStamp: _tick(0),
      viewId: _viewId,
    ));
  }

  static void _tap(Offset p) {
    final id = _seq++;
    _down(id, p);
    _up(id, p);
  }

  static Future<void> _press(Offset p, int ms) async {
    final id = _seq++;
    _down(id, p);
    await Future<void>.delayed(Duration(milliseconds: ms));
    _up(id, p);
  }

  static Future<void> _swipe(
      Offset from, Offset to, int ms, int steps) async {
    final id = _seq++;
    final step = (ms / steps).round().clamp(8, 200);
    var prev = from;
    _down(id, from);
    for (var i = 1; i <= steps; i++) {
      await Future<void>.delayed(Duration(milliseconds: step));
      final t = i / steps;
      final cur = Offset.lerp(from, to, t)!;
      GestureBinding.instance.handlePointerEvent(PointerMoveEvent(
        pointer: id,
        position: cur,
        delta: cur - prev,
        kind: PointerDeviceKind.touch,
        buttons: kPrimaryButton,
        timeStamp: _tick(step),
        viewId: _viewId,
      ));
      prev = cur;
    }
    // 抬手前多等一帧，让最后一个 move 被识别器处理完
    await Future<void>.delayed(const Duration(milliseconds: 16));
    _up(id, to);
  }
}

/// D7 工装：假的夸克 transport —— 只有一棵「根 → N 个目录 → 每个 M 集」的树。
/// 生产代码 `collectShareVideos` 一行不改，直接跑在它上面。
class _FakeQuark extends QuarkClient {
  _FakeQuark({required this.dirs, required this.eps}) : super('');
  final int dirs;
  final int eps;
  int calls = 0;

  @override
  Future<List<QuarkEntry>> shareDetail(String pwdId, String stoken,
      {String pdirFid = '0'}) async {
    calls++;
    if (pdirFid == '0') {
      return List<QuarkEntry>.generate(
        dirs,
        (i) => QuarkEntry(
            fid: 'dir$i', name: '目录$i', size: 0, isDir: true),
      );
    }
    return <QuarkEntry>[
      for (var j = 0; j < eps; j++)
        QuarkEntry(
          fid: '$pdirFid-ep$j',
          name: '第${j + 1}集.mp4',
          size: 1000,
          isDir: false,
        ),
    ];
  }
}

/// 路由栈观察者：只记录 push/pop/remove/replace，并把名字写进 `/trace`。
///
/// 2026-12-10 加：真机上「详情页点不动」时，`/texts` 和 `/gtree` 返回的都是剧场首页内容，
/// 需要确认详情页 route 到底还在不在栈上。
class RouteStackObserver extends NavigatorObserver {
  final List<Route<dynamic>> stack = <Route<dynamic>>[];

  String _name(Route<dynamic>? r) {
    if (r == null) return '-';
    final n = r.settings.name;
    return (n == null || n.isEmpty) ? r.runtimeType.toString() : n;
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    stack.add(route);
    trace('route.push', '${_name(route)} depth=${stack.length} cur=${_name(stack.last)}');
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    stack.remove(route);
    trace('route.pop', '${_name(route)} depth=${stack.length}');
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    stack.remove(route);
    trace('route.remove', '${_name(route)} depth=${stack.length}');
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final i = oldRoute == null ? -1 : stack.indexOf(oldRoute);
    if (i >= 0 && newRoute != null) {
      stack[i] = newRoute;
    } else if (newRoute != null) {
      stack.add(newRoute);
    }
    trace('route.replace', '${_name(oldRoute)} -> ${_name(newRoute)} depth=${stack.length}');
  }
}

