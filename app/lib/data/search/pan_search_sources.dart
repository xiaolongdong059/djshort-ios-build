/// 多源网盘搜索 —— 源定义与解析（2026-12-03 阶段 2 步骤 6）。
///
/// ## 源清单（任务书 §4.2 实测结论）
///
/// | 源 | 接口 | 特点 |
/// |---|---|---|
/// | 云库宝（PanSou 部署） | `GET https://yunkubao.com/api/search?kw=` | 105 条，不限流，**主源** |
/// | PanSou 官方站 | `GET https://so.252035.xyz/api/search?kw=` | 42 条，限流凶（连打 3~4 次 403），**备源** |
/// | uuuka（短剧垂直） | `GET https://api.uuuka.com/api/search?keyword=` | 20 条，不限流，只覆盖短剧 |
/// | qixipan（聚盘搜） | `GET https://qixipan.com/?s=` | SSR，51KB HTML 直接含夸克链 |
/// | 盘搜搜（沃TV「盘小子」同款 SSR） | `GET https://www.wangpansou.com/search.php?kw=` | 长视频覆盖，卡片 `card-title` a 标签直出标题+链接 |
///
/// ## 盘搜搜（12-03 curl 实测 n=2）
///
/// 沃TV 结果页来源名「盘小子」实际来自 `www.wangpansou.com` 的 SSR 搜索页
///（它的公开 API 不开放，`/api/search` 一律 400 空；沃TV 自己走的也是
/// HTML 解析适配器 `builtin://cloud-html`）。我们直接解析它的 SSR 结果：
///
/// · `两京十五日` → 10 卡、8 条夸克，首条 `两京十五日 /s/c3ab61ab10ba?pwd=aju4`；
/// · `八仙` → 16 卡、7 条夸克（含「八仙！【正式版】全集」）。
///
/// 结构（n=2 稳定）：`<li class="card">` → `h2.card-title > a[href=夸克链]`，
/// 提取码在 href 的 `?pwd=` 参数或文本「提取码」里。页面里还有 badge
/// 「夸克网盘」，我们只收 href 是 pan.quark.cn 的（过滤百度/迅雷 tab）。
///
/// ## 字段口径（诚实版）
///
/// uuuka 的条目形状 12-03 真机实测过（`pan_search.dart` 在用）。
/// yunkubao 的 `merged_by_type` 结构实测过，但**条目内部字段名本机网络不通没法
/// 复核**（沙箱 curl 返回 0 字节）——解析按 PanSou 协议通识写，字段名做了
/// 多拼容忍（title/name、link/url/share_link/source_link、pwd/passcode/password），
/// 真机验收时如果 0 条，优先查这里（标 `Assumed`）。
library;

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:html/parser.dart' as html_parser;

import '../../infra/trace.dart';

/// 一条原始分享（一个夸克分享链接）。
class RawShare {
  const RawShare({
    required this.title,
    required this.link,
    this.pwd = '',
    this.updateTime = '',
    required this.source,
    this.cover = '',
    this.verified = false,
  });

  final String title;
  final String link;
  final String pwd;

  /// `2026-11-29 12:40:05` 式，可空。
  final String updateTime;

  /// 来源名（云库宝 / uuuka / 聚盘搜…）。
  final String source;

  /// **源自带的封面 URL**（2026-12-04 照抄沃TV：它的海报就是源给的，
  /// 不走豆瓣搜索 —— 所以能做到「全都有图、零延迟」）。
  /// 目前只有爱盼的 `cover` 能拿到；其余源没有这个字段。
  final String cover;

  /// 源站自己已探活并确认「这条活得下来」（小强盘 `state: "ok"`）。
  ///
  /// 2026-12-05 实测：小强盘响应里有两个块 ——
  /// `local`（1 组 / 150 条链接，**带 state**：2 条 ok + 148 条 untested）
  /// 和 `remote`（369 组 / 369 条，**完全没有 state 字段**）。
  /// 旧代码只读 `remote`，等于把带探活的那块整个跳过了。
  /// 这个标记只作排序加分，不冒充真探活（真探活仍是详情页 `probeShare`）。
  final bool verified;

  String get shareId {
    final m = RegExp(r'/s/([0-9a-zA-Z]+)').firstMatch(link);
    return m?.group(1) ?? '';
  }

  bool get isQuark => link.contains('pan.quark.cn') && shareId.isNotEmpty;
}

/// 抓取函数签名（测试注入桩用）。返回 (statusCode, bodyBytes)。
typedef ShareFetcher = Future<(int, List<int>)> Function(Uri uri);

/// 一个搜索源。
abstract class SearchSource {
  const SearchSource({required this.name});

  /// 展示用来源名（结果行「来源｜清晰度｜组数」的第一段）。
  final String name;

  /// 同一源两次请求的最小间隔（2026-12-04）。
  ///
  /// 默认 1 秒（聚合层会**等**到满 1 秒再发）；超过 2 秒的源语义变成
  /// 「冷却中本轮直接跳过」—— 这类源是**硬限流**（不二尘：连续 3~5 次就
  /// 返回空列表），干等只会让用户白等。
  Duration get minGap => const Duration(seconds: 1);

  /// 搜一个关键词。失败抛异常（聚合层决定轮换）。
  Future<List<RawShare>> search(String keyword, {ShareFetcher? fetch});
}

