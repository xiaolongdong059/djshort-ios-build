import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/hg/hg_search_client.dart';

void main() {
  test('capture missing catalog evidence', () async {
    HttpOverrides.global = null;
    const root = 'D:/djshort';
    const evidence = '$root/docs/evidence/20261214-197-feed-fixes';
    final device = jsonDecode(await File('$root/.tmp/197-device.json').readAsString());
    final report = jsonDecode(await File('$evidence/catalog-report.json').readAsString());
    final results = <String, dynamic>{};
    for (final keyword in [
      '争霸开局赵子龙', '开局赵子龙', '争霸开局', '赵子龙',
      '君心纵火权臣是我心上人', '君心纵火', '权臣是我心上人',
    ]) {
      final page = await HgSearchClient.search(
        keyword,
        deviceId: device['device_id'],
        iid: device['iid'],
        cdid: device['cdid'],
        openudid: '',
        count: 30,
        maxPages: 8,
      );
      results[keyword] = {
        'items': page?.items,
        'hasMore': page?.hasMore,
        'nextOffset': page?.nextOffset,
        'error': HgSearchClient.lastError,
      };
      await File('$evidence/catalog-deep-search.json').writeAsString(jsonEncode(results));
      print('$keyword count=${page?.items.length} more=${page?.hasMore}');
    }
    final ids = (report['missing_brief'] as List).map((item) => '${item['sid']}').toList();
    final details = await HgSearchClient.details(
      ids,
      deviceId: device['device_id'],
      iid: device['iid'],
      cdid: device['cdid'],
      openudid: '',
    );
    await File('$evidence/catalog-missing-batch.json').writeAsString(jsonEncode(details));
    print('missing details ${details.length}/${ids.length}');
  }, timeout: const Timeout(Duration(minutes: 10)));
}
