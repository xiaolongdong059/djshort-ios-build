import AVFoundation
import Darwin
import QuartzCore
import CryptoKit
import Flutter
import MachO
import Security
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    registerAudioRoute(engineBridge.pluginRegistry)
    registerBattery(engineBridge.pluginRegistry)
    registerLicense(engineBridge.pluginRegistry)
    registerPip(engineBridge.pluginRegistry)
    registerSocial(engineBridge.pluginRegistry)
    registerWakeLock(engineBridge.pluginRegistry)
    registerScreenLock(engineBridge.pluginRegistry)
    registerOrientation(engineBridge.pluginRegistry)
    // 第十轮：原生主线程探针（心跳 / run loop 忙等 / 武装窗内栈采样）
    registerProbeChannel(engineBridge.pluginRegistry)
  }

  /// 播放期防熄屏（2026-12-29 · P0 问题⑤）：看剧时没设 `isIdleTimerDisabled`，
  /// 屏幕会按系统自动锁定时间自己熄灭（截屏全黑；因 UIBackgroundModes=audio 声音还在放）。
  /// Dart 侧 PlaybackSession 在「播放中+前台+非用户暂停」时置 true，其余置 false。
  private func registerWakeLock(_ registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "ScreenWake") else {
      NSLog("[wakelock] registrar 拿不到，通道未注册")
      return
    }
    FlutterMethodChannel(
      name: "com.heihei.djshort/wakelock",
      binaryMessenger: registrar.messenger()
    ).setMethodCallHandler { call, result in
      guard call.method == "setKeepScreenOn" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let args = call.arguments as? [String: Any]
      let on = (args?["on"] as? Bool) ?? false
      DispatchQueue.main.async {
        UIApplication.shared.isIdleTimerDisabled = on
        result(nil)
      }
    }
  }

  /// 锁屏停声（2026-12-29）：看剧时自动锁屏，屏幕全黑但声音还在放、还自动
  /// 连播了 4 集。根因：有 UIBackgroundModes=audio + AVAudioSession `.playback`，
  /// 锁屏时 Flutter lifecycle 只给到 inactive，没给 paused —— Dart 侧「退后台
  /// 暂停」拦不住。这里盯设备锁屏信号推给 Dart（`ScreenLock`）：
  ///   · protectedDataWillBecomeUnavailable / DidBecomeAvailable：带密码设备的锁/解锁
  ///   · didEnterBackground / willEnterForeground：无密码设备 / 按 Home 的兜底
  private func registerScreenLock(_ registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "ScreenLock") else {
      NSLog("[screenlock] registrar 拿不到，通道未注册")
      return
    }
    let channel = FlutterMethodChannel(
      name: "com.heihei.djshort/screenlock",
      binaryMessenger: registrar.messenger()
    )
    channel.setMethodCallHandler { call, result in
      if call.method == "isLocked" {
        result(!UIApplication.shared.isProtectedDataAvailable)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
    let center = NotificationCenter.default
    center.addObserver(
      forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
      object: nil, queue: .main
    ) { _ in channel.invokeMethod("lock", arguments: true) }
    center.addObserver(
      forName: UIApplication.protectedDataDidBecomeAvailableNotification,
      object: nil, queue: .main
    ) { _ in channel.invokeMethod("lock", arguments: false) }
    center.addObserver(
      forName: UIApplication.didEnterBackgroundNotification,
      object: nil, queue: .main
    ) { _ in channel.invokeMethod("lock", arguments: true) }
    center.addObserver(
      forName: UIApplication.willEnterForegroundNotification,
      object: nil, queue: .main
    ) { _ in channel.invokeMethod("lock", arguments: false) }
    // 2026-12-31（无密码设备锁屏不停声）：`protectedData*` 只在带密码设备发；
    // 无密码设备锁屏又不进后台（UIBackgroundModes=audio）⇒ didEnterBackground 也不发
    // ⇒ ScreenLock.locked 永远不翻（真机实测：diagnostics sleep 后 /player 仍
    // playing=true、pos 30 秒照涨、trace 无 app.lock.pause）。
    // `willResignActive` 锁屏时一定会到（下拉通知中心/来电也会到，顺带暂停可接受），
    // 解锁回前台由 didBecomeActive + Flutter 的 resumed 接上（VideoPlayerView 的 app.fg.resume）。
    center.addObserver(
      forName: UIApplication.willResignActiveNotification,
      object: nil, queue: .main
    ) { _ in channel.invokeMethod("lock", arguments: true) }
    center.addObserver(
      forName: UIApplication.didBecomeActiveNotification,
      object: nil, queue: .main
    ) { _ in channel.invokeMethod("lock", arguments: false) }
  }

  /// 强转竖屏（2026-12-31 · iOS 冷启残留横屏）：`setPreferredOrientations` 只改
  /// 「允许的方向」，冷启时不一定把界面转回来（真机：横屏全屏时被系统回收 → 重开，
  /// 首页 874x402 一直横着，postFrame /+500ms 两次锁 portrait 都没转）。
  /// iOS 16+ 的 `requestGeometryUpdate` 是系统给的真·强转入口。
  /// Dart 侧：`app/lib/infra/orientation_lock.dart`（`FeedPage._lockPortrait` 里调）。
  private func registerOrientation(_ registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "Orientation") else {
      NSLog("[orientation] registrar 拿不到，通道未注册")
      return
    }
    FlutterMethodChannel(
      name: "com.heihei.djshort/orientation",
      binaryMessenger: registrar.messenger()
    ).setMethodCallHandler { call, result in
      guard call.method == "forcePortrait" else {
        result(FlutterMethodNotImplemented)
        return
      }
      if #available(iOS 16.0, *) {
        DispatchQueue.main.async {
          var asked = false
          for case let ws as UIWindowScene in UIApplication.shared.connectedScenes {
            ws.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            asked = true
          }
          if asked {
            result(nil)
          } else {
            result(FlutterMethodNotImplemented)
          }
        }
      } else {
        // iOS 15：没有 requestGeometryUpdate，靠 Dart 侧 setPreferredOrientations。
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// 系统跳转通道（2026-12-28 免费版激活弹层）：一键转发到群 / 一键加 QQ 群 / 打开下载链接。
  ///
  /// iOS 没接微信 SDK（没有开放平台 AppID）：把文案写进剪贴板再 `weixin://` 拉起微信，
  /// 用户自己在群聊里粘贴发送（苹果不允许第三方 App 预填微信输入框）。
  /// QQ 群用 `mqqapi://` scheme 打开群卡片（群号在链接里，界面不展示）。
  private func registerSocial(_ registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "SocialShare") else {
      NSLog("[social] registrar 拿不到，通道未注册")
      return
    }
    FlutterMethodChannel(
      name: "com.heihei.djshort/social",
      binaryMessenger: registrar.messenger()
    ).setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any]
      switch call.method {
      case "openWechatShare":
        let text = args?["text"] as? String ?? ""
        UIPasteboard.general.string = text
        if let url = URL(string: "weixin://"), UIApplication.shared.canOpenURL(url) {
          UIApplication.shared.open(url, options: [:]) { ok in
            DispatchQueue.main.async { result(ok ? "opened" : "fail") }
          }
        } else {
          result("noapp")
        }
      case "openQqGroup":
        let uin = args?["uin"] as? String ?? ""
        if uin.isEmpty {
          result("noapp")
          return
        }
        let candidates = [
          "mqqapi://card/show_pslcard?src_type=internal&version=1&uin=\(uin)&card_type=group&source=qrcode",
          "mqq://card/show_pslcard?src_type=internal&version=1&uin=\(uin)&card_type=group&source=qrcode",
        ]
        for s in candidates {
          if let url = URL(string: s), UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url, options: [:]) { ok in
              DispatchQueue.main.async { result(ok ? "ok" : "fail") }
            }
            return
          }
        }
        result("noapp")
      case "openUrl":
        let raw = args?["url"] as? String ?? ""
        if let url = URL(string: raw) {
          UIApplication.shared.open(url, options: [:]) { ok in
            DispatchQueue.main.async { result(ok) }
          }
        } else {
          result(false)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// 画中画通道（2026-11-20）。实现在文件末尾 `IosPipController`。
  private func registerPip(_ registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "IosPip") else {
      NSLog("[pip] registrar 拿不到，PiP 通道未注册")
      return
    }
    if #available(iOS 15.0, *) {
      IosPipController.shared.register(with: registrar)
    } else {
      NSLog("[pip] iOS < 15，画中画不可用")
    }
  }

  /// 电量读数（2026-11-16 CL2）。
  ///
  /// 龙哥报「电量一直 100%」的根因：顶栏电池是纯装饰，从没读数。
  /// iOS 侧要点：`batteryLevel` 在 `isBatteryMonitoringEnabled = false`（默认）
  /// 时**恒返回 -1**，所以必须显式打开；模拟器上仍然是 -1，此时回 null，
  /// Dart 侧会沿用上一个已知值而不是画成 0%。
  private func registerBattery(_ registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "HaitunBattery") else {
      NSLog("[battery] registrar 拿不到，电量通道未注册")
      return
    }
    UIDevice.current.isBatteryMonitoringEnabled = true
    FlutterMethodChannel(
      name: "com.heihei.djshort/battery",
      binaryMessenger: registrar.messenger()
    ).setMethodCallHandler { call, result in
      switch call.method {
      case "level":
        let l = UIDevice.current.batteryLevel  // 0.0~1.0；-1 = 未知
        if l < 0 {
          result(nil)
        } else {
          result(Int((l * 100).rounded()))
        }
      case "charging":
        let s = UIDevice.current.batteryState
        result(s == .charging || s == .full)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// 音频会话 + 路由事件。
  ///
  /// **为什么必须做**：不配置 `AVAudioSession` 时默认是 `soloAmbient`，后果是
  ///   1. 静音拨片一拨就没声（soloAmbient 遵循静音开关）
  ///   2. 锁屏/切后台立刻停播 —— Info.plist 里那个 `UIBackgroundModes=audio`
  ///      是**死配置**，没有 playback category 根本不起作用
  ///   3. 来电/闹钟不暂停（没有 interruption 处理）
  ///   4. 拔耳机继续外放（没有 routeChange 处理；AVAudioSession 的自动暂停
  ///      只对 AVPlayer 生效，我们用 libmpv，不吃这套）
  ///
  /// 事件名沿用 Android 那套（loss / loss_transient / gain / becoming_noisy /
  /// route_changed），Dart 侧 `AudioRouteController` 一行都不用改。
  private func registerAudioRoute(_ registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "HaitunAudioRoute") else {
      NSLog("[audio] registrar 拿不到，音频会话未配置")
      return
    }
    let messenger = registrar.messenger()

    // ① 会话：playback ⇒ 静音拨片不影响声音、支持后台播放
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .moviePlayback, options: [])
      try session.setActive(true)
      NSLog("[audio] session ready category=playback")
    } catch {
      NSLog("[audio] session setup failed: \(error)")
    }

    // ② 事件通道（发往 Dart）
    FlutterEventChannel(
      name: "com.heihei.djshort/audio_events",
      binaryMessenger: messenger
    ).setStreamHandler(AudioRouteStreamHandler.shared)

    // ③ 方法通道（Dart 侧 requestFocus / abandonFocus / currentRoute）
    FlutterMethodChannel(
      name: "com.heihei.djshort/audio",
      binaryMessenger: messenger
    ).setMethodCallHandler { call, result in
      switch call.method {
      case "requestFocus":
        do {
          let s = AVAudioSession.sharedInstance()
          // 2026-12-29：静音模式没声音。flutter_volume_controller 的 addListener
          // 会把类别设回默认的 .ambient（听静音拨片），这里兜底抢回 .playback。
          if s.category != .playback {
            try s.setCategory(.playback, mode: .moviePlayback, options: [])
          }
          try s.setActive(true)
          result(true)
        } catch {
          NSLog("[audio] activate failed: \(error)")
          result(false)
        }
      case "abandonFocus":
        // 不真的 deactivate：一 deactivate 别的 App 就会抢走会话，
        // 这里只是「暂停」，用户随时可能继续播。
        result(nil)
      case "hasFocus":
        result(!AVAudioSession.sharedInstance().isOtherAudioPlaying)
      case "currentRoute":
        result(AudioRouteStreamHandler.routeTag())
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    // ④ 通知：来电/闹钟、拔耳机
    let nc = NotificationCenter.default
    nc.addObserver(
      forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
    ) { note in
      guard
        let info = note.userInfo,
        let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
        let type = AVAudioSession.InterruptionType(rawValue: raw)
      else { return }
      if type == .began {
        NSLog("[audio] interruption began")
        AudioRouteStreamHandler.shared.send(["event": "loss_transient"])
      } else {
        // 结束后把会话抢回来，再通知 Dart 可以续播
        try? AVAudioSession.sharedInstance().setActive(true)
        NSLog("[audio] interruption ended")
        AudioRouteStreamHandler.shared.send(["event": "gain"])
      }
    }

    // ⑤ 回前台把音频会话抢回来（2026-11-11 iOS 卡顿排查）。
    //
    // iOS 在切后台 / 被别的 App 抢占时会 deactivate 我们的 AVAudioSession，
    // 而 libmpv 的 audiounit AO 不会自己重建 —— 回到前台后表现就是
    // 「画面冻住、声音没有、也不缓冲」，用户双击一下（mpv 重新走一次
    // pause→play）才恢复。这里在 `didBecomeActive` 里先把会话激活，
    // 再给 Dart 发一次 `gain`，让会话层按「短暂丢失」的语义续播。
    nc.addObserver(
      forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { _ in
      do {
        let s = AVAudioSession.sharedInstance()
        // 2026-12-29：每次回前台把类别按回 .playback（别处若改成 ambient，
        // 静音拨片会把剧静掉）。已是 playback 就不重复 setCategory。
        if s.category != .playback {
          try s.setCategory(.playback, mode: .moviePlayback, options: [])
        }
        try s.setActive(true)
        NSLog("[audio] became active, session reactivated")
      } catch {
        NSLog("[audio] reactivate failed: \(error)")
      }
      AudioRouteStreamHandler.shared.send(["event": "gain"])
    }

    nc.addObserver(
      forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
    ) { note in
      guard
        let info = note.userInfo,
        let raw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
        let reason = AVAudioSession.RouteChangeReason(rawValue: raw)
      else { return }
      if reason == .oldDeviceUnavailable {
        // 拔耳机/断开蓝牙：暂停，防外放社死
        NSLog("[audio] route old device unavailable")
        AudioRouteStreamHandler.shared.send(["event": "becoming_noisy"])
      }
      AudioRouteStreamHandler.shared.send([
        "event": "route_changed",
        "added": AudioRouteStreamHandler.routeTag(),
      ])
    }
  }
}

/// 把原生音频事件转发给 Dart 的 EventChannel。
final class AudioRouteStreamHandler: NSObject, FlutterStreamHandler {
  static let shared = AudioRouteStreamHandler()
  private var sink: FlutterEventSink?

  func onListen(
    withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    sink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  func send(_ event: [String: Any]) {
    DispatchQueue.main.async { [weak self] in
      self?.sink?(event)
    }
  }

  /// 当前出声设备的短标签，形如 `bt_a2dp` / `speaker`。
  /// 对齐 Android 侧 `currentRoute` 的返回格式。
  static func routeTag() -> String {
    guard let out = AVAudioSession.sharedInstance().currentRoute.outputs.first else {
      return "unknown"
    }
    switch out.portType {
    case .bluetoothA2DP: return "bt_a2dp"
    case .bluetoothLE: return "bt_le"
    case .bluetoothHFP: return "bt_hfp"
    case .headphones, .headsetMic: return "wired_headphones"
    case .builtInSpeaker: return "speaker"
    case .builtInReceiver: return "receiver"
    case .airPlay: return "airplay"
    case .usbAudio: return "usb"
    default: return out.portType.rawValue
    }
  }
}

import AVFoundation
import Darwin
import QuartzCore
import AVKit
import Flutter
import UIKit

/// iOS 画中画（PiP）。
///
/// ## 为什么不是「照搬 Android 那一套」
///
/// Android 的 PiP 是系统把整个 Activity 塞进 pinned Stack，Flutter 画面自然跟着缩；
/// iOS 没有这种机制 —— `AVPictureInPictureController` 只吃两种内容源：
/// `AVPlayerLayer` 或 `AVSampleBufferDisplayLayer`。
///
/// 我们用 media_kit（libmpv）走 Metal 纹理画到 Flutter 的 `Texture` 上，
/// 这条链路接不进 PiP。换 AVPlayer 就能进 PiP，但 AVPlayer 解不了这批
/// 采集源的非常规 HEVC / 无索引 ts —— 那正是选 media_kit 的理由。
///
/// ## 折中：JPEG 帧泵 + AVSampleBufferDisplayLayer
///
/// media_kit 自带 `Player.screenshot(format: 'image/jpeg')`（我们本来就在用
/// 它做画面方向探测）。PiP 期间 Dart 侧按 ~8fps 抓帧、压成 JPEG 塞过通道，
/// 这里解码成 CVPixelBuffer → CMSampleBuffer → `AVSampleBufferDisplayLayer`。
/// 8fps 够看，带宽 ~0.6MB/s（1080p JPEG ~70KB/帧），比双路解码省得多。
@available(iOS 15.0, *)
final class IosPipController: NSObject, AVPictureInPictureControllerDelegate,
  AVPictureInPictureSampleBufferPlaybackDelegate {

  static let shared = IosPipController()

  private var displayLayer: AVSampleBufferDisplayLayer?
  private var hostView: UIView?
  private var controller: AVPictureInPictureController?
  private var eventSink: FlutterEventSink?
  private var playing = true
  private var lastPixelBufferSize = CGSize.zero

  /// PiP 里的播放/暂停按钮 → 回 Dart。
  var onSetPlaying: ((Bool) -> Void)?

  /// 这次 PiP 结束是「用户点还原回 App」还是「用户点了关闭」。
  ///
  /// AVKit 只给一个 `didStop` 回调，两种语义混在一起：
  ///   · 点小窗上的**还原**按钮 → 先调
  ///     `restoreUserInterfaceForPictureInPictureStop`，再 `didStop`；
  ///   · 点**关闭**（×）→ 只调 `didStop`。
  ///
  /// 以前不区分，两种都只发 `exit`，Dart 侧以为「只是退出小窗」就什么都不做
  /// —— 于是用户关掉小窗后 App 在后台照样出声（`UIBackgroundModes: audio`
  /// 让 mpv 一直播）。2026-11-29 用户报的就是这个。
  private var restoringUI = false

  var isActive: Bool { controller?.isPictureInPictureActive ?? false }

  // MARK: - 通道

  func register(with registrar: FlutterPluginRegistrar) {
    let ch = FlutterMethodChannel(
      name: "com.heihei.djshort/pip",
      binaryMessenger: registrar.messenger()
    )
    ch.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(false)
        return
      }
      switch call.method {
      case "isSupported":
        result(AVPictureInPictureController.isPictureInPictureSupported())
      case "enter":
        result(self.enter())
      case "exit":
        self.controller?.stopPictureInPicture()
        result(nil)
      case "frame":
        if let bytes = call.arguments as? FlutterStandardTypedData {
          self.enqueue(bytes.data)
        }
        result(nil)
      case "setAutoEnter":
        // 2026-11-29 用户要求：回桌面**不自动进小窗**（双端一致）。
        // Dart 侧已经把值恒发 false（`kAutoPipOnLeave`），这里再硬钳一次，
        // 免得将来别处又把 true 递进来。
        // 手动入口走 "enter" → `startPictureInPicture()`，不受影响。
        let m = call.arguments as? [String: Any]
        let on = (m?["enabled"] as? Bool) ?? false
        self.setupIfNeeded()
        self.controller?.canStartPictureInPictureAutomaticallyFromInline = on && false
        result(nil)
      case "setPlaying":
        let m = call.arguments as? [String: Any]
        self.playing = (m?["playing"] as? Bool) ?? true
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    FlutterEventChannel(
      name: "com.heihei.djshort/pip_events",
      binaryMessenger: registrar.messenger()
    ).setStreamHandler(PipEvents(sink: { [weak self] s in self?.eventSink = s }))
  }

  // MARK: - 生命周期

  private func setupIfNeeded() {
    if controller != nil { return }
    guard let window = UIApplication.shared.connectedScenes
      .compactMap({ ($0 as? UIWindowScene)?.keyWindow })
      .first ?? UIApplication.shared.windows.first
      else { return }

    // 内容层必须挂在**可见的**视图层级里，隐藏（alpha=0 / hidden）会黑屏。
    // 用 1×1 的透明容器放在左下角：看不见，但满足 AVKit 的要求。
    let host = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    host.backgroundColor = .clear
    host.isUserInteractionEnabled = false
    window.addSubview(host)
    hostView = host

    let layer = AVSampleBufferDisplayLayer()
    layer.frame = CGRect(x: 0, y: 0, width: 16, height: 9)
    layer.videoGravity = .resizeAspect
    host.layer.addSublayer(layer)
    displayLayer = layer

    // 注意：`sampleBufferDisplayLayer:` 这个初始化器在 iOS 15 上是**非 failable**
    //（CI 报过 `Initializer for conditional binding must have Optional type`），
    // 写成 guard let 直接编译不过。
    let source = AVPictureInPictureController.ContentSource(
      sampleBufferDisplayLayer: layer,
      playbackDelegate: self
    )
    let pip = AVPictureInPictureController(contentSource: source)
    pip.delegate = self
    pip.canStartPictureInPictureAutomaticallyFromInline = true
    controller = pip
  }

  func enter() -> Bool {
    setupIfNeeded()
    guard let pip = controller else { return false }
    guard AVPictureInPictureController.isPictureInPictureSupported() else {
      return false
    }
    if pip.isPictureInPictureActive { return true }
    guard pip.isPictureInPicturePossible else {
      NSLog("[pip] not possible (no frames yet?)")
      return false
    }
    pip.startPictureInPicture()
    return true
  }

  // MARK: - 帧

  private func enqueue(_ jpeg: Data) {
    setupIfNeeded()
    guard let layer = displayLayer else { return }
    guard let buffer = pixelBuffer(fromJPEG: jpeg) else { return }

    var format: CMVideoFormatDescription?
    CMVideoFormatDescriptionCreateForImageBuffer(
      allocator: kCFAllocatorDefault,
      imageBuffer: buffer,
      formatDescriptionOut: &format
    )
    guard let fmt = format else { return }

    var timing = CMSampleTimingInfo(
      // duration 只决定 AVKit 认为「这一帧能显示多久」，与真实帧率对齐即可。
      // 原来写死 1/8（8fps，那时泵是 125ms）；泵提到 20fps 后改成 1/30，
      // 让系统按更密的时序排帧，画面才不会一格一格跳。
      duration: CMTime(value: 1, timescale: 30),
      presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
      decodeTimeStamp: .invalid
    )
    var sample: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(
      allocator: kCFAllocatorDefault,
      imageBuffer: buffer,
      formatDescription: fmt,
      sampleTiming: &timing,
      sampleBufferOut: &sample
    )
    guard let s = sample else { return }
    if layer.status == .failed { layer.flush() }
    layer.enqueue(s)
  }

  /// JPEG → CVPixelBuffer，**在解码阶段就直接出 640 宽的图**。
  ///
  /// 为什么不用 `UIImage(data:)`：那条路先把整帧（1080p）解成位图，再让我们
  /// 缩到 640 —— 等于每帧白解 6 倍像素。PiP 泵把帧率往上抬之后，这部分成本
  /// 直接从「每帧 ~20ms」变成「每帧 ~4ms」，是 8fps → 20fps 能成立的前提。
  ///
  /// `kCGImageSourceCreateThumbnailFromImageAlways` 保证即使 JPEG 自带缩略图
  /// 也重新解码（mpv 截图的 JPEG 没有内嵌缩略图，但写上更稳）。
  private func pixelBuffer(fromJPEG data: Data, maxWidth: Int = 640) -> CVPixelBuffer? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let opts: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxWidth,
    ]
    guard
      let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    else { return nil }

    // 640 宽够 PiP 用（系统小窗最大也就 480 宽）。
    let w = max(2, cg.width)
    let h = max(2, cg.height)
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [
      kCVPixelBufferCGImageCompatibilityKey: true,
      kCVPixelBufferCGBitmapContextCompatibilityKey: true,
      kCVPixelBufferIOSurfacePropertiesKey: [:],
    ]
    guard
      CVPixelBufferCreate(
        kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
        attrs as CFDictionary, &pb
      ) == kCVReturnSuccess, let buffer = pb
    else { return nil }

    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard
      let ctx = CGContext(
        data: CVPixelBufferGetBaseAddress(buffer),
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
          | CGBitmapInfo.byteOrder32Little.rawValue
      )
    else { return nil }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    return buffer
  }

  // MARK: - AVPictureInPictureControllerDelegate

  func pictureInPictureControllerDidStartPictureInPicture(
    _ controller: AVPictureInPictureController
  ) {
    // 每轮小窗从「没请求过还原」开始算，避免上一轮残留把 close 误判成 restore。
    restoringUI = false
    eventSink?(["event": "enter"])
    NSLog("[pip] enter")
  }

  func pictureInPictureControllerDidStopPictureInPicture(
    _ controller: AVPictureInPictureController
  ) {
    // reason 让 Dart 侧能区分「还原回 App（继续播）」和「用户关掉了（该停）」。
    // 先把 reason 定住再复位标记，下一轮（`didStart` 也会复位）从头算。
    let reason = restoringUI ? "restore" : "close"
    restoringUI = false
    eventSink?(["event": "exit", "reason": reason])
    NSLog("[pip] exit reason=\(reason)")
  }

  /// 用户点了小窗上的「还原」按钮（要回到 App 内继续看）。
  /// 不实现这个方法的话 AVKit 会把「还原」和「关闭」当成同一种结束。
  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler:
      @escaping (Bool) -> Void
  ) {
    restoringUI = true
    completionHandler(true)
    NSLog("[pip] restore requested")
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    NSLog("[pip] failed: \(error)")
    // 起小窗失败跟「用户关掉」不是一回事：播放本来就还在正常跑，不能停。
    eventSink?(["event": "exit", "reason": "fail"])
  }

  // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

  func pictureInPictureControllerTimeRangeForPlayback(
    _ controller: AVPictureInPictureController
  ) -> CMTimeRange {
    // 直播语义：时长无穷，系统就不会画进度条/快进键。
    CMTimeRange(start: .zero, duration: .positiveInfinity)
  }

  func pictureInPictureControllerIsPlaybackPaused(
    _ controller: AVPictureInPictureController
  ) -> Bool {
    !playing
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    setPlaying playing: Bool
  ) {
    self.playing = playing
    onSetPlaying?(playing)
    eventSink?(["event": playing ? "play" : "pause"])
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    didTransitionToRenderSize newRenderSize: CMVideoDimensions
  ) {}

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) {
    completionHandler()
  }
}

