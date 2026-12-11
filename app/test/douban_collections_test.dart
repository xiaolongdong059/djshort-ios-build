// 剧场频道映射表单测（2026-12-03 步骤 1）。
// 纯数据校验，不碰网络 —— 网络实测按任务书 12-03 已做过，真机阶段复核。
import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/douban/douban_collections.dart';

void main() {
  test('五个频道、顺序 = 剧集/电影/动漫/综艺/短剧（短剧垫底，2026-12-05）', () {
    expect(kTheaterChannels.length, 5);
    expect(kTheaterChannels.map((c) => c.label).toList(),
        ['剧集', '电影', '动漫', '综艺', '短剧']);
  });

  test('短剧频道全走红果、卡片是竖版海报；其余四个频道全走豆瓣、横图', () {
    final sd = kTheaterChannels.last;
    expect(sd.horizontal, isFalse);
    expect(sd.chips.every((c) => c.source == ChannelSource.hongguo), isTrue);
    expect(sd.chips.map((c) => c.label).toList(), ['真人剧', '漫剧', '排行榜']);
    for (final ch in kTheaterChannels.where((c) => c.label != '短剧')) {
      expect(ch.horizontal, isTrue, reason: '${ch.label} 应为横图网格');
      expect(ch.chips.isNotEmpty, isTrue, reason: '${ch.label} 至少一个 chip');
    }
  });

  test('每个豆瓣 chip 的参数都齐：collection 要 value，recentHot 要 category',
      () {
    for (final ch in kTheaterChannels.where((c) => c.label != '短剧')) {
      for (final chip in ch.chips) {
        switch (chip.source) {
          case ChannelSource.collection:
            expect(chip.value, isNotEmpty,
                reason: '${ch.label}·${chip.label} 缺集合 id');
          case ChannelSource.recentHot:
            expect(chip.category, isIn(['tv', 'movie']),
                reason: '${ch.label}·${chip.label} category 非法');
          // 2026-12-05 新增：tag 接口要 kind + tag 都齐，排序只能是 U/T/S。
          case ChannelSource.tagRecommend:
            expect(chip.kind, isIn(['tv', 'movie']),
                reason: '${ch.label}·${chip.label} kind 非法');
            expect(chip.tag, isNotEmpty,
                reason: '${ch.label}·${chip.label} 缺 tag');
            expect(chip.sort, isIn(['U', 'T', 'S']),
                reason: '${ch.label}·${chip.label} sort 非法');
          case ChannelSource.hongguo:
            fail('${ch.label} 不该出现红果 chip');
        }
      }
    }
  });

  test('已死的集合一个都不许出现（12-03 实测 404/0 条的那批）', () {
    const dead = <String>{
      'tv_british', // 404
      'movie_soon', // 0 条
      'tv_japanese_animation', // 404
      'tv_chinese_animation', // 404
    };
    for (final ch in kTheaterChannels.where((c) => c.label != '短剧')) {
      for (final chip in ch.chips) {
        expect(dead.contains(chip.value), isFalse,
            reason: '${ch.label}·${chip.label} 用了死集合 ${chip.value}');
      }
    }
    // 电影近期热门不许再走 recent_hot/movie（0 条）。
    final movie = kTheaterChannels.firstWhere((c) => c.label == '电影');
    expect(
      movie.chips.where((c) => c.source == ChannelSource.recentHot).isEmpty,
      isTrue,
      reason: '电影频道不许用 recentHot',
    );
  });
}