/// 抓取 + 状态码检查的公共实现。
Future<String> _fetchBody(Uri uri, ShareFetcher? fetch) async {
  final f = fetch ?? _liveFetch;
  final (status, bytes) = await f(uri);
  if (status == 403 || status == 429) {
    throw RateLimitedException('源限流 HTTP $status');
  }
  if (status != 200) {
    throw SourceHttpException('源返回 HTTP $status');
  }
  return utf8.decode(bytes, allowMalformed: true);
}

Future<(int, List<int>)> _liveFetch(Uri uri) async {
  // 2026-12-05：**必须带 Referer**。不带时 PanSou 官方站直接 403 ——
  // 这就是我们搜「兰香如故」时它 0 条 / 403 的真正原因
  //（带 Referer 同一个词 200 / 313KB / 295 条）。
  final r = await http.get(uri, headers: {
    'Accept': 'application/json, text/html, */*',
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
    'Referer': '${uri.scheme}://${uri.host}/',
  }).timeout(const Duration(seconds: 15));
  return (r.statusCode, r.bodyBytes);
}

/// 源限流（聚合层按 1/2/4s 退避 + 轮换处理）。
class RateLimitedException implements Exception {
  const RateLimitedException(this.msg);
  final String msg;
  @override
  String toString() => msg;
}

class SourceHttpException implements Exception {
  const SourceHttpException(this.msg);
  final String msg;
  @override
  String toString() => msg;
}

class TruncatedJsonException implements Exception {
  const TruncatedJsonException();
  @override
  String toString() => '响应被截断';
}

// ── PanSou 协议（云库宝 / 官方站）────────────────────────────────────

class PanSouSource extends SearchSource {
  const PanSouSource({required super.name, required this.host});

  final String host;

  @override
  Future<List<RawShare>> search(String keyword, {ShareFetcher? fetch}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final uri =
        Uri.parse('$host/api/search').replace(queryParameters: {'kw': kw});
    // 2026-12-04 真机：PanSou 时好时坏（400 / 超时 / 11 条），
    // 而它是**最后一个回**的源，15 秒上限会把"全部完成"拖到最后一刻。
    // 单独给 8 秒：拿不到就这轮放弃，别拖累收尾。
    var body =
        await _fetchBody(uri, fetch).timeout(const Duration(seconds: 15));
    // 任务书 §4.2：so.252035 有时回半截 JSON —— 截断重试一次。
    Map? js;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        js = jsonDecode(body) as Map;
        break;
      } catch (_) {
        if (attempt == 1) throw const TruncatedJsonException();
        body = await _fetchBody(uri, fetch)
            .timeout(const Duration(seconds: 15));
      }
    }
    // 2026-12-05 打点：排查「手机端 200 但 n=0」。
    trace('pansou.raw',
        'len=${body.length} head=${body.length > 60 ? body.substring(0, 60) : body}');
    final data = js!['data'];
    if (data is! Map) {
      trace('pansou.bad', 'data type=${data.runtimeType}');
      return const [];
    }
    final merged = data['merged_by_type'];
    if (merged is! Map) {
      trace('pansou.bad', 'merged type=${merged.runtimeType} keys=${data.keys.toList()}');
      return const [];
    }
    trace('pansou.quark',
        'n=${(merged['quark'] as List? ?? const []).length}');
    // 只取夸克（转存链路只支持夸克）；别的类型丢弃并打点，方便排查。
    final out = <RawShare>[];
    for (final e in (merged['quark'] as List? ?? const [])) {
      if (e is! Map) continue;
      final s = _rawOf(e, name);
      if (s.isQuark) out.add(s);
    }
    return out;
  }

  static RawShare _rawOf(Map m, String source) =>
      rawShareOfPansou(m, source);
}

// ── uuuka（短剧垂直，复用 pan_search 的形状）─────────────────────────

class UuukaSource extends SearchSource {
  const UuukaSource() : super(name: 'uuuka');

  @override
  Future<List<RawShare>> search(String keyword, {ShareFetcher? fetch}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final uri =
        Uri.parse('https://api.uuuka.com/api/search').replace(queryParameters: {
      'keyword': kw,
    });
    final body = await _fetchBody(uri, fetch);
    final js = jsonDecode(body);
    if (js is! Map) return const [];
    if (js['success'] == false) {
      throw SourceHttpException('${js['message'] ?? '搜索失败'}');
    }
    final data = js['data'];
    final items = data is Map ? data['items'] : null;
    final out = <RawShare>[];
    if (items is List) {
      for (final e in items) {
        if (e is! Map) continue;
        final s = RawShare(
          title: _str(e, const ['title']),
          link: _str(e, const ['source_link', 'url', 'link']),
          pwd: '',
          updateTime: _str(e, const ['update_time']),
          source: name,
        );
        if (s.isQuark) out.add(s);
      }
    }
    return out;
  }
}

// ── qixipan（SSR，HTML 解析）────────────────────────────────────────

class QixipanSource extends SearchSource {
  const QixipanSource() : super(name: '聚盘搜');

  @override
  Future<List<RawShare>> search(String keyword, {ShareFetcher? fetch}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final uri = Uri.parse('https://qixipan.com/')
        .replace(queryParameters: {'s': kw});
    final body = await _fetchBody(uri, fetch);
    return parseQixipan(body, source: name);
  }

