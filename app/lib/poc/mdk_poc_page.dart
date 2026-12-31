// MDK POC（2026-12-01 建，2026-12-02 扩到安卓）
//
// 目的：**只验证一件事** —— fvp/MDK 能不能播我们的红果流（含 bytevc + CENC 那批），
// 以及能不能硬解。
//
// 为什么不接进 playback_session：那是 7000+ 行的核心，改动面太大。
// POC 用一个独立页面，不复用任何播放会话逻辑，失败了删文件就行。
//
// 入口：`--dart-define=MDK_POC=1` 启动即进本页（见 main.dart `_kMdkPoc`）。
//
// 验收四条（缺一不可）：
//   1. 能出画面（截图确认，不是黑屏）
//   2. 日志里出现硬解解码器（iOS: videocodecd/AppleAVD；安卓: c2.qti.* / OMX.*）
//   3. 分辨率、时长正常显示
//   4. 连看 3 分钟不出错
//
// 2026-12-02 安卓首测目标剧：`7621200213801176126`（libmpv 播不了的 bytevc 那批，
// 现象 `vd: Failed to initialize a decoder for codec ''`）。
library;

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:fvp/mdk.dart' as mdk;

import '../data/local/catalog_store.dart';
import '../data/local/local_source.dart';
import '../infra/trace.dart';

class MdkPocPage extends StatefulWidget {
  const MdkPocPage({super.key});

  @override
  State<MdkPocPage> createState() => _MdkPocPageState();
}

class _MdkPocPageState extends State<MdkPocPage> {
  // 2026-12-02 对照实验：默认填「主链路里黑屏」的那部（《逍遥王爷第二季》第62集，
  // 7701710865858317374 / ep=62）。已确认可播的《万妖图录传》是 7621200213801176126。
  // 两部各跑一次就能分清：是剧的问题，还是页面环境的问题。
  final TextEditingController _sidCtl =
      TextEditingController(text: '7701710865858317374');
  final TextEditingController _epCtl = TextEditingController(text: '62');

