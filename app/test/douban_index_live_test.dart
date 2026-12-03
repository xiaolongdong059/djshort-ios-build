import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/douban/douban_client.dart';
import 'package:heihei/data/douban/douban_index.dart';

/// 豆瓣索引活体测试：拉列表接口建索引 → 本地匹配 → 打详情。
///
/// 跑法：`flutter test test/douban_index_live_test.dart`
/// 会发 ~39 个请求（4MB），约 10~15 秒。`search` 接口此时通常已被限流，
/// 所以这里**故意不测 search**，只测「不碰 search 也能拿到海报」这条主路径。
void main() {
  // 不能调 `TestWidgetsFlutterBinding.ensureInitialized()`：那会把所有
  // HttpClient 请求变成 400（Flutter 测试框架的拦截），活体测试就全废了。
  // 没有 binding 时 `getTemporaryDirectory()` 会抛，被索引内部 catch 住 →
  // 只走内存索引、不落盘，正好是这里要测的部分。

  test('索引能建起来并且匹配到条目', () async {
    final sw = Stopwatch()..start();
    await DoubanIndex.ensure();
    // ignore: avoid_print
    print('ensure ${sw.elapsedMilliseconds}ms ready=${DoubanIndex.ready} '
        'size=${DoubanIndex.size} v=${DoubanIndex.version}');
    expect(DoubanIndex.ready, isTrue);
    expect(DoubanIndex.size, greaterThan(800));

    // 这几部在列表接口里一定有
    for (final t in <String>['繁花', '漫长的季节', '三体']) {
      final hit = DoubanIndex.lookup(t);
      // ignore: avoid_print
      print('lookup $t -> ${hit?.id} ${hit?.title} ${hit?.poster}');
      expect(hit, isNotNull, reason: '索引里应该有「$t」');
      expect(hit!.poster.contains('m_ratio_poster'), isTrue);
    }

    // 采集站常见的带副标题写法要能兜底命中
    final fuzzy = DoubanIndex.lookup('繁花 沪语版');
    // ignore: avoid_print
    print('fuzzy 繁花 沪语版 -> ${fuzzy?.title}');
    expect(fuzzy, isNotNull);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('索引命中的条目能直接打详情（海报换竖版 + 简介）', () async {
    final hit = DoubanIndex.lookup('漫长的季节');
    expect(hit, isNotNull);
    final full = await DoubanClient.detail(hit!);
    // ignore: avoid_print
    print('detail title=${full?.title} rate=${full?.rate} '
        'intro=${full?.intro.length} poster=${full?.poster}');
    expect(full, isNotNull);
    expect('${full?.intro}'.length, greaterThan(20));
    expect(full!.poster.contains('m_ratio_poster'), isTrue);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
