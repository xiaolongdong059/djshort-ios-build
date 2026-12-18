// T142 · 红果源详情页与入口分流纯逻辑单测。
import 'package:flutter_test/flutter_test.dart';

import 'package:heihei/pages/hg_detail_logic.dart';

void main() {
  group('T142 入口分流（只红果源走 B 路线）', () {
    test('hg=true，其它源全 false', () {
      expect(hgUsesDirectPlayer('hg'), isTrue);
      expect(hgUsesDirectPlayer('pan'), isFalse);
      expect(hgUsesDirectPlayer('hy'), isFalse);
      expect(hgUsesDirectPlayer('cms'), isFalse);
      expect(hgUsesDirectPlayer(''), isFalse);
    });
  });

  group('T142 区块顺序对齐 T140 §2.2', () {
    test('11 段顺序逐项一致', () {
      expect(hgDetailSectionOrder, [
        HgDetailSection.appBar,
        HgDetailSection.hero,
        HgDetailSection.stats,
        HgDetailSection.basicInfo,
        HgDetailSection.people,
        HgDetailSection.reviewsHeader,
        HgDetailSection.ratingCard,
        HgDetailSection.reviewCards,
        HgDetailSection.relatedWorks,
        HgDetailSection.recommend,
        HgDetailSection.writeReview,
      ]);
    });

    test('降级：无接口区块不渲染（剧评头/横滑卡/相关作品/写剧评）', () {
      expect(hgDetailRenderedSections, isNot(contains(HgDetailSection.reviewsHeader)));
      expect(hgDetailRenderedSections, isNot(contains(HgDetailSection.reviewCards)));
      expect(hgDetailRenderedSections, isNot(contains(HgDetailSection.relatedWorks)));
      expect(hgDetailRenderedSections, isNot(contains(HgDetailSection.writeReview)));
      // 渲染集合是顺序表的保序子集
      final idx = [
        for (final s in hgDetailSectionOrder)
          if (hgDetailRenderedSections.contains(s)) s,
      ];
      expect(idx, hgDetailRenderedSections.toList());
    });

    test('改造三：播放源/下载/投屏/选集不在红果详情页', () {
      expect(hgDetailRemovedFeatures,
          containsAll(<String>['播放源', '下载', '投屏', '选集']));
      final names = HgDetailSection.values.map((e) => e.name).toList();
      expect(names, isNot(contains('sourceSection')));
      expect(names, isNot(contains('download')));
      expect(names, isNot(contains('cast')));
      expect(names, isNot(contains('episodeSection')));
    });
  });

  group('T142 基本信息 / 标签 / 人物', () {
    test('标签最多 4 颗、去空 trim', () {
      final raw = <String, dynamic>{
        'tags': ['古装', ' 朝堂谋略 ', '', '势力纷争', '揭露阴谋', '第五颗'],
      };
      expect(hgTagsOf(raw), ['古装', '朝堂谋略', '势力纷争', '揭露阴谋']);
      expect(hgTagsOf(<String, dynamic>{}), isEmpty);
    });

    test('标签 → 搜索词（trim）', () {
      expect(hgTagSearchQuery(' 古装 '), '古装');
      expect(hgTagSearchQuery(''), '');
    });

    test('人物串拆分（空格/逗号/顿号）', () {
      expect(hgPeopleOf('高阳 武曌'), ['高阳', '武曌']);
      expect(hgPeopleOf('A，B、C'), ['A', 'B', 'C']);
      expect(hgPeopleOf('  '), isEmpty);
    });

    test('简介折叠 2 行 / 展开 7 行', () {
      expect(hgBriefCollapsedLines, 2);
      expect(hgBriefExpandedLines, 7);
    });
  });

  group('T142 三格数据降级', () {
    test('收藏量：缺失/null/<=0 → 不成格', () {
      expect(hgFavoriteCountOf(<String, dynamic>{}), isNull);
      expect(hgFavoriteCountOf(<String, dynamic>{'favoriteCount': null}), isNull);
      expect(hgFavoriteCountOf(<String, dynamic>{'favoriteCount': 0}), isNull);
      expect(hgFavoriteCountOf(<String, dynamic>{'favoriteCount': 241000}), 241000);
      expect(hgShowFavoriteCell(null), isFalse);
      expect(hgShowFavoriteCell(0), isFalse);
      expect(hgShowFavoriteCell(1), isTrue);
    });

    test('收藏量文案（万/亿/原值）', () {
      expect(hgFormatCount(241000), '24.1万');
      expect(hgFormatCount(45630000), '4563万');
      expect(hgFormatCount(120000000), '1.2亿');
      expect(hgFormatCount(999), '999');
    });

    test('评分：stars<=0 = 暂无评分（本地 meta 无 rating 字段）', () {
      expect(hgHasRating(0), isFalse);
      expect(hgHasRating(8.8), isTrue);
    });
  });

  group('T142 收藏态 / 标题截断', () {
    test('收藏点一次切一次', () {
      expect(hgNextFavoriteState(false), isTrue);
      expect(hgNextFavoriteState(true), isFalse);
    });

    test('顶栏标题按 rune 截断', () {
      expect(hgEllipsizeTitle('大乾毒士，千古第三阳谋！第六季'),
          '大乾毒士，千古第三阳谋！第六…');
      expect(hgEllipsizeTitle('短剧'), '短剧');
      expect(hgEllipsizeTitle('abcdefghijklmnopq', maxRunes: 5), 'abcde…');
    });
  });
}