  mdk.Player? _p;
  String _status = '待开始';
  String _detail = '';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // 2026-12-02：把 ffmpeg / mdk 自己的日志抓出来直接显示。
    //
    // 之前一直黑屏但看不到原因——MDK 默认把 ffmpeg 日志关着，
    // syslog 里只有内核层的 AppleAVD 报错（-12909 bad data），
    // 看不到「选项有没有传到 demuxer」「有没有走解密分支」。
    // 官方 Global Options 页有 `ffmpeg.loglevel`，配合 setLogHandler 就能拿到。
    try {
      mdk.setGlobalOption('ffmpeg.loglevel', 'debug');
      mdk.setLogHandler((level, msg) {
        // 只留有用的，否则一屏刷不完：解密/容器/错误/关键选项
        final low = msg.toLowerCase();
        if (low.contains('decrypt') ||
            low.contains('cenc') ||
            low.contains('key') ||
            low.contains('moov') ||
            low.contains('senc') ||
            low.contains('error') ||
            low.contains('invalid') ||
            low.contains('unknown')) {
          _log('[ff] $msg');
        }
      });
      _log('ffmpeg.loglevel=debug 已开');
    } catch (e) {
      _log('开日志失败 $e');
    }
  }

  @override
  void dispose() {
    _p?.dispose();
    _sidCtl.dispose();
    _epCtl.dispose();
    super.dispose();
  }

  void _log(String s) {
    debugPrint('[mdkpoc] $s');
    if (!mounted) return;
    setState(() => _detail = '$s\n$_detail'.split('\n').take(40).join('\n'));
  }

  /// 把 `recentTrace` 最后 N 条打到日志区。
  ///
  /// 为什么需要：`LocalSource.hgPlayLocal` 内部所有失败分支都是
  /// `trace('local.play.err', ...)` + `return null`，异常被吞掉了，
  /// 调用方只看得到「null」。这些 trace **无条件**进内存环（不受 release
  /// 开关影响），所以直接在界面上读出来，就能看到断在设备注册、分集、
  /// 还是 v5 签名。
  void _dumpTrace([int n = 25]) {
    final all = recentTrace;
    if (all.isEmpty) {
      _log('(trace 空)');
      return;
    }
    final tail = all.length <= n ? all : all.sublist(all.length - n);
    _log('--- trace 末 ${tail.length} 条 ---');
    for (final l in tail) {
      _log('  $l');
    }
  }

  Future<void> _stop() async {
    final p = _p;
    _p = null;
    if (p != null) {
      try {
        p.dispose();
      } catch (e) {
        _log('dispose err $e');
      }
    }
    if (mounted) setState(() => _status = '已停止');
  }

  /// 从本地目录里换一个真实 sid。
  ///
  /// 2026-12-02：探针页原来硬编码的 `7621226646028160024` 在红果侧已经失效
  /// （`hgvids.http status=404` → `local.play.noep`），害得整条链路看着像断了。
  /// 目录里有 6000+ 条带 sid 的真实条目，从这里取最稳。
  void _pickFromCatalog() {
    final items = CatalogStore.instance.items;
    if (items.isEmpty) {
      _log('目录为空（count=${CatalogStore.instance.count}）');
      return;
    }
    final it = items[0];
    _sidCtl.text = it.sid;
    _epCtl.text = '1';
    _log('取目录第一部：${it.title} sid=${it.sid} 共 ${items.length} 集/条');
  }

  Future<void> _play() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = '取流中…';
      _detail = '';
    });
    await _stop();
    setState(() => _status = '取流中…');

    final sid = int.tryParse(_sidCtl.text.trim()) ?? 0;
    final ep = int.tryParse(_epCtl.text.trim()) ?? 1;
    if (sid <= 0) {
      setState(() {
        _status = 'sid 无效';
        _busy = false;
      });
      return;
    }

    try {
      // 2026-12-02：先单独问一次本地取流，把「本地层失败」和「MDK 失败」分开。
      // 上一版只调 Api.hgPlay，本地返回 null 后 Api 抛「本机模式未配置服务端」，
      // 那句话把真正的原因（本地取流失败）盖住了。
      final local = await LocalSource.hgPlayLocal('$sid', ep);
      _log('local.hgPlayLocal=${local == null ? "null" : "ok=${local.ok} errCode=${local.errCode} err=${local.error} ${local.streams.length} streams"}');
      if (local == null || !local.ok) {
        _dumpTrace();
        setState(() => _status = '本地取流失败：${local?.errCode ?? "null"} ${local?.error ?? ""}（看下方 trace 断在哪）');
        _busy = false;
        return;
      }
      final key = local.key;
      final streams = local.streams
          .where((e) => e.url.startsWith('http'))
          .toList();
      _log('key=${key.length} streams=${streams.length}');
      if (streams.isEmpty) {
        setState(() {
          _status = '没有可播地址';
          _busy = false;
        });
        return;
      }
      // 2026-12-02 对照实验：默认挑第一个可播档（360p）。带
      // `--dart-define=MDK_FORCE_Q=1080P` 可强制指定档位，用来验证
      // 「某部剧只是低档坏了、还是全档都解不了」。
      const forceQ = String.fromEnvironment('MDK_FORCE_Q');
      final pick = forceQ.isEmpty
          ? streams.firstWhere(
              (e) => e.playable,
              orElse: () => streams.first,
            )
          : streams.firstWhere(
              (e) => e.definition.toUpperCase().contains(forceQ.toUpperCase()),
              orElse: () => streams.firstWhere(
                (e) => e.playable,
                orElse: () => streams.first,
              ),
            );
      _log('pick def=${pick.definition} 共${streams.length}档 '
          '(${streams.map((e) => e.definition).join("/")})');

      await _startMdk(pick.url, key, 'def=${pick.definition}');
    } catch (e) {
      _log('err $e');
      _dumpTrace(15);
      setState(() => _status = '出错：$e');
      _busy = false;
    }
  }

  /// 直接用公开 HEVC 测试流验 MDK：
  /// 不签名、不登录、不涉后端 —— 只回答「iOS 上 MDK 能不能硬解 + 出画面」。
  Future<void> _playTestStream() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _detail = '';
      _status = '测试流启动…';
    });
    await _stop();
    setState(() => _status = '测试流启动…');
    try {
      await _startMdk(
        'https://test-videos.co.uk/vids/bigbuckbunny/mp4/h265/1080/Big_Buck_Bunny_1080_10s_1MB.mp4',
        '',
        'test-hevc-1080p',
      );
    } catch (e) {
      _log('test err $e');
      setState(() => _status = '测试流出错：$e');
      _busy = false;
    }
  }

  Future<void> _startMdk(String url, String key, String tag) async {
    setState(() => _status = 'MDK prepare… $tag');
    // 2026-12-02：把完整 URL 打出来——解密走哪条路径取决于它是 mp4 还是 m3u8。
    _log('url=${url.length > 110 ? '${url.substring(0, 110)}…' : url}');
    _log('urlTail=${url.split('?').length > 1 ? url.split('?').last : '(无参数)'}');
    final p = mdk.Player();
    _p = p;
    // 解码器：iOS 强制 VT（VideoToolbox）；安卓不设 —— MDK 在安卓默认就是
    // AMediaCodec 优先，硬塞名字反而可能因为名字不认而回退。
    // 安卓这边要观察的是 logcat 里 c2.qti.* / OMX.* 有没有起来。
    if (!Platform.isAndroid) {
      p.videoDecoders = const ['VT', 'hap', 'FFmpeg'];
    } else {
      _log('platform=android，解码器走 MDK 默认（AMediaCodec 优先）');
    }
    if (key.isNotEmpty) {
      // 2026-12-02：CENC key 的传法**踩了两个坑**，这里记清楚。
      //
      // 坑一（选项名）：CENC 用 `cenc_decryption_key`，不是 `decryption_key`。
      //   名字从 MDK 二进制的 ffmpeg 选项表翻到：
      //   `cenc_decryption_key  Media default decryption key (hex)`
      //
      // 坑二（API 语法，**这才是黑屏的真因**）：MDK 的 avformat 选项必须
      //   **一个属性一个选项**，没有 `avformat.options` 这个批量 key。
      //   官方 wiki（Player-APIs → FFmpeg 属性）原文：
      //     `player.setProperty("avformat.$opt_name", "$val")`  ← 正确
      //   我一开始写的是 `setProperty("avformat.options", "k=v,k2=v2")`，
      //   MDK 把它当成一个不存在的属性名，**整串被忽略**，一个选项都没进 ffmpeg。
      //   症状：容器能打开（prepare=0、尺寸 360x640 都对），但解码器收到的是
      //   密文 → AppleAVD 报 -12909 (kVTVideoDecoderBadDataErr) → 全黑。
      //
      // 必须在 setMedia() 之前设，否则不作用于本次打开。
      //
      // 两个都设（多设一个没有副作用；少设一个就可能正好漏掉生效的那个）：
      //  1. `decryption_key` —— **我们自己的文档实测过能解红果**
      //     （docs/S0-B-cenc-format.md：「ffmpeg -decryption_key 能直接解」，
      //      tools/probe_play.sh 验证的老路径）
      //  2. `cenc_decryption_key` —— MDK 二进制里的 ffmpeg 选项表原文：
      //     "Media default decryption key (hex)"
      // 注：没有 key_id，所以不设 `cenc_decryption_keys`（复数版要 kid:key 格式）。
      // 2026-12-02 修正（有实证，不是猜）：把 MDK 内置 `libffmpeg.so` 的字符串表翻了一遍 ——
      //   `decryption_key`      出现 2 次   ✅ 真选项
      //   `cenc_decryption_key` 出现 0 次   ❌ 这个选项根本不存在
      // 而 CENC 解析能力全在：senc 12 / tenc 25 / saiz 8 / saio 9 / pssh 2 / sinf 3。
      //
      // 跟安卓真机日志完全吻合：
      //   `unused avformat options: timeout=10000 cenc_decryption_key=5ebf…`
      // 它被列进 unused 就是因为选项名不存在 —— 设了等于没设。
      //
      // 所以这里只保留 `decryption_key`。**只设本实例的 Player 属性，不设进程级全局**：
      // 全局 `avformat.decryption_key` 会在多台 MDK 实例之间互相覆盖（T168 根因、
      // T169 已从 `mdk_backend.dart` 删掉那一行），这个 POC 页也一起改掉。
      p.setProperty('avformat.decryption_key', key);
      // 回读确认属性真的落进去了（读不到不代表没生效，但读得到就能排除写法问题）。
      final String? echo = p.getProperty('avformat.decryption_key');
      _log('回读 avformat.decryption_key = ${echo ?? "(null)"}');
      _log('cenc key len=${key.length}（只设 decryption_key：Player 属性）');
    }
    p.setProperty('avformat.timeout', '10000');
    p.media = url;
    final r = await p.prepare();
    _log('prepare=$r');
    if (r < 0) {
      setState(() => _status = 'prepare 失败 r=$r');
      _busy = false;
      return;
    }
    p.state = mdk.PlaybackState.playing;
    // 2026-12-02：纹理**必须主动建**。fvp 的注释：
    //   "Texture will be created when media is loaded and mediaInfo.video is not empty."
    // 光监听 `textureId` 不会自己变，必须调 updateTexture()。
    // 上一版就是漏了这一步，结果 prepare=0、size 也有，界面一直停在「等待纹理…」。
    final size = await p.textureSize;
    _log('textureSize=${size == null ? "null" : "${size.width.toInt()}x${size.height.toInt()}"}');
    if (size == null) {
      setState(() => _status = '拿不到视频尺寸，无法建纹理');
      _busy = false;
      return;
    }
    final tid = await p.updateTexture();
    _log('textureId=$tid');
    if (tid < 0) {
      setState(() => _status = '建纹理失败 tid=$tid');
      _busy = false;
      return;
    }
    setState(() => _status = '播放中 $tag ${size.width.toInt()}x${size.height.toInt()}');
    _busy = false;
  }

  @override
  Widget build(BuildContext context) {
    final p = _p;
    return Scaffold(
      appBar: AppBar(
        title: const Text('MDK POC'),
        actions: [
          IconButton(onPressed: _stop, icon: const Icon(Icons.stop)),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(8),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _sidCtl,
                    decoration: const InputDecoration(
                      labelText: 'sid',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 70,
                  child: TextField(
                    controller: _epCtl,
                    decoration: const InputDecoration(
                      labelText: 'ep',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _busy ? null : _play,
                  child: const Text('红果'),
                ),
                const SizedBox(width: 6),
                OutlinedButton(
                  onPressed: _busy ? null : _playTestStream,
                  child: const Text('测试流'),
                ),
                const SizedBox(width: 6),
                OutlinedButton(
                  onPressed: _busy ? null : _pickFromCatalog,
                  child: const Text('取目录'),
                ),
              ],
            ),
          ),
          Text(_status, style: const TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 4),
          Expanded(
            child: p == null
                ? const Center(child: Text('未开始'))
                : ValueListenableBuilder<int?>(
                    valueListenable: p.textureId,
                    builder: (context, id, _) {
                      if (id == null) {
                        return const Center(child: Text('等待纹理…'));
                      }
                      return Container(
                        color: Colors.black,
                        child: Texture(textureId: id),
                      );
                    },
                  ),
          ),
          Container(
            height: 260,
            width: double.infinity,
            color: const Color(0xFF111111),
            padding: const EdgeInsets.all(6),
            child: SingleChildScrollView(
              child: Text(
                _detail,
                style: const TextStyle(
                  color: Color(0xFF88FF88),
                  fontSize: 11,
                  fontFamily: 'monospace',
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
