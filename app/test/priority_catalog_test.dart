import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:heihei/data/local/catalog_store.dart';
import 'package:heihei/data/local/local_source.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<Map<String, dynamic>> priority;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    LocalSource.onlineSearch = false;
    final payload = jsonDecode(await File('assets/catalog.json').readAsString());
    priority = (payload['data']['items'] as List)
        .where((item) => item['priority'] == true)
        .map((item) => Map<String, dynamic>.from(item as Map))
        .toList();
    await LocalSource.warmup();
  });

  test('priority catalog has unique seasons and searchable CSV aliases', () async {
    expect(priority.length, greaterThan(500));
    expect(priority.map((item) => item['sid']).toSet().length, priority.length);
    final aliases = priority.expand((item) => item['aliases'] as List).toSet();
    expect(aliases, containsAll(['君心纵火权臣是我心上人', '争霸开局赵子龙']));
    for (final alias in aliases) {
      final result = await LocalSource.intercept('/api/j/search', {'kw': '$alias'}) as List;
      expect(result, isNotEmpty, reason: '$alias');
      final matching = priority.where((item) => (item['aliases'] as List).contains(alias));
      expect(result.any((card) => matching.any((item) => '${card['id']}' == item['sid'])), isTrue, reason: '$alias');
    }
  });

  test('recommendations prioritize imported dramas', () async {
    final result = await LocalSource.intercept('/api/j/list', {'id': '100', 'page': '1'}) as Map;
    final cards = (result['sections'] as List).first['items'] as List;
    final ids = priority.map((item) => item['sid']).toSet();
    expect(cards.length, 40);
    expect(cards.every((card) => ids.contains('${card['id']}')), isTrue);
  });

  test('bundled brief and orientation survive detail and batch enrichment', () async {
    final metadata = jsonDecode(await File('assets/catalog_meta.json').readAsString()) as Map;
    for (final item in priority) {
      final sid = item['sid'] as String;
      final fields = metadata[sid] as Map;
      expect(item['ep'], greaterThan(0), reason: sid);
      expect(item['cover'], isNotEmpty, reason: sid);
      expect(fields['t'], isNotEmpty, reason: sid);
      expect('${fields['b'] ?? ''}'.trim(), isNotEmpty, reason: sid);
      if (fields['seriesBriefSource'] != null) {
        expect(fields['b'], '【系列简介】${metadata[fields['seriesBriefSource']]['b']}');
      }
      final detail = await LocalSource.intercept('/api/j/detail', {'id': sid}) as Map;
      expect(detail['brief'], fields['b'], reason: sid);
      expect((detail['episodes'] as List).length, item['ep']);
      expect((detail['episodes'] as List).every((episode) => episode['vertical'] == detail['vertical']), isTrue);
      final batch = await LocalSource.intercept('/api/j/detail/batch', {'ids': sid}) as Map?;
      expect(batch, isNotNull);
      expect(batch?[sid]?['brief'], fields['b'], reason: sid);
    }
  });

  test('catalog aliases round trip for installed catalog refresh', () {
    final original = CatalogItem.fromJson(priority.first);
    final restored = CatalogItem.fromJson(original.toJson());
    expect(restored.aliases, original.aliases);
    expect(CatalogStore.kCatalogAssetVersion, 5);
  });
}
