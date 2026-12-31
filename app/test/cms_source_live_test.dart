// 采集源活体验收：搜索 → 详情 → 取流。真连公开采集站。
//
// 跑法：flutter test test/cms_source_live_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'dart:io';

import 'package:heihei/data/cms/cms_source.dart';

/// 这套要真连公开采集站，网络抖动会让断言假失败 —— 常规回归里跳过，
/// 需要时 `CMS_LIVE=1 flutter test test/cms_source_live_test.dart`。
final bool _skip = Platform.environment['CMS_LIVE'] != '1';

void main() {
  test('多源搜索能出正片，且带来源信息', () async {
    final sw = Stopwatch()..start();
    final list = await CmsSource.search('庆余年');
    // ignore: avoid_print
    print('搜索 ${sw.elapsedMilliseconds}ms 共 ${list.length} 条');
    expect(list, isNotEmpty);
    for (final v in list.take(3)) {
      // ignore: avoid_print
      print('  ${v['id']} ${v['name']} | ${v['remark']} | ${v['cate']}');
    }
    final first = list.first;
    expect(first['id'], isA<int>());
    expect('${first['name']}'.trim(), isNotEmpty);
    // id 必须能解回 (vod_id, 源)
    expect(CmsSource.decodeId('${first['id']}'), isNotNull);
  }, skip: _skip ? '需要 CMS_LIVE=1（真连采集站）' : false);

  test('详情有分集，取流能拿到 m3u8', () async {
    final list = await CmsSource.search('庆余年');
    expect(list, isNotEmpty);
    final gid = '${list.first['id']}';
    final d = await CmsSource.detail(gid);
    expect(d, isNotNull, reason: '详情解析失败');
    final eps = d!['episodes'] as List;
    // ignore: avoid_print
    print('${d['name']} 分集=${eps.length} 线路=${(d['groups'] as List).length}');
    expect(eps, isNotEmpty);
    final url = await CmsSource.playUrl(gid, 1);
    // ignore: avoid_print
    print('第1集: $url');
    expect(url, isNotNull);
    expect('$url'.contains('.m3u8') || '$url'.contains('/share/'), isTrue);
  }, skip: _skip ? '需要 CMS_LIVE=1（真连采集站）' : false);
}