  /// 纯函数（可单测）：HTML → 分享列表。
  ///
  /// ## 2026-12-04 真机复盘（「聚盘搜 n=0」查因）
  ///
  /// 结论：**源没废，是解析器写错了**。
  ///
  /// · 它是 WordPress（Dux 主题），条目容器 `<article class="excerpt">`，
  ///   标题在 `h2 > a`，而**夸克链接在 `<p class="note">` 的正文文本里**，
  ///   根本不在 `a` 标签上 —— 旧实现只遍历 `<a>`，所以永远 0 条。
  /// · 另一个坑：搜不到时页面会渲染「最新文章」列表（同样 4 个 `article`），
  ///   那些也带夸克链接，会被误当成结果。判据是页面里有「没有找到」。
  ///
  /// 实测：`泥面人` → 0 条（它库里没这片，页面有「没有找到」）；
  /// `和平饭店` → 1 条（链接在 `p.note` 里）。
  static List<RawShare> parseQixipan(String html, {required String source}) {
    final doc = html_parser.parse(html);
    final out = <RawShare>[];
    final seen = <String>{};
    // 0 结果页会把「最新文章」当列表渲染，必须先判掉
    if (html.contains('没有找到') ||
        html.contains('未找到') ||
        html.contains('Nothing Found')) {
      return out;
    }
    for (final art in doc.querySelectorAll('article.excerpt')) {
      final h = art.querySelector('h2');
      final a = art.querySelector('h2 a');
      final title = (a?.text ?? h?.text ?? '').trim();
      if (title.isEmpty) continue;
      final note = art.querySelector('p.note')?.text ?? art.text;
      for (final m
          in RegExp(r'pan\.quark\.cn/s/([0-9a-zA-Z]+)').allMatches(note)) {
        final id = m.group(1)!;
        if (!seen.add(id)) continue;
        out.add(RawShare(
          title: title,
          link: 'https://pan.quark.cn/s/$id',
          pwd: _pwdOf(note),
          updateTime: '',
          source: source,
        ));
      }
    }
    return out;
  }

  static String _pwdOf(String text) {
    final m =
        RegExp(r'(?:提取码|密码)[:：]?\s*([0-9a-zA-Z]{4})').firstMatch(text);
    return m?.group(1) ?? '';
  }
}

// ── 虎斑（xhban.xyz:20720，沃TV 结果页的常客）──────────────────────
//
// ## 2026-12-04 从 PanSou 的 `plugin/huban/huban.go`（703 行）里挖出来的
//
// 沃TV **没有服务器** —— 它把 PanSou 的 Go 插件**用 Dart 重写了一遍**
//（so 里 `_detailHunhePan`/`_searchAiPan` 这些方法名 + 注释里的
//  `github.com/fish2018/pansou/blob/.../plugin/huban/huban.go` 都是证据）。
// 所以正确做法不是接服务，是**照抄这段解析逻辑**。
//
// 两步（和 Go 版一致）：
//
// 1. 搜索页 `GET /index.php/vod/search/wd/<词>.html`（苹果 CMS）
//    ```html
//    <div class="module-search-item">
//      <img data-src="https://pic3.yzzyimg.online/upload/vod/…jpg">   ← 封面
//      <a class="video-serial" href="/vod/detail/id/503821.html">NF 4K</a>  ← 版本
//      <h3><a href="/vod/detail/id/503821.html">黑球</a></h3>          ← 标题
//    ```
// 2. 详情页 `GET /index.php/vod/detail/id/<id>.html`
//    ```html
//    <a data-clipboard-text="https://pan.quark.cn/s/03959880e701">   ← 网盘链接
//    ```
//
// **封面来自源站**（`pic3.yzzyimg.online`），不走豆瓣 —— 这就是沃TV
// 「21 条 20 张图」的真相。
class HubanSource extends SearchSource {
  const HubanSource({this.base = 'http://xhban.xyz:20720', String name = '虎斑'})
      : super(name: name);

  /// 站点根。HTTP + 非标准端口，`AndroidManifest` 已开 `usesCleartextTraffic`。
  ///
  /// **闪电（shandian）和虎斑是同一套苹果 CMS 模板**（`huban.go` 与
  /// `shandian.go` 的搜索/详情路径逐字相同，只是 base 不同），
  /// 所以同一个类实例化两次就多一个源 —— 2026-12-04 实测
  /// `http://sd.sduc.site/index.php/vod/search/wd/黑球.html` 返回 200 / 11KB。
  final String base;

  /// 最多为几个条目取详情（每个一次 HTML 请求）。
  static const int maxDetail = 6;

  @override
  Future<List<RawShare>> search(String keyword, {ShareFetcher? fetch}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final uri = Uri.parse(
        '$base/index.php/vod/search/wd/${Uri.encodeComponent(kw)}.html');
    final html = await _fetchBody(uri, fetch);
    final items = parseHubanList(html);
    if (items.isEmpty) return const [];

    final lists = await Future.wait(items.take(maxDetail).map((it) async {
      try {
        final d = await _fetchBody(
            Uri.parse('$base/index.php/vod/detail/id/${it.id}.html'), fetch);
        return parseHubanDetail(d, title: it.title, cover: it.cover, source: name);
      } catch (_) {
        return const <RawShare>[];
      }
    }));
    return [for (final l in lists) ...l];
  }

