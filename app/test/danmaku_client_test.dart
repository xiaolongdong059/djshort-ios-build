// 红果弹幕客户端单测（T69，2026-12-11）。
//
// 只测**纯逻辑**：毫秒→秒、排序、去重、分页终止条件。全部用假响应，
// 不打真接口、不碰 QuickJS、不碰设备身份（`drain` 是注入式入口）。
//
// 真机能不能拿到弹幕由 T69 §7 的 `/trace` 取证负责，不在这里。
import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/hg/hg_danmaku_client.dart';

const String _vid = '7674632108484086846';

/// 一条上游 item 的最小形状（字段路径照 T67 §3.1 实测）。
Map<String, dynamic> _item(String id, int offsetMs, String text) => {
      'comment': {
        'comment_id': id,
        'common': {
          'content': {'text': text},
          'create_timestamp': 1791370079,
          'group_id': _vid,
        },
        'expand': {'offset_time': offsetMs},
      },
      'data_type': 4,
    };

/// 一窗响应。`next` 就是 `extra.next_query_danmaku_list_time`。
Map<String, dynamic> _resp({
  required int next,
  required List<Map<String, dynamic>> items,
  int code = 0,
}) =>
    {
      'code': code,
      'message': '请求成功',
      'data': {
        'data_list': items,
        'common_list_info': {'total': items.length, 'has_more': false},
        'extra': {'next_query_danmaku_list_time': next},
      },
    };

/// 造一个「按 startMs 依次给答案」的取数函数，同时记录被调用了几次、每次起点。
/// [body] 返回这一窗的响应（null = 拿不到）。
DanmakuPageFetch _scripted(
  Map<String, dynamic>? Function(int start, int call) body,
  List<int> calls,
) {
  return ({
    required String seriesId,
    required String videoId,
    required int startMs,
    required int durationMs,
    String cursor = '',
  }) async {
    calls.add(startMs);
    return body(startMs, calls.length - 1);
  };
}

Future<List<dynamic>> _run(
  DanmakuPageFetch page, {
  int totalMs = 60000,
}) async {
  final list = await HgDanmakuClient.drain(
    sid: '7674630261790739481',
    vid: _vid,
    totalMs: totalMs,
    page: page,
    gap: Duration.zero,
  );
  return list;
}

