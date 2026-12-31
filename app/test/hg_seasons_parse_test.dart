// 2026-12-28：红果「系列剧行」解析 / 过滤单测。
//
// 只测纯逻辑（不联网）：parseSeasonsResponse + visibleSeasons。
// 真机/在线验证走 `HG_PROFILE=... flutter test test/hg_seasons_live_test.dart`。
import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/hg/hg_search_client.dart';

Map<String, dynamic> _row(String id, String title, int ep, int idx) => {
      'series_id': id,
      'title': title,
      'cover': 'https://img/$id',
      'episode_cnt': ep,
      'season_index': idx,
      'video_desc': '简介-$title',
    };

void main() {
  test('parseSeasonsResponse：只取 show_type=547，按季号排序', () {
    final js = <String, dynamic>{
      'code': 0,
      'data': [
        {'show_type': 11, 'video_data': [_row('1', '别的行', 10, 1)]},
        {
          'show_type': 547,
          'cell_name': '系列剧',
          'video_data': [
            _row('222', '烛九阴第十二季', 0, 12),
            _row('111', '烛九阴第一季', 92, 1),
            _row('333', '烛九阴第十一季', 215, 11),
            _row('111', '重复的同一季', 92, 1),
            {'series_id': '', 'title': '没 id', 'episode_cnt': 5, 'season_index': 2},
          ],
        },
      ],
    };
    final list = HgSearchClient.parseSeasonsResponse(js);
    expect(list.length, 3);
    expect(list.map((e) => e.seasonIndex).toList(), [1, 11, 12]);
    expect(list.first.title, '烛九阴第一季');
    expect(list.first.episodeCount, 92);
    expect(list.first.cover, 'https://img/111');
    expect(list.first.brief, '简介-烛九阴第一季');
  });

  test('visibleSeasons：0 集（预约态）不显示', () {
    const all = <HgSeason>[
      HgSeason(seriesId: '1', title: '第一季', cover: '', episodeCount: 92, seasonIndex: 1),
      HgSeason(seriesId: '2', title: '第十二季', cover: '', episodeCount: 0, seasonIndex: 12),
      HgSeason(seriesId: '3', title: '第十一季', cover: '', episodeCount: 215, seasonIndex: 11),
    ];
    final v = HgSearchClient.visibleSeasons(all);
    expect(v.map((e) => e.seasonIndex).toList(), [1, 11]);
  });

  test('缓存 TTL 是 30 分钟', () {
    expect(HgSearchClient.seasonsTtl, const Duration(minutes: 30));
  });
}