  /// 纯函数（可单测）：搜索页 → `(id, 标题, 封面)` 列表。
  static List<({String id, String title, String cover})> parseHubanList(
      String html) {
    final doc = html_parser.parse(html);
    final out = <({String id, String title, String cover})>[];
    for (final el in doc.querySelectorAll('.module-search-item')) {
      final a = el.querySelector('h3 a');
      final title = (a?.text ?? '').trim();
      final href = a?.attributes['href'] ?? '';
      final id = RegExp(r'/vod/detail/id/(\d+)').firstMatch(href)?.group(1) ?? '';
      if (id.isEmpty || title.isEmpty) continue;
      final cover =
          (el.querySelector('.module-item-pic img')?.attributes['data-src'] ?? '')
              .trim();
      out.add((id: id, title: title, cover: cover));
    }
    return out;
  }

  /// 纯函数（可单测）：详情页 → 分享列表（带封面）。
  static List<RawShare> parseHubanDetail(String html,
      {required String title, String cover = '', required String source}) {
    final doc = html_parser.parse(html);
    final out = <RawShare>[];
    final seen = <String>{};
    for (final a in doc.querySelectorAll('[data-clipboard-text]')) {
      final u = (a.attributes['data-clipboard-text'] ?? '').trim();
      final m = RegExp(r'pan\.quark\.cn/s/([0-9a-zA-Z]+)').firstMatch(u);
      if (m == null) continue;
      final id = m.group(1)!;
      if (!seen.add(id)) continue;
      out.add(RawShare(
        title: title,
        link: 'https://pan.quark.cn/s/$id',
        pwd: '',
        updateTime: '',
        source: source,
        cover: cover,
      ));
    }
    return out;
  }
}

// ── 不二尘（buerchen.top，沃TV 的「不二尘」源）──────────────────────
//
// ## 2026-12-04 逆向结论：**不用破它的加密**
//
// 它的 `/api2/content` 接口给的 `quarkLink` 是 `IV:密文` 的 AES-CBC 密文
//（每次请求 IV 都变），密钥在前端异步 chunk 里，一度以为要破。
// 但它首页搜索框提交的是**服务端路由**：
//
//   GET https://buerchen.top/s/<关键词>.html
//
// 这个页面是 SSR 的，**链接已经是明文**，形如：
//
// ```html
// <div class="btn" @click.stop="copyText($event,'🔥侦战 (2026)（4K正式版）【动作/悬疑/犯罪】',
//                                       'https://pan.quark.cn/s/a12f9116177d','')">
// ```
//
// 所以直接解析 SSR 页面即可，一次请求拿标题 + 链接 + 提取码。
class BuerchenSource extends SearchSource {
  const BuerchenSource({
    this.host = 'buerchen.top',
    String name = '不二尘',
    this.gapSeconds = 60,
  }) : super(name: name);

  /// 站点域名。**海豚搜（www.haitunsou.com）用的是同一套 PHP 模板**，
  /// `/s/<词>.html` + `copyText($event,标题,链接,码)` 完全一致 ——
  /// 2026-12-04 实测，所以同一个类实例化两次即可多一个源。
  final String host;

  /// 最小请求间隔。
  ///
  /// 不二尘实测：连续 3~5 次后页面返回「空列表」（`len` 从 101927 掉到 98277，
  /// HTTP 仍 200，看不出报错），所以 60 秒；
  /// 海豚搜同模板但没测出限流（0.4 秒响应），给 10 秒。
  final int gapSeconds;

  @override
  Duration get minGap => Duration(seconds: gapSeconds);

  @override
  Future<List<RawShare>> search(String keyword, {ShareFetcher? fetch}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final uri =
        Uri.parse('https://$host/s/${Uri.encodeComponent(kw)}.html');
    final body = await _fetchBody(uri, fetch);
    return parseBuerchen(body, source: name);
  }

  /// 纯函数（可单测）：SSR HTML → 分享列表。
  ///
  /// `copyText($event,'标题','链接','提取码')` 是它页面上每个「复制」按钮的
  /// 内联调用，参数顺序固定。同一条会出现两次（悬浮层 + 按钮），按 shareId 去重。
  static List<RawShare> parseBuerchen(String html, {required String source}) {
    // raw 三引号：正则里同时有 `\s` 和 `$`，普通字符串会被 Dart 当成转义/插值
    final re = RegExp(
        r'''copyText\(\s*\$event\s*,\s*'([^']*)'\s*,\s*'([^']*)'\s*,\s*'([^']*)'\s*\)''');
    final out = <RawShare>[];
    final seen = <String>{};
    for (final m in re.allMatches(html)) {
      final title = m.group(1)!.trim();
      final url = m.group(2)!.trim();
      var pwd = m.group(3)!.trim();
      final sm = RegExp(r'pan\.quark\.cn/s/([0-9a-zA-Z]+)').firstMatch(url);
      if (sm == null) continue;
      final id = sm.group(1)!;
      // 2026-12-05：提取码有时在 URL 里、不在第 3 个参数。
      // 云搜（wpys.cc）就是这种：`.../s/ceac22f499dd?pwd=8888` + 第 3 参为空。
      // 不兜底的话 pwd 是空串，转存时 shareToken 直接失败。
      if (pwd.isEmpty) {
        final q = RegExp(r'[?&]p(?:wd)?=([0-9a-zA-Z]{4})').firstMatch(url);
        pwd = q?.group(1) ?? '';
      }
      if (!seen.add(id)) continue;
      if (title.isEmpty) continue;
      out.add(RawShare(
        title: title,
        link: 'https://pan.quark.cn/s/$id',
        pwd: pwd,
        updateTime: '',
        source: source,
      ));
    }
    return out;
  }
}