void main() {
  group('offset_time 毫秒 → 秒', () {
    test('0 / 中间值 / 窗边界', () {
      final rows = HgDanmakuClient.parseRows([
        _item('a', 0, '开头'),
        _item('b', 17250, '中间'),
        _item('c', 29999, '窗末'),
        _item('d', 30000, '下一窗起点'),
      ], vid: _vid);

      expect(rows.length, 4);
      expect(rows[0].timeSec, 0.0);
      expect(rows[1].timeSec, 17.25);
      expect(rows[2].timeSec, closeTo(29.999, 1e-9));
      expect(rows[3].timeSec, 30.0);
      // 毫秒原值也要留住（去重 / 排序都按毫秒，避免浮点抖动）
      expect(rows.map((e) => e.timeMs), [0, 17250, 29999, 30000]);
    });

    test('offset_time 缺失 / 负数 / 非数字 → 丢弃，不炸', () {
      final rows = HgDanmakuClient.parseRows([
        _item('a', 1000, 'x'),
        {
          'comment': {
            'comment_id': 'b',
            'common': {
              'content': {'text': 'no offset'},
            },
            'expand': <String, dynamic>{},
          },
        },
        _item('c', -1, 'negative'),
      ], vid: _vid);
      expect(rows.map((e) => e.id), ['a']);
    });

    test('文本清洗：控制字符剔除、超长截到 180 rune', () {
      final rows = HgDanmakuClient.parseRows([
        _item('a', 0, '  别走！！\u0007这个真的很好看  '),
        _item('b', 0, 'x' * 300),
      ], vid: _vid);
      expect(rows[0].text, '别走！！ 这个真的很好看');
      expect(rows[1].text.length, HgDanmakuClient.maxTextLen);
    });
  });

  group('排序', () {
    test('按 time 升序（乱序输入）', () async {
      final calls = <int>[];
      final page = _scripted(
        (start, i) => _resp(next: 0, items: [
          _item('3', 9000, 'c'),
          _item('1', 0, 'a'),
          _item('2', 4000, 'b'),
        ]),
        calls,
      );
      final list = await _run(page);
      expect(list.map((e) => e.text), ['a', 'b', 'c']);
      expect(list.map((e) => e.time), [0.0, 4.0, 9.0]);
    });

    test('跨窗也按全局时间升序（第二窗起点更晚）', () async {
      final calls = <int>[];
      final page = _scripted((start, i) {
        if (i == 0) {
          return _resp(next: 30000, items: [_item('a', 20000, 'w1-late')]);
        }
        if (i == 1) {
          return _resp(next: 0, items: [_item('b', 30000, 'w2')]);
        }
        return null;
      }, calls);
      final list = await _run(page);
      expect(list.map((e) => e.text), ['w1-late', 'w2']);
    });
  });

  group('去重（同 comment_id）', () {
    test('同一 id 出现在两个窗口 → 只留一条', () async {
      final calls = <int>[];
      final page = _scripted((start, i) {
        if (i == 0) {
          return _resp(next: 30000, items: [
            _item('dup', 1000, '同一条'),
            _item('u1', 2000, '独有1'),
          ]);
        }
        if (i == 1) {
          return _resp(next: 60000, items: [
            _item('dup', 1000, '同一条'), // 上游重复下发
            _item('u2', 30000, '独有2'),
          ]);
        }
        return _resp(next: 0, items: const []);
      }, calls);
      final list = await _run(page);
      expect(list.length, 3);
      expect(list.map((e) => e.text), ['同一条', '独有1', '独有2']);
    });

    test('同窗口内重复 id → 只留一条', () {
      final rows = HgDanmakuClient.parseRows([
        _item('dup', 0, 'A'),
        _item('dup', 0, 'B'),
      ], vid: _vid);
      expect(rows.length, 1);
      expect(rows.first.text, 'A');
    });

    test('别的集的弹幕（group_id 不符）→ 丢弃', () {
      final rows = HgDanmakuClient.parseRows([
        _item('a', 0, '本集'),
        {
          'comment': {
            'comment_id': 'b',
            'common': {
              'content': {'text': '别的集'},
              'group_id': '1111111111111111111',
            },
            'expand': {'offset_time': 10},
          },
        },
      ], vid: _vid);
      expect(rows.map((e) => e.id), ['a']);
    });
  });

  group('分页', () {
    test('下一窗起点用服务端给的 next_query_danmaku_list_time（不自己 +30000）', () async {
      final calls = <int>[];
      final page = _scripted((start, i) {
        if (i == 0) return _resp(next: 37777, items: [_item('a', 0, 'w1')]);
        if (i == 1) return _resp(next: 0, items: [_item('b', 37777, 'w2')]);
        return null;
      }, calls);
      final list = await _run(page);
      // 第二次请求的起点必须**逐字等于**服务端给的 37777
      expect(calls, [0, 37777]);
      expect(list.length, 2);
    });

    test('连续 5 个空窗就停（空窗不算失败）', () async {
      final calls = <int>[];
      final page = _scripted(
        (start, i) => _resp(next: start + HgDanmakuClient.windowMs, items: const []),
        calls,
      );
      // totalMs=0：时长未知时不做「走没走过片尾」早停，专门看空窗终止条件
      final list = await _run(page, totalMs: 0);
      expect(calls.length, HgDanmakuClient.maxEmptyRun); // = 5
      expect(list, isEmpty);
    });

    test('空窗计数会被「非空窗」清零', () async {
      final calls = <int>[];
      final page = _scripted((start, i) {
        if (i == 0) return _resp(next: 30000, items: [_item('a', 0, 'hit')]);
        // 之后一直是空窗
        return _resp(next: start + HgDanmakuClient.windowMs, items: const []);
      }, calls);
      final list = await _run(page, totalMs: 0);
      // 第 0 页非空 + 5 个空窗 = 6 页
      expect(calls.length, 1 + HgDanmakuClient.maxEmptyRun);
      expect(list.length, 1);
    });

    test('40 页上限', () async {
      final calls = <int>[];
      final page = _scripted((start, i) {
        return _resp(next: start + 1000, items: [
          _item('id-$i', start, 'page$i'),
        ]);
      }, calls);
      final list = await _run(page, totalMs: 0); // 关掉片尾早停，只看页数上限
      expect(calls.length, HgDanmakuClient.maxPages); // = 40
      expect(list.length, 40);
    });

    test('3000 条上限（每页 90 条 → 第 34 页收工）', () async {
      final calls = <int>[];
      final page = _scripted((start, i) {
        final items = List<Map<String, dynamic>>.generate(
          HgDanmakuClient.countPerPage,
          (j) => _item('p$i-$j', start + j, 'x$j'),
        );
        return _resp(next: start + 30000, items: items);
      }, calls);
      final list = await _run(page, totalMs: 0);
      expect(list.length, HgDanmakuClient.maxItems); // = 3000
      expect(calls.length, 34);
    });

    test('next 缺失 → 立刻收工（不猜 +30000）', () async {
      final calls = <int>[];
      final page = _scripted(
        (start, i) => {
          'code': 0,
          'data': {
            'data_list': [_item('a', 0, 'x')],
          },
        },
        calls,
      );
      final list = await _run(page);
      expect(calls.length, 1);
      expect(list.length, 1);
    });

    test('next 不前进（<= 当前起点）→ 收工，不死循环', () async {
      final calls = <int>[];
      final page = _scripted(
        (start, i) => _resp(next: start, items: [_item('a-$i', start, 'x')]),
        calls,
      );
      final list = await _run(page);
      expect(calls.length, 1);
      expect(list.length, 1);
    });

    test('起点越过片尾 → 收工', () async {
      final calls = <int>[];
      final page = _scripted(
        (start, i) => _resp(next: 40000, items: [_item('a', 0, 'x')]),
        calls,
      );
      final list = await _run(page, totalMs: 35000);
      expect(calls.length, 1);
      expect(list.length, 1);
    });

    test('业务码非 0 / 响应 null / 抛异常 → 停，但不抛给上层', () async {
      // ① 业务码非 0
      var calls = <int>[];
      var page = _scripted((s, i) => _resp(next: 30000, items: const [], code: 110001), calls);
      expect(await _run(page), isEmpty);
      expect(calls.length, 1);

      // ② 响应 null（HTTP 挂了）
      calls = <int>[];
      page = _scripted((s, i) => null, calls);
      expect(await _run(page), isEmpty);
      expect(calls.length, 1);

      // ③ 抛异常
      calls = <int>[];
      page = ({
        required String seriesId,
        required String videoId,
        required int startMs,
        required int durationMs,
        String cursor = '',
      }) async {
        calls.add(startMs);
        throw StateError('boom');
      };
      expect(await _run(page), isEmpty);
      expect(calls.length, 1);
    });

    test('一集 0 条是正常返回值：不重试、不抛', () async {
      final calls = <int>[];
      final page = _scripted((start, i) {
        // 全 0 条，且服务端还在给 next —— 走满 5 个空窗
        return _resp(next: start + HgDanmakuClient.windowMs, items: const []);
      }, calls);
      final list = await _run(page, totalMs: 0);
      expect(list, isEmpty);
      expect(calls.length, HgDanmakuClient.maxEmptyRun);
    });
  });

  group('缓存口径', () {
    test('成功 / 0 条 5 分钟，失败 15 秒', () {
      expect(HgDanmakuClient.ttlOk, const Duration(minutes: 5));
      expect(HgDanmakuClient.ttlEmpty, const Duration(minutes: 5));
      expect(HgDanmakuClient.ttlFail, const Duration(seconds: 15));
    });

    test('窗口宽度是 30 秒（不是 60）', () {
      expect(HgDanmakuClient.windowMs, 30000);
    });
  });
}

