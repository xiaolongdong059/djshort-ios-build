// 网盘页（2026-12-03）：搜剧 → 转存到自己夸克 → 本地代理播放。
//
// ## 为什么是「最小集」
//
// 这一版的验收目标是**链路通**，不是产品级体验：
//   · 一个输入框 + 一个列表 + 点一条就转存播放
//   · 不做分类、不做多季合并、不做进度记忆
// 链路通了之后再谈交互。
//
// ## 播放怎么接
//
// 转存后在网盘里定位视频文件，拿它的 fid 拼成 `pan://<fid>?q=<文件名>`
// 交给 `PlayerPage.localUrl` —— 那个入口本来是给离线缓存用的，语义上正好
// 一致：**完全不请求后端**（不查 /api/j/play、不拉线路、不拉弹幕）。
// 真正的地址由 `PlaybackSession._directUrlOf` 认出 `pan://` 之后经
// PanProxy → 本地代理发布出来。
library;

import 'package:flutter/material.dart';

import '../app/ui_switches.dart';
import '../data/net/api.dart';
import '../data/pan/pan_account.dart';
import '../data/pan/pan_search.dart';
import '../data/pan/pan_transfer_service.dart';
import '../data/pan/quark_client.dart';
import '../data/search/pan_search_sources.dart';
import '../infra/audio_route.dart';
import '../infra/trace.dart';
import '../theme/app_theme.dart';
import '../widgets/page_header.dart';
import '../widgets/skin_background.dart';

class PanPage extends StatefulWidget {
  const PanPage({super.key});

  @override
  State<PanPage> createState() => _PanPageState();
}

class _PanPageState extends State<PanPage> {
  final TextEditingController _kw = TextEditingController();

  bool _hasCookie = false;
  bool _searching = false;
  String? _err;
  List<PanHit> _hits = const [];

  /// 转存/解析进度（null = 空闲）。转存要几秒，不给提示会以为卡死。
  String? _step;

  @override
  void initState() {
    super.initState();
    // 2026-12-08（同网盘搜索页）：本页不播任何东西，进来就让当前音频 owner
    // 暂停 + 放焦点，退出时还给它。开关：`kAudioYieldOnPanOpen`。
    if (kAudioYieldOnPanOpen) {
      AudioRouteController.instance.yieldForPage('pan.page.open');
    }
    _loadCookie();
    // 登录失效由代理层/接口层标记（401 / code=31001），这里只负责把红条画出来
    PanAccount.instance.expired.addListener(_onAuthChanged);
  }

  @override
  void dispose() {
    if (kAudioYieldOnPanOpen) {
      AudioRouteController.instance.endPageYield('pan.page.close');
    }
    PanAccount.instance.expired.removeListener(_onAuthChanged);
    _kw.dispose();
    super.dispose();
  }

  void _onAuthChanged() {
    if (mounted) setState(() {});
  }

  bool get _authExpired => PanAccount.instance.expired.value;

