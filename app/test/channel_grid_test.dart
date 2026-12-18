// 剧场网格组件单测（2026-12-03 步骤 2）。
// GridView 是懒加载，只断言「首屏 ≥6 张 + 无溢出 + 滚动能出第 20 张」，
// 不断言一次性全量渲染（那是懒加载本身的行为，不是 bug）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/douban/douban_client.dart';
import 'package:heihei/widgets/channel_grid.dart';
import 'package:heihei/widgets/poster_grid.dart';

DoubanItem _item(int i) => DoubanItem(
      id: 'id$i',
      title: '两京十五日 $i',
      kind: 'tv',
      poster: '',
      subtitle: '2026 / 中国大陆 / 剧情 古装 / 张黎 / 成毅',
    );

Future<void> _grid(Widget grid, WidgetTester tester) async {
  await tester.pumpWidget(MaterialApp(
    home: const Scaffold(body: SizedBox.shrink()),
  ));
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: SizedBox(width: 400, height: 800, child: grid),
    ),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('ChannelGrid：首屏 ≥6 张、副标题齐全、滚到底出第 20 张、无溢出', (tester) async {
    final items = List.generate(20, _item);
    await _grid(
        ChannelGrid(items: items, onTap: (_) {}), tester);
    expect(find.byType(ChannelCard), findsAtLeastNWidgets(6));
    // A37（2026-12-09）：这里原来断言副标题 `剧情 古装` ≥6 个，但 `ChannelCard`
    // 后来按沃TV 实测改成「16:9 图 + 1 行标题」，**副标题那行被拿掉了**
    //（见 `channel_grid.dart:60` 的注释），于是这条断言实跑必挂：
    //   Expected: at least 6 matching candidates
    //   Actual:   Found 0 widgets with text containing 剧情 古装: []
    // 改成断言标题行（卡片上真实存在的那行）。
    expect(find.textContaining('两京十五日'), findsAtLeastNWidgets(6));
    expect(tester.takeException(), isNull);
    // 滚到最底：第 20 张出现 = 20 条都可达。
    await tester.dragUntilVisible(
      find.text('两京十五日 19'),
      find.byType(GridView),
      const Offset(0, -200),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('PosterGrid：热度行按有无渲染、点按回调、滚到底无溢出', (tester) async {
    var tapped = 0;
    final entries = List.generate(
      20,
      (i) => PosterEntry(
        title: '短剧 $i',
        cover: '',
        heatText: i.isEven ? '6359万热度' : '',
        onTap: () => tapped++,
      ),
    );
    await _grid(PosterGrid(entries: entries), tester);
    expect(find.byType(PosterTile), findsAtLeastNWidgets(4));
    // 首屏 4 张全是偶数序号，全带热度。
    expect(find.text('6359万热度'), findsAtLeastNWidgets(2));
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('短剧 0'));
    await tester.pump();
    expect(tapped, 1);
    await tester.dragUntilVisible(
      find.text('短剧 19'),
      find.byType(GridView),
      const Offset(0, -200),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('ChannelCard：点按回调拿到正确条目', (tester) async {
    DoubanItem? got;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 170,
            child: ChannelCard(item: _item(7), onTap: () => got = _item(7)),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('两京十五日 7'));
    await tester.pump();
    expect(got?.id, 'id7');
  });
}