/// EventChannel 的桥：把 sink 交给控制器。
final class PipEvents: NSObject, FlutterStreamHandler {
  private let sinkHook: (FlutterEventSink?) -> Void
  init(sink: @escaping (FlutterEventSink?) -> Void) {
    sinkHook = sink
  }

  func onListen(
    withArguments arguments: Any?,
    eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    sinkHook(events)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sinkHook(nil)
    return nil
  }
}


// MARK: - 本地激活授权（2026-11-26）
//
// 与 Android 的 LicenseBridge.kt 是同一份协议、同一把 secret：
//   设备码 = base32(SHA256(idfv|bundleId) 前 6 字节) → 10 字符
//   激活码 v2 = devFp(4B)+days(2B)+mac(4B) → 16 字符 base32
//   mac = HMAC-SHA256(secret_v2, "v2"+edition(1B)+devFp+days) 前 4B
//   2026-12-28：换新密钥（旧码全失效）；码带版本位（0=免费版，1=会员版），
//   不再绑包版本号，发新包不用换码。
// 校验全在这里做，Dart 只拿结果。
enum HHKeychain {
  static let svc = "com.heihei.djshort"

  static func get(_ k: String) -> String? {
    let q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: svc,
      kSecAttrAccount as String: k,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var out: AnyObject?
    guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
          let d = out as? Data else { return nil }
    return String(data: d, encoding: .utf8)
  }

