import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/domain/models/home_series.dart';
import 'package:heihei/widgets/danmu_layer.dart';
import 'package:heihei/widgets/home_feed_overlays.dart';
import 'package:heihei/widgets/home_series_sheet.dart';

List<HomeSeriesItem> makeSeasons([int count = 8]) =>
    HomeSeriesItem.fromRecommendations(
      List.generate(
        count,
        (index) => {
          'id': index + 1,
          'name': '测试剧第${index + 1}季',
          'season': index + 1,
          'isSeason': true,
          'remark': '全24集',
          'cover': '',
        },
      ),
    );

void installViewport(
  WidgetTester tester, {
  double width = 1220 / 3,
  double height = 904,
}) {
  tester.view.physicalSize = Size(width * 3, height * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
}

Widget host(Widget child, {double textScale = 1}) => MaterialApp(
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
          ),
          child: Scaffold(body: child),
        ),
  ),
);

Widget seriesSheet({
  VoidCallback? onClose,
  ValueChanged<HomeSeriesItem>? onPlay,
  Future<void> Function(HomeSeriesItem)? onFavorite,
  String novel = '原著小说',
}) => HomeSeriesSheet(
  items: makeSeasons(),
  novel: novel,
  onClose: onClose ?? () {},
  onPlay: onPlay ?? (_) {},
  onFavorite: onFavorite ?? (_) async {},
  isFavorite: (_) => false,
  imageUrl: (_) => '',
);

