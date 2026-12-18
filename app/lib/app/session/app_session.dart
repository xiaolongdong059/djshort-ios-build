import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/net/api.dart';
import '../license.dart';

/// 登录态 + 设备标识。
///
/// ## 设备绑定（2026-11-01 用户要求）
///
/// 「一个账号只能绑定一台设备」——用来防共享账号。落地方式：
/// · 首次启动生成 `deviceId`（16 字节随机 hex），存本地，永不变；
/// · 登录时连同账号一起发给后端，后端做「账号 ↔ deviceId」一对一绑定；
/// · 之后每个请求都带 `X-Device-Id`，后端可核对（换设备直接 401）；
/// · 冲突时后端回明确文案（含旧设备尾号），App 原样弹出，不做自动换绑
///   —— 自动抢占等于把限制做成摆设（A 踢 B、B 再踢 A，白嫖）。
class AppSession {
  static const _kToken = 'session.appToken';
  static const _kDevice = 'session.deviceId';
  static const _kAccount = 'session.account';
  static const _kPlan = 'session.plan';
  static const _kMember = 'session.member';
  static const _kExpires = 'session.expiresAt';

  /// 收藏键前缀（`fav_local_<src>`，src ∈ hg/hy/cms/pan，见 `local_fav.dart`）。
  /// 「清除全部数据」要保留它，与对话框「收藏不会被删除」保持一致。
  static const String _kFavPrefix = 'fav_local_';

  /// 本地账号凭据（2026-12-18）：没有后端的纯本地构建用它登录。
  /// 只在本机保存，不联网；「清除全部数据」也保留，方便直接重新登录。
  static const String _kLocalEmail = 'session.localAccount.email';
  static const String _kLocalPwd = 'session.localAccount.pwd';
  static const String _kLocalPrefix = 'session.localAccount.';

  static String _localHash(String pwd) {
    var h = 0x811c9dc5;
    for (final c in pwd.codeUnits) {
      h ^= c;
      h = (h * 0x01000193) & 0x7fffffff;
    }
    return '${h.toRadixString(16)}:${pwd.length}';
  }

  static String _normLocalAcc(String raw) {
    final s = raw.trim().toLowerCase();
    if (RegExp(r'^\d{5,12}$').hasMatch(s)) return '$s@qq.com';
    return s;
  }

  static bool _isLocalToken(String t) => t.startsWith('local:');

  static String deviceId = '';
  static String account = '';
  static String plan = 'free';
  static String expiresAt = '';
  static bool member = false;

  /// 服务端当前是否开着**付费墙**（2026-11-16 新增）。
  ///
  /// 龙哥拍板「先免费」：服务端 `PAYWALL=0` 时所有人可看完整版，
  /// `/api/j/user/me`、`/api/j/user/login` 返回的 `trialSeconds` 是 **0**。
  /// 客户端据此判断「非会员也不该被限制从头播 / 不许续播」。
  ///
  /// 默认 **false**：游客根本没有 `/user/me` 调用，只能靠默认值。
  /// 默认成 true 会让未登录用户一进来就被当试看用户（连续播都回 0），
  /// 与「先让用户免费用」直接冲突。将来恢复收费时服务端下发 >0 会覆盖它。
  static bool paywall = false;

  /// 我的页那一行副标题。付费墙关着 = 免费，开着 = 老口径的试看提示。
  static String get tierLine =>
      paywall ? '普通用户 · 可试看 5 分钟' : '免费使用 · 全片可用';

  static bool get loggedIn => Api.appToken.isNotEmpty;

  static final ValueNotifier<int> rev = ValueNotifier<int>(0);

  /// 登录态被服务端判定失效时 +1（token 过期 / 被别的设备顶掉 / 服务端重启丢记录）。
  ///
  /// 为什么要这个信号（2026-11-04）：原来 [refresh] 拿到 `user: null` 就直接
  /// `logout(local: true)` 静默清态，界面上什么都不说。用户刚登录完、会员权益
  /// 却突然没了，只会以为是 App 坏了 —— 实际是他手里的 token 已经在服务端失效。
  /// 现在先发信号让 UI 弹「登录已过期」，再清态。
  static final ValueNotifier<int> expired = ValueNotifier<int>(0);

  static void _bump() => rev.value++;

  /// 从服务端响应里读付费墙状态（见 [paywall]）。
  ///
  /// 以 `trialSeconds` 为准：0 = 服务端已放开（`PAYWALL=0`），>0 = 还在试看制。
  /// 缺字段时**不动**当前值，避免老服务端把状态打回默认。
  static void _readPaywall(Map<String, dynamic> m) {
    final v = m['trialSeconds'];
    if (v is num) {
      paywall = v > 0;
      return;
    }
    final b = m['paywall'];
    if (b is bool) paywall = b;
  }

  static String _randHex(int bytes) {
    final r = Random.secure();
    final b = List<int>.generate(bytes, (_) => r.nextInt(256));
    return b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  }

