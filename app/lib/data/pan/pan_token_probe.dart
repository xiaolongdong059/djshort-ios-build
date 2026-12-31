/// 41020「转存文件token校验异常」只读定因探针（2026-12-09）。
///
/// 背景（`docs/AUDIT-403-41020转存token校验异常-20261209.md` §4.3）：
/// 点击主链把**详情页扫描时**拿到的 `share_fid_token` 配**转存时新取的**
/// `stoken` 提交给 `sharepage/save`，两把票不同源；而换源路径（只传名字、
/// 现场用本次 stoken 列目录取票）按同一规则本该能过，今天也全灭。
/// 改码之前必须先用只读探针钉住三个事实，否则是盲改：
///
///   1. 连续两次 `sharepage/token` 是否回同一把 stoken（A == B ?）；
///   2. 同一条目在两次不同 stoken 的 `detail` 里 `share_fid_token` 是否不同；
///   3. 下钻读子目录之后，同一把 stoken 再列根层，票是否被轮换。
///
/// **只打读类接口**：`sharepage/token` 与 `sharepage/detail`。
/// 不调 `save` / `mkdir` / `rename` / `file`，不往用户网盘写任何东西。
/// 输出只带票的「长度 + 8 位 sha1 前缀」，不回明文票据、不回 Cookie。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' as hgcrypto;

import '../../infra/trace.dart';
import 'pan_account.dart';
import 'pan_search.dart';
import 'quark_client.dart';

class PanTokenProbe {
  PanTokenProbe._();

  /// 票/会话号的对外呈现：长度 + 8 位哈希前缀。空串给 `-`。
  static String _tk(String s) => s.isEmpty
      ? '-'
      : '${s.length}:'
          '${hgcrypto.sha1.convert(utf8.encode(s)).toString().substring(0, 8)}';

  static String _short(String s, [int n = 12]) =>
      s.length <= n ? s : s.substring(0, n);

  /// `/s/<id>` 或整条链接 → 分享 id。
  static String sidOf(String linkOrId) {
    final m = RegExp(r'/s/([0-9a-zA-Z]+)').firstMatch(linkOrId);
    if (m != null) return m.group(1)!;
    return linkOrId.trim();
  }

