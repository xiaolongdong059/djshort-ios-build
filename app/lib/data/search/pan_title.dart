/// 网盘分享标题 → **标准片名**（对齐沃TV 搜索结果，2026-12-04 P1-1）。
///
/// ## 为什么需要
///
/// 沃TV 搜索结果里，标题几乎都是干净片名（`欢迎来龙餐馆`、
/// `欢迎来龙餐馆（臻彩）`），第二行才是 `来源 ｜ 清晰度 · 夸克 · N 组分享`。
///
/// 我们的源是网盘分享，标题就是**文件名 / 分享描述**，脏得离谱。真实样本
///（2026-12-04 从小强盘拉「欢迎来龙餐馆」173 条统计）：
///
/// ```
/// 欢迎来龙餐馆 (2026)剧情 战争 沈腾 蒋奇明 4KHQHDR60FPS 杜比视界 全音轨
/// 标题：欢迎来龙餐馆 (2026)（4K）【剧情/战争】【沈腾/蒋奇明】
/// 欢迎来龙餐馆/剧情/战争/沈腾/蒋奇明/李治廷/苇青
/// 【电影】欢迎来龙餐馆
/// 欢迎来龙餐馆‎ (2026) 4K HDR 高码率 <20D 内嵌中英双字【27GB】沈腾/蒋奇明，纯净
/// ```
///
/// 直接铺到卡片上，一屏三行全被规格词和演员名占满，同一部剧还会因为标题
/// 不同被拆成十几组。
///
/// ## 口径（保守优先：宁可少剥，不可错剥）
///
/// **步骤顺序很关键**（踩过）：分隔符必须**先归一**再判类型词 ——
/// `欢迎来龙餐馆/剧情/战争` 里 `剧情` 前面是 `/` 不是空格，先归一才截得断。
///
/// 1. 归一括号、去零宽字符；
/// 2. 括号段：版本白名单留、年份/集数/广告/规格/分类词整段丢，其余保留内容；
/// 3. **分隔符归一**（`.` `-` `_` `/` `,` `丨` … → 空格）；
/// 4. 去源加的前缀（`标题：` / `【电影】` / `<电影>` / `#电影名称：`）；
/// 5. 删技术规格 token（中文直接删，英文按边界）；
/// 6. **类型词截断**（独立 token 命中就砍掉后面全部，演员名随之消失）；
/// 7. 删孤立数字碎片、中英双名只留中文、去首尾符号；
/// 8. 清洗后不足 2 字 → 回退原始标题（宁可丑，不可空）。
library;

/// 清洗结果。
class PanTitle {
  const PanTitle({required this.name, this.year = '', this.note = ''});

  /// 干净片名（不含年份括注）。
  final String name;

  /// 四位年份，取不到为空串。
  final String year;

  /// 保留的版本括注（白名单），如 `臻彩`、`国语`。
  final String note;

  /// 卡片标题用：`片名(括注)` 或 `片名(年份)`；两者都有时优先括注。
  String get display {
    if (note.isNotEmpty) return '$name($note)';
    if (year.isNotEmpty) return '$name($year)';
    return name;
  }

  /// 分组键用：名字 + 括注（年份不参与分组 —— 同一部剧不同源标不标年份
  /// 不该拆成两组；版本括注不同才该拆）。
  String get groupKey => note.isEmpty ? name : '$name($note)';

  @override
  String toString() => display;
}

/// 版本括注白名单（其余括注一律丢或拆内容）。
const Set<String> _kNoteWhitelist = {
  '臻彩', '国语', '粤语', '双语', '国粤', '双版本', '多版本',
  '导演剪辑', '加长', '未删减', '无删减', '完整版', '重制', '修复',
  '杜比', '3d', 'imax',
};

/// 分类词（括号里出现就整段丢：`【电影】欢迎来龙餐馆`）。
const Set<String> _kCategoryWords = {
  '电影', '电视剧', '剧集', '动漫', '动画', '综艺', '纪录片', '短片',
  '美剧', '日剧', '韩剧', '港剧', '台剧', '泰剧', '英剧',
};

/// 广告段判定词（括号里出现任一 → 整段删）。
final RegExp _kAdWords = RegExp(
    r'https?://|www\.|\.com|\.cn|\.net|更多|关注|公众号|微信|qq|群|网址|下载|访问|收藏|备用');