  Future<void> _loadCookie() async {
    final ok = await PanAccount.instance.hasCookie;
    if (mounted) setState(() => _hasCookie = ok);
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 3)),
    );
  }

  // ── Cookie 录入 ─────────────────────────────────────────────────────

  Future<void> _editCookie() async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('粘贴夸克 Cookie'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '在电脑浏览器登录 pan.quark.cn，按 F12 → Network，随便点一个请求，'
              '复制请求头里的 Cookie 整行粘进来。',
              style: TextStyle(fontSize: 12.5, height: 1.5),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              maxLines: 3,
              style: const TextStyle(fontSize: 12),
              decoration: const InputDecoration(
                hintText: '__pus=...; __puus=...',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '只存在本机加密存储里，不会上传到任何服务器。',
              style: TextStyle(fontSize: 11.5, color: AppTheme.textSub),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
        ],
      ),
    );
    if (ok != true) return;
    final saved = await PanAccount.instance.save(ctrl.text);
    if (!saved) {
      _toast('没认出登录态：里面要含 __pus 或 __puus');
      return;
    }
    // 顺手验一次，避免"存进去但已经失效"下次才发现
    final alive = await QuarkClient(await PanAccount.instance.cookie()).checkLogin();
    await _loadCookie();
    _toast(alive ? '网盘已登录' : '已保存，但校验没过（Cookie 可能已过期）');
  }

  // ── 搜索 ────────────────────────────────────────────────────────────

  Future<void> _search() async {
    final kw = _kw.text.trim();
    if (kw.isEmpty) return;
    setState(() {
      _searching = true;
      _err = null;
      _hits = const [];
    });
    try {
      final hits = await PanSearch.instance.search(kw);
      if (!mounted) return;
      setState(() {
        _hits = hits;
        _searching = false;
        _err = hits.isEmpty ? '没搜到，换个关键词试试' : null;
      });
    } catch (e) {
      // 打点留原文：屏幕上是人话，原始异常进 trace 给排查用（2026-12-08 体检 A5-1）。
      // `PanSearch` 抛的是裸 `Exception('搜索源返回 500')`，`friendly` 会兜底成
      // 「出了点问题，请重试」——用户不再看到「Exception: 搜索源返回 500」。
      trace('pan.search.err', 'kw=${_kw.text} ${e.runtimeType}: $e');
      if (!mounted) return;
      setState(() {
        _searching = false;
        _err = Api.friendly(e);
      });
    }
  }

  // ── 转存 + 播放 ─────────────────────────────────────────────────────
  //
  // 2026-12-03 阶段 2：链路本体抽到 `PanTransferService`（pan_detail_page
  // 也要用同一份，不许复制 PanPage）。这里只剩「转 hit + 画进度」。

  Future<void> _open(PanHit hit, {int ep = 1}) async {
    if (_step != null) return;
    setState(() => _step = '正在准备…（1/6）');
    try {
      await PanTransferService.instance.transferAndPlay(
        context,
        share: RawShare(
          title: hit.title,
          link: hit.link,
          pwd: hit.passcode,
          updateTime: hit.updateTime,
          source: 'uuuka',
        ),
        ep: ep,
        onStep: (s) {
          if (mounted) setState(() => _step = s.isDone ? null : '${s.label}…（${s.i}/${s.n}）');
        },
      );
    } catch (_) {
      // 2026-12-09：转存被拒现在会从服务层上抛（F2 死代码修复）。
      // 本页没有换源候选，失败提示已由服务层 toast；接住只是为了不把它
      // 交给 Flutter 的未捕获异步错误通道。
    } finally {
      // 收尾：服务报错走 toast，这里只负责把进度卡撤掉。
      if (mounted) setState(() => _step = null);
    }
  }

  // ── UI ─────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return SkinBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              const PageHeader(title: '网盘'),
              Expanded(child: _body()),
            ],
          ),
        ),
      ),
    );
  }

  Widget _body() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      children: [
        _accountCard(),
        if (_authExpired) _authBanner(),
        const SizedBox(height: 12),
        _searchBar(),
        if (_step != null) ...[
          const SizedBox(height: 12),
          // 转存一条链要 1~2 秒，光一行小字不够「有反应」——
          // 给一个卡片 + 不定长进度条，用户知道在动、也知道走到第几步。
          Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(_step!,
                          style: const TextStyle(fontSize: 13, height: 1.3)),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    minHeight: 3,
                    backgroundColor: Colors.white.withValues(alpha: 0.12),
                    color: AppTheme.accent,
                  ),
                ),
              ],
            ),
          ),
        ],
        if (_err != null) ...[
          const SizedBox(height: 16),
          Text(_err!, style: TextStyle(color: AppTheme.textSub, fontSize: 13)),
        ],
        const SizedBox(height: 8),
        for (final h in _hits) _hitRow(h),
        if (_hits.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 16),
            child: Text(
              '点一条会转存到「我的网盘 / 短剧 / 剧名」再播放，占你网盘空间。',
              style: TextStyle(fontSize: 11.5, color: AppTheme.textSub, height: 1.5),
            ),
          ),
      ],
    );
  }

  /// 登录失效的红条。刻意做成「能点一下就修」的样子 ——
  /// 用户看到「一直转圈」时，唯一有用的信息是「你的登录过期了」。
  Widget _authBanner() {
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      decoration: BoxDecoration(
        color: const Color(0x33FF6B6B),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0x66FF6B6B)),
      ),
      child: Row(
        children: [
          const Icon(Icons.error_outline, size: 18, color: Color(0xFFFF8A80)),
          const SizedBox(width: 8),
          const Expanded(
            child: Text('夸克登录已过期，请重新登录',
                style: TextStyle(fontSize: 12.5, color: Color(0xFFFFB4B4))),
          ),
          TextButton(
            onPressed: _editCookie,
            child: const Text('重新登录',
                style: TextStyle(fontSize: 12.5, color: Color(0xFFFF8A80))),
          ),
        ],
      ),
    );
  }

  Widget _accountCard() {
    final ok = _hasCookie && !_authExpired;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(ok ? Icons.cloud_done_outlined : Icons.cloud_off_outlined,
              size: 20, color: ok ? AppTheme.accent : AppTheme.textSub),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              _authExpired
                  ? '登录已失效（上游返回 401）'
                  : (_hasCookie ? '夸克网盘已登录' : '还没登录：播放前需要粘贴一次 Cookie'),
              style: const TextStyle(fontSize: 13),
            ),
          ),
          TextButton(
            onPressed: _editCookie,
            child: Text(ok ? '更换' : '去登录'),
          ),
        ],
      ),
    );
  }

  Widget _searchBar() {
    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: _kw,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _search(),
            style: const TextStyle(fontSize: 14),
            decoration: InputDecoration(
              hintText: '输入剧名，例如 万妖图录传',
              isDense: true,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        FilledButton(
          onPressed: _searching ? null : _search,
          child: _searching
              ? const SizedBox(
                  width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : const Text('搜索'),
        ),
      ],
    );
  }

  Widget _hitRow(PanHit h) {
    final typeLabel = switch (h.type) {
      'post' => 'AI短剧',
      'dongman' => '漫剧',
      _ => h.type.isEmpty ? '短剧' : h.type,
    };
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: InkWell(
        onTap: _step == null ? () => _open(h) : null,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.05),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(h.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13.5, height: 1.35)),
              const SizedBox(height: 6),
              Row(
                children: [
                  Text(typeLabel,
                      style: TextStyle(fontSize: 11, color: AppTheme.accent)),
                  const SizedBox(width: 8),
                  Text(h.updateTime,
                      style: TextStyle(fontSize: 11, color: AppTheme.textSub)),
                  const Spacer(),
                  if (h.needsPasscode)
                    Text('有提取码',
                        style: TextStyle(fontSize: 11, color: AppTheme.textSub)),
                  Icon(Icons.play_circle_outline,
                      size: 18, color: AppTheme.textSub),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
