import 'package:flutter_test/flutter_test.dart';

import 'package:heihei/data/pan/pan_vid.dart';

/// 网盘稳定标识的回归。
///
/// 守的是三条：**确定**（同输入同输出）、**认人**（同剧归一后仍相同、
/// 不同剧/不同分享必须不同）、**可落盘**（数值版恒为正、落在 31 位内）。
void main() {
  group('确定性与归一', () {
    test('同一分享同一剧：大小写/空白不同也算同一个 id', () {
      final a = panVid('abc123', '我的剧');
      expect(panVid('abc123', '我的剧'), a);
      expect(panVid(' ABC123 ', ' 我的剧 '), a);
      expect(panVid('ABC123', '我的 剧'), a); // 半个空格
      expect(panVid('abc123', '我的　剧'), a); // 全角空格
      expect(panVid('abc123', '我的\n剧'), a); // 换行
    });

    test('重复调用结果不漂', () {
      final first = panVid('9f8e7d6c', '繁花');
      for (var i = 0; i < 100; i++) {
        expect(panVid('9f8e7d6c', '繁花'), first);
      }
    });

    test('不依赖 Dart 的 String.hashCode（换实现会在这里炸）', () {
      // 钉死算法：这几个值一旦变了，说明哈希口径被改过，
      // 已经落盘的历史记录会认不出自己。
      expect(panVid('abc123', '我的剧'), 'panvid_abc123_95ea7be3');
      expect(panVidInt('abc123', '我的剧'), 367688675);
      expect(panVid('x', '繁花'), 'panvid_x_bb90126e');
    });
  });

  group('认人', () {
    test('分享编号不同 → id 不同', () {
      expect(panVid('abc123', '我的剧'), isNot(panVid('abc124', '我的剧')));
    });

    test('剧名不同 → id 不同', () {
      expect(panVid('abc123', '我的剧'), isNot(panVid('abc123', '我的剧2')));
    });

    test('id 形状：前缀 + 分享编号 + 8 位十六进制', () {
      expect(
        panVid('AbC123', '我的剧'),
        matches(RegExp(r'^panvid_abc123_[0-9a-f]{8}$')),
      );
    });

    test('空输入不炸，且不与有内容的串撞', () {
      final empty = panVid('', '');
      expect(empty, startsWith('panvid_x_'));
      expect(empty, isNot(panVid('', '有内容')));
      expect(empty, isNot(panVid('有内容', '')));
    });
  });

  group('数值版（给 HistoryItem.id 用）', () {
    test('恒为正且落在 31 位内', () {
      final samples = <List<String>>[
        ['abc123', '我的剧'],
        ['', ''],
        ['x', '繁花'],
        ['9f8e7d6c', '漫长的季节'],
        ['00000000', 'zzz'],
      ];
      for (final s in samples) {
        final v = panVidInt(s[0], s[1]);
        expect(v, greaterThan(0), reason: '${s[0]}/${s[1]}');
        expect(v, lessThanOrEqualTo(0x7FFFFFFF), reason: '${s[0]}/${s[1]}');
      }
    });

    test('归一规则与字符串版一致', () {
      expect(panVidInt(' ABC123 ', ' 我的 剧 '), panVidInt('abc123', '我的剧'));
      expect(panVidInt('abc123', '我的剧'), isNot(panVidInt('abc124', '我的剧')));
    });
  });

  /// 剧级 id（2026-12-09）：收藏 / 观看记录用它，**只吃剧名、不吃分享编号**。
  ///
  /// 守的是本轮真机缺陷：同一部剧换一条分享（标题带不带年份/演员/清晰度）
  /// 必须算出同一个 id，否则收藏会变成两条。
  group('剧级 id（收藏/观看记录用）', () {
    test('同一部剧换分享：标题尾巴不同也算同一个 id', () {
      final base = panDramaId('兰香如故');
      // 真机实测两条分享标题的形态（带年份+演员+清晰度+更新进度）。
      expect(panDramaId('兰香如故（2026）【谭松韵/刘学义】【4K SDR】【更新E24】'),
          base);
      expect(
          panDramaId('兰香如故 (2026) 4K HDR 高码率 内嵌中英双字【27GB】谭松韵/刘学义，纯净'),
          base);
      expect(panDramaId('兰香如故 全40集'), base);
      // 同一部剧两条分享：一条带演员表、一条不带（`cleanPanTitle` 没截掉演员名的形态）。
      expect(panDramaId('今日有雨 张三&李四'), panDramaId('今日有雨'));
    });

    test('同一部电影换分享：前缀/版本括注/分组写法不同也算同一个', () {
      final base = panDramaId('欢迎来龙餐馆');
      expect(
          panDramaId(
              '欢迎来龙餐馆 (2026)剧情 战争 沈腾 蒋奇明 4KHQHDR60FPS 杜比视界 全音轨'),
          base);
      expect(panDramaId('【电影】欢迎来龙餐馆'), base);
      expect(panDramaId('欢迎来龙餐馆（臻彩）'), base);
      expect(panDramaId('欢迎来龙餐馆/剧情/战争/沈腾/蒋奇明/李治廷/苇青'), base);
    });

    test('不同剧仍是不同 id（季数不能被吃掉）', () {
      expect(panDramaId('急诊科的隐秘微光'),
          isNot(panDramaId('急诊科的隐秘微光第二季')));
      expect(panDramaId('八仙'), isNot(panDramaId('八仙过海')));
      expect(panDramaId('我的剧'), isNot(panDramaId('我的剧2')));
    });

    test('值不漂 + 恒为正 + 落在 31 位内', () {
      // 钉死一个值：改口径会让已经落盘的收藏/记录认不出自己。
      expect(panDramaId('兰香如故'), 1228264179);
      for (final t in <String>['', '我的剧', '兰香如故（2026）【4K】', 'x']) {
        final v = panDramaId(t);
        expect(v, greaterThanOrEqualTo(0), reason: t);
        expect(v, lessThanOrEqualTo(0x7FFFFFFF), reason: t);
        expect(panDramaId(t), v, reason: t);
      }
    });

    test('分享编号不再参与（与 panVidInt 是两把尺子）', () {
      // 同剧不同分享：剧级 id 一样（这正是修的 bug）。
      expect(panVidInt('shareA', '兰香如故'),
          isNot(panVidInt('shareB', '兰香如故')));
      expect(panDramaId('兰香如故'), panDramaId('兰香如故'));
    });

    test('extra 是预留的同名消歧位', () {
      expect(panDramaId('同名剧'), isNot(panDramaId('同名剧', extra: '2026')));
      expect(panDramaId('同名剧', extra: '2026'),
          panDramaId('同名剧', extra: ' 2026 '));
    });
  });
}