/// 技术规格 token（按"前后是边界"匹配）。
///
/// 注意顺序：长的放前面（`hdr10` 要在 `hdr` 之前，`1080p` 要在 `1080` 之前），
/// 否则短词先把长词吃掉一半，剩下 `10`/`p` 这种碎片。
const List<String> _kSpecWords = [
  'dolbyvision', 'dolby', '杜比视界', '杜比全景声', '杜比音效', '杜比',
  'hdr10plus', 'hdr10+', 'hdr10', 'hdr', 'dv', 'sdr', '菁彩hdr',
  '2160p', '1080p', '1080i', '720p', '480p', '8k', '4k', 'uhd', 'hd',
  'bluray', 'blu-ray', 'blu ray', 'web-dl', 'web dl', 'webdl', 'webrip',
  'hdtv', 'remux', '原盘',
  'hevc', 'h265', 'h264', 'x265', 'x264', 'avc', '10bit', '8bit', 'flac',
  '高码率', '高帧率', '高码', 'hq', '60fps', '50fps', '60hz', '50hz', '120fps',
  '台粤日', '国粤日', '台粤', '双字', '中英双字', '简英', '简中', '简英双语',
  '内封', '内嵌', '简繁', '中英', '双语字幕', '中英字幕', '中字', '字幕',
  '国语', '粤语', '英语', '日语', '韩语', '台配', '国粤', '多音轨', '音轨',
  'atmos', 'ddp5.1', 'ddp', 'dd5.1', 'dts5.1', 'dts', 'aac', 'truehd', 'mp3',
  '蓝光', '超清', '高清', '标清', '原画', '修复版', '完整版', '抢先版', '枪版',
  '无水印', '收藏版', '典藏版', '纯净版', '纯净', '正式版', '流媒体', '泄露版',
  '杜比音效', '环绕声', 'hifi', '合集', '部合集',
  'mp4', 'mkv', 'avi', 'mov', 'ts', 'flv', 'wmv', 'm2ts', 'web-mkv', 'bd-mkv',
  '夸克', '百度', '阿里', '迅雷', '网盘', '云盘',
  // 真实样本里那些"说明性"的碎片（`评分：8.9 类型：剧情 主演：沈腾`）
  '更新', '菁彩', '主演', '评分', '类型', '地区', '语言', '导演', '片长',
  '已完结', '连载', '抢先', '电影', '电视剧', '剧集', '动漫', '综艺', '版',
];

/// 源加的前缀（`标题：` / `#电影名称：` / `【电影】` / `<电影>`）。
const List<String> _kPrefixWords = [
  '标题', '片名', '剧名', '名称', '资源名', '电影名称', '剧集名称',
  '电影', '电视剧', '剧集', '动漫', '综艺', '纪录片',
];

/// 地区词：只作**独立 token** 删（`中国大陆 欢迎来龙餐馆` 里的「中国大陆」），
/// 不能用无边界匹配 —— 「美国往事」「日本沉没」这种片名会被误伤。
const List<String> _kRegionWords = [
  '中国大陆', '中国香港', '中国台湾', '大陆', '港台', '欧美',
  '美国', '日本', '韩国', '法国', '英国', '德国', '印度', '泰国',
  '西班牙', '意大利', '俄罗斯', '加拿大', '澳大利亚',
];

/// 类型词：出现在标题里说明「片名到此为止」，后面是类型/演员/简介。
///
/// 只在**独立 token**（空格分隔）时才算 —— 「战争与和平」「剧情之王」这种
/// 片名本身含类型字，不会被误截。
const List<String> _kGenreWords = [
  '剧情', '喜剧', '动作', '爱情', '科幻', '悬疑', '惊悚', '恐怖', '犯罪',
  '动画', '纪录片', '奇幻', '冒险', '家庭', '古装', '武侠', '历史', '音乐',
  '歌舞', '传记', '灾难', '西部', '战争', '运动', '情色', '同性', '真人秀',
  '脱口秀', '短片', '儿童', '黑色电影', '戏曲', '综艺', '人性', '反战',
];

