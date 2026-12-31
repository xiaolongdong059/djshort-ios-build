// 2026-12-28：搜索结果的「系列连续 + 季号升序」排序单测。
import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/hg/hg_search_merge.dart';
import 'package:heihei/domain/models/vod.dart';

List<String> _names(List<Map<String, dynamic>> list) =>
    list.map((e) => '${e['name']}').toList();

void main() {
  test('系列卡按季号升序排最前，其它短剧挪后', () {
    final cards = <Map<String, dynamic>>[
      {'id': 9, 'name': '烛九阴第九季'},
      {'id': 100, 'name': '别的短剧'},
      {'id': 1, 'name': '烛九阴第一季'},
      {'id': 11, 'name': '烛九阴第十一季'},
      {'id': 101, 'name': '另一个短剧'},
      {'id': 10, 'name': '烛九阴第十季'},
    ];
    final out = orderBySeasonForQuery(cards, '烛九阴');
    expect(_names(out), [
      '烛九阴第一季',
      '烛九阴第九季',
      '烛九阴第十季',
      '烛九阴第十一季',
      '别的短剧',
      '另一个短剧',
    ]);
  });

  test('seasonIndex 优先（无季号的第一季也能排最前）', () {
    final cards = <Map<String, dynamic>>[
      {'id': 2, 'name': '某剧第二季', 'seasonIndex': 2},
      {'id': 100, 'name': '无关'},
      {'id': 1, 'name': '某剧', 'seasonIndex': 1},
      {'id': 3, 'name': '某剧第三季', 'seasonIndex': 3},
    ];
    final out = orderBySeasonForQuery(cards, '某剧');
    expect(_names(out), ['某剧', '某剧第二季', '某剧第三季', '无关']);
  });

  test('没有明显多季系列时原样返回', () {
    final cards = <Map<String, dynamic>>[
      {'id': 1, 'name': '总裁的替身新娘'},
      {'id': 2, 'name': '总裁夫人马甲掉了'},
    ];
    expect(_names(orderBySeasonForQuery(cards, '总裁')), [
      '总裁的替身新娘',
      '总裁夫人马甲掉了',
    ]);
  });

  test('「期」当季号：与「季」同系列，按季号连续排序', () {
    final cards = <Map<String, dynamic>>[
      {'id': 32, 'name': '烬九州第三十二期'},
      {'id': 100, 'name': '别的剧'},
      {'id': 31, 'name': '烬九州第三十一季'},
      {'id': 42, 'name': '烬九州第四十二期'},
    ];
    expect(_names(orderBySeasonForQuery(cards, '烬九州')), [
      '烬九州第三十一季',
      '烬九州第三十二期',
      '烬九州第四十二期',
      '别的剧',
    ]);
    final t = parseSeasonTitle('烬九州第四十二期');
    expect(t.base, '烬九州');
    expect(t.season, 42);
    expect(t.hasSeason, isTrue);
    // 官方数据里「烬九州二十六季」省了「第」字，也得认成 26 季
    final t2 = parseSeasonTitle('烬九州二十六季');
    expect(t2.base, '烬九州');
    expect(t2.season, 26);
    expect(t2.hasSeason, isTrue);
  });

  test('同一季两张卡（本地旧条目 + 在线新条目）只留在线那张', () {
    final cards = <Map<String, dynamic>>[
      {'id': 10, 'name': '烬九州', 'source': '本地'},
      {'id': 11, 'name': '烬九州', 'source': '在线'},
      {'id': 12, 'name': '烬九州第二季', 'source': '在线'},
      {'id': 13, 'name': '无关剧', 'source': '在线'},
    ];
    final out = orderBySeasonForQuery(cards, '烬九州');
    expect(out.map((e) => e['id']).toList(), [11, 12, 13]);
  });

  test('VodCard 版本同样生效', () {
    VodCard c(int id, String name) => VodCard.fromJson({'id': id, 'name': name});
    final out = orderVodCardsBySeasonForQuery(<VodCard>[
      c(2, '烛九阴第二季'),
      c(100, '干扰项'),
      c(1, '烛九阴第一季'),
    ], '烛九阴');
    expect(out.map((e) => e.name).toList(), ['烛九阴第一季', '烛九阴第二季', '干扰项']);
  });
}
