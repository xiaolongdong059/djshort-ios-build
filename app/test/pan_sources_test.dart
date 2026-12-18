import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/search/pan_search_sources.dart';

/// P1-1：PanSou 协议字段（2026-12-04 真机实测）。
///
/// 真实响应形如：
/// ```json
/// {"data":{"merged_by_type":{"quark":[
///   {"url":"https://pan.quark.cn/s/df5408d057a9","password":"2598",
///    "note":"泥面人 Clayface (2026) 1:48:30完整版 ...","datetime":"2026-12-04"}
/// ]}}}
/// ```
/// 标题叫 `note`、提取码叫 `password`。原来只认 title/name + pwd/passcode，
/// 结果每条 title 都是空串被分组层丢掉 —— 真机表现就是「云库宝 0 条」。
void main() {
  final body = jsonEncode({
    'data': {
      'merged_by_type': {
        'quark': [
          {
            'url': 'https://pan.quark.cn/s/df5408d057a9',
            'password': '2598',
            'note': '泥面人 Clayface (2026) 1:48:30完整版 1080p.WEB-DL',
            'datetime': '2026-12-04 12:00:00',
          },
          // /go/ 包装链接（yunkubao 那种）：拿不到 shareId，必须丢
          {
            'url': 'https://yunkubao.com/go/2byJWMlN8mb',
            'password': '2598',
            'note': '泥面人 另一条',
          },
        ],
        'baidu': [
          {'url': 'https://pan.baidu.com/s/xxx', 'note': '泥面人 百度'},
        ],
      },
    },
  });

  test('note 当标题、password 当提取码、/go/ 链接被过滤', () async {
    const src = PanSouSource(name: '测试源', host: 'https://example.com');
    final got = await src.search('泥面人', fetch: (uri) async {
      expect(uri.queryParameters['kw'], '泥面人');
      return (200, utf8.encode(body));
    });
    expect(got.length, 1, reason: '/go/ 和百度都要被丢掉');
    expect(got.first.title.contains('泥面人'), isTrue);
    expect(got.first.pwd, '2598');
    expect(got.first.shareId, 'df5408d057a9');
  });

  aiPanTests();
  xiaoqiangTests();
  zuidouyinTests();
  qixipanTests();
  buerchenTests();
  hubanTests();
}

/// 爱盼 AiPan：两步（搜索 JSON + 详情 HTML）。
void aiPanTests() {
  test('爱盼：panKinds 无 quark 的跳过，详情 HTML 里的夸克链接去重提取', () async {
    const src = AiPanSource();
    var detailCalls = 0;
    final got = await src.search('泥面人', fetch: (uri) async {
      if (uri.path.contains('/api/movies/search')) {
        expect(uri.queryParameters['q'], '泥面人');
        final body = jsonEncode({
          'movies': [
            {
              'id': '1037154591',
              'title': '泥面人',
              'panKinds': ['quark', 'guangya', 'baidu'],
            },
            {
              'id': '999',
              'title': '只有百度',
              'panKinds': ['baidu'],
            },
          ],
        });
        return (200, utf8.encode(body));
      }
      detailCalls++;
      expect(uri.path, '/movie/1037154591');
      // 真实 HTML 里同一链接出现多次（复制按钮/打开按钮/头像），要按 shareId 去重
      final html = '<a href="https://pan.quark.cn/s/4468e56e2061">打开</a>'
          '<span data-url="https://pan.quark.cn/s/4468e56e2061">复制</span>';
      return (200, utf8.encode(html));
    });
    expect(detailCalls, 1, reason: '只有 panKinds 含 quark 的那部才进详情');
    expect(got.length, 1);
    expect(got.first.shareId, '4468e56e2061');
    expect(got.first.title, '泥面人');
  });
}

/// 小强盘：开放 JSON API（沃TV 聚合源之一，2026-12-04 抓包所得）。
void xiaoqiangTests() {
  test('小强盘：remote[].ls[] 里的夸克链接摊平成多条，非夸克丢弃', () async {
    const src = XiaoqiangSource();
    final got = await src.search('泥面人', fetch: (uri) async {
      expect(uri.queryParameters['kw'], '泥面人');
      final body = jsonEncode({
        'source': 'all',
        'ms': 793,
        'remote': [
          {
            'w': '泥面人',
            'disk': 'quark',
            'nw': '2026-12-04',
            'ls': [
              {'d': 'quark', 'u': 'https://pan.quark.cn/s/dae988729c82', 'p': ''},
              {'d': 'quark', 'u': 'https://pan.quark.cn/s/4403099bfb56', 'p': 'ab12'},
            ],
          },
          {
            'w': '只要百度',
            'ls': [
              {'d': 'baidu', 'u': 'https://pan.baidu.com/s/xxx', 'p': ''},
            ],
          },
        ],
      });
      return (200, utf8.encode(body));
    });
    expect(got.length, 2);
    expect(got[0].shareId, 'dae988729c82');
    expect(got[1].pwd, 'ab12');
    expect(got.every((e) => e.title == '泥面人'), isTrue);
  });
}

