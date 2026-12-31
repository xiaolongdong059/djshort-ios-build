import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/domain/models/home_series.dart';

Map<String, dynamic> seriesRecord(
  int id,
  String name, {
  bool? isSeason = true,
  int season = 1,
}) => {'id': '$id', 'name': name, 'isSeason': isSeason, 'season': season};

void main() {
  test('series requires at least two explicitly identified seasons', () {
    expect(HomeSeriesItem.fromRecommendations(null), isEmpty);
    expect(HomeSeriesItem.fromRecommendations({'data': []}), isEmpty);
    expect(
      HomeSeriesItem.fromRecommendations([seriesRecord(1, '第一季')]),
      isEmpty,
    );
    expect(
      HomeSeriesItem.fromRecommendations([
        seriesRecord(1, '第一季'),
        seriesRecord(2, '推荐剧', isSeason: false),
        seriesRecord(3, '未确认', isSeason: null),
      ]),
      isEmpty,
    );
  });

  test('series preserves API order and large identifiers', () {
    final items = HomeSeriesItem.fromRecommendations([
      seriesRecord(7674632108484086846, '第二季', season: 2),
      seriesRecord(7674632108484086845, '第一季'),
    ]);
    expect(items.map((item) => item.id), [
      7674632108484086846,
      7674632108484086845,
    ]);
    expect(items.map((item) => item.season), ['2', '1']);
  });

  test('series removes invalid and duplicate entries', () {
    final items = HomeSeriesItem.fromRecommendations([
      seriesRecord(1, '第一季'),
      seriesRecord(1, '重复编号'),
      seriesRecord(2, '第一季'),
      seriesRecord(0, '无效编号'),
      seriesRecord(3, ''),
      seriesRecord(4, '第二季', season: 2),
    ]);
    expect(items.map((item) => item.id), [1, 4]);
  });
}