// ── 秒搜鸭（msouy.com，沃TV `miov1/search` 同源）──────────────────────
//
// 2026-12-05 实测（本机 curl + 真机对照沃TV 1.1.99）：
//
//   `GET https://msouy.com/miov1/search?keyword=<词>`
//
// | 项 | 值 |
// |---|---|
// | 参数名 | **`keyword`**（传 `kw` 会 400「关键词不能为空」） |
// | 鉴权 | **无**。站点首页挂着自研人机验证（`/verify`），但它只挡页面， |
// |      | 只对 `/share/` 前缀要 `X-Page-Ticket`；`/miov1/` 直接放行 |
// | 格式 | **SSE 流**，不是纯 JSON |
// | 耗时 | 0.41 ~ 0.59s（n=6） |
//
// 原始返回（兰香如故）：
// ```
// event: snapshot
// data: {"merged_by_type":{"quark":[{"url":"https://pan.quark.cn/s/f92abe079279",
//        "note":"兰香如故 (2026) 完结47集","keyword":"兰香如故",
//        "stream_key":"quark|https://pan.quark.cn/s/f92abe079279"}]},"total":1}
// event: done
// data: {"total":1}
// ```
//
// **一个词只给 1 条**，不是量源 —— 但那条几乎「整理好了一部」：
// 兰香如故→47 个 mkv 正片；两京十五日→4K HDR 60帧；再婚皇后→杜比视界；
// 凡人修仙传→34 个 mp4。零音频、零空壳（6 个词逐个下钻 2 层验过）。
//
// 所以定位是「保底一条能播的」，不是替代盘搜。
class MsouySource extends SearchSource {
  const MsouySource() : super(name: '秒搜鸭');

  @override
  Future<List<RawShare>> search(String keyword, {ShareFetcher? fetch}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final uri = Uri.parse('https://msouy.com/miov1/search')
        .replace(queryParameters: {'keyword': kw});
    final body =
        await _fetchBody(uri, fetch).timeout(const Duration(seconds: 12));
    final out = <RawShare>[];
    final seen = <String>{};
    // SSE：一屏里可能有多条 `data:` 行（snapshot / done / 心跳）。
    for (final block in body.split('\n\n')) {
      for (final line in block.split('\n')) {
        if (!line.startsWith('data:')) continue;
        Map? js;
        try {
          js = jsonDecode(line.substring(5).trim()) as Map;
        } catch (_) {
          continue; // done 事件、心跳、畸形行
        }
        final merged = js['merged_by_type'];
        if (merged is! Map) continue;
        for (final e in (merged['quark'] as List? ?? const [])) {
          if (e is! Map) continue;
          final u = '${e['url'] ?? ''}'.trim();
          final title = '${e['note'] ?? e['keyword'] ?? ''}'.trim();
          if (!u.contains('pan.quark.cn/s/') || title.isEmpty) continue;
          if (!seen.add(u)) continue;
          out.add(RawShare(
            title: title,
            link: u,
            pwd: '${e['pwd'] ?? ''}'.trim(),
            source: name,
          ));
        }
      }
    }
    trace('msouy.quark', 'n=${out.length}');
    return out;
  }
}

// ── 小强盘（xiaoqiang.it.com，沃TV 的聚合源之一）────────────────────
//
// 2026-12-04 从沃TV 的 so 里挖出域名 `xiaoqiang.it.com/search.html`，
// 再用 Chrome 抓 XHR 拿到**开放 JSON API**（不需要 cookie、不需要 Referer、
// 没有签名）：
//
//   GET https://xiaoqiang.it.com/s/api/search?kw=<词>
//
// 响应（实测 32KB / **793ms**，比爱盼快 5 倍）：
// ```json
// {"source":"all","ms":793,
//  "remote":[{"w":"泥面人","cat":"综合","disk":"quark",
//             "ls":[{"d":"quark","u":"https://pan.quark.cn/s/dae988729c82","p":""}],
//             "nw":"2026-12-04","src":"melost"}]}
// ```
// `w` 标题、`ls[].u` 网盘链接、`ls[].p` 提取码、`nw` 更新日期、`src` 它自己的上游。
//
// **这条是「照抄沃TV」最直接的收获**：沃TV 快，不是它手快，是它用了一个
// 已经把 melost 等多个来源聚合好的站 —— 一次请求顶我们打五个源。
class XiaoqiangSource extends SearchSource {
  const XiaoqiangSource() : super(name: '小强盘');

