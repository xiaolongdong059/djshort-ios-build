// T144：B11 批量详情空正文重试 / B13 翻页触发 / B15 裸「十二」季号。
import 'package:flutter_test/flutter_test.dart';

import 'package:heihei/data/hg/hg_search_client.dart';
import 'package:heihei/data/hg/hg_search_merge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('B11 批量详情空正文重试 + 解析', () {
    test('只有 post empty 才重试，最多 3 次', () {
      expect(
        shouldRetryDetailEmpty(attempts: 1, error: 'post empty 200'),
        isTrue,
      );
      expect(
        shouldRetryDetailEmpty(attempts: 2, error: 'post empty 200'),
        isTrue,
      );
      expect(
        shouldRetryDetailEmpty(attempts: 3, error: 'post empty 200'),
        isFalse,
      );
      // 签名 / 参数 / 网络错不重试。
      expect(
        shouldRetryDetailEmpty(attempts: 1, error: 'post code=10001'),
        isFalse,
      );
      expect(
        shouldRetryDetailEmpty(attempts: 1, error: 'SocketException: x'),
        isFalse,
      );
    });

    test('解析保留 brief / tags / ep，空正文无副作用', () {
      final js = <String, dynamic>{
        'code': 0,
        'data': <String, dynamic>{
          '7703109492040272921': <String, dynamic>{
            'video_data': <String, dynamic>{
              'series_id': '7703109492040272921',
              'series_intro': '简介正文',
              'series_title': '剧名',
              'series_cover': 'https://x/c.jpg',
              'episode_cnt': 126,
              'secondary_infos': <dynamic>[
                <String, dynamic>{'content': '古装'},
              ],
            },
          },
        },
      };
      final out = HgSearchClient.parseDetailsResponse(js);
      expect(out['7703109492040272921']?['brief'], '简介正文');
      expect(out['7703109492040272921']?['title'], '剧名');
      expect(out['7703109492040272921']?['ep'], 126);
      expect(out['7703109492040272921']?['tags'], contains('古装'));
      expect(
        HgSearchClient.parseDetailsResponse(<String, dynamic>{'code': 0}),
        isEmpty,
      );
    });
  });

  group('B13 翻页触发判据', () {
    bool call({
      required double pixels,
      required double max,
      required bool hasMore,
      required bool loading,
      required int pages,
      required int next,
    }) =>
        shouldAutoLoadMore(
          pixels: pixels,
          maxScrollExtent: max,
          hasMore: hasMore,
          loadingMore: loading,
          pagesLoaded: pages,
          nextOffset: next,
          maxPages: 16,
        );

    test('距底 400 内 / 列表未填满视口 → 触发', () {
      expect(
          call(
              pixels: 600,
              max: 1000,
              hasMore: true,
              loading: false,
              pages: 1,
              next: 20),
          isTrue);
      // 列表还没填满视口（max=0），没有滚动事件也要续页。
      expect(
          call(
              pixels: 0,
              max: 0,
              hasMore: true,
              loading: false,
              pages: 1,
              next: 20),
          isTrue);
      // 正好到底。
      expect(
          call(
              pixels: 1000,
              max: 1000,
              hasMore: true,
              loading: false,
              pages: 1,
              next: 20),
          isTrue);
    });

    test('未到底 / 正在加载 / 无下一页 / 到 16 页 → 不触发', () {
      expect(
          call(
              pixels: 100,
              max: 1000,
              hasMore: true,
              loading: false,
              pages: 1,
              next: 20),
          isFalse);
      expect(
          call(
              pixels: 900,
              max: 1000,
              hasMore: true,
              loading: true,
              pages: 1,
              next: 20),
          isFalse);
      expect(
          call(
              pixels: 900,
              max: 1000,
              hasMore: false,
              loading: false,
              pages: 1,
              next: 20),
          isFalse);
      expect(
          call(
              pixels: 900,
              max: 1000,
              hasMore: true,
              loading: false,
              pages: 1,
              next: 0),
          isFalse);
      expect(
          call(
              pixels: 900,
              max: 1000,
              hasMore: true,
              loading: false,
              pages: 16,
              next: 320),
          isFalse);
    });
  });

  group('B15 裸「十二」季号', () {
    test('复合中文数词解析', () {
      expect(parseSeasonNumber('十二'), 12);
      expect(parseSeasonNumber('二十'), 20);
      expect(parseSeasonNumber('二十三'), 23);
      expect(parseSeasonNumber('一百零五'), 105);
    });

    test('末尾裸季号进入季组，不误伤剧名中间的数字', () {
      const title = '大乾毒士，千古第三阳谋！十二';
      final t = parseSeasonTitle(title);
      expect(t.hasSeason, isTrue);
      expect(t.season, 12);
      expect(t.unit, '季');
      expect(t.base, '大乾毒士千古第三阳谋');
      expect(t.matched, '十二');

      final withDi = parseSeasonTitle('大乾毒士，千古第三阳谋！第十二');
      expect(withDi.hasSeason, isTrue);
      expect(withDi.season, 12);
      expect(withDi.matched, '第十二');

      final noSeason = parseSeasonTitle('大乾毒士，千古第三阳谋！');
      expect(noSeason.hasSeason, isFalse);
      expect(noSeason.season, 1);
    });

    test('「十二」与 1..11 季一起排序 → 1..12', () {
      final cards = <Map<String, dynamic>>[
        for (var n = 1; n <= 11; n++)
          <String, dynamic>{
            'id': 's$n',
            'name': '大乾毒士，千古第三阳谋！第$n季',
          },
        <String, dynamic>{
          'id': 's12',
          'name': '大乾毒士，千古第三阳谋！十二',
        },
      ];
      // 打乱：十二放最前，第 5 季放最后。
      cards.insert(0, cards.removeLast());
      cards.add(cards.removeAt(5));
      final sorted = sortCardsBySeason(cards);
      final seasons = sorted
          .map((c) => parseSeasonTitle('${c['name']}').season)
          .toList();
      expect(seasons, <int>[for (var n = 1; n <= 12; n++) n]);
    });
  });
}
