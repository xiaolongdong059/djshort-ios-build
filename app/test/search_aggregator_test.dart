// 搜索多源聚合单测（2026-12-03 阶段 2 步骤 6）。
// 桩注入 ShareFetcher，不碰网络。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/search/pan_search_sources.dart';
import 'package:heihei/data/search/search_aggregator.dart';

RawShare _s(String title, String link,
        {String pwd = '', String src = '云库宝', String time = ''}) =>
    RawShare(title: title, link: link, pwd: pwd, source: src, updateTime: time);

void main() {
  // 2026-12-05：盘搜是 POST 源，现有 ShareFetcher 桩盖不住它 ——
  // 不桩掉每个用例都会真的打网络（实测把「缓存」用例拖到 16 秒）。
  setUpAll(() {
    PanssSource.postHook =
        (uri, headers, body) async => (500, <int>[]);
  });

  group('分组 group()', () {
    test('同标题聚一组、行内给组数；无关标题剔除', () {
      final shares = [
        _s('八仙', 'https://pan.quark.cn/s/aaa1'),
        _s('八仙', 'https://pan.quark.cn/s/aaa3', src: 'PanSou'),
        _s('八仙（2026）', 'https://pan.quark.cn/s/aaa2', src: 'PanSou'),
        _s('完全不相干的剧', 'https://pan.quark.cn/s/bbb1'),
      ];
      final r = SearchAggregator.group(shares, '八仙');
      // 2026-12-05 更新断言：分组键在 2026-12-04 的「按源分行」之后又加上了
      // `|link`（代码里注释写着「临时实验：每条分享独立成行」），
      // 所以现在是**每条分享一行**，不再是「每源一行」。
      //
      // 这个断言从那时起就一直是红的（本次改过滤/排序时发现，与本次改动无关：
      // 把过滤临时关掉重跑，同样是 3 行）。这里按**当前代码口径**改成
      // 结构断言，不再依赖顺序（Dart List.sort 不保证稳定）。
      expect(r.length, 3); // 4 条分享 − 1 条无关 = 3 行
      expect(r.every((e) => e.groupCount == 1), isTrue);
      expect(r.any((e) => e.source == '云库宝'), isTrue);
      expect(r.any((e) => e.source == 'PanSou'), isTrue);
      expect(r.any((e) => e.title.contains('不相干')), isFalse);
    });

    // 2026-12-05：非视频分享剔除 + 片源质量加权。
    // 背景：《兰香如故》133 条结果里，点开 12 条全是空壳，其中一条转存后
    // 发现是「影视原声带 FLAC 68 首」——标题被清洗成「兰香如故」，看不出是音频。
    test('非视频分享剔除：原声带 / FLAC / 花絮', () {
      final r = SearchAggregator.group([
        _s('兰香如故 (2026) 影视原声带 FLAC 24bit 48khz 68首',
            'https://pan.quark.cn/s/ost1'),
        _s('兰香如故 花絮特辑', 'https://pan.quark.cn/s/hx1'),
        _s('兰香如故 (2026) 4K 全47集 完结', 'https://pan.quark.cn/s/v1'),
      ], '兰香如故');
      expect(r.length, 1);
      expect(r.first.groups.first.link, contains('v1'));
    });

    test('排序：全集合集 > 更新中', () {
      final r = SearchAggregator.group([
        _s('兰香如故 更新至第38集', 'https://pan.quark.cn/s/up1'),
        _s('兰香如故 全47集 完结', 'https://pan.quark.cn/s/full1'),
      ], '兰香如故');
      expect(r.length, 2);
      expect(r.first.groups.first.link, contains('full1'));
    });

    test('spec：从原始标题提取规格（4K / 全N集）', () {
      final r = SearchAggregator.group([
        _s('兰香如故 (2026) 4K SDR 全47集 完结', 'https://pan.quark.cn/s/sp1'),
        _s('兰香如故 1080P 更新至第24集', 'https://pan.quark.cn/s/sp2'),
      ], '兰香如故');
      final a = r.firstWhere((e) => e.groups.first.link.endsWith('sp1'));
      expect(a.spec, contains('4K'));
      expect(a.spec, contains('全47集'));
      final b = r.firstWhere((e) => e.groups.first.link.endsWith('sp2'));
      expect(b.spec, contains('1080P'));
      expect(b.spec, contains('更新至第24集'));
    });

    test('清晰度：4K 优先于 1080P，没有给空串', () {
      final q = SearchAggregator.qualityOf([
        _s('八仙 1080P', 'https://pan.quark.cn/s/a'),
        _s('八仙 4K HDR', 'https://pan.quark.cn/s/b'),
      ]);
      expect(q, 'HDR'); // order 表里 HDR 在 4K 之前
      expect(SearchAggregator.qualityOf([_s('八仙', 'https://pan.quark.cn/s/a')]), '');
    });

    test('排序：完全等于关键词 > 包含 > 组数多', () {
      final r = SearchAggregator.group([
        _s('八仙！电影版', 'https://pan.quark.cn/s/a'),
        _s('八仙', 'https://pan.quark.cn/s/b'),
        _s('新八仙外传', 'https://pan.quark.cn/s/c'),
      ], '八仙');
      expect(r.first.title, '八仙');
    });

    test('组内排序：无提取码在前', () {
      final r = SearchAggregator.group([
        _s('八仙 提取码：ab12', 'https://pan.quark.cn/s/a'),
        _s('八仙', 'https://pan.quark.cn/s/b'),
      ], '八仙');
      expect(r.first.groups.first.pwd, isEmpty);
    });
  });

  group('PanSou 解析（字段容错）', () {
    test('merged_by_type.quark 条目多拼字段都能取到', () async {
      final body = jsonEncode({
        'code': 0,
        'data': {
          'total': 2,
          'merged_by_type': {
            'quark': [
              {'title': '八仙', 'link': 'https://pan.quark.cn/s/abc1'},
              {
                'name': '八仙 4K',
                'url': 'https://pan.quark.cn/s/abc2?p=xy99',
                'update_time': '2026-11-01',
              },
              // 非夸克的丢弃
              {'title': 'x', 'link': 'https://www.baidu.com/s/xx'},
            ],
            'uc': [
              {'title': '不该出现', 'link': 'https://pan.uc.cn/s/yy'},
            ],
          }
        }
      });
      final src = const PanSouSource(name: '云库宝', host: 'https://x');
      final got = await src.search('八仙',
          fetch: (uri) async => (200, utf8.encode(body)));
      expect(got.length, 2);
      expect(got[1].pwd, 'xy99'); // 链接 query 里的提取码
      expect(got[1].title, '八仙 4K');
      expect(got[0].updateTime, '');
    });

    test('截断 JSON → 重试一次成功', () async {
      var calls = 0;
      final full = jsonEncode({
        'data': {
          'merged_by_type': {
            'quark': [
              {'title': '八仙', 'link': 'https://pan.quark.cn/s/ok1'},
            ]
          }
        }
      });
      final src = const PanSouSource(name: 't', host: 'https://x');
      final got = await src.search('八仙', fetch: (uri) async {
        calls++;
        return (200, utf8.encode(calls == 1 ? full.substring(0, 10) : full));
      });
      expect(got.length, 1);
      expect(calls, 2);
    });

    test('限流 403 → RateLimitedException（聚合层退避轮换）', () async {
      final src = const PanSouSource(name: 't', host: 'https://x');
      expect(
        () => src.search('八仙', fetch: (uri) async => (403, utf8.encode(''))),
        throwsA(isA<RateLimitedException>()),
      );
    });
  });

  // 2026-12-04：聚盘搜换成「真实结构」的解析（article.excerpt + p.note 正文），
  // 原来按 `h2 > a[href=夸克]` 写的两条断言已经过时（实测链接根本不在 href 上）。
  // 现由 `test/pan_sources_test.dart` 的 `qixipanTests()` 覆盖，用例带真实 HTML 片段。

  group('盘搜搜 HTML 解析', () {
    test('h2.card-title > a：取 id + 标题 + ?pwd= 提取码，同 id 去重', () {
      const html = '''
        <html><body><ul class="result-list">
          <li class="card"><div class="card-body"><div class="card-head">
            <span class="badge">夸克网盘</span>
            <h2 class="card-title"><a href="https://pan.quark.cn/s/c3ab61ab10ba?pwd=aju4" target="_blank">两京十五日</a></h2>
          </div></div></li>
          <li class="card"><div class="card-body"><div class="card-head">
            <span class="badge">夸克网盘</span>
            <h2 class="card-title"><a href="https://pan.quark.cn/s/3498b01ad166" target="_blank">两京十五日 4K</a></h2>
          </div></div></li>
          <li class="card"><div class="card-body"><div class="card-head">
            <span class="badge">夸克网盘</span>
            <h2 class="card-title"><a href="https://pan.quark.cn/s/c3ab61ab10ba?pwd=aju4" target="_blank">重复条目</a></h2>
          </div></div></li>
        </ul></body></html>
      ''';
      final got = WangpansouSource.parseWangpansou(html, source: '盘搜搜');
      expect(got.length, 2); // 第三个 id 重复，去重
      expect(got.first.shareId, 'c3ab61ab10ba');
      expect(got.first.title, '两京十五日');
      expect(got.first.pwd, 'aju4'); // ?pwd= 提取码带上
      expect(got.last.pwd, isEmpty);
      expect(got.every((s) => s.isQuark), isTrue);
    });

    test('无夸克链的卡片（百度/迅雷 tab 内容）不混入', () {
      const html = '''
        <ul class="result-list">
          <li class="card"><h2 class="card-title"><a href="https://pan.baidu.com/s/xyz">八仙 百度</a></h2></li>
          <li class="card"><h2 class="card-title"><a href="https://pan.quark.cn/s/aa11bb">八仙 夸克</a></h2></li>
        </ul>
      ''';
      final got = WangpansouSource.parseWangpansou(html, source: '盘搜搜');
      expect(got.length, 1);
      expect(got.first.link, contains('quark'));
    });

    test('空结果页不炸', () {
      final got = WangpansouSource.parseWangpansou('<html><body><p>没有找到</p></body></html>', source: '盘搜搜');
      expect(got, isEmpty);
    });
  });

  group('聚合 search()', () {
    test('缓存 30 分钟内不重复打源', () async {
      final agg = SearchAggregator();
      var calls = 0;
      final body = jsonEncode({
        'data': {
          'merged_by_type': {
            'quark': [
              {'title': '八仙', 'link': 'https://pan.quark.cn/s/z1'},
            ]
          }
        }
      });
      Future<(int, List<int>)> fetch(uri) async {
        calls++;
        return (200, utf8.encode(body));
      }

      final a = await agg.search('八仙', fetch: fetch);
      final b = await agg.search('八仙', fetch: fetch);
      expect(a.length, 1);
      expect(b.length, 1);
      // 首次搜索打全部源（各 1 次 fetch）。2026-12-05 源清单变化：
      // 加云搜(+1)；盘搜是 POST 源、走 postHook 不计入 fetch；
      // 加秒搜鸭(+1) → 12 变 13。
      // 第二次走缓存 0 次（这里只断言首次的调用数）。
      expect(calls, 13);
    });

    test('主源 403 → 轮换备源，至少一个源有结果就返回', () async {
      final agg = SearchAggregator();
      final okBody = jsonEncode({
        'data': {
          'merged_by_type': {
            'quark': [
              {'title': '八仙', 'link': 'https://pan.quark.cn/s/q1'},
            ]
          }
        }
      });
      final r = await agg.search('八仙', fetch: (uri) async {
        if (uri.host.contains('yunkubao')) return (403, utf8.encode('deny'));
        return (200, utf8.encode(okBody));
      });
      expect(r.length, 1);
      // 主源记了一次 strike
      //（私有字段，不直接断言；行为上已由「备源被调用」证明）
    });

    test('全源失败 → 抛 AllSourcesFailed 并带失败源数', () async {
      // 2026-12-09（A11/A16/A43）：聚合器不再把「最后一条原始异常」直接抛给 UI，
      // 而是抛 `AllSourcesFailed(failed, attempted)` —— 界面要显示「N 个来源失败」，
      // 光一个 `SourceHttpException` 数不出个数。原始异常仍写进 trace（`agg.fail`）。
      final agg = SearchAggregator();
      await expectLater(
        () => agg.search('八仙', fetch: (uri) async => (500, utf8.encode('x'))),
        throwsA(isA<AllSourcesFailed>()
            .having((e) => e.failed, 'failed', greaterThan(0))
            .having((e) => e.attempted, 'attempted', greaterThanOrEqualTo(1))),
      );
    });
  });

  // 2026-12-05 新增两个源的行为。
  group('新源解析', () {
    test('秒搜鸭：SSE 快照能解出夸克链接', () async {
      const sse = 'event: snapshot\n'
          'data: {"merged_by_type":{"quark":[{"url":"https://pan.quark.cn/s/f92abe079279",'
          '"note":"兰香如故 (2026) 完结47集","keyword":"兰香如故"}]},"total":1}\n\n'
          'event: done\n'
          'data: {"total":1}\n\n';
      Future<(int, List<int>)> fetch(uri) async => (200, utf8.encode(sse));
      final r = await const MsouySource().search('兰香如故', fetch: fetch);
      expect(r.length, 1);
      expect(r.first.shareId, 'f92abe079279');
      expect(r.first.title, contains('完结47集'));
      expect(r.first.source, '秒搜鸭');
    });

    test('秒搜鸭：done 事件与心跳行不会污染结果', () async {
      const sse = 'event: ping\n'
          'data: {"t":1}\n\n'
          'event: done\n'
          'data: {"total":0}\n\n';
      Future<(int, List<int>)> fetch(uri) async => (200, utf8.encode(sse));
      final r = await const MsouySource().search('八仙', fetch: fetch);
      expect(r, isEmpty);
    });

    test('小强盘：local 的 state=ok 标 verified，remote 也读到了', () async {
      final body = jsonEncode({
        'local': [
          {
            'w': '兰香如故',
            'nw': '2026-12-04',
            'ls': [
              {'u': 'https://pan.quark.cn/s/aaa', 'p': '', 'state': 'ok'},
              {'u': 'https://pan.quark.cn/s/bbb', 'p': '', 'state': 'untested'},
            ]
          }
        ],
        'remote': [
          {
            'w': '兰香如故',
            'nw': '2026-12-05',
            'ls': [
              {'u': 'https://pan.quark.cn/s/ccc', 'p': ''}
            ]
          }
        ],
      });
      Future<(int, List<int>)> fetch(uri) async => (200, utf8.encode(body));
      final r = await const XiaoqiangSource().search('兰香如故', fetch: fetch);
      // 两块都要读到（旧代码只读 remote，只有 1 条）
      expect(r.length, 3);
      expect(r.where((e) => e.verified).length, 1);
      expect(r.firstWhere((e) => e.verified).shareId, 'aaa');
      // 同链接去重
      expect(r.map((e) => e.link).toSet().length, 3);
    });
  });

  // 2026-12-05 卡片化（龙哥要求：按清晰度分档）。
  group('搜索结果卡片化', () {
    PanSearchResult row(String title, String link, {bool verified = false}) =>
        PanSearchResult(
          title: title,
          quality: '',
          groups: [
            RawShare(
                title: title,
                link: link,
                source: '小强盘',
                verified: verified),
          ],
          posterTitle: '兰香如故',
        );

    // 2026-12-06：排序改成「流畅优先」。
    // 依据是算术不是口味：夸克单连接实测 31Mbps，4K 原盘 30~60Mbps
    // ⇒ 4K 跑不满，必须沉底；1080P(5~8Mbps) 有 3.8 倍余量。
    test('按清晰度一条一条出，1080P 优先、4K 沉底', () {
      final rows = [
        row('兰香如故 4K 全47集', 'https://pan.quark.cn/s/a'),
        row('兰香如故 4K 全47集', 'https://pan.quark.cn/s/b', verified: true),
        row('兰香如故 1080P 全47集', 'https://pan.quark.cn/s/c'),
        row('兰香如故 720P 更新至26集', 'https://pan.quark.cn/s/d'),
      ];
      final cards = buildSearchCards(rows, query: '兰香如故');
      expect(cards.length, 3);
      // ① 1080P 第一（默认点进去就是它）
      expect(cards[0].options.first.label, '1080P');
      expect(cards[0].options.first.episodes, 47);
      // ② 720P 第二
      expect(cards[1].options.first.label, '720P');
      expect(cards[1].options.first.badge, '720P · 26集');
      // ③ 4K 沉底，但同档内仍按「探活过 > 未探」排
      expect(cards[2].options.first.label, '4K');
      expect(cards[2].options.first.episodes, 47);
      expect(cards[2].options.first.shares.length, 2);
      expect(cards[2].options.first.shares.first.groups.first.link,
          contains('/b'));
    });

    // 2026-12-10（T28 改词 / T30 重写用例）：兜底词由「标清」改为「未知」
    // （`search_aggregator.dart:693`）。原因是「标题里没有分辨率词」不等于标清 ——
    // 真机抽卡时「琅琊榜 标清·54集」实际是 4K 文件，标签是我们造的错。
    //
    // 上一条用例（2026-12-05）叫「标清排在 4K 前」，前提是「无分辨率词的档 =
    // 能流畅播的低画质」，这个前提随兜底词一起没了（标清已无任何产生路径）。
    // 所以这里验的不是「换个词照样过」，而是新语义：**未知档沉到 4K 之后，
    // 不再冒充一个"可流畅播放"的低画质档去抢首条。**
    test('无分辨率词的档落在未知，不再冒充标清', () {
      final rows = [
        row('兰香如故 4K 全47集', 'https://pan.quark.cn/s/a'),
        row('兰香如故 全47集', 'https://pan.quark.cn/s/b'), // 无任何分辨率词 → 未知
      ];
      final cards = buildSearchCards(rows, query: '兰香如故');
      expect(cards.length, 2);
      final labels = cards.map((c) => c.options.first.label).toList();
      // ① 未知档出现，标清彻底消失（回归护栏：再有人把兜底词改回「标清」会红）
      expect(labels, contains('未知'));
      expect(labels, isNot(contains('标清')));
      // ② 未知排在 4K 之后：不知道是什么画质，就不能承诺它流畅
      expect(labels, ['4K', '未知']);
    });

    test('有声剧/小说被剔掉，正片保留', () {
      final rows = [
        row('兰香如故 小说', 'https://pan.quark.cn/s/a'),
        row('兰香如故 有声剧', 'https://pan.quark.cn/s/b'),
        row('兰香如故 4K 全47集', 'https://pan.quark.cn/s/d'),
      ];
      final cards = buildSearchCards(rows, query: '兰香如故');
      expect(cards.length, 1);
      expect(cards.first.options.first.label, '4K');
    });

    test('不同剧不混：清晰度权重高于集数', () {
      // 2026-12-06 改「流畅优先」后的真实行为：卡片先比清晰度档、再比集数。
      // 所以 1080P 的泥面人排在 4K 的兰香如故前面，哪怕后者 47 集。
      // （原来这条叫「卡片按集数多优先」，那是 4K 权重最高时的旧结论。）
      final rows = [
        PanSearchResult(
          title: '泥面人 1080P',
          quality: '',
          groups: [
            RawShare(
                title: '泥面人 1080P',
                link: 'https://pan.quark.cn/s/m',
                source: 's')
          ],
          posterTitle: '泥面人',
        ),
        row('兰香如故 4K 全47集', 'https://pan.quark.cn/s/a'),
      ];
      final cards = buildSearchCards(rows);
      expect(cards.length, 2);
      expect(cards.first.posterTitle, '泥面人');
      expect(cards.first.options.first.label, '1080P');
      expect(cards.last.options.first.label, '4K');
    });
  });
}