void main() {
  testWidgets('drawer scales its height on a smaller viewport', (tester) async {
    installViewport(tester, width: 320, height: 760);
    await tester.pumpWidget(host(seriesSheet(novel: '')));
    final bounds = tester.getRect(find.byKey(const ValueKey('home-series-panel')));
    expect(bounds.height, closeTo(760 * 1646 / 2712, 0.001));
    expect(bounds.bottom, 760);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'slow downward pull at the top of the list dismisses the drawer',
    (tester) async {
      installViewport(tester);
      var closed = 0;
      await tester.pumpWidget(host(seriesSheet(onClose: () => closed++)));
      final gesture = await tester.startGesture(const Offset(200, 520));
      for (var step = 0; step < 35; step++) {
        await gesture.moveBy(const Offset(0, 4));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await tester.pumpAndSettle();
      expect(closed, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'homepage danmu uses two fixed lanes and preserves player defaults',
    (tester) async {
      installViewport(tester);
      final position = ValueNotifier<Duration>(Duration.zero);
      addTearDown(position.dispose);
      await tester.pumpWidget(
        host(
          Stack(
            children: [
              HomeDanmakuOverlay(
                position: position,
                items: const [],
                enabled: true,
                opacity: 0.7,
                speed: 2,
              ),
            ],
          ),
        ),
      );
      final layer = tester.widget<DanmakuLayer>(find.byType(DanmakuLayer));
      expect(layer.tracks, 2);
      expect(layer.fontSize, 16);
      expect(layer.area, 1);
      expect(layer.opacity, 0.7);
      expect(layer.flyTime, const Duration(milliseconds: 4250));
      final bounds = tester.getRect(find.byType(DanmakuLayer));
      expect(bounds.top, 96);
      expect(bounds.height, 82);
      expect(bounds.width, closeTo(1220 / 3, 0.001));
      final playerLayer = DanmakuLayer(position: position, items: const []);
      expect(playerLayer.tracks, 4);
      expect(playerLayer.fontSize, 13);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test('homepage danmu and drawer reference metrics', () {
    expect(HomeFeedMetrics.danmuFontSize, 16);
    expect(HomeFeedMetrics.danmuTracks, 2);
    expect(HomeFeedMetrics.danmuTop, 96);
    expect((HomeFeedMetrics.danmuHeight - 14) / 2, 34);
    expect(HomeFeedMetrics.sheetHeight(904), closeTo(1646 / 3, 0.001));
    expect(
      HomeFeedMetrics.previewTop(
        screenHeight: 904,
        videoHeight: 1220 / 3 * 9 / 16,
        statusBarHeight: 41.333,
      ),
      closeTo(84, 0.5),
    );
  });

  testWidgets('homepage capsules match measured sizes and remain interactive', (
    tester,
  ) async {
    installViewport(tester);
    var toggled = false;
    var opened = false;
    await tester.pumpWidget(
      host(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            HomeDanmuChip(enabled: true, onTap: () => toggled = true),
            HomeSeriesCapsule(seasonCount: 12, onTap: () => opened = true),
          ],
        ),
      ),
    );
    expect(tester.getSize(find.byType(HomeDanmuChip)), const Size(32, 32));
    expect(tester.getSize(find.byType(HomeSeriesCapsule)).height, 28);
    expect(find.text('系列剧·已上线12季'), findsOneWidget);
    final text = tester.widget<Text>(find.text('系列剧·已上线12季'));
    expect(text.style?.fontSize, 12);
    await tester.tap(find.byType(HomeDanmuChip));
    await tester.tap(find.byType(HomeSeriesCapsule));
    expect(toggled, isTrue);
    expect(opened, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('single season does not show a series capsule', (tester) async {
    await tester.pumpWidget(
      host(HomeSeriesCapsule(seasonCount: 1, onTap: () {})),
    );
    expect(find.textContaining('系列剧'), findsNothing);
  });

  testWidgets(
    'drawer height, covers, buttons and row pitch match the reference',
    (tester) async {
      installViewport(tester);
      await tester.pumpWidget(host(seriesSheet()));
      final panel = find.descendant(
        of: find.byType(HomeSeriesSheet),
        matching: find.byType(Material),
      );
      final bounds = tester.getRect(panel);
      expect(bounds.height, closeTo(1646 / 3, 0.001));
      expect(bounds.top, closeTo(1066 / 3, 0.001));
    final handle = find.byKey(const ValueKey('home-series-handle'));
    final handleInk = tester.getRect(find.descendant(
      of: handle,
      matching: find.byType(DecoratedBox),
    ));
    expect(handleInk.size, const Size(36, 4));
    expect(handleInk.top - bounds.top, 8);
    expect(tester.getSize(find.byKey(const ValueKey('home-series-favorite-1'))),
        const Size(60, 28));
    expect(tester.widget<Material>(panel).borderRadius,
        const BorderRadius.vertical(top: Radius.circular(12)));
      final first = tester.getRect(find.text('测试剧第1季'));
      final second = tester.getRect(find.text('测试剧第2季'));
      expect(first.left, closeTo(16 + 208 / 3 + 12, 0.01));
      expect(second.top - first.top, closeTo(118, 0.01));
      final buttons = find.text('收藏');
      expect(buttons, findsWidgets);
      final coverBoxes = find.byWidgetPredicate(
        (widget) =>
            widget is SizedBox &&
            widget.width == 208 / 3 &&
            widget.height == 98,
      );
      expect(coverBoxes, findsWidgets);
      expect(tester.widget<Text>(find.text('测试剧第1季')).style?.fontSize, 14);
      expect(
        tester.widget<Text>(find.textContaining('原著小说')).style?.fontSize,
        12,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('novel and heading scroll with rows while handle stays fixed', (
    tester,
  ) async {
    installViewport(tester);
    await tester.pumpWidget(host(seriesSheet()));
    final heading = find.textContaining('系列剧');
    expect(heading, findsOneWidget);
    final panelBefore = tester.getRect(
      find.descendant(
        of: find.byType(HomeSeriesSheet),
        matching: find.byType(Material),
      ),
    );
    await tester.drag(find.byType(ListView), const Offset(0, -230));
    await tester.pumpAndSettle();
    expect(heading, findsNothing);
    expect(
      tester.getRect(
        find.descendant(
          of: find.byType(HomeSeriesSheet),
          matching: find.byType(Material),
        ),
      ),
      panelBefore,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('handle cannot expand upward and downward drag dismisses', (
    tester,
  ) async {
    installViewport(tester);
    var closed = 0;
    await tester.pumpWidget(host(seriesSheet(onClose: () => closed++)));
    final top = 904 - HomeFeedMetrics.sheetHeight(904);
    await tester.dragFrom(Offset(200, top + 12), const Offset(0, -100));
    await tester.pumpAndSettle();
    expect(closed, 0);
    await tester.dragFrom(Offset(200, top + 12), const Offset(0, 140));
    await tester.pumpAndSettle();
    expect(closed, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('row selection and favorite callbacks receive the real season', (
    tester,
  ) async {
    installViewport(tester);
    HomeSeriesItem? played;
    HomeSeriesItem? favorite;
    await tester.pumpWidget(
      host(
        seriesSheet(
          onPlay: (item) => played = item,
          onFavorite: (item) async => favorite = item,
        ),
      ),
    );
    await tester.tap(find.text('收藏').first);
    await tester.pumpAndSettle();
    expect(favorite?.id, 1);
    expect(played, isNull);
    await tester.tap(find.text('测试剧第2季'));
    expect(played?.id, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('drawer supports large text and absent novel without overflow', (
    tester,
  ) async {
    installViewport(tester, width: 320);
    await tester.pumpWidget(host(seriesSheet(novel: ''), textScale: 1.5));
    expect(find.text('原著小说'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