  static func set(_ k: String, _ v: String) {
    let q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: svc,
      kSecAttrAccount as String: k,
    ]
    SecItemDelete(q as CFDictionary)
    var add = q
    add[kSecValueData as String] = Data(v.utf8)
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
    SecItemAdd(add as CFDictionary, nil)
  }
}

enum HeiHeiLicense {
  static let alpha = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
  // secret = A ++ B
  static let keyBytes: [UInt8] = [
    0x0A, 0x00, 0x3C, 0x53, 0x82, 0xA3, 0x36, 0xEE,
    0x8F, 0x4B, 0x48, 0xAD, 0x09, 0x17, 0xDE, 0x88,
    0x63, 0x2E, 0x11, 0xC8, 0xB5, 0x38, 0xD3, 0x56,
    0x7B, 0xB3, 0x6F, 0xCD, 0x92, 0xE8, 0x3C, 0x85,
  ]

  static func sha256(_ s: String) -> [UInt8] {
    Array(SHA256.hash(data: Data(s.utf8)))
  }

  static func hmac(_ data: [UInt8]) -> [UInt8] {
    let key = SymmetricKey(data: Data(keyBytes))
    let mac = HMAC<SHA256>.authenticationCode(for: Data(data), using: key)
    return Array(mac)
  }