  /// 探一条分享，返回逐行结果（同时进 trace 环）。
  static Future<List<String>> probeOne(String sid, String pwd) async {
    final out = <String>[];
    final ck = await PanAccount.instance.cookie();
    if (ck.isEmpty) return <String>['pantok login=empty (先粘贴网盘 Cookie)'];
    final c = QuarkClient(ck);
    final tag = 'pantok ${_short(sid)}';

    // ① 第一次取会话票 + 列根层
    final i1 = await c.shareTokenInfo(sid, passcode: pwd);
    final a = i1.stoken;
    final sw1 = Stopwatch()..start();
    final r1 = await c.shareDetail(i1.pwdId, a);
    final ms1 = sw1.elapsedMilliseconds;

    // ② 第二次取会话票 + 列根层（同一分享、紧接着）
    final i2 = await c.shareTokenInfo(sid, passcode: pwd);
    final b = i2.stoken;
    final sw2 = Stopwatch()..start();
    final r2 = await c.shareDetail(i2.pwdId, b);
    final ms2 = sw2.elapsedMilliseconds;

    out.add('$tag pwd_in=${_short(i1.pwdId)} echo_same=${i1.pwdId == sid} '
        'A=${_tk(a)} B=${_tk(b)} token_same=${a == b}');
    out.add('$tag root nA=${r1.length} nB=${r2.length} msA=$ms1 msB=$ms2');

    // ③ 同一 fid 的票：A 会话 vs B 会话
    final byFid = <String, QuarkEntry>{for (final e in r2) e.fid: e};
    var same = 0, diff = 0, empty = 0, missing = 0;
    for (final e in r1) {
      if (e.shareToken.isEmpty) empty++;
      final f = byFid[e.fid];
      if (f == null) {
        missing++;
        continue;
      }
      if (e.shareToken.isNotEmpty && e.shareToken == f.shareToken) same++;
      if (e.shareToken != f.shareToken) {
        diff++;
        if (diff <= 4) {
          out.add('$tag ticket_diff name="${e.name}" '
              'tA=${_tk(e.shareToken)} tB=${_tk(f.shareToken)}');
        }
      }
    }
    out.add('$tag ticket_cmp same=$same diff=$diff empty=$empty missing=$missing');
    final lens = <String>{for (final e in r1) '${e.shareToken.length}'}.toList()
      ..sort();
    out.add('$tag ticket_len={${lens.join(',')}} '
        'dirs=${r1.where((e) => e.isDir).length} '
        'files=${r1.where((e) => !e.isDir).length}');

    // ④ 下钻子目录（同一把 A），看子层票是否可用、耗时多少
    final dirs = r1.where((e) => e.isDir).take(2).toList();
    for (final d in dirs) {
      final sw3 = Stopwatch()..start();
      List<QuarkEntry> sub;
      try {
        sub = await c.shareDetail(i1.pwdId, a, pdirFid: d.fid);
      } catch (e) {
        out.add('$tag sub_err dir="${d.name}" $e');
        continue;
      }
      final ms3 = sw3.elapsedMilliseconds;
      final subLens = <String>{for (final e in sub) '${e.shareToken.length}'}
          .toList()
        ..sort();
      out.add('$tag sub dir="${d.name}" n=${sub.length} ms=$ms3 '
          'ticket_len={${subLens.join(',')}} '
          'dirs=${sub.where((e) => e.isDir).length} '
          'files=${sub.where((e) => !e.isDir).length}');
      final vids = sub.where((e) => !e.isDir && e.isVideo).toList();
      if (vids.isNotEmpty) {
        out.add('$tag sub_first name="${vids.first.name}" '
            'size=${vids.first.size} ticket=${_tk(vids.first.shareToken)}');
      }
    }

    // ⑤ 下钻之后再用同一把 A 列根层：票会不会被轮换
    if (dirs.isNotEmpty) {
      final sw4 = Stopwatch()..start();
      final r3 = await c.shareDetail(i1.pwdId, a);
      final ms4 = sw4.elapsedMilliseconds;
      final byFid3 = <String, QuarkEntry>{for (final e in r3) e.fid: e};
      var rotated = 0;
      for (final e in r1) {
        final f = byFid3[e.fid];
        if (f != null && f.shareToken != e.shareToken) rotated++;
      }
      out.add('$tag after_drill root n=${r3.length} ms=$ms4 rotated=$rotated');
    }

    // ⑥ 取过 B 之后，A 这把会话票还有效吗？
    //    并发风险点：用户点击取到 A 之后，后台预取又取了一次 token（B），
    //    若服务端「一发新 token 就作废旧 token」，点击那次 list/save 会全灭。
    //    这正是「换源路径 (只传名字、现场取票) 也全灭」唯一还没排除的解释。
    try {
      final sw5 = Stopwatch()..start();
      final rA = await c.shareDetail(i1.pwdId, a);
      out.add('$tag a_after_b ok n=${rA.length} ms=${sw5.elapsedMilliseconds}');
    } catch (e) {
      out.add('$tag a_after_b err $e');
    }

    trace('tool.pantok',
        'sid=${_short(sid)} same_token=${a == b} diff=$diff empty=$empty rotated=${dirs.isNotEmpty}');
    return out;
  }

  /// 入口：`id=` 或 `link=` 指定一条分享；或 `kw=` 走网盘搜索再逐条探。
  static Future<String> run({
    required String link,
    required String id,
    required String pwd,
    required String kw,
    String quality = '',
    int n = 3,
  }) async {
    final buf = StringBuffer();
    if (kw.trim().isNotEmpty) {
      List<PanHit> hits;
      try {
        hits = await PanSearch.instance.search(kw.trim());
      } catch (e) {
        return 'pantok search_err $e\n';
      }
      buf.writeln('pantok search kw=${kw.trim()} hits=${hits.length}');
      final q = quality.trim().toUpperCase();
      final pick = <PanHit>[];
      for (final h in hits) {
        if (!h.link.contains('pan.quark.cn/s/')) continue;
        if (q.isNotEmpty &&
            !('${h.title} ${h.link}'.toUpperCase().contains(q))) {
          continue;
        }
        pick.add(h);
        if (pick.length >= (n <= 0 ? 3 : n)) break;
      }
      buf.writeln('pantok picked=${pick.length}');
      for (final h in pick) {
        buf.writeln('pantok hit title="${h.title}" '
            'sid=${_short(h.shareId)} pwd=${h.passcode.isEmpty ? '-' : 'set'}');
        try {
          final lines = await probeOne(h.shareId, h.passcode);
          for (final l in lines) {
            buf.writeln(l);
          }
        } catch (e) {
          buf.writeln('pantok probe_err ${_short(h.shareId)} $e');
        }
      }
      return buf.toString();
    }

    final sid = sidOf(link.trim().isNotEmpty ? link : id);
    if (sid.isEmpty) return 'need link= or id= or kw=\n';
    try {
      final lines = await probeOne(sid, pwd.trim());
      for (final l in lines) {
        buf.writeln(l);
      }
    } catch (e) {
      buf.writeln('pantok probe_err ${_short(sid)} $e');
    }
    return buf.toString();
  }
}
