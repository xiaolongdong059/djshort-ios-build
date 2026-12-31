import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/app/play_gate.dart';

void main() {
  group('T133 play gate · shouldBlockPlay', () {
    test('免费区间：第 1~5 集（0-based 0..4）放行', () {
      for (final ep in [0, 1, 2, 3, 4]) {
        expect(
          shouldBlockPlay(activated: false, epIndex: ep),
          isFalse,
          reason: 'epIndex=$ep 属于免费集',
        );
      }
    });

    test('第 6 集起（0-based 5+）未激活必拦', () {
      for (final ep in [5, 6, 11, 100]) {
        expect(
          shouldBlockPlay(activated: false, epIndex: ep),
          isTrue,
          reason: 'epIndex=$ep 需要激活',
        );
      }
    });

    test('已激活一律放行', () {
      for (final ep in [0, 4, 5, 11, 999]) {
        expect(shouldBlockPlay(activated: true, epIndex: ep), isFalse);
      }
    });

    test('无集号（电影/单文件）放行', () {
      expect(shouldBlockPlay(activated: false, epIndex: null), isFalse);
      expect(shouldBlockPlay(activated: true, epIndex: null), isFalse);
    });

    test('免费集数常量固定为 5', () {
      expect(kFreeEpisodes, 5);
    });
  });

  group('T133 play gate · 连播与预取', () {
    test('连播：第 5 集播完进第 6 集要拦，第 4 集进第 5 集不拦', () {
      // currentEpIndex 是正在播的集（0-based）
      expect(
        shouldBlockAutoNext(activated: false, currentEpIndex: 3),
        isFalse,
        reason: '第 4 集播完进第 5 集仍免费',
      );
      expect(
        shouldBlockAutoNext(activated: false, currentEpIndex: 4),
        isTrue,
        reason: '第 5 集播完进第 6 集要激活',
      );
      expect(shouldBlockAutoNext(activated: true, currentEpIndex: 4), isFalse);
    });

    test('预取：第 6 集目标不预热，第 5 集目标仍预热', () {
      expect(
        shouldBlockPrefetch(activated: false, epIndex: 4),
        isFalse,
      );
      expect(
        shouldBlockPrefetch(activated: false, epIndex: 5),
        isTrue,
      );
      expect(shouldBlockPrefetch(activated: true, epIndex: 5), isFalse);
    });
  });

  group('T133 play gate · 地址集号解析', () {
    test('hg:// 与 hy:// 的 1-based 集号转 0-based', () {
      expect(episodeIndexOfPlayUrl('hg://123/1'), 0);
      expect(episodeIndexOfPlayUrl('hg://123/5'), 4);
      expect(episodeIndexOfPlayUrl('hg://123/6'), 5);
      expect(episodeIndexOfPlayUrl('hg://123/12?q=720P'), 11);
      expect(episodeIndexOfPlayUrl('hy://456/6'), 5);
    });

    test('无集号地址返回 null（http / pan / 本地文件）', () {
      expect(episodeIndexOfPlayUrl('https://cdn.example.com/01.m3u8'), isNull);
      expect(episodeIndexOfPlayUrl('pan://abc?q=01.mp4'), isNull);
      expect(episodeIndexOfPlayUrl('/sdcard/Download/01.mp4'), isNull);
    });

    test('畸形分集地址返回 null 而不是抛异常', () {
      expect(episodeIndexOfPlayUrl('hg://123'), isNull);
      expect(episodeIndexOfPlayUrl('hg://123/0'), isNull);
      expect(episodeIndexOfPlayUrl('hg://123/abc'), isNull);
      expect(episodeIndexOfPlayUrl(''), isNull);
    });
  });
}
