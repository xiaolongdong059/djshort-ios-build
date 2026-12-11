import 'package:heihei/data/douban/douban_collections.dart';
import 'package:heihei/data/theater/hongguo_channel.dart';
import 'package:heihei/domain/models/vod.dart';
import 'package:flutter_test/flutter_test.dart';

/// 短剧频道数据层的纯逻辑断言（2026-12-03 步骤 4）。
///
/// 不碰网络：只验三档参数表与热度文案换算。接口本身的状态在 EXEC 记录里
/// 单列（本机 curl 连不上后端 → NOT RUN）。
VodCard _vod({int heatNum = 0, String heat = ''}) => VodCard(
      id: 1,
      name: '测',
      cover: '',
      heatNum: heatNum,
      heat: heat,
    );

void main() {
  test('短剧三档：参数表与 chips 的 hongguoTab 一一对应', () {
    // A37（2026-12-09）：原来取 `kTheaterChannels.first` —— 剧场频道表加了
    // 采集源频道（近期热门/国产剧/美剧…）之后，`first` 不再是红果那一档，
    // 这条断言从那天起**静态看必挂**（实跑 Expected ['真人剧','漫剧','排行榜']
    // / Actual ['近期热门','国产剧','美剧','英剧','韩剧','日剧','港剧','台剧','泰剧']）。
    // 现在按「chips 的 source 是红果」去找那一档，断言内容不变。
    final ch = kTheaterChannels.firstWhere(
      (c) => c.chips.isNotEmpty &&
          c.chips.every((x) => x.source == ChannelSource.hongguo),
      orElse: () => throw StateError('频道表里没有红果档'),
    );
    final chips = ch.chips;
    expect(chips.map((c) => c.label).toList(), <String>['真人剧', '漫剧', '排行榜']);
    expect(chips.map((c) => c.hongguoTab).toList(), <int>[0, 1, 2]);
    expect(kHongguoTabs.length, 3);
    for (var i = 0; i < chips.length; i++) {
      expect(chips[i].source, ChannelSource.hongguo);
      expect(kHongguoTabs[i].label, chips[i].label);
    }
  });

  test('三档参数：真人剧/漫剧 = 111，排行榜 = 108；type = human/comic/all', () {
    expect(HongguoChannel.specOf(0).tagId, 111);
    expect(HongguoChannel.specOf(0).typeKey, 'human');
    expect(HongguoChannel.specOf(1).tagId, 111);
    expect(HongguoChannel.specOf(1).typeKey, 'comic');
    expect(HongguoChannel.specOf(2).tagId, 108);
    expect(HongguoChannel.specOf(2).typeKey, 'all');
  });

  test('热度文案三段换算（照 rank_page._heatCapsule）', () {
    // ≥1 亿：1 位小数
    expect(HongguoChannel.heatTextOf(_vod(heatNum: 123456789)), '1.2亿热度');
    expect(HongguoChannel.heatTextOf(_vod(heatNum: 100000000)), '1.0亿热度');
    // 1 万~1 亿：四舍五入到整数万
    expect(HongguoChannel.heatTextOf(_vod(heatNum: 63590000)), '6359万热度');
    expect(HongguoChannel.heatTextOf(_vod(heatNum: 10000)), '1万热度');
    expect(HongguoChannel.heatTextOf(_vod(heatNum: 99999999)), '10000万热度');
    // 个位
    expect(HongguoChannel.heatTextOf(_vod(heatNum: 935)), '935热度');
  });

  test('heatNum 为 0 退回 vod.heat 原文，两者皆空给空串（不渲染热度行）', () {
    expect(HongguoChannel.heatTextOf(_vod(heatNum: 0, heat: '222万收藏')), '222万收藏');
    expect(HongguoChannel.heatTextOf(_vod(heatNum: 0, heat: '  ')), '');
    // heatNum 优先于 heat 文案
    expect(
      HongguoChannel.heatTextOf(_vod(heatNum: 63590000, heat: '222万收藏')),
      '6359万热度',
    );
  });
}