  /// 设备标识：Keychain 里的一条随机 UUID（首次生成后永久复用）。
  ///
  /// 为什么不用 `identifierForVendor`：iOS 在「该开发者签名下的 App 全被卸载」后
  /// 会重置 IDFV，用户重装就得重新要码。Keychain 的数据在 App 删除后仍保留，
  /// 所以拿它当设备标识 = 重装不掉激活（2026-11-26）。
  static func fingerprint() -> [UInt8] {
    var did = HHKeychain.get("device_id") ?? ""
    if did.isEmpty {
      did = UUID().uuidString
      HHKeychain.set("device_id", did)
    }
    let bid = Bundle.main.bundleIdentifier ?? ""
    return Array(sha256("\(did)|\(bid)").prefix(6))
  }

  /// 运行环境自检（越狱 / 注入框架）。签名自校验在 iOS 侧没意义
  /// —— Sideloadly 本来就是重签，所以这一项恒 true。
  static func integrity() -> [String: Any] {
    var jail = false
    for p in [
      "/Applications/Cydia.app", "/usr/sbin/sshd", "/etc/apt",
      "/var/lib/dpkg/status", "/private/var/lib/apt",
    ] where FileManager.default.fileExists(atPath: p) {
      jail = true
      break
    }
    var hook = false
    let n = _dyld_image_count()
    var i: UInt32 = 0
    while i < n {
      if let c = _dyld_get_image_name(i) {
        let s = String(cString: c).lowercased()
        if s.contains("frida") || s.contains("substrate") || s.contains("substitute") {
          hook = true
          break
        }
      }
      i += 1
    }
    return [
      // 2026-12-09：包名从 com.heihei.djshort 改为 app.coral8757.pisces1195
      //（对齐用户的 Ad Hoc 签名证书里锁死的 AppID）。这里原来写死旧包名，
      // 不改的话新包一启动就 pkg=false → 被当成「被改包重签」直接降级为未激活。
      // 用 hasPrefix 而不是等值：RunnerTests 的 bundle id 是主包名 + `.RunnerTests`。
      "pkg": (Bundle.main.bundleIdentifier ?? "").hasPrefix("app.coral8757.pisces1195"),
      "sign": true,
      "jail": jail,
      "hook": hook,
      "debugger": false,
    ]
  }

