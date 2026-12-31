/// 频道顺序 / 显示开关（U2，2026-12-07）。
///
/// 沃TV 的「全部频道」弹层底部有一行 **调整频道顺序与显示**，点进去能改顺序、
/// 能把不看的频道关掉。我们这边原来没有这一层，所以那行字只能做成**真能用**，
/// 不然就是一个点了没反应的假按钮。
///
/// 存法：一条 JSON 字符串进 SharedPreferences（`theater_channel_prefs_v1`）：
///
/// ```json
/// [{"label":"剧集","visible":true},{"label":"电影","visible":false}]
/// ```
///
/// 只存 label —— `ChannelSpec` 是编译期常量表，改顺序不需要复制整个 spec，
/// 而且这样即使以后 chips 改了也不会读到旧数据。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../infra/trace.dart';

class ChannelOrderEntry {
  const ChannelOrderEntry(this.label, {this.visible = true});
  final String label;
  final bool visible;
  ChannelOrderEntry copyWith({bool? visible}) =>
      ChannelOrderEntry(label, visible: visible ?? this.visible);
  Map<String, dynamic> toJson() => {'label': label, 'visible': visible};
}

class ChannelOrderStore {
  ChannelOrderStore._();
  static final ChannelOrderStore instance = ChannelOrderStore._();

  static const String _key = 'theater_channel_prefs_v1';

  List<ChannelOrderEntry>? _cache;

  /// 读顺序；[defaults] 是编译期频道表，第一次运行 / 有新增频道时用来补全。
  Future<List<ChannelOrderEntry>> load(List<String> defaults) async {
    if (_cache != null) return _cache!;
    final sp = await SharedPreferences.getInstance();
    final raw = sp.getString(_key) ?? '';
    final out = <ChannelOrderEntry>[];
    if (raw.isNotEmpty) {
      try {
        final arr = jsonDecode(raw);
        if (arr is List) {
          for (final e in arr) {
            if (e is Map && e['label'] is String) {
              final label = e['label'] as String;
              if (!defaults.contains(label)) continue; // 频道表删过的，丢掉
              out.add(ChannelOrderEntry(label,
                  visible: e['visible'] != false));
            }
          }
        }
      } catch (e) {
        trace('channel.prefs.err', '$e');
      }
    }
    // 补全新频道（放在末尾，默认显示）
    for (final d in defaults) {
      if (!out.any((e) => e.label == d)) out.add(ChannelOrderEntry(d));
    }
    _cache = out;
    trace('channel.prefs.load',
        'n=${out.length} hidden=${out.where((e) => !e.visible).length}');
    return out;
  }

  Future<void> save(List<ChannelOrderEntry> entries) async {
    _cache = List<ChannelOrderEntry>.from(entries);
    final sp = await SharedPreferences.getInstance();
    await sp.setString(
        _key, jsonEncode(entries.map((e) => e.toJson()).toList()));
    trace('channel.prefs.save',
        '${entries.map((e) => '${e.label}${e.visible ? '' : '(隐藏)'}').join('>')}');
  }

  Future<void> reset() async {
    _cache = null;
    final sp = await SharedPreferences.getInstance();
    await sp.remove(_key);
    trace('channel.prefs.reset', 'ok');
  }
}