  @override
  Future<List<RawShare>> search(String keyword, {ShareFetcher? fetch}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final uri = Uri.parse('https://xiaoqiang.it.com/s/api/search')
        .replace(queryParameters: {'kw': kw});
    final body = await _fetchBody(uri, fetch);
    Map? js;
    try {
      js = jsonDecode(body) as Map;
    } catch (_) {
      // 2026-12-05：响应能到 234KB，被截断是常态（本机 curl 实测撞到过
      // `Unterminated string`）。截断就正则捞链接，总比整源归零强。
      return _salvageQuarkLinks(body, name);
    }
    // **两块都要读**（2026-12-05 实测结论）：
    //   local  —— 本站存档，**带 state**（ok / untested），兰香如故 150 条；
    //   remote —— 上游实时，369 条，**完全没有 state 字段**。
    // 旧代码只读 remote，等于把唯一带探活信息的那块丢掉了 ——
    // 而 local 里那 2 条 ok 恰恰是真能播的（47 集正片 / 68 首原声带）。
    final out = <RawShare>[];
    final seen = <String>{};
    for (final key in const ['local', 'remote']) {
      final arr = js[key];
      if (arr is! List) continue;
      for (final e in arr) {
        if (e is! Map) continue;
        final title = '${e['w'] ?? ''}'.trim();
        if (title.isEmpty) continue;
        final ls = e['ls'];
        if (ls is! List) continue;
        for (final l in ls) {
          if (l is! Map) continue;
          final u = '${l['u'] ?? ''}'.trim();
          if (!u.contains('pan.quark.cn/s/')) continue;
          if (!seen.add(u)) continue;
          out.add(RawShare(
            title: title,
            link: u,
            pwd: '${l['p'] ?? ''}'.trim(),
            updateTime: '${e['nw'] ?? ''}'.trim(),
            source: name,
            verified: '${l['state'] ?? ''}' == 'ok',
          ));
        }
      }
    }
    trace('xiaoqiang.quark',
        'n=${out.length} ok=${out.where((e) => e.verified).length}');
    return out;
  }
}

/// 响应被截断时的兜底：直接从原文里捞「标题 + 夸克链接」。
///
/// 只在小强盘整段 JSON 解析失败时用。抓的是同一对象内的 `w` 与 `ls[].u`，
/// 400 字符窗口足够覆盖单条记录，跨到下一条的概率极低（真跨了也只是标题串味，
/// 链接仍是有效夸克链接）。
List<RawShare> _salvageQuarkLinks(String body, String source) {
  final out = <RawShare>[];
  final seen = <String>{};
  final re = RegExp(
    r'"w"\s*:\s*"([^"]*)"[\s\S]{0,400}?"u"\s*:\s*"(https://pan\.quark\.cn/s/[0-9a-zA-Z]+)"',
  );
  for (final m in re.allMatches(body)) {
    final link = m.group(2)!;
    if (!seen.add(link)) continue;
    out.add(RawShare(
      title: (m.group(1) ?? '').trim(),
      link: link,
      source: source,
    ));
  }
  trace('xiaoqiang.salvage', 'n=${out.length} len=${body.length}');
  return out;
}

// ── 爱盼 AiPan（影视库 + 网盘链接，沃TV `_searchAiPan` 同源）──────────
//
// 2026-12-04 用 Chrome（playwright 抓 XHR）逆出来的，实测两步：
//
//   1. 搜索（JSON，直连可用，**不需要 cookie**）
//      `GET https://www.aipan.win/api/movies/search?q=<词>&page=1&pageSize=30`
//      → `{"movies":[{"id":"1037154591","title":"泥面人","year":2026,
//          "genres":["科幻","惊悚","恐怖"],"panKinds":["quark","guangya","baidu"],
//          "cover":"…","rate":"7.7"}]}`
//      `id` 就是**豆瓣 subject id**。
//
//   2. 详情（服务端渲染的 HTML，125KB，**不带 RSC header 也能拿**）
//      `GET https://www.aipan.win/movie/<id>`
//      里面直接有 `"urls":["https://pan.quark.cn/s/4468e56e2061", …]`
//      和每行的 `linkLabel` / 大小（`15.0 GB`）。
//
// 它是个**影视元数据库**（海报/年份/类型都齐），比纯网盘搜索干净得多 ——
// 标题天然就是片名，正好对上沃TV 那种「标准统一」的结果。
//
// ## 2026-12-04 22:4x：**主站挂了，必须走镜像**
//
// 手机实测：`www.aipan.me` 搜索接口 **25 秒超时**（-m 25 都没下完）、详情页同样；
// `aipan.win`（不带 www）也超时；
// **`www.aipan.win` 搜索 3.6s / 详情 4.1s，完全可用** —— 这就是沃TV 能跑爱盼的原因
// （它的 so 里有 aipan.win 镜像地址）。
//
// 代价：每部片要多请求一次详情页，所以只对「前 N 部 + panKinds 含 quark」
// 的做详情，且**并发**（串行 6 部要 10 秒以上）。
class AiPanSource extends SearchSource {
  const AiPanSource() : super(name: '爱盼');

  /// 最多为几部片取详情（每部一次 HTML 请求）。首屏够用，再多多余。
  static const int maxDetail = 4;

