/// 首页左上角 ☰ 的抽屉 —— **两个界面族共用这一份**（S1，2026-11-28）。
///
/// ## 为什么抽出来
///
/// 之前有两份，而且配色不一样：
/// · 短剧族（`lib/pages/feed_page.dart`）：深色 `#1B1B1B`，播放源走二级弹窗；
/// · 痞帅兔族（`lib/xpg/pages/home_page.dart`）：浅色 `AppTheme.card`，三个源直接平铺。
///
/// 龙哥 2026-11-28 定：**两个族都用短剧这一套**（深色、播放源二级）。
/// 所以这里保留短剧那边的结构与配色，痞帅兔那边只是换了个调用点。
///
/// ## 行为
///
/// ```
/// ☰ → [观看历史 / 我的收藏 / 播放源(当前源) / 设置]
///                 └─点播放源→ [红果 / 黄果 / 影视] 单选
/// ```
/// 选源后 `SourceStore.set` 会 notify，`RootShell` 换 key 重建整棵页面树。
library;

import 'package:flutter/material.dart';

import '../data/net/source_store.dart';

class SourceDrawer {
  SourceDrawer._();

  static const Color _sheetBg = Color(0xFF1B1B1B);
  static const Color _accent = Color(0xFFFF4D4F);
  static const ShapeBorder _shape = RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
  );

  /// 弹出抽屉。两个界面族的首页 ☰ 都调这个。
  ///
  /// 需要跳转的页面（历史/收藏/设置）由调用方通过 [onHistory] 等回调给，
  /// 不在这里 import 页面 —— 这样 `lib/widgets/` 不依赖 `lib/pages/`。
  static Future<void> show(
    BuildContext context, {
    VoidCallback? onHistory,
    VoidCallback? onFav,
    VoidCallback? onSettings,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      backgroundColor: _sheetBg,
      shape: _shape,
      builder: (ctx) {
        Widget item(IconData ic, String label, VoidCallback? tap) => ListTile(
              leading: Icon(ic, color: Colors.white70, size: 22),
              title: Text(label,
                  style: const TextStyle(color: Colors.white, fontSize: 15)),
              onTap: () {
                Navigator.of(ctx).pop();
                tap?.call();
              },
            );

        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const SizedBox(height: 8),
              _handle(),
              const SizedBox(height: 6),
              item(Icons.history, '观看历史', onHistory),
              item(Icons.star_outline, '我的收藏', onFav),
              ListTile(
                leading: const Icon(Icons.swap_horiz,
                    color: Colors.white70, size: 22),
                title: const Text('播放源',
                    style: TextStyle(color: Colors.white, fontSize: 15)),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(SourceStore.currentName,
                        style: const TextStyle(
                            color: Colors.white54, fontSize: 14)),
                    const Icon(Icons.chevron_right,
                        color: Colors.white38, size: 20),
                  ],
                ),
                onTap: () {
                  Navigator.of(ctx).pop();
                  showSourcePicker(context);
                },
              ),
              item(Icons.settings_outlined, '设置', onSettings),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  /// 播放源单选（二级弹窗）。三个源都列，当前项打红点 + 加粗。
  static Future<void> showSourcePicker(BuildContext context) {
    return showModalBottomSheet<void>(
      context: context,
      backgroundColor: _sheetBg,
      shape: _shape,
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const SizedBox(height: 8),
              _handle(),
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 6, 16, 4),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text('播放源',
                      style: TextStyle(color: Colors.white54, fontSize: 13)),
                ),
              ),
              ...SourceStore.all.map((s) {
                final id = s['id']!;
                final on = SourceStore.current == id;
                return ListTile(
                  leading: Icon(
                    on ? Icons.radio_button_checked : Icons.radio_button_off,
                    color: on ? _accent : Colors.white38,
                    size: 22,
                  ),
                  title: Text(s['name']!,
                      style: TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight:
                              on ? FontWeight.w600 : FontWeight.normal)),
                  subtitle: Text(s['desc']!,
                      style: const TextStyle(
                          color: Colors.white38, fontSize: 12)),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    if (!on) SourceStore.set(id);
                  },
                );
              }),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  static Widget _handle() => Container(
        width: 36,
        height: 4,
        decoration: BoxDecoration(
          color: Colors.white24,
          borderRadius: BorderRadius.circular(2),
        ),
      );
}
