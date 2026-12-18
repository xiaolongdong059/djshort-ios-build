import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/hg/hg_search_client.dart';

String normalize(String value) => value
    .replaceAll(RegExp(r'第[零一二三四五六七八九十百千万两0-9]+[季部]'), '')
    .replaceAll(RegExp(r'[\s\p{P}]', unicode: true), '')
    .toLowerCase();

void main() {
  test('capture real upstream catalog metadata', () async {
    HttpOverrides.global = null;
    final root = 'D:/djshort';
    final device = jsonDecode(await File('$root/.tmp/197-device.json').readAsString());
    final rows = jsonDecode(await File('$root/.tmp/197-priority-input.json').readAsString()) as List;
    final catalog = jsonDecode(await File('$root/app/assets/catalog.json').readAsString())['data']['items'] as List;
    final output = File('$root/docs/evidence/20261214-197-feed-fixes/catalog-upstream.json');
    final captured = output.existsSync()
        ? Map<String, dynamic>.from(jsonDecode(await output.readAsString()))
        : <String, dynamic>{};
    for (final row in rows) {
      final title = row['剧名'] as String;
      if ((captured[title]?['matches'] as List?)?.isNotEmpty == true) continue;
      final aliases = <String>{title, ...(row['别名'] as String).split(' / ')}.map(normalize).toSet();
      var matches = catalog.where((item) => aliases.contains(normalize(item['title']))).toList();
      final candidates = <Map<String, dynamic>>[];
      if (matches.isEmpty) {
        for (final keyword in <String>{
          title,
          ...(row['别名'] as String).split(' / ').where((alias) => alias.trim().isNotEmpty),
          title.substring(0, title.length.clamp(0, 6)),
        }) {
          final page = await HgSearchClient.search(
            keyword,
            deviceId: device['device_id'], iid: device['iid'], cdid: device['cdid'],
            openudid: '', count: 30, maxPages: 1,
          );
          candidates.addAll(page?.items ?? []);
          matches = candidates.where((item) => aliases.contains(normalize('${item['name']}'))).map((item) => {
            'sid': '${item['id']}', 'title': item['name'],
            'cover': item['cover'], 'ep': int.tryParse('${item['remark']}'.replaceAll(RegExp(r'\D'), '')) ?? 0,
          }).toList();
          if (matches.isNotEmpty) break;
          await Future<void>.delayed(const Duration(milliseconds: 350));
        }
      }
      captured[title] = {'matches': matches, 'candidates': candidates};
      await output.writeAsString(jsonEncode(captured));
      print('capture ${captured.length}/${rows.length} $title matched=${matches.length}');
    }
  }, timeout: const Timeout(Duration(minutes: 45)));
}