  static func b32(_ b: [UInt8], _ chars: Int) -> String {
    var out = ""
    var buffer = 0
    var bits = 0
    for x in b {
      buffer = (buffer << 8) | Int(x)
      bits += 8
      while bits >= 5 {
        out.append(alpha[(buffer >> (bits - 5)) & 0x1F])
        bits -= 5
        if out.count >= chars { return out }
      }
    }
    if bits > 0 && out.count < chars {
      out.append(alpha[(buffer << (5 - bits)) & 0x1F])
    }
    return out
  }

  static func unb32(_ s: String) -> [UInt8]? {
    var buffer = 0
    var bits = 0
    var out: [UInt8] = []
    for c in s {
      guard let v = alpha.firstIndex(of: c) else { return nil }
      buffer = (buffer << 5) | v
      bits += 5
      if bits >= 8 {
        out.append(UInt8((buffer >> (bits - 8)) & 0xFF))
        bits -= 8
      }
    }
    return out
  }

  static func deviceCode() -> String { b32(fingerprint(), 10) }

  /// 返回 {ok, days, why}
  /// 2026-12-28 协议 v2：mac 输入 = "v2" + edition(1B) + devFp + days；
  /// edition 由 Dart 按本包版别传（"free" / "vip"），两种码互不通用。
  static func verify(_ code: String, edition: String = "vip") -> [String: Any] {
    guard code.count == 16, let raw = unb32(code), raw.count >= 10 else {
      return ["ok": false, "why": "mac"]
    }
    let dev4 = Array(raw[0..<4])
    let days = (Int(raw[4]) << 8) | Int(raw[5])
    let mac = Array(raw[6..<10])
    let mine = Array(fingerprint().prefix(4))
    if dev4 != mine { return ["ok": false, "why": "device"] }
    let body = Array(raw[0..<6])
    let ed: UInt8 = (edition.lowercased() == "free") ? 0x00 : 0x01
    let want = Array(hmac([0x76, 0x32, ed] + body).prefix(4))
    if mac != want { return ["ok": false, "why": "mac"] }
    return ["ok": true, "days": days, "dev": deviceCode()]
  }
}

