// 网盘两条纯逻辑的回归（2026-12-03）：Cookie 规范化 + 搜索结果排序。
// 这两块最容易「看起来对、实际全 miss」，用断言钉住。
import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/pan/episode_name.dart';
import 'package:heihei/data/pan/pan_account.dart';
import 'package:heihei/data/pan/pan_search.dart';
import 'package:heihei/data/pan/quark_client.dart';

PanHit _hit(String title, String time, {String link = 'https://pan.quark.cn/s/abc'}) =>
    PanHit(title: title, link: link, type: 'post', updateTime: time);

void main() {
  group('PanAccount.normalize', () {
    test('去掉 Cookie: 前缀与换行，只留 k=v', () {
      final out = PanAccount.normalize(
          'Cookie: __pus=AAA; __puus=BBB;\nHost: pan.quark.cn');
      expect(out, '__pus=AAA; __puus=BBB');
    });

    test('没有登录态返回空串', () {
      expect(PanAccount.normalize('foo=bar'), '');
      expect(PanAccount.normalize(''), '');
    });

    test('只有 __puus 也算登录态', () {
      expect(PanAccount.normalize('__puus=XXX'), '__puus=XXX');
    });
  });

  group('PanSearch.rank', () {
    test('标题完全包含排在只是沾边的前面', () {
      final hits = [
        _hit('万妖谱（69集）AI短剧 (2026)', '2026-11-29 12:40:05'),
        _hit('万妖图录传第十四季（202集）', '2026-11-20 10:00:00'),
      ];
      final r = PanSearch.rank(hits, '万妖图录传');
      expect(r.first.title.contains('万妖图录传'), isTrue);
    });

    test('同关键词时季号对得上优先', () {
      final hits = [
        _hit('万妖图录传第十四季（202集）', '2026-11-28 10:00:00'),
        _hit('万妖图录传第十五季（187集）', '2026-11-10 10:00:00'),
      ];
      final r = PanSearch.rank(hits, '万妖图录传第十五季');
      expect(r.first.title.contains('第十五季'), isTrue);
    });

    test('标题与时间都相同的条件下，要提取码的靠后', () {
      final hits = [
        _hit('某剧（100集） 提取码：ab12', '2026-11-20 10:00:00',
            link: 'https://pan.quark.cn/s/aaa?pwd=ab12'),
        _hit('某剧（100集）', '2026-11-20 10:00:00'),
      ];
      final r = PanSearch.rank(hits, '某剧');
      expect(r.first.needsPasscode, isFalse);
    });

    test('同分时更新时间新的在前', () {
      final hits = [
        _hit('剧名', '2026-11-01 10:00:00'),
        _hit('剧名', '2026-11-29 10:00:00'),
      ];
      final r = PanSearch.rank(hits, '别的关键词');
      expect(r.first.updateTime, '2026-11-29 10:00:00');
    });
  });

  group('PanHit 解析', () {
    test('shareId 与 passcode', () {
      const h = PanHit(
        title: '某剧 提取码：zz99',
        link: 'https://pan.quark.cn/s/1a2b3c',
        type: 'post',
        updateTime: '',
      );
      expect(h.shareId, '1a2b3c');
      expect(h.passcode, 'zz99');
    });
  });
  group('episodeOfFile / pickEpisode', () {
    test('01.mp4 / 第01集.mp4 / E01.mp4 三种命名都能认', () {
      expect(episodeOfFile('01.mp4'), 1);
      expect(episodeOfFile('第01集.mp4'), 1);
      expect(episodeOfFile('E01.mp4'), 1);
      expect(episodeOfFile('EP12 - 大结局.mp4'), 12);
      expect(episodeOfFile('短剧名/第 3 话.mp4'), 3);
    });

    test('分辨率/年份不冒充集号', () {
      expect(episodeOfFile('1080p.mp4'), isNull);
      expect(episodeOfFile('2026-01-01.mp4'), isNull);
      expect(episodeOfFile('花絮.mp4'), isNull);
    });

    test('pickEpisode 只认目标集，找不到返回 null', () {
      final files = <QuarkEntry>[
        QuarkEntry(fid: 'a', name: '01.mp4', size: 0, isDir: false),
        QuarkEntry(fid: 'b', name: '02.mp4', size: 0, isDir: false),
        QuarkEntry(fid: 'c', name: '03.mp4', size: 0, isDir: false),
      ];
      expect(pickEpisode(files, 2)?.fid, 'b');
      // 关键：目录里有视频 ≠ 这一集存在，不能退化成「随便给一个」
      expect(pickEpisode(files, 10), isNull);
    });
  });

}