  @override
  Future<List<RawShare>> search(String keyword, {ShareFetcher? fetch}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final uri = Uri.parse('https://www.aipan.win/api/movies/search')
        .replace(queryParameters: {'q': kw, 'page': '1', 'pageSize': '30'});
    final body = await _fetchBody(uri, fetch);
    final js = jsonDecode(body);
    if (js is! Map) return const [];
    final movies = js['movies'];
    if (movies is! List) return const [];

    // 先筛：只留「有夸克链接」的前 N 部
    final picks = <(String, String, String)>[];
    for (final m in movies) {
      if (m is! Map) continue;
      final kinds =
          (m['panKinds'] as List?)?.map((e) => '$e').toList() ?? const <String>[];
      if (!kinds.contains('quark')) continue;
      final id = '${m['id'] ?? ''}';
      final title = '${m['title'] ?? ''}'.trim();
      final cover = '${m['cover'] ?? ''}'.trim();
      if (id.isEmpty || title.isEmpty) continue;
      picks.add((id, title, cover));
      if (picks.length >= maxDetail) break;
    }
    if (picks.isEmpty) return const [];

    // 详情并发拉；单部失败不影响其它
    final lists = await Future.wait(picks.map((p) async {
      try {
        final html = await _fetchBody(
            Uri.parse('https://www.aipan.win/movie/${p.$1}'), fetch);
        final seen = <String>{};
        final out = <RawShare>[];
        for (final mm
            in RegExp(r'pan\.quark\.cn/s/([0-9a-zA-Z]+)').allMatches(html)) {
          final sid = mm.group(1)!;
          if (!seen.add(sid)) continue;
          out.add(RawShare(
            title: p.$2,
            link: 'https://pan.quark.cn/s/$sid',
            pwd: '',
            updateTime: '',
            source: name,
            cover: p.$3,
          ));
        }
        return out;
      } catch (_) {
        return const <RawShare>[];
      }
    }));
    return [for (final l in lists) ...l];
  }
}

// ── 盘搜搜（SSR，沃TV「盘小子」同款）─────────────────────────────────

class WangpansouSource extends SearchSource {
  const WangpansouSource() : super(name: '盘搜搜');

  @override
  Future<List<RawShare>> search(String keyword, {ShareFetcher? fetch}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final uri = Uri.parse('https://www.wangpansou.com/search.php')
        .replace(queryParameters: {'kw': kw});
    // 2026-12-04 真机：这个源在移动网络下**常年 12s+ 甚至打不通**，
    // 而聚合是 Future.wait —— 它一个就把整体从 18s 拖到 29s。
    // 单独给 6s 上限：拿不到就这轮放弃，别拖累其它源。
    final body = await _fetchBody(uri, fetch)
        .timeout(const Duration(seconds: 6));
    return parseWangpansou(body, source: name);
  }

  /// 纯函数（可单测）：盘搜搜 SSR HTML → 分享列表。
  ///
  /// 12-03 curl 实测（n=2）：卡片 `<li class="card">` 内
  /// `h2.card-title > a[href=https://pan.quark.cn/s/…]`，文本即标题；
  /// 提取码在 href 的 `?pwd=` 参数里（n=1 见过 `?pwd=aju4`）。
  /// 同一链接在页面重复出现（卡头/卡尾各一次），按 shareId 去重。
  static List<RawShare> parseWangpansou(String html, {required String source}) {
    final doc = html_parser.parse(html);
    final out = <RawShare>[];
    final seen = <String>{};
    for (final h2 in doc.querySelectorAll('h2.card-title')) {
      final a = h2.querySelector('a');
      if (a == null) continue;
      final href = a.attributes['href'] ?? '';
      final m =
          RegExp(r'https?://pan\.quark\.cn/s/([0-9a-zA-Z]+)').firstMatch(href);
      if (m == null) continue;
      final id = m.group(1)!;
      if (!seen.add(id)) continue;
      final title = a.text.trim();
      if (title.isEmpty) continue; // 没标题下游没法分组
      final pwd = RegExp(r'[?&]pwd=([0-9a-zA-Z]{4})').firstMatch(href)
              ?.group(1) ??
          _pwdOf(h2.parent?.text ?? '');
      out.add(RawShare(
        title: title,
        link: 'https://pan.quark.cn/s/$id',
        pwd: pwd,
        updateTime: '',
        source: source,
      ));
    }
    return out;
  }

  static String _pwdOf(String text) {
    final m =
        RegExp(r'(?:提取码|密码)[:：]?\s*([0-9a-zA-Z]{4})').firstMatch(text);
    return m?.group(1) ?? '';
  }
}

// ── 醉都音（zuidouyin.com，WordPress SSR）────────────────────────────
//
// 2026-12-04 抓包：`GET https://zuidouyin.com/?s=<词>` 返回 80KB SSR HTML，
// 结构是标准 WordPress（Dux 主题）：
//
// ```html
// <h2><a href="https://zuidouyin.com/?p=52080"
//        title="[美国电影]《泥面人》（2026年）[夸克网盘]-醉都音影视资源网">
//      [美国电影]《泥面人》（2026年）[夸克网盘]</a></h2>
// <p class="note">夸克网盘丨泥面人：https://pan.quark.cn/s/7dd02b4b42f9 泥面人 Clayface…</p>
// ```
//
// 一个词一般只匹配到 1~3 篇（它是「一部片一篇文」的资源站），量不大但**准**，
// 而且标题里自带 `[夸克网盘]` 这类标记，正好被我们的标题清洗吃掉。
class ZuidouyinSource extends SearchSource {
  const ZuidouyinSource() : super(name: '醉都音');

  @override
  Future<List<RawShare>> search(String keyword, {ShareFetcher? fetch}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final uri =
        Uri.parse('https://zuidouyin.com/').replace(queryParameters: {'s': kw});
    final body = await _fetchBody(uri, fetch);
    return parseZuidouyin(body, source: name);
  }

