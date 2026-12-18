import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/douban/douban_client.dart';
import 'package:heihei/data/douban/douban_index.dart';

void main() {
  // 现在 `match` 走的是本地索引（`rexxar/search` 按 IP 限流，5~6 次就 403，
  // 已经退成兜底）。所以测试必须先建索引，否则测的是那条走不通的旧路。
  setUpAll(() async {
    await DoubanIndex.ensure();
  });

  test('豆瓣：按片名匹配 + 详情 + 榜单', () async {
    final sw = Stopwatch()..start();
    final hit = await DoubanClient.match('繁花', year: 2023);
    // ignore: avoid_print
    print('match ${sw.elapsedMilliseconds}ms id=${hit?.id} title=${hit?.title} poster=${hit?.poster}');
    expect(hit, isNotNull);

    sw.reset();
    final full = await DoubanClient.detail(hit!);
    // ignore: avoid_print
    print('detail ${sw.elapsedMilliseconds}ms intro=${full?.intro.substring(0, full.intro.length > 40 ? 40 : full.intro.length)}');
    // ignore: avoid_print
    print('  rate=${full?.rate} genres=${full?.genres} actors=${full?.actors?.take(3)}');
    expect(full, isNotNull);
    expect('${full?.intro}'.length, greaterThan(20));

    sw.reset();
    final chart = await DoubanClient.chart('11', limit: 5);
    // ignore: avoid_print
    print('chart ${sw.elapsedMilliseconds}ms n=${chart.length} 首条=${chart.isEmpty ? '-' : chart.first.title}');
    expect(chart, isNotEmpty);
  });
}
