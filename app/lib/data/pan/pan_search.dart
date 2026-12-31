// 网盘搜索（2026-12-03）。
//
// ## 源
//
// `GET https://api.uuuka.com/api/search?keyword=<剧名>`
//   → {"success":true,"data":{"items":[{title,source_link,type,update_time}]}}
//
// 这是从沃TV APK 里扒出来的短剧垂直库（`docs/REF-沃TV内置源逆向-20261203.md`）：
// 返回全是夸克分享链接、无鉴权、单次 <1s。参数名必须叫 `keyword`，
// 传 `kw` 会 422。
//
// 备用源 `so.252035.xyz`（限流凶）本轮**不接**：先只做夸克这一条，
// 接第二条的收益不如先把链路跑通。
//
// ## 排序（产品口径，不是"接口给什么顺序就什么顺序"）
//
//   1. 标题完全包含关键词      —— 搜「万妖图录传」不该先给「万妖谱」
//   2. 季号/集数对得上        —— 搜「第十五季」先给第十五季
//   3. 更新时间新            —— 新上传的连载更全
//   4. 要提取码的靠后        —— 多一步输入就多一次失败
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../infra/trace.dart';
import 'quark_client.dart';

/// 一条搜索结果。
class PanHit {
  const PanHit({
    required this.title,
    required this.link,
    required this.type,
    required this.updateTime,
  });

  final String title;

  /// 夸克分享链接（`https://pan.quark.cn/s/xxxx`）。
  final String link;

  /// `post` = AI短剧 / `dongman` = 漫剧 / 其它按原值显示。
  final String type;

  /// `2026-11-29 12:40:05`，可能为空。
  final String updateTime;

  /// 分享 id（`/s/` 后面那段）。
  String get shareId {
    final m = RegExp(r'/s/([0-9a-zA-Z]+)').firstMatch(link);
    return m?.group(1) ?? '';
  }

  /// 提取码：链接 `?pwd=xxxx` 或标题里「提取码：xxxx」。
  String get passcode {
    final q = RegExp(r'[?&]pwd=([0-9a-zA-Z]{4})').firstMatch(link);
    if (q != null) return q.group(1)!;
    final t = RegExp(r'提取码[:：]\s*([0-9a-zA-Z]{4})').firstMatch(title);
    return t?.group(1) ?? '';
  }

  bool get needsPasscode => passcode.isNotEmpty;

  factory PanHit.fromJson(Map m) => PanHit(
        title: '${m['title'] ?? ''}'.trim(),
        link: '${m['source_link'] ?? m['url'] ?? ''}'.trim(),
        type: '${m['type'] ?? ''}',
        updateTime: '${m['update_time'] ?? ''}',
      );
}

class PanSearch {
  PanSearch._();

  static final PanSearch instance = PanSearch._();

  static const String _base = 'https://api.uuuka.com/api/search';

  /// 搜索超时。接口实测 <1s，给 8s 是留给手机弱网。
  static const Duration _timeout = Duration(seconds: 8);

  /// 搜剧名。失败抛异常（调用方显示原文，不自己编文案）。
  Future<List<PanHit>> search(String keyword) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const <PanHit>[];
    final sw = Stopwatch()..start();
    final uri = Uri.parse(_base).replace(queryParameters: {'keyword': kw});
    // 和夸克请求共用同一个节流闸（2026-12-03）：一次「搜索→转存」本来就是
    // 串行的，两个闸只会让排查时更难对时间线。间隔 200ms 对搜索体感无影响。
    final r = await QuarkGate.run(QuarkGateKind.read, () => http
        .get(uri, headers: const {'Accept': 'application/json'})
        .timeout(_timeout));
    if (r.statusCode != 200) {
      throw Exception('搜索源返回 ${r.statusCode}');
    }
    final body = jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true));
    if (body is! Map) throw Exception('搜索源返回格式不认识');
    if (body['success'] == false) {
      throw Exception('${body['message'] ?? '搜索失败'}');
    }
    final data = body['data'];
    final items = data is Map ? data['items'] : null;
    final out = <PanHit>[];
    if (items is List) {
      for (final e in items) {
        if (e is! Map) continue;
        final h = PanHit.fromJson(e);
        // 只要夸克：这条接口理论上全是夸克，真混进别的先跳过，别让下游猜协议
        if (h.link.isEmpty || !h.link.contains('pan.quark.cn')) continue;
        out.add(h);
      }
    }
    trace('pan.search', 'kw=$kw n=${out.length} +${sw.elapsedMilliseconds}ms');
    return rank(out, kw);
  }

  /// 按产品口径排序（见文件头）。纯函数，方便回归。
  static List<PanHit> rank(List<PanHit> hits, String keyword) {
    final kw = _norm(keyword);
    final kwSeason = _seasonOf(kw);
    int score(PanHit h) {
      final t = _norm(h.title);
      var s = 0;
      if (t == kw) {
        s += 3000;
      } else if (t.contains(kw)) {
        s += 1000;
      }
      // 集数/季号：搜「第十五季」时把同季的提到前面
      if (kwSeason != null && _seasonOf(t) == kwSeason) s += 600;
      // 要提取码的靠后（多一步输入 = 多一次失败）
      if (h.needsPasscode) s -= 400;
      return s;
    }

    final list = List<PanHit>.from(hits);
    list.sort((a, b) {
      final d = score(b) - score(a);
      if (d != 0) return d;
      // 同分看时间新；解析不出来就当最旧
      return _time(b.updateTime).compareTo(_time(a.updateTime));
    });
    return list;
  }

  /// 去掉空白与常见标点，只留汉字/字母/数字：标题里「（187集）」「(2026)」
  /// 和搜索词的写法经常对不上，带上标点就永远匹配不到。
  static String _norm(String s) =>
      s.toLowerCase().replaceAll(RegExp(r'[\s（）()【】\[\]《》·,，.。:：\-_/|]'), '');

  /// 从标题里抠季号（「第十五季」→ 15，「第2季」→ 2）。没有返回 null。
  static int? _seasonOf(String s) {
    final m = RegExp(r'第([一二三四五六七八九十百零\d]+)季').firstMatch(s);
    if (m == null) return null;
    final raw = m.group(1)!;
    final n = int.tryParse(raw);
    if (n != null) return n;
    const digits = {
      '零': 0, '一': 1, '二': 2, '三': 3, '四': 4,
      '五': 5, '六': 6, '七': 7, '八': 8, '九': 9,
    };
    // 只覆盖 1~99（短剧季号不会更大）：十五 / 二十 / 二十三
    var total = 0;
    var cur = 0;
    for (final ch in raw.split('')) {
      if (ch == '十') {
        total += (cur == 0 ? 1 : cur) * 10;
        cur = 0;
      } else if (ch == '百') {
        total += (cur == 0 ? 1 : cur) * 100;
        cur = 0;
      } else if (digits.containsKey(ch)) {
        cur = digits[ch]!;
      }
    }
    total += cur;
    return total == 0 ? null : total;
  }

  static DateTime _time(String s) {
    final d = DateTime.tryParse(s.replaceFirst(' ', 'T'));
    return d ?? DateTime.fromMillisecondsSinceEpoch(0);
  }
}