extension AppDelegate {
  /// 激活通道注册（实现在 `HeiHeiLicense`）。
  fileprivate func registerLicense(_ registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "HeiHeiLicense") else {
      NSLog("[license] registrar 拿不到，授权通道未注册")
      return
    }
    FlutterMethodChannel(
      name: "com.heihei.djshort/license",
      binaryMessenger: registrar.messenger()
    ).setMethodCallHandler { call, result in
      switch call.method {
      case "deviceCode":
        result(HeiHeiLicense.deviceCode())
      case "verify":
        let args = call.arguments as? [String: Any]
        let code = args?["code"] as? String ?? ""
        let edition = args?["edition"] as? String ?? "vip"
        result(HeiHeiLicense.verify(code.uppercased(), edition: edition))
      case "integrity":
        result(HeiHeiLicense.integrity())
      case "saveCode":
        let c = (call.arguments as? [String: Any])?["code"] as? String ?? ""
        if !c.isEmpty { HHKeychain.set("license_code", c) }
        result(nil)
      case "loadCode":
        result(HHKeychain.get("license_code") ?? "")
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
// MARK: - MainProbe（第十轮一次性探针的原生侧）
//
// 目的只有一个：回答「主线程那 344~605ms 花在哪」。
//
// Dart 侧的探针能证明「应用自己的定时器被迟到了」，但 Dart 看不到原生：
//   · 视频面 / 纹理交接（FlutterTexture ↔ mpv vo）
//   · HEIC→JPEG 平台通道（heif_converter → ImageIO）
//   · CoreAnimation / 音频会话
// 这些都跑在**平台线程**上，而 iOS 上平台线程就是 Dart UI 线程，所以它一卡，
// 界面、Dart 定时器、调试桥一起停 —— 这正是真机测到的现象。
//
// 三路证据：
//   ① 主线程心跳（50ms 的 Timer）：迟到 >120ms 就记一条 —— 证明「主线程被占」，
//      与 Dart 侧心跳互为交叉验证（两边同时停 = 同一个冻结）。
//   ② run loop 忙等区间：`.afterWaiting`（醒）→ `.beforeWaiting`（要睡）之间的
//      时长 >60ms 记一条 —— 区分「忙」和「睡」。
//   ③ 武装窗口内每 5ms 暂停主线程取一次 PC/返回地址链，恢复后符号化。
//      有了栈就能看出停在 mpv / ImageIO / Flutter / Dart 哪一层。
//
// 全部只读：不注册任何 hook，不改播放行为，采样窗由 Dart 侧 `Probe.arm()` 开，
// 到点自动关。
final class MainProbe {
  static let shared = MainProbe()

  private let lock = NSLock()
  private var blocks: [String] = []          // 主线程停顿/忙等
  private var stacks: [String] = []          // 采样到的栈
  private var armedUntil: CFTimeInterval = 0
  private var armWhy: String = "-"
  private var armCount = 0
  private var lastTick: CFTimeInterval = 0
  private var lastAfter: CFTimeInterval = 0
  private var sampling = false
  private let queue = DispatchQueue(label: "dsh.mainprobe", qos: .userInitiated)
  private var sampleTimer: DispatchSourceTimer?
  private var mainBeat: Timer?
  private var observer: CFRunLoopObserver?
  private var started = false
  /// 主线程的 mach port。在 `start()`（主线程）里抓一次。
  /// 不能用 `pthread_main_thread_np`：它是宏，Swift 里不可见（首轮编译就是这么挂的）。
  private var mainPort: mach_port_t = 0

  private let capBlocks = 300
  private let capStacks = 600

  func start() {
    guard !started else { return }
    started = true
    mainPort = mach_thread_self()
    lastTick = CACurrentMediaTime()
    lastAfter = CACurrentMediaTime()

    // ① 主线程心跳
    let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
      guard let self else { return }
      let now = CACurrentMediaTime()
      let gap = now - self.lastTick
      self.lastTick = now
      if gap > 0.12 {
        self.add("beat gap=\(Int(gap * 1000))ms armed=\(self.isArmed ? 1 : 0)")
      }
    }
    RunLoop.main.add(t, forMode: .common)
    mainBeat = t

    // ② run loop 忙等区间
    let acts = CFRunLoopActivity.afterWaiting.rawValue
      | CFRunLoopActivity.beforeWaiting.rawValue
    let obs = CFRunLoopObserverCreateWithHandler(
      kCFAllocatorDefault, acts, true, 0
    ) { [weak self] _, act in
      guard let self else { return }
      let now = CACurrentMediaTime()
      if act == .afterWaiting {
        self.lastAfter = now
      } else {
        let busy = now - self.lastAfter
        if busy > 0.06 {
          self.add("loop busy=\(Int(busy * 1000))ms armed=\(self.isArmed ? 1 : 0)")
        }
      }
    }
    if let obs {
      CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
      observer = obs
    }
  }

  private var isArmed: Bool {
    return CACurrentMediaTime() < armedUntil
  }

  func arm(ms: Int, why: String) {
    lock.lock()
    armedUntil = CACurrentMediaTime() + Double(max(200, min(ms, 20000))) / 1000.0
    armWhy = why
    armCount += 1
    stacks.removeAll()
    lock.unlock()
    add("arm why=\(why) ms=\(ms)")
    startSampling()
  }

  func clear() {
    lock.lock()
    blocks.removeAll()
    stacks.removeAll()
    lock.unlock()
  }

  private func add(_ s: String) {
    lock.lock()
    blocks.append(s)
    if blocks.count > capBlocks { blocks.removeFirst(blocks.count - capBlocks) }
    lock.unlock()
  }

  // MARK: 采样

  private func startSampling() {
    queue.async { [weak self] in
      guard let self, self.sampleTimer == nil else { return }
      let t = DispatchSource.makeTimerSource(queue: self.queue)
      t.schedule(deadline: .now() + .milliseconds(5),
                 repeating: .milliseconds(5),
                 leeway: .milliseconds(2))
      t.setEventHandler { [weak self] in
        guard let self else { return }
        if !self.isArmed {
          self.stopSampling()
          return
        }
        let frames = self.sampleMainThread()
        if frames.isEmpty { return }
        self.lock.lock()
        self.stacks.append(frames.joined(separator: " < "))
        if self.stacks.count > self.capStacks {
          self.stacks.removeFirst(self.stacks.count - self.capStacks)
        }
        self.lock.unlock()
      }
      self.sampleTimer = t
      t.resume()
    }
  }

  private func stopSampling() {
    queue.async { [weak self] in
      guard let self else { return }
      self.sampleTimer?.cancel()
      self.sampleTimer = nil
    }
  }

  // MARK: 主线程栈

  private func sampleMainThread() -> [String] {
    #if arch(arm64)
    let port = mainPort
    if port == 0 { return [] }
    if thread_suspend(port) != KERN_SUCCESS { return [] }
    var addrs: [UInt64] = []
    var state = arm_thread_state64_t()
    var count = mach_msg_type_number_t(
      MemoryLayout<arm_thread_state64_t>.stride / MemoryLayout<UInt32>.stride)
    let kr: kern_return_t = withUnsafeMutablePointer(to: &state) { sp in
      sp.withMemoryRebound(to: natural_t.self, capacity: Int(count)) { tp in
        thread_get_state(port, ARM_THREAD_STATE64, tp, &count)
      }
    }
    if kr == KERN_SUCCESS {
      addrs.append(UInt64(state.__pc))
      var fp = UInt64(state.__fp)
      var n = 0
      while fp != 0 && n < 24 {
        guard let pair = readPair(fp) else { break }
        if pair.0 == 0 { break }
        addrs.append(pair.0)
        fp = pair.1
        n += 1
      }
    }
    thread_resume(port)
    return addrs.map { symbolize($0) }
    #else
    return []
    #endif
  }

  private func readPair(_ addr: UInt64) -> (UInt64, UInt64)? {
    var buf = [UInt64](repeating: 0, count: 2)
    var outCnt: vm_size_t = 0
    let kr: kern_return_t = buf.withUnsafeMutableBytes { raw -> kern_return_t in
      guard let base = raw.baseAddress else { return KERN_FAILURE }
      // 用 `vm_read_overwrite`（mach_vm_read_overwrite 在 Swift 里不可见，首轮编译报错）
      return vm_read_overwrite(
        mach_task_self_,
        vm_address_t(addr),
        16,
        vm_address_t(UInt(bitPattern: base)),
        &outCnt)
    }
    if kr != KERN_SUCCESS || outCnt != 16 { return nil }
    return (buf[0], buf[1])
  }

  private func symbolize(_ raw: UInt64) -> String {
    let addr = raw & 0x0000_FFFF_FFFF_FFFF
    if addr == 0 { return "0x0" }
    guard let p = UnsafeRawPointer(bitPattern: UInt(addr)) else {
      return "0x" + String(addr, radix: 16)
    }
    var info = Dl_info()
    if dladdr(p, &info) != 0 {
      let fname = info.dli_fname.map { String(cString: $0) } ?? "?"
      let short = (fname as NSString).lastPathComponent
      if let sname = info.dli_sname {
        return short + "!" + String(cString: sname)
      }
      let base = UInt64(UInt(bitPattern: info.dli_fbase))
      return short + "+0x" + String(addr &- base, radix: 16)
    }
    return "0x" + String(addr, radix: 16)
  }

  // MARK: 导出

  func dump() -> String {
    lock.lock()
    let b = blocks
    let s = stacks
    let armed = isArmed
    let why = armWhy
    let cnt = armCount
    lock.unlock()

    var out = "mainProbe arms=\(cnt) lastWhy=\(why) armed=\(armed ? 1 : 0)\n"
    out += "blocks(\(b.count)):\n"
    for x in b.suffix(40) { out += "  \(x)\n" }
    out += "stacks(\(s.count)):\n"
    for x in s.suffix(120) { out += "  \(x)\n" }
    return out
  }
}

/// 注册原生探针通道（`com.heihei.djshort/probe`）。
func registerProbeChannel(_ registry: FlutterPluginRegistry) {
  MainProbe.shared.start()
  guard let registrar = registry.registrar(forPlugin: "DshMainProbe") else {
    NSLog("[probe] registrar 拿不到，原生探针通道未注册")
    return
  }
  FlutterMethodChannel(
    name: "com.heihei.djshort/probe",
    binaryMessenger: registrar.messenger()
  ).setMethodCallHandler { call, result in
    switch call.method {
    case "arm":
      let a = call.arguments as? [String: Any] ?? [:]
      let ms = a["ms"] as? Int ?? 4000
      let why = a["why"] as? String ?? "manual"
      MainProbe.shared.arm(ms: ms, why: why)
      result(nil)
    case "dump":
      result(MainProbe.shared.dump())
    case "clear":
      MainProbe.shared.clear()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}