/// 醉都音：WordPress SSR，链接在 p.note 正文里（不在 href 上）。
void zuidouyinTests() {
  test('醉都音：标题取 h2，链接取同篇 p.note，跨篇不串', () {
    const html = '''
<article><header><h2><a href="https://zuidouyin.com/?p=52080"
  title="[美国电影]《泥面人》（2026年）[夸克网盘]-醉都音影视资源网">[美国电影]《泥面人》（2026年）[夸克网盘]</a></h2></header>
<p class="note">夸克网盘丨泥面人：https://pan.quark.cn/s/7dd02b4b42f9 泥面人 Clayface (2026) 导演: 詹姆斯</p></article>
<article><header><h2><a href="https://zuidouyin.com/?p=999">另一部片</a></h2></header>
<p class="note">链接：https://pan.quark.cn/s/aaaabbbbcccc 提取码: k9m2</p></article>
''';
    final got = ZuidouyinSource.parseZuidouyin(html, source: '醉都音');
    expect(got.length, 2);
    expect(got[0].shareId, '7dd02b4b42f9');
    expect(got[0].title.contains('泥面人'), isTrue);
    expect(got[1].shareId, 'aaaabbbbcccc');
    expect(got[1].title, '另一部片');
    expect(got[1].pwd, 'k9m2');
  });
}

/// 聚盘搜：WordPress(article.excerpt + p.note)，2026-12-04 修。
void qixipanTests() {
  test('聚盘搜：链接在 p.note 正文；0 结果页的「最新文章」不能当结果', () {
    // 有结果页
    const hit = '''
<article class="excerpt"><header><h2><a href="https://qixipan.com/?p=35303">中国大陆电视剧《和平饭店》（2018）42集全[夸克网盘]</a></h2></header>
<p class="note">[夸克网盘]和平饭店：https://pan.quark.cn/s/34b39672d12d 剧情简介 上世纪30年代…</p></article>
''';
    final a = QixipanSource.parseQixipan(hit, source: '聚盘搜');
    expect(a.length, 1);
    expect(a.first.shareId, '34b39672d12d');
    expect(a.first.title.contains('和平饭店'), isTrue);

    // 0 结果页：带「没有找到」+ 一堆推荐文章，必须返回空
    const miss = '''
<p>没有找到和「泥面人」相关的内容</p>
<article class="excerpt"><h2><a href="/?p=1">法国电影《如沐爱河》</a></h2>
<p class="note">[夸克网盘]如沐爱河:https://pan.quark.cn/s/81907f7f1a5b</p></article>
''';
    expect(QixipanSource.parseQixipan(miss, source: '聚盘搜').length, 0);
  });
}

/// 不二尘：走 SSR 页面 `/s/<词>.html`，**不用破它的 AES 加密**。
void buerchenTests() {
  test('不二尘：copyText 三参数取标题/链接/提取码，同 id 去重', () {
    // 真实页面片段（2026-12-04 抓的，只用其中一段）
    const html = '''
<div class="btns">
  <div class="btn" @click.stop="copyText(\$event,'🔥欢迎来龙餐馆  (2026)（4K正式版）【剧 情/战 争】【沈腾/蒋奇明】','https://pan.quark.cn/s/a12f9116177d','')">
    <i class="iconfont"></i>
  </div>
  <div class="btn" @click.stop="copyText(\$event,'🔥欢迎来龙餐馆  (2026)（4K正式版）【剧 情/战 争】【沈腾/蒋奇明】','https://pan.quark.cn/s/a12f9116177d','')"></div>
  <div class="btn" @click.stop="copyText(\$event,'另一部片','https://pan.quark.cn/s/bbbb2222cccc','k9m2')"></div>
</div>
''';
    final got = BuerchenSource.parseBuerchen(html, source: '不二尘');
    expect(got.length, 2, reason: '同 shareId 出现两次要去重');
    expect(got[0].shareId, 'a12f9116177d');
    expect(got[0].title.contains('欢迎来龙餐馆'), isTrue);
    expect(got[1].pwd, 'k9m2');
  });

  test('不二尘：非夸克链接丢弃', () {
    const html =
        '''<div @click="copyText(\$event,'x','https://pan.baidu.com/s/abc','')"></div>''';
    expect(BuerchenSource.parseBuerchen(html, source: '不二尘'), isEmpty);
  });
}

/// 虎斑：照抄 PanSou 的 huban.go（两步：搜索页 → 详情页）。
void hubanTests() {
  test('虎斑：搜索页取 id/标题/封面，详情页取夸克链接并带封面', () {
    const list = '''
<div class="module-search-item">
  <div class="module-item-pic"><img class="lazy" data-src="https://pic3.yzzyimg.online/upload/vod/2026-10-24/x.jpg" src="/loading.png" alt="黑球"></div>
  <a class="video-serial" href="/index.php/vod/detail/id/503821.html">NF 4K</a>
  <h3><a href="/index.php/vod/detail/id/503821.html" title="黑球">黑球</a></h3>
</div>''';
    final items = HubanSource.parseHubanList(list);
    expect(items.length, 1);
    expect(items.first.id, '503821');
    expect(items.first.title, '黑球');
    expect(items.first.cover, contains('yzzyimg'));

    const detail = '''
<a class="module-row-text copy" data-clipboard-text="https://pan.quark.cn/s/03959880e701">复制</a>
<a data-clipboard-text="https://pan.baidu.com/s/xxx">百度</a>''';
    final got = HubanSource.parseHubanDetail(detail,
        title: '黑球', cover: 'https://pic3.yzzyimg.online/x.jpg', source: '虎斑');
    expect(got.length, 1, reason: '非夸克丢弃');
    expect(got.first.shareId, '03959880e701');
    expect(got.first.cover, 'https://pic3.yzzyimg.online/x.jpg');
  });
}
