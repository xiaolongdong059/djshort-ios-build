// T139 · 线上搜索 P0+P1+P2 纯逻辑单测（M1/M2/M3/M4/M5）。
import 'package:flutter_test/flutter_test.dart';

import 'package:heihei/data/hg/hg_search_client.dart';
import 'package:heihei/data/hg/hg_search_merge.dart';
import 'package:heihei/data/local/local_source.dart';
import 'package:heihei/domain/models/vod.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('M1 归一化', () {
    test('带标点 / 不带标点同一词 → 同一个 k', () {
      final a = normalizeSearchKeyword('大乾毒士，千古第三阳谋！');
      final b = normalizeSearchKeyword('大乾毒士千古第三阳谋');
      expect(a, b);
      expect(a, '大乾毒士千古第三阳谋');
      // LocalSource 内部 _norm 必须与回归项同一实现
      expect(LocalSource.normKeyword('大乾毒士，千古第三阳谋！'),
          LocalSource.normKeyword('大乾毒士千古第三阳谋'));
      expect(normalizeSearchKeyword('  ABC，def! '), 'abcdef');
    });
  });

  group('M2 翻页纯逻辑', () {
    test('按 id 去重合并，保留首次出现', () {
      final base = <Map<String, dynamic>>[
        {'id': 1, 'name': 'a'},
        {'id': 2, 'name': 'b'},
      ];
      final more = <Map<String, dynamic>>[
        {'id': 2, 'name': 'b2'},
        {'id': 3, 'name': 'c'},
      ];
      final out = mergeByKey(base, more, (m) => m['id']);
      expect(out.map((e) => e['id']).toList(), [1, 2, 3]);
      expect(out[1]['name'], 'b');
    });

    test('has_more=false / 无 next / 到 16 页上限都停', () {
      expect(
          shouldContinuePaging(
              pagesLoaded: 1, hasMore: false, nextOffset: 20),
          isFalse);
      expect(
          shouldContinuePaging(
              pagesLoaded: 1, hasMore: true, nextOffset: 0),
          isFalse);
      expect(
          shouldContinuePaging(
              pagesLoaded: 16, hasMore: true, nextOffset: 320),
          isFalse);
      expect(
          shouldContinuePaging(
              pagesLoaded: 1, hasMore: true, nextOffset: 20),
          isTrue);
    });
  });

  group('M3 名称索引字段取法（T138 口径）', () {
    Map<String, dynamic> item({
      required String wordTypeStr,
      String? keyword,
      Map<String, dynamic>? videoData,
      String name = '',
    }) =>
        <String, dynamic>{
          // 数值 word_type 故意都给 2：它同时对应 title 与 short_play_name
          'word_type': 2,
          'word_type_str': wordTypeStr,
          'keyword': keyword,
          'name': name,
          if (videoData != null) 'video_data': videoData,
        };

    test('word_type_str 过滤、sid 取法、19 位校验、1001 过滤、需补全标记', () {
      final js = <String, dynamic>{
        'code': 0,
        'data': <String, dynamic>{
          'query_result_v2': <dynamic>[
            // title：数值 word_type=2 与 short_play_name 相同，必须靠 str 排除
            item(
              wordTypeStr: 'title',
              keyword: '1111111111111111111',
              videoData: <String, dynamic>{
                'series_id': '1111111111111111111',
                'title': '标题条目',
                'content_type': 1004,
                'episode_cnt': 10,
              },
            ),
            // 无 video_data：只有 keyword（19 位）→ 需补全
            item(
              wordTypeStr: 'short_play_name',
              keyword: '2222222222222222222',
              name: '只补全的季',
            ),
            // 正常正剧：sid 取 video_data.series_id
            item(
              wordTypeStr: 'short_play_name',
              keyword: '3333333333333333333',
              videoData: <String, dynamic>{
                'series_id': '4444444444444444444',
                'title': '正常正剧',
                'content_type': 1004,
                'episode_cnt': 88,
                'cover': 'https://x/cover.jpg',
              },
            ),
            // 1001 切片 → 不并入
            item(
              wordTypeStr: 'short_play_name',
              keyword: '5555555555555555555',
              videoData: <String, dynamic>{
                'series_id': '6666666666666666666',
                'title': '话题切片',
                'content_type': 1001,
              },
            ),
            // keyword 不是 19 位 → 不要
            item(
              wordTypeStr: 'short_play_name',
              keyword: '12345',
              name: '短词',
            ),
            // video_data.series_id 存在但不是 19 位 → 不回退 keyword，直接不要
            item(
              wordTypeStr: 'short_play_name',
              keyword: '7777777777777777777',
              videoData: <String, dynamic>{
                'series_id': 'not-a-sid',
                'title': '脏 sid',
                'content_type': 1004,
              },
            ),
          ],
        },
      };
      final out = HgSearchClient.parseNameIndex(js);
      expect(out.length, 2);
      final need = out.first;
      expect(need['id'], 2222222222222222222);
      expect(need['name'], '只补全的季');
      expect(need['needsFill'], isTrue);
      expect(need['remark'], '需补全');
      expect(need['cover'], '');
      final normal = out.last;
      expect(normal['id'], 4444444444444444444);
      expect(normal['name'], '正常正剧');
      expect(normal['needsFill'], isFalse);
      expect(normal['remark'], '全88集');
      expect(normal['cover'], 'https://x/cover.jpg');
      expect(normal['source'], '在线');
    });

    test('搜索页 1001 切片过滤，content_type=1 的正剧保留，非法 sid 丢弃', () {
      final js = <String, dynamic>{
        'code': 0,
        'search_tabs': <dynamic>[
          <String, dynamic>{
            'tab_type': 11,
            'has_more': false,
            'next_offset': 0,
            'data': <dynamic>[
              <String, dynamic>{
                'video_data': <dynamic>[
                  <String, dynamic>{
                    'title': '切片',
                    'series_id': '1001',
                    'content_type': 1001,
                  },
                  <String, dynamic>{
                    'title': '演员词命中的正剧',
                    'series_id': '2002',
                    'content_type': 1,
                    'episode_cnt': 81,
                  },
                  <String, dynamic>{
                    'title': '没有 sid',
                    'series_id': '',
                  },
                  <String, dynamic>{
                    'title': 'sid 不是数字',
                    'series_id': 'abc',
                    'content_type': 1004,
                  },
                ],
              },
            ],
          },
        ],
      };
      final page = HgSearchClient.parseResponse(js);
      expect(page.items.map((e) => e['name']).toList(), ['演员词命中的正剧']);
      expect(page.items.first['id'], 2002);
      expect(page.items.first['remark'], '全81集');
    });
  });

  group('M4 分季补齐纯逻辑', () {
    test('中文季号解析（零〇一二两三四五六七八九十百）', () {
      expect(parseSeasonNumber('零'), 0);
      expect(parseSeasonNumber('〇'), 0);
      expect(parseSeasonNumber('一'), 1);
      expect(parseSeasonNumber('两'), 2);
      expect(parseSeasonNumber('十'), 10);
      expect(parseSeasonNumber('十一'), 11);
      expect(parseSeasonNumber('二十'), 20);
      expect(parseSeasonNumber('三十五'), 35);
      expect(parseSeasonNumber('一百'), 100);
      expect(parseSeasonNumber('一百零三'), 103);
      expect(parseSeasonNumber('二百一十'), 210);
      expect(parseSeasonNumber('35'), 35);
    });

    test('标题拆 base / 季号 / 单位；无季号视为第 1 季', () {
      final a = parseSeasonTitle('大乾毒士，千古第三阳谋！第四季');
      expect(a.base, '大乾毒士千古第三阳谋');
      expect(a.season, 4);
      expect(a.unit, '季');
      expect(a.hasSeason, isTrue);
      final b = parseSeasonTitle('凡人修仙传 第35季');
      expect(b.season, 35);
      expect(b.base, '凡人修仙传');
      final c = parseSeasonTitle('总裁归来：从天桥开始');
      expect(c.hasSeason, isFalse);
      expect(c.season, 1);
      expect(keywordHasSeason('凡人第35季'), isTrue);
      expect(keywordHasSeason('总裁'), isFalse);
    });

    test('分组：base + 单位；无季号并进第 1 季', () {
      final cards = <Map<String, dynamic>>[
        {'id': 1, 'name': '大乾毒士，千古第三阳谋！第一季'},
        {'id': 2, 'name': '大乾毒士，千古第三阳谋！第四季'},
        {'id': 3, 'name': '大乾毒士，千古第三阳谋！'},
        {'id': 4, 'name': '某剧 第一部'},
        {'id': 5, 'name': '某剧 第二部'},
      ];
      final groups = groupBySeason(cards);
      final g1 = groups.firstWhere((g) => g.base == '大乾毒士千古第三阳谋');
      expect(g1.unit, '季');
      expect(g1.seasons, {1, 4});
      expect(g1.needsFill, isTrue);
      final g2 = groups.firstWhere((g) => g.base == '某剧');
      expect(g2.unit, '部');
      expect(g2.seasons, {1, 2});
      expect(g2.needsFill, isFalse, reason: '已知季数 == 最大季，不缺季');
    });

    test('缺季候选词：数字/中文 + 季/部，预算封顶', () {
      final cards = <Map<String, dynamic>>[
        {'id': 1, 'name': '大乾毒士，千古第三阳谋！第一季'},
        {'id': 2, 'name': '大乾毒士，千古第三阳谋！第四季'},
      ];
      final plans = planSeasonFill(cards);
      expect(plans.length, 1);
      expect(plans.first.missing, [2, 3]);
      expect(plans.first.candidates, contains('大乾毒士千古第三阳谋第二季'));
      expect(plans.first.candidates, contains('大乾毒士千古第三阳谋第2部'));
      expect(plans.first.candidates.length, lessThanOrEqualTo(10));

      final capped = planSeasonFill(cards, maxQueries: 3);
      expect(capped.first.candidates.length, 3);
    });

    test('单季剧不补；同系列按季号升序重排', () {
      final single = <Map<String, dynamic>>[
        {'id': 1, 'name': '单季剧'},
      ];
      expect(planSeasonFill(single), isEmpty);

      final items = <Map<String, dynamic>>[
        {'id': 1, 'name': '系列第四季'},
        {'id': 2, 'name': '别的剧'},
        {'id': 3, 'name': '系列第一季'},
        {'id': 4, 'name': '系列第三季'},
        {'id': 5, 'name': '系列第二季'},
      ];
      final sorted = sortCardsBySeason(items);
      expect(sorted.map((e) => e['name']).toList(), [
        '系列第一季',
        '别的剧',
        '系列第二季',
        '系列第三季',
        '系列第四季',
      ]);
    });
  });

  group('M5 字段补全', () {
    test('详情解析成功 / 失败（空 data 不给简介）', () {
      final ok = HgSearchClient.parseDetailsResponse(<String, dynamic>{
        'code': 0,
        'data': <String, dynamic>{
          '1234567890123456789': <String, dynamic>{
            'video_data': <String, dynamic>{
              'series_id': '1234567890123456789',
              'series_title': '有简介的剧',
              'series_intro': '这是简介',
              'series_cover': 'https://x/c.jpg',
              'episode_cnt': 80,
              'secondary_infos': <dynamic>[
                <String, dynamic>{'content': '都市爱情'},
                <String, dynamic>{'content': '演员·张三'},
                <String, dynamic>{'content': '全80集'},
              ],
            },
          },
        },
      });
      expect(ok.length, 1);
      final d = ok['1234567890123456789']!;
      expect(d['brief'], '这是简介');
      expect(d['ep'], 80);
      expect(d['cover'], 'https://x/c.jpg');
      expect(d['tags'], contains('都市爱情'));
      expect(d['actors'], contains('张三'));

      // 失败 / 空 / 结构不对一律空 map
      expect(
          HgSearchClient.parseDetailsResponse(<String, dynamic>{
            'code': 0,
            'data': <String, dynamic>{},
          }),
          isEmpty);
      expect(
          HgSearchClient.parseDetailsResponse(<String, dynamic>{
            'code': 0,
            'data': <String, dynamic>{
              '123': <String, dynamic>{},
            },
          }),
          isEmpty);
      expect(
          HgSearchClient.parseDetailsResponse(<String, dynamic>{
            'code': 1,
            'data': 'x',
          }),
          isEmpty);
    });

    test('详情失败时卡上简介仍为空（不假装有），成功才补', () {
      final cur = VodCard(
        id: 1,
        name: '剧',
        cover: '',
        brief: '',
        remark: '需补全',
      );
      final unchanged = mergeDetailIntoVodCard(cur, null);
      expect(unchanged.brief, '');
      final empty = mergeDetailIntoVodCard(cur, <String, dynamic>{});
      expect(empty.brief, '');
      expect(empty.remark, '需补全');

      final filled = mergeDetailIntoVodCard(cur, <String, dynamic>{
        'brief': '补上了',
        'ep': 80,
        'cover': 'https://x/c.jpg',
      });
      expect(filled.brief, '补上了');
      expect(filled.remark, '全80集');
      expect(filled.cover, 'https://x/c.jpg');
    });

    test('卡片元信息行含集数与来源', () {
      final card = VodCard(
        id: 1,
        name: '剧',
        cover: '',
        remark: '全95集',
        cate: '短剧',
        source: '在线',
      );
      final meta = searchItemMeta(card);
      expect(meta, contains('全95集'));
      expect(meta, contains('在线'));
      expect(meta, '短剧/全95集/在线');
    });
  });
}