  /// App 启动时调用一次：恢复 token / deviceId（没有就生成）。
  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    var dev = p.getString(_kDevice) ?? '';
    if (dev.isEmpty) {
      dev = _randHex(8);
      await p.setString(_kDevice, dev);
    }
    deviceId = dev;
    Api.deviceId = dev;
    Api.appToken = p.getString(_kToken) ?? '';
    account = p.getString(_kAccount) ?? '';
    plan = p.getString(_kPlan) ?? 'free';
    member = p.getBool(_kMember) ?? false;
    expiresAt = p.getString(_kExpires) ?? '';
    _bump();
    if (Api.appToken.isNotEmpty) {
      // 静默复核一次：网站上续费/到期，App 侧要跟着变（后端 10 分钟回源一次）
      unawaited(refresh());
    }
  }

  /// 用网站账号密码登录。成功返回空串，失败返回给用户看的文案。
  static Future<String> login(String acc, String pwd) async {
    // 纯本地构建（没配 API_BASE）：走本机账号，不联网
    if (!Api.hasServer) return _localLogin(acc, pwd);
    try {
      final data = await Api.post('/api/j/user/login', {
        'account': acc,
        'password': pwd,
        'deviceId': deviceId,
      });
      return await _applyAuth(data, acc);
    } catch (e) {
      return Api.friendly(e);
    }
  }

  /// 注册（2026-11-02）：**只收 QQ 邮箱，密码 6~64 位，不发邮箱验证码**。
  ///
  /// 账号真源在站点侧，后端转发过去建号，成功后直接回 token ——
  /// 不用让用户注册完再登一次。
  ///
  /// 防刷在服务端（同 IP 5 次/时·10 次/天，同设备 3 次/天），这里只做
  /// 格式预检，省一次跨境往返。
  static Future<String> register(String email, String pwd) async {
    if (!Api.hasServer) return _localRegister(email, pwd);
    try {
      final data = await Api.post('/api/j/user/register', {
        'email': email,
        'password': pwd,
        'deviceId': deviceId,
      });
      return await _applyAuth(data, email);
    } catch (e) {
      return Api.friendly(e);
    }
  }

  /// 本地账号登录：只校验本机注册过的邮箱与密码。
  static Future<String> _localLogin(String acc, String pwd) async {
    final p = await SharedPreferences.getInstance();
    final saved = p.getString(_kLocalEmail) ?? '';
    if (saved.isEmpty) return '本机还没有账号，请先点「注册」创建';
    if (_normLocalAcc(acc) != saved) return '账号或密码不对';
    if (_localHash(pwd) != (p.getString(_kLocalPwd) ?? '')) {
      return '账号或密码不对';
    }
    await _applyLocalAuth(saved);
    return '';
  }

  /// 本地账号注册：账号只写进本机 SharedPreferences，不上传。
  static Future<String> _localRegister(String email, String pwd) async {
    final norm = _normLocalAcc(email);
    if (!RegExp(r'^[0-9A-Za-z._%+-]+@[0-9A-Za-z.-]+\.[A-Za-z]{2,}$')
        .hasMatch(norm)) {
      return '请输入有效邮箱，例如 name@example.com';
    }
    if (pwd.length < 6 || pwd.length > 64) return '密码须为 6–64 位';
    final p = await SharedPreferences.getInstance();
    // 本机只存一个账号：重新注册即覆盖旧账号（本地没有找回密码的通道）。
    await p.setString(_kLocalEmail, norm);
    await p.setString(_kLocalPwd, _localHash(pwd));
    await _applyLocalAuth(norm);
    return '';
  }

  static Future<void> _applyLocalAuth(String email) async {
    Api.appToken = 'local:$email';
    account = email;
    plan = 'free';
    member = false;
    expiresAt = '';
    paywall = false;
    final p = await SharedPreferences.getInstance();
    await p.setString(_kToken, Api.appToken);
    await p.setString(_kAccount, account);
    await p.setString(_kPlan, plan);
    await p.setBool(_kMember, member);
    await p.setString(_kExpires, expiresAt);
    _bump();
  }

  /// 登录/注册成功后落地：存 token + 账号快照。
  static Future<String> _applyAuth(Object? data, String fallbackAcc) async {
    final m = data as Map<String, dynamic>;
    Api.appToken = (m['token'] ?? '').toString();
    final u = (m['user'] as Map?)?.cast<String, dynamic>() ?? {};
    account = (u['account'] ?? fallbackAcc).toString();
    plan = (u['plan'] ?? 'free').toString();
    member = u['member'] == true;
    expiresAt = (u['expiresAt'] ?? '').toString();
    _readPaywall(m);
    final p = await SharedPreferences.getInstance();
    await p.setString(_kToken, Api.appToken);
    await p.setString(_kAccount, account);
    await p.setString(_kPlan, plan);
    await p.setBool(_kMember, member);
    await p.setString(_kExpires, expiresAt);
    _bump();
    return '';
  }

  /// 重置到「首次安装」状态：账号、会员快照、所有本地偏好一把清掉。
  ///
  /// 为什么要有（2026-11-04 用户要求）：设置页原来的「清理缓存」只删临时目录，
  /// 登录态、播放历史、预取片段都还在。用户清了缓存以为干净了，实际
  /// 游客期的 5 分钟片段仍在被复用，于是「清了缓存、也登录了，会员还是不生效」。
  ///
  /// 清的是 SharedPreferences **除下面两类之外**的全部键（token / 账号 / 会员 /
  /// 历史 / 偏好），调用方还需要另外清文件目录（封面临时目录、prefetch），
  /// 见 settings_page。
  ///
  /// **保留三类**（2026-12-08，见 `docs/PLAN-体检复核六项-代价与最小安全改法-20261208.md`
  /// A6-1 漏洞二 / 漏洞三）：
  /// · 收藏 `fav_local_<src>` —— 对话框写着「收藏不会被删除」，原来 `p.clear()`
  ///   连它一起删，而 `FavStore._cache` 还在内存里，当场看不出来，**重启就空**。
  /// · 设备码 `session.deviceId` —— 属身份，不随「清除数据」换号（重启换新号
  ///   会撞后端「一账号一设备」的绑定）。
  /// · 激活码 [License.prefKey]（2026-12-09 真机实测补的）—— 之前清完重启
  ///   `activated=false code=` 空，用户得重新输码；对话框从没说过会清激活。
  ///   盘上的码保住后，[License.resync] 再把内存授权重算一遍，两边一致。
  static Future<void> wipeAll() async {
    Api.appToken = '';
    account = '';
    plan = 'free';
    member = false;
    expiresAt = '';
    final p = await SharedPreferences.getInstance();
    // 逐键删而不是 `p.clear()`：能精确跳过「必须留下」的那几个键。
    for (final k in p.getKeys().toList()) {
      if (k.startsWith(_kFavPrefix) ||
          k.startsWith(_kLocalPrefix) ||
          k == _kDevice ||
          k == License.prefKey) {
        continue;
      }
      await p.remove(k);
    }
    // 内存与磁盘对齐：deviceId 上面被保住了，这里再写一次是兜底
    // （万一盘上本来就没这条、内存里有，写回去两者才一致）。
    if (deviceId.isNotEmpty) await p.setString(_kDevice, deviceId);
    expired.value = 0;
    _bump();
  }

  /// 拉一次 `/api/j/user/me`（会员状态以后端回源结果为准）
  static Future<void> refresh() async {
    // 本地账号没有服务端，静默跳过
    if (_isLocalToken(Api.appToken)) return;
    try {
      final data = await Api.get('/api/j/user/me');
      final m = (data as Map?)?.cast<String, dynamic>() ?? {};
      final u = (m['user'] as Map?)?.cast<String, dynamic>();
      if (u == null) {
        // 先发「过期」信号（UI 弹提示），再清本地态 —— 顺序不能反：
        // 清态会触发 `rev` 重建，UI 若先看到「已退出登录」就不会再提示原因。
        expired.value++;
        await logout(local: true);
        return;
      }
      account = (u['account'] ?? account).toString();
      plan = (u['plan'] ?? plan).toString();
      member = u['member'] == true;
      expiresAt = (u['expiresAt'] ?? '').toString();
      _readPaywall(m);
      final p = await SharedPreferences.getInstance();
      await p.setString(_kAccount, account);
      await p.setString(_kPlan, plan);
      await p.setBool(_kMember, member);
      await p.setString(_kExpires, expiresAt);
      _bump();
    } catch (_) {
      // 后端连不上：保留本地状态，别把用户踢出去
    }
  }

  /// 退出登录。
  ///
  /// **顺序很关键**（2026-11-01 用户反馈「退出登录点不了」）：
  /// 原实现先 `await` 撤销接口再清本地 —— 隧道一断就要干等 30 秒超时，
  /// 期间弹窗已关但界面仍是账号名，用户以为按钮坏了，会反复点。
  ///
  /// 现在：**先本地清态 + 立刻刷新 UI**，撤销后端 token 降级成
  /// fire-and-forget（带旧 token，5 秒超时，失败无所谓 ——
  /// 本地已经退出，token 也不在 App 里了）。
  static Future<void> logout({bool local = false}) async {
    final oldToken = Api.appToken;
    Api.appToken = '';
    account = '';
    plan = 'free';
    member = false;
    expiresAt = '';
    final p = await SharedPreferences.getInstance();
    await p.remove(_kToken);
    await p.remove(_kAccount);
    await p.remove(_kPlan);
    await p.remove(_kMember);
    await p.remove(_kExpires);
    _bump();

    if (!local && oldToken.isNotEmpty && !_isLocalToken(oldToken)) {
      // 不 await：退出必须立刻生效，撤销只是尽力而为
      unawaited(() async {
        try {
          await Api.post('/api/j/user/logout', {},
              token: oldToken, timeoutSec: 5);
        } catch (_) {}
      }());
    }
  }

  static String get planLabel {
    switch (plan) {
      case 'lifetime':
        return '永久会员';
      case 'year':
        return '年费会员';
      case 'month':
        return '月度会员';
      case 'trial':
        return '体验会员';
      default:
        return member ? '会员' : '普通用户';
    }
  }
}