final RegExp _kEpisodes = RegExp(
  r'(?:全\s*\d{1,4}\s*[集话期])|(?:第\s*\d{1,4}\s*[集话期])'
  r'|(?:更新至\s*\d{1,4}\s*[集话期])|(?:更新\s*\d{1,4})'
  r'|(?:\d{1,4}\s*[-~]\s*\d{1,4}\s*集)|(?:\d{1,4}\s*[集话期])'
  r'|(?:共\s*\d{1,4}\s*部)',
);

final RegExp _kYear = RegExp(r'(?:19|20)\d{2}');

/// 主入口。
PanTitle cleanPanTitle(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return const PanTitle(name: '');

  // 0. 去零宽字符（真实样本里 `欢迎来龙餐馆‎ (2026)` 中间夹了 U+200E）
  s = s.replaceAll(RegExp('[\u200b\u200c\u200d\u200e\u200f\ufeff]'), '');

  // 1. 全角括号归一（后面全部按半角处理）
  s = s
      .replaceAll('【', '[')
      .replaceAll('】', ']')
      .replaceAll('（', '(')
      .replaceAll('）', ')')
      .replaceAll('《', '')
      .replaceAll('》', '')
      .replaceAll('「', '')
      .replaceAll('」', '')
      .replaceAll('<', ' ')
      .replaceAll('>', ' ');

  // 2. 抽年份（先抽再删括号，避免年份跟着广告段一起没了）
  var year = '';
  final ym = _kYear.firstMatch(s);
  if (ym != null) year = ym.group(0)!;

  // 3. 括号段处理
  var note = '';
  s = s.replaceAllMapped(RegExp(r'\[([^\]]*)\]|\(([^)]*)\)'), (m) {
    final inner = (m.group(1) ?? m.group(2) ?? '').trim();
    if (inner.isEmpty) return ' ';
    final low = inner.toLowerCase();
    if (_kNoteWhitelist.contains(low)) {
      note = inner;
      return ' ';
    }
    if (RegExp(r'^(?:19|20)\d{2}$').hasMatch(inner)) return ' ';
    if (RegExp(r'^\d{1,4}\s*[集话期部]?$').hasMatch(inner)) return ' ';
    if (_kCategoryWords.contains(low)) return ' ';
    if (_kAdWords.hasMatch(low)) return ' ';
    if (_looksLikeSpec(inner)) return ' ';
    // 括号里是「剧情/战争」「沈腾/蒋奇明」这类：拆成空格，让后面的类型截断接住
    return ' $inner ';
  });

  // 4. **先把分隔符归一**（`/` `,` `丨` `|` 都变空格）——
  //    类型截断靠空格判 token，这一步必须在前。
  s = s.replaceAll(RegExp(r'[.\-_|/\\+~,，、:：;；!！?？*#"“”丨]'), ' ');
  s = s.replaceAll(RegExp('[\u0027\u2018\u2019]'), ' ');
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();

  // 5. 去源加的前缀（可能在开头重复出现，循环几次）
  for (var i = 0; i < 3; i++) {
    var changed = false;
    for (final w in _kPrefixWords) {
      final re = RegExp('^' + RegExp.escape(w) + r'(?=\s|$)');
      if (re.hasMatch(s)) {
        s = s.replaceFirst(re, '').trim();
        changed = true;
      }
    }
    if (!changed) break;
  }

  // 6. 删集数
  s = s.replaceAll(_kEpisodes, ' ');
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();

  // 7. 删技术规格 token + 文件大小（`162.9G` / `9.05GB`）
  s = _stripSpec(s);
  s = s.replaceAll(
      RegExp(r'\d{1,5}(?:\.\d{1,2})?\s*(?:gb|g|tb|t|mb|m)(?![a-z])',
          caseSensitive: false),
      ' ');
  s = s.replaceAll(RegExp(r'[.\-_|]'), ' ');
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();

  // 7.5 删残留年份（`肖申克的救赎 1994` 里的 1994；年份已单独存了）
  s = s.replaceAll(RegExp(r'(?<!\d)(?:19|20)\d{2}(?!\d)'), ' ');

  // 7.8 删地区词（只在独立 token 时删）
  for (final r in _kRegionWords) {
    s = s.replaceAll(
        RegExp(r'(?:^|\s)' + RegExp.escape(r) + r'(?=\s|$)'), ' ');
  }
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();

  // 8. 类型词截断：`欢迎来龙餐馆 剧情 战争 沈腾 蒋奇明` → `欢迎来龙餐馆`
  for (final g in _kGenreWords) {
    final re = RegExp(r'(?:^|\s)' + RegExp.escape(g) + r'(?=\s|$)');
    final m = re.firstMatch(s);
    if (m != null && m.start > 0) {
      final head = s.substring(0, m.start).trim();
      if (head.length >= 2) {
        s = head;
        break;
      }
    }
  }

  // 9. 删孤立碎片：纯数字（`台粤日3音轨` 剩的 `3`）和单字母（`H.264` 剩的 `H`）
  s = s.replaceAll(RegExp(r'(?:^|\s)\d{1,3}(?=\s|$)'), ' ');
  s = s.replaceAll(RegExp(r'(?:^|\s)[A-Za-z](?=\s|$)'), ' ');
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();

  // 10. 中英双名只留中文（`001 肖申克的救赎 The Shawshank Redemption`）
  if (_hasCjk(s)) {
    s = s.replaceAllMapped(
        RegExp(r'[A-Za-z][A-Za-z0-9]*(?:\s+[A-Za-z][A-Za-z0-9]*)*'), (m) {
      final w = m.group(0)!.trim();
      return w.length >= 4 ? ' ' : m.group(0)!;
    });
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  // 11. 去前导编号 + 首尾非文字符号
  // 前导编号：真实见过 5 位的（`30809 春深锁双阙 陈云廷 &陈小瑜`），放宽到 6 位
  s = s.replaceFirst(RegExp(r'^\d{1,6}\s+(?=[^\d\s])'), '').trim();
  s = s.replaceAll(RegExp(r'^[^\w\u4e00-\u9fff]+'), '').trim();
  s = s.replaceAll(RegExp(r'[^\w\u4e00-\u9fff]+$'), '').trim();

  // 12. 兜底：清洗后太短就回退（取原始标题第一段）
  if (_cjkLen(s) < 2) {
    final first = raw.split(RegExp(r'[\s\-\|_]')).first.trim();
    final fallback = first.isEmpty ? raw.trim() : first;
    return PanTitle(name: fallback, year: year, note: note);
  }

  // 13. 太长（>40 字）截到 40
  if (s.length > 40) s = s.substring(0, 40).trim();

  return PanTitle(name: s, year: year, note: note);
}

/// 一个括号内容是否"含规格词"（是 → 这段可以整段丢）。
bool _looksLikeSpec(String inner) {
  final stripped = _stripSpec(inner);
  if (stripped != inner) return true;
  final t = inner.toLowerCase().replaceAll(RegExp(r'[\s.\-_|,，/+&]+'), ' ');
  return t
      .replaceAll(RegExp(r'\d+(?:\.\d+)?\s*(?:gb|g|tb|t|mb|m)?\s*'), '')
      .trim()
      .isEmpty;
}

/// 把规格词从串里删掉（返回新串；没命中就原样返回）。
///
/// 中文词**不能**用 `[a-z0-9]` 做边界 —— 中文之间没有空格，
/// `高码率HDR杜比视界` 连在一起，lookbehind 看到 `R` 就判失败。
String _stripSpec(String src) {
  var t = src;
  for (final w in _kSpecWords) {
    final re = _hasCjk(w)
        ? RegExp(RegExp.escape(w), caseSensitive: false)
        : RegExp('(?<![a-z0-9])${RegExp.escape(w)}(?![a-z0-9])',
            caseSensitive: false);
    t = t.replaceAll(re, ' ');
  }
  return t;
}

/// 是否含中文（决定"中英双名要不要砍掉英文那半"）。
bool _hasCjk(String s) {
  for (final r in s.runes) {
    if (r >= 0x4E00 && r <= 0x9FFF) return true;
  }
  return false;
}

/// 计"有效字数"：中日韩字符 + 字母数字，标点不算。
int _cjkLen(String s) {
  var n = 0;
  for (final r in s.runes) {
    if (r > 0x2E80) {
      n++; // CJK 及全角区
    } else if ((r >= 0x30 && r <= 0x39) ||
        (r >= 0x41 && r <= 0x5A) ||
        (r >= 0x61 && r <= 0x7A)) {
      n++;
    }
  }
  return n;
}
