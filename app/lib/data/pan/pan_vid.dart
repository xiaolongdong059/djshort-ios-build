/// 网盘剧集的**稳定标识**（分享编号 + 剧名 → 一个 id）。
///
/// ## 为什么要有这个文件
///
/// 网盘记录现在的 id 是「运行时算出来的假 id」（Dart 的 `hashCode` 取模），
/// 有三个毛病：
///
/// 1. **不稳定**：同一个分享同一部剧，两次算出来的 id 不一定一样；
/// 2. **不可反查**：从 id 看不出是哪一条分享、哪一部剧；
/// 3. **换个进程就变**：落盘的历史记录下次启动对不上自己。
///
/// 网盘这边真正能认人的只有两样：**分享编号**（`shareId`）和**剧名**（`title`）。
/// 所以这里用确定性哈希把字符串算成 id：只要输入不变，任何时候、任何进程
/// 算出来都一样。
///
/// ## 两把尺子：分享级 / 剧级（2026-12-09）
///
/// · **分享级**（[panVid] / [panVidInt]）：`分享编号 + 剧名`。同一部剧换一条分享
///   （搜索结果重排、自动换源、别人重传）就是另一个人 —— 真机实测收藏因此
///   变成两条（`id=759888834` 与 `788275833`）。所以它**不再用于收藏/记录**，
///   只留给「按分享认人」的地方。
/// · **剧级**（[panDramaId]）：**只吃剧名**。同一部剧换分享、换进程都是同一个 id，
///   收藏/观看记录从 2026-12-09 起一律用它；分享编号降级成记录里的附加信息
///   （只存不判等）。代价是「同名不同剧」会被并成一条 —— 取舍见
///   `docs/PLAN-网盘记录按剧算id与换源失败文案-20261209.md`。
///
/// ## 纯函数、可单测
///
/// 不读盘、不读全局状态、不用 `String.hashCode`（它的值随平台/版本变）——
/// 只吃字符串。同一输入永远同一输出，所以可以直接写断言：
///
/// ```dart
/// panVid('abc123', '我的剧') == panVid(' ABC123 ', ' 我的 剧　');
/// panVid('abc123', '我的剧') != panVid('abc124', '我的剧');
/// panDramaId('我的剧') == panDramaId('我的剧(2026)');
/// ```
library;

import '../search/pan_title.dart';

/// 拼 id 时的分隔符。
///
/// 用 `\u0001` 而不是 `-` / `_`：分隔符必须**不可能出现在内容里**，
/// 否则「分享编号 A + 剧名 B」和「分享编号 A-剧名前缀 + 剧名尾」可能拼成同一串。
/// 控制字符不会出现在正常的分享编号或剧名里。
const String _sep = '\u0001';

/// id 前缀。网盘 id 与红果/黄果/影视的 `drama_<gid>` 分属两套编号，
/// 加前缀避免日志/缓存里看混。
const String panVidPrefix = 'panvid';

/// 分享编号归一：去首尾空白、去掉内部所有空白、转小写。
///
/// 分享编号是字母数字串（夸克/虎斑都是），大小写不该改变身份。
/// 只在**可读前缀**里用；哈希算的是归一后的完整串。
String normalizePanShareId(String shareId) =>
    shareId.replaceAll(RegExp(r'\s+'), '').toLowerCase();

/// 剧名归一：把所有空白（半角/全角空格、制表、换行、首尾空白）一律去掉 → 小写。
///
/// 只做「肉眼看不出差别」这一层归并：`「我的 剧」`、`「我的　剧」`、`「 我的剧 」`
/// 都是同一部；`「我的剧」` 与 `「我的剧2」` 仍是两部 —— 不猜，也不删季数/副标题。
String normalizePanTitle(String title) =>
    title.replaceAll(RegExp(r'[\s\u3000]+'), '').toLowerCase();

/// 稳定 id：`panvid_<分享编号>_<8 位十六进制哈希>`。
///
/// 前缀那段是给人看的（认得出是哪条分享），哈希那段才是判等依据。
/// 同一 `(shareId, title)` 永远得到同一个字符串。
String panVid(String shareId, String title) {
  final sid = normalizePanShareId(shareId);
  final h = _fnv1a32(_keyOf(sid, title)).toRadixString(16).padLeft(8, '0');
  // 分享编号里如果混进非字母数字（不该有），可读前缀里剔掉，别污染 id 形状。
  final shown = sid.replaceAll(RegExp(r'[^a-z0-9]'), '');
  return '${panVidPrefix}_${shown.isEmpty ? 'x' : shown}_$h';
}