  /// 纯函数（可单测）：WordPress 结果页 → 分享列表。
  ///
  /// 逐篇文章处理：标题取 `h2 > a` 文本，链接在**同一篇**的 `p.note` 正文里
  ///（不在 href 上）。所以要先定位"这篇"的范围再扫链接 ——
  /// 全文扫会把 A 篇的链接配给 B 篇的标题。
  static List<RawShare> parseZuidouyin(String html, {required String source}) {
    final doc = html_parser.parse(html);
    final out = <RawShare>[];
    final seen = <String>{};
    for (final a in doc.querySelectorAll('h2 > a')) {
      final title = a.text.trim();
      if (title.isEmpty) continue;
      // 向上找"这一篇"的容器：优先 <article>，其次最近的带 p.note 的祖先
      dynamic node = a.parent;
      dynamic scope = a.parent;
      var hops = 0;
      while (node != null && hops++ < 8) {
        final name = node.localName;
        if (name == 'article') {
          scope = node;
          break;
        }
        if (node.querySelector('p.note') != null) {
          scope = node;
          break;
        }
        if (name == 'body') break;
        node = node.parent;
      }
      final text = '${scope?.text ?? ''}';
      for (final m
          in RegExp(r'pan\.quark\.cn/s/([0-9a-zA-Z]+)').allMatches(text)) {
        final id = m.group(1)!;
        if (!seen.add(id)) continue;
        out.add(RawShare(
          title: title,
          link: 'https://pan.quark.cn/s/$id',
          pwd: _pwdOf(text),
          updateTime: '',
          source: source,
        ));
      }
    }
    return out;
  }

  static String _pwdOf(String text) {
    final m =
        RegExp(r'(?:提取码|密码|访问码)[:：]?\s*([0-9a-zA-Z]{4})').firstMatch(text);
    return m?.group(1) ?? '';
  }
}

String _str(Map m, List<String> keys) {
  for (final k in keys) {
    final v = '${m[k] ?? ''}'.trim();
    if (v.isNotEmpty) return v;
  }
  return '';
}

/// PanSou 协议单条解析（PanSouSource / PanssSource 共用）。
RawShare rawShareOfPansou(Map m, String source) {

  var link = _str(m, const ['link', 'url', 'share_link', 'source_link']);
  // 2026-12-04（P1-1 真机实测）：PanSou 的字段是
  // `{url, password, note, datetime}` —— **标题叫 `note`**。
  // 原来只认 title/name，于是每一条的 title 都是空串、被分组层丢掉，
  // 真机上表现成「云库宝 0 条」。加 note 之后同一个词立刻 11 条。
  final title = _str(m, const ['title', 'name', 'note', 'desc']);
  var pwd = _str(m, const ['pwd', 'passcode', 'password', 'code']);
  if (pwd.isEmpty) {
    final q = RegExp(r'[?&]p(?:wd)?=([0-9a-zA-Z]{4})').firstMatch(link);
    pwd = q?.group(1) ?? '';
  }
  if (pwd.isEmpty) pwd = _str(m, const ['password']);
  if (pwd.isEmpty) {
    final t = RegExp(r'提取码[:：]\s*([0-9a-zA-Z]{4})').firstMatch(title);
    pwd = t?.group(1) ?? '';
  }
  return RawShare(
    title: title,
    link: link,
    pwd: pwd,
    updateTime: _str(m, const ['update_time', 'time', 'date']),
    source: source,
  );
}

/// 盘搜 `panss.dpdns.org`（2026-12-05 实测接入）。
///
/// 与 PanSou 官方站**同一套响应协议**（`merged_by_type.quark`），差别只有三点：
/// · **POST JSON** `{"kw":"..."}` —— 用 GET 会 422；
/// · 偶尔整体 500（它上游挂），超时给 10 秒、失败直接跳过；
/// · 必须带 UA，FastAPI 会拦裸请求。
///
/// 实测：`两京十五日` 42 条、`兰香如故` 52 条，全部夸克直链。
class PanssSource extends SearchSource {
  const PanssSource({
    this.host = 'https://panss.dpdns.org',
    String name = '盘搜',
  }) : super(name: name);

  final String host;

  @override
  Duration get minGap => const Duration(seconds: 5);

  /// 单测用：替换真实的 POST 实现（现有 [ShareFetcher] 只支持 GET，
  /// 不桩掉的话每个单测都会真的打网络，把用例拖到 16 秒并污染结果）。
  static Future<(int, List<int>)> Function(
      Uri uri, Map<String, String> headers, String body)? postHook;

  static const Map<String, String> _headers = {
    'Content-Type': 'application/json',
    'Accept': 'application/json',
    'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
        'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
  };

  @override
  Future<List<RawShare>> search(String keyword, {ShareFetcher? fetch}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final uri = Uri.parse('$host/api/search');
    final payload = jsonEncode({'kw': kw});
    int code;
    List<int> bytes;
    final hook = postHook;
    if (hook != null) {
      (code, bytes) =
          await hook(uri, _headers, payload).timeout(const Duration(seconds: 8));
    } else {
      final r = await http
          .post(uri, headers: _headers, body: payload)
          .timeout(const Duration(seconds: 8));
      code = r.statusCode;
      bytes = r.bodyBytes;
    }
    if (code != 200) {
      throw SourceHttpException('盘搜 HTTP $code');
    }
    final js = jsonDecode(utf8.decode(bytes, allowMalformed: true));
    if (js is! Map) return const [];
    final merged = js['merged_by_type'];
    if (merged is! Map) return const [];
    final out = <RawShare>[];
    for (final e in (merged['quark'] as List? ?? const [])) {
      if (e is! Map) continue;
      final s = rawShareOfPansou(e, name);
      if (s.isQuark) out.add(s);
    }
    return out;
  }
}