/// 数值版 id：给 `HistoryItem.id`（`int`）这类只能存数字的地方用。
///
/// 取 32 位哈希的低 31 位，**始终为正**、不超过 2^31-1 —— dart2js 下的
/// double 也能精确表示（JS 安全整数上限是 2^53）。
///
/// 判等规则与 [panVid] 完全一致；两者冲突概率同量级（32 位空间）。
int panVidInt(String shareId, String title) =>
    _fnv1a32(_keyOf(normalizePanShareId(shareId), title)) & 0x7FFFFFFF;

/// 剧名 → **判等用的名字**：先过 `cleanPanTitle` 剥掉「分享之间会变」的尾巴
/// （年份 / 清晰度 / 集数 / 文件大小 / 版本规格），再取**第一个词**去掉剩下的
/// 演员名单，最后按 [normalizePanTitle] 归一。
///
/// 为什么要取第一个词（实测 `tool` 探针）：`cleanPanTitle` 只会在碰到类型词
/// （`剧情` / `战争` …）时才截断，**演员名单没有类型词可附就会留在名字里** ——
/// `兰香如故（2026）【谭松韵/刘学义】` 清完是 `兰香如故 谭松韵 刘学义`。
/// 同一部剧的两条分享，一条带演员表、一条不带，就会算出两个 id（正是要修的 bug）。
/// 取第一个词后两边都是 `兰香如故`。这个口径与 `posterTitle`（拿去豆瓣搜海报的
/// 最短片名）完全一致，不是新造的猜法。
///
/// 代价（实测 6 个关键词 × 20 条 = 120 条真实标题，见 PLAN §一）：
///
/// 1. **不同部剧的第一个词一样会被并成一条**（如 `泥面人` 与其 `泥面人 外挂`；
///    首词本身就短/泛的标题更明显）。实测 120 条里首词归并只发生 2 组、
///    且两组都是同一部剧的重复分享。
/// 2. **脏前缀标题会被切得太短**：`微短剧 …` → `微短剧`、`我用 分享了67 …` →
///    `我用`（实测 3/120 ≈ 2.5%）。这类标题本身就是广告/合集垃圾，用户不会收藏。
///
/// 权衡与兜底见 `docs/PLAN-网盘记录按剧算id与换源失败文案-20261209.md`
/// （同一套 `extra` 预留位可以随时补年份/首集名做同名消歧）。
String panDramaKey(String title) {
  final cleaned = cleanPanTitle(title).name.trim();
  final first = cleaned.split(RegExp(r'\s+')).first;
  return normalizePanTitle(first.isEmpty ? title : first);
}

/// 「按剧」算的稳定 id（2026-12-09）：**只吃剧名，不吃分享编号**。
///
/// 收藏 / 观看记录一律用它。同一部剧换一条分享算出来是同一个 id。
///
/// [extra] 是预留的「同名消歧」位：真要区分同名不同剧时，把年份 / 首集名拼进来
/// 即可，**调用点不用改签名**。现在一律传空（空串也参与哈希，但只贡献一个
/// 固定尾部，不影响判等）。
int panDramaId(String title, {String extra = ''}) =>
    _fnv1a32('${panDramaKey(title)}$_sep${normalizePanTitle(extra)}') &
        0x7FFFFFFF;

/// 哈希输入串：归一后的分享编号 + 分隔符 + 归一后的剧名。
/// [panVid] 与 [panVidInt] 必须吃同一份输入，否则两把尺子会量出不同的人。
String _keyOf(String normalizedShareId, String title) =>
    '$normalizedShareId$_sep${normalizePanTitle(title)}';

/// FNV-1a 32 位，输入按 UTF-8 字节走。
///
/// 手写而不用 `String.hashCode`：后者不承诺跨 Dart 版本 / 跨平台一致
/// （web 与 VM 实现不同），而这里的 id 要落盘、下次启动还得对得上。
int _fnv1a32(String s) {
  var h = 0x811C9DC5;
  for (final b in _utf8Bytes(s)) {
    h ^= b;
    h = (h * 0x01000193) & 0xFFFFFFFF;
  }
  return h;
}

/// 手写 UTF-8 编码，避免为一个纯函数把 `dart:convert` 拖进依赖面
/// （也保证结果不随 SDK 的编码实现浮动）。
List<int> _utf8Bytes(String s) {
  final out = <int>[];
  for (final rune in s.runes) {
    if (rune <= 0x7F) {
      out.add(rune);
    } else if (rune <= 0x7FF) {
      out.add(0xC0 | (rune >> 6));
      out.add(0x80 | (rune & 0x3F));
    } else if (rune <= 0xFFFF) {
      out.add(0xE0 | (rune >> 12));
      out.add(0x80 | ((rune >> 6) & 0x3F));
      out.add(0x80 | (rune & 0x3F));
    } else {
      out.add(0xF0 | (rune >> 18));
      out.add(0x80 | ((rune >> 12) & 0x3F));
      out.add(0x80 | ((rune >> 6) & 0x3F));
      out.add(0x80 | (rune & 0x3F));
    }
  }
  return out;
}
