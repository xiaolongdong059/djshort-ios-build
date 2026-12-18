import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as hgcrypto;

import '../../app/ui_switches.dart';
import '../../domain/models/playback.dart';
import './hg_sign.dart';
import '../../infra/js_signer.dart';
import '../../infra/trace.dart';

/// 红果 v5 取流（QuickJS 跑 THL 签名器 → 新接口 video_model）。
///
/// ## 为什么单独一个文件
///
/// 上游的取流接口换过三代：
///  · 旧 POST + 自研签名（`HgSign.signPlaybackV5`）—— **上游已不认**；
///  · GET `video_tab`（无签名）—— 目前还活着，但随时可能关；
///  · **新 POST `video_model/v1` + THL 签名器** —— 现在上游用的就是这条。
///
/// 前两条在 `hg_play_client.dart` 里，这里是第三条。签名算法不重写，而是把
/// 反编译出来的 `thl-sign.js`（307KB，THLRedGuo 便携签名器）原样扔进 QuickJS
/// 执行 —— 这样上游改算法时只要换一份 JS，Dart 侧一行不用动。
///
/// 真机实测（Android 16，2026-11-26 release 包）：签名 13~24ms，HTTP 200，
/// 稳定出 5 档 + spade key。
class HgV5Client {
  HgV5Client._();

  static const String _base =
      'https://reading.snssdk.com/novel/player/video_model/v1/';

  /// 分集列表接口（2026-11-27 上游改版后新增）。
  /// 必须与 `_base` 一样给**完整 URL**：签名器会把 host 也带进返回的 url，
  /// 只给相对路径会在 `Uri.parse` 那一步炸 "No host specified"。
  static const String _detailPath =
      'https://reading.snssdk.com/novel/player/video_detail/v1/';

  /// 红果 App 公共 query 参数（playback 与 detail 共用）。
  static Map<String, dynamic> _baseValues(
      String deviceId, String iid, String cdid, int now) {
    return <String, dynamic>{
      'ac': 'wifi',
      'channel': 'update_64',
      'aid': '8662',
      'app_name': 'novelread',
      'version_code': '73932',
      'version_name': '7.3.9.32',
      'device_platform': 'android',
      'os': 'android',
      'ssmix': 'a',
      'device_type': '25053RT47C',
      'device_brand': 'Redmi',
      'language': 'zh',
      'os_api': '36',
      'os_version': '16',
      'manifest_version_code': '73932',
      'resolution': '1280*2772',
      'dpi': '520',
      'update_version_code': '73932',
      'host_abi': 'arm64-v8a',
      'dragon_device_type': 'phone',
      'pv_player': '73932',
      'compliance_status': '0',
      'need_personal_recommend': '1',
      'player_so_load': '1',
      'is_android_pad_screen': '0',
      'iid': iid,
      'cdid': cdid,
      'device_id': deviceId,
      'ts': (now ~/ 1000).toString(),
    };
  }

  /// 一次 POST 的整体时限（2026-12-08）。
  ///
  /// 为什么需要它：`connectionTimeout` **只管 TCP 建连**。上游「接了电话不说话」
  /// （建连/TLS 都成功，之后一个字节不吐）时，`openUrl` / `close` / `fold` 三步
  /// 各自无限等，界面永远转圈、走不到失败换源。图片那条路
  /// （`local_hls_server.dart` 的 `_downloadAndDecode`）修的就是同一类坑。
  ///
  /// 取值 8s 的依据：
  ///  · 这是几十 KB 的 JSON，签名 13~24ms，正常整条 <1s，8s 是 10 倍以上余量；
  ///  · 与已修好的图片（8/10/10）与分片（10/10/20）同一口径；
  ///  · 小于调用方的 `connectionTimeout`（`local_source` 传 12s）与会话层首帧
  ///    等待（`_warmSizeWait` 12s），保证「先报取流失败，而不是播放器先超时」；
  ///  · 弱网（3G / 电梯 / 地铁）DNS+TLS+回包通常 2~5s，8s 不会误杀；真误杀也只是
  ///    回落官网 HTML（分集）或下一通道（取流），不是死路。
  static const Duration _overallTimeout = Duration(seconds: 8);

  /// 发一次 POST 并把响应体读全，**整段**受 [_overallTimeout] 约束。
  ///
  /// 这里不 catch：超时抛 `TimeoutException`，由调用点既有的 catch 转成
  /// `return null` / `PlaybackResult(ok:false)`，走原来的失败路径。
  /// `finally` 里的 force close 是必须的 —— 超时后那条半截连接如果留着，
  /// 会一直在后台读，既占 socket 又可能吐一堆迟到错误。
  static Future<({int status, List<int> raw})> _postWithDeadline({
    required String url,
    required Map<String, String> headers,
    required List<int> body,
    required int connectTimeoutSec,
  }) async {
    // connectionTimeout 的值保持调用方原样，这里只新增「整体」这一层。
    final client = HttpClient()
      ..connectionTimeout = Duration(seconds: connectTimeoutSec);
    try {
      final exchange = () async {
        final req = await client.openUrl('POST', Uri.parse(url));
        headers.forEach(req.headers.set);
        req.add(body);
        final resp = await req.close();
        final raw =
            await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
        return (status: resp.statusCode, raw: raw);
      }();
      // 超时后 finally 会 force close，内层链会再抛一次（Connection closed）；
      // 标成已处理，避免日志里出现看着像新 bug 的 unhandled 错误。
      exchange.ignore();
      return await exchange.timeout(_overallTimeout);
    } finally {
      client.close(force: true);
    }
  }

  /// 分集列表（2026-11-27）：`POST /novel/player/video_detail/v1/`。
  ///
  /// 为什么必须走这里：官网 HTML 的 `vid_list` 已改成只吐 5 个 `v1_` 前缀 id，
  /// 而 `video_model/v1` 的 `video_id` 只认纯数字 —— 两条路对不上，红果整站不能播。
  /// 这个接口返回 `video_list[{vid, vid_index}]`，`vid` 是数字，可以直接喂给取流，
  /// 而且给的是**完整集数**（官网只暴露前 5 集）。
  ///
  /// 失败返回 null（调用方回落官网 HTML，不要抛）。
  static Future<List<String>?> fetchDetail({
    required String deviceId,
    required String iid,
    required String cdid,
    required String seriesId,
    int timeoutSec = 12,
  }) async {
    try {
      if (!await JsSigner.warmup()) {
        trace('hgdetail.sign.err', '${JsSigner.lastError}');
        return null;
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      final values = _baseValues(deviceId, iid, cdid, now);
      final body = utf8.encode(jsonEncode(<String, dynamic>{
        'series_id': seriesId,
      }));
      final signed = JsSigner.signPlaybackV5(
        base: _detailPath,
        values: values,
        body: body,
        nowMs: now,
      );
      if (signed == null) {
        trace('hgdetail.sign.err', 'null');
        return null;
      }
      final headers = <String, String>{
        'User-Agent': _ua,
        'Accept': 'application/json; charset=utf-8,application/x-protobuf',
        'Content-Type': 'application/json; charset=UTF-8',
        'x-xs-from-web': '0',
        'x-ss-req-ticket': '$now',
        'x-tt-request-tag': 't=0;n=0',
        'sdk-version': '2',
        'passport-sdk-version': '50561',
        'x-vc-bdturing-sdk-version': '3.7.2.cn',
        'x-ss-stub': hgcrypto.md5.convert(body).toString().toUpperCase(),
        'x-tt-dt': '',
      };
      for (final e in (signed['headers'] as Map).entries) {
        headers[e.key.toString()] = e.value.toString();
      }
      final resp = await _postWithDeadline(
        url: signed['url'] as String,
        headers: headers,
        body: body,
        connectTimeoutSec: timeoutSec,
      );
      final raw = resp.raw;
      if (raw.isEmpty) {
        trace('hgdetail.http', 'sid=$seriesId empty ${resp.status}');
        return null;
      }
      final js = jsonDecode(utf8.decode(raw, allowMalformed: true));
      final list = _parseDetail(js);
      trace('hgdetail.ok', 'sid=$seriesId n=${list?.length ?? 0}');
      return list;
    } catch (e) {
      // 只加参数、不改事件名：超时时 $e 会带 TimeoutException after 0:00:08
      trace('hgdetail.err', 'sid=$seriesId $e');
      return null;
    }
  }

  /// 从 detail 响应里抠 `video_list`，按 `vid_index` 排序，只留数字 vid。
  static List<String>? _parseDetail(dynamic js) {
    if (js is! Map) return null;
    final data = js['data'];
    if (data is! Map) return null;
    final vd = data['video_data'];
    if (vd is! Map) return null;
    final rows = vd['video_list'];
    if (rows is! List) return null;
    final out = <({int idx, String vid})>[];
    for (final r in rows) {
      if (r is! Map) continue;
      final vid = (r['vid'] ?? '').toString().trim();
      var idx = int.tryParse('${r['vid_index'] ?? ''}');
      idx ??= int.tryParse('${r['episode'] ?? ''}');
      if (vid.isEmpty || !RegExp(r'^\d{1,32}$').hasMatch(vid)) continue;
      out.add((idx: idx ?? (out.length + 1), vid: vid));
    }
    if (out.isEmpty) return null;
    out.sort((a, b) => a.idx.compareTo(b.idx));
    return out.map((e) => e.vid).toList();
  }

  static const String _ua = 'com.phoenix.read/71332 (Linux; U; Android 16; '
      'zh_CN; 25053RT47C; Build/BP2A.250605.031.A3; '
      'Cronet/TTNetVersion:04657795 2026-01-23 '
      'QuicVersion:c67e9834 2025-09-08)';

  /// 取一集的播放信息。结构与会话层期望的完全一致（见 `hg_play_client._parse`）。
  ///
  /// 失败返回 `{ok:false, v5:true, error:...}`，调用方可以直接回退到别的路径。
  static Future<PlaybackResult> fetch({
    required String deviceId,
    required String iid,
    required String cdid,
    required String episodeId,
    int timeoutSec = 25,
    // 2026-12-02：默认档位从 3 改成 4。
    //
    // 3 → 上游五档全 `bytevc2`（= MP4 四字码 `bvc2`，VVC/H.266 系），
    //     libmpv 和 MDK 的 ffmpeg 里都没有这个解码器，只能报 `unknown codec`。
    // 4 / 1 → 五档全 `bytevc1`（= HEVC），两端都能解。
    // 实测（同一集 60.867s）：4 与 1 返回的字节数**一模一样**，5 档齐全，
    // 1080p 码率反而从 909 KB/s 升到 1191 KB/s。
    int deviceLevel = 4,
  }) async {
    try {
      if (!await JsSigner.warmup()) {
        return PlaybackResult(
          ok: false,
          error: 'quickjs_warmup: ${JsSigner.lastError}',
          reason: PlaybackReason.unknown,
        );
      }

      final now = DateTime.now().millisecondsSinceEpoch;
      final values = _baseValues(deviceId, iid, cdid, now);

      final bodyJson = jsonEncode(<String, dynamic>{
        'video_id': episodeId,
        'content_type': 1,
        'biz_param': <String, dynamic>{
          'detail_page_version': 0,
          'device_level': deviceLevel,
          'disable_digg_stat': false,
          'need_all_video_definition': true,
          'need_mp4_align': false,
          'use_os_player': false,
          'use_server_dns': false,
          'video_platform': 1024,
        },
      });
      final body = utf8.encode(bodyJson);

      final sw = Stopwatch()..start();
      final signed = JsSigner.signPlaybackV5(
        base: _base,
        values: values,
        body: body,
        nowMs: now,
      );
      if (signed == null) {
        return PlaybackResult(
          ok: false,
          error: 'sign_null${JsSigner.lastError}',
          reason: PlaybackReason.signReject,
        );
      }
      final signMs = sw.elapsedMilliseconds;

      final headers = <String, String>{
        'User-Agent': _ua,
        'Accept': 'application/json; charset=utf-8,application/x-protobuf',
        'Content-Type': 'application/json; charset=UTF-8',
        'x-xs-from-web': '0',
        'x-ss-req-ticket': '$now',
        'x-tt-request-tag': 't=0;n=0',
        'sdk-version': '2',
        'passport-sdk-version': '50561',
        'x-vc-bdturing-sdk-version': '3.7.2.cn',
        'x-ss-stub': hgcrypto.md5.convert(body).toString().toUpperCase(),
        'x-tt-dt': '',
      };
      for (final e in (signed['headers'] as Map).entries) {
        headers[e.key.toString()] = e.value.toString();
      }

      // 仅测试用（`debugTestForceStreamBlackhole`，运行期开关，默认 false）：
      // 把取流 POST 指到黑洞地址，用来验下面的 8 秒整体时限。
      // 默认 false 时 `postUrl` 与改前实参同一表达式、同一值，后面
      // `_postWithDeadline` 入参逐字不变。
      // 2026-12-09：从读编译期 const 改成读运行期变量，同一个包能验两条路径；
      // 变量初值就是那个 const，不设置时行为与改前一致。
      final String postUrl = debugTestForceStreamBlackhole
          ? debugTestForceStreamBlackholeUrl
          : (signed['url'] as String);
      final resp = await _postWithDeadline(
        url: postUrl,
        headers: headers,
        body: body,
        connectTimeoutSec: timeoutSec,
      );
      final raw = resp.raw;
      if (raw.isEmpty) {
        return PlaybackResult(
          ok: false,
          error: 'empty_body_${resp.status}',
          reason: PlaybackReason.emptyBody,
        );
      }

      // 不要再手动 gunzip：`HttpClient.autoUncompress` 默认 true，
      // 到这里 raw 已经是明文。之前照抄旧代码又解了一次，直接
      // `FormatException: Filter error, bad data`（真机实测 2026-11-26）。
      final js = jsonDecode(utf8.decode(raw, allowMalformed: true));
      final parsed = _parse(js, episodeId);
      if (parsed == null) {
        final code = js is Map ? js['code'] : null;
        return PlaybackResult(
          ok: false,
          error: 'no_model_http${resp.status}_code$code',
          reason: PlaybackReason.fieldChanged,
        );
      }
      // 2026-12-02：主档位 4 若仍拿到 bytevc2（上游策略会漂，别当稳定规律），
      // 用档位 1 再要一次。1 是「低端设备档」，上游给的一定是 HEVC —— 老通道
      // `hg_play_client` 一直用 1，线上跑了很久没问题。
      // 最坏情况：两次都拿不到 → 跟改之前一样，不会更差。
      if (deviceLevel != 1 &&
          parsed.streams.isNotEmpty &&
          parsed.streams.every((s) => s.codecReal.contains('bytevc2'))) {
        trace('hgv5.retry.l1', 'ep=$episodeId all bytevc2 @lv$deviceLevel');
        return await fetch(
          deviceId: deviceId,
          iid: iid,
          cdid: cdid,
          episodeId: episodeId,
          timeoutSec: timeoutSec,
          deviceLevel: 1,
        );
      }
      trace('hgv5.ok', 'ep=$episodeId sign=${signMs}ms '
          'streams=${parsed.streams.length} lv=$deviceLevel');
      return parsed;
    } catch (e) {
      // 只加参数、不改事件名：超时时 $e 会带 TimeoutException after 0:00:08
      trace('hgv5.err', 'ep=$episodeId $e');
      return PlaybackResult(ok: false, error: '$e');
    }
  }

  /// 新接口的响应 → 会话层统一结构。
  ///
  /// 字段位置和旧接口不同（`video_meta.definition` vs 顶层 `quality_type`），
  /// 但 `streams[]` 的形状保持一致，上层不用区分。
  static PlaybackResult? _parse(Object? js, String ep) {
    if (js is! Map) return null;
    final data = js['data'];
    if (data is! Map) return null;
    final modelRaw = data['video_model'];
    if (modelRaw == null) return null;
    var model = modelRaw;
    if (model is String) {
      try {
        model = jsonDecode(model);
      } catch (_) {
        return null;
      }
    }
    if (model is! Map) return null;
    final items = model['video_list'];
    if (items is! List) return null;

    final streams = <PlaybackStream>[];
    var key = '';
    for (final it in items) {
      if (it is! Map) continue;
      final u = (it['main_url'] ?? it['backup_url'] ?? '').toString();
      if (u.isEmpty) continue;
      final meta = (it['video_meta'] as Map?) ?? const {};
      final enc = (it['encrypt_info'] as Map?) ?? const {};
      final spade = (enc['spade_a'] ?? it['spade_a'] ?? '').toString();
      if (key.isEmpty && spade.isNotEmpty) {
        try {
          key = HgSign.deriveKey(spade);
        } catch (_) {}
      }
      final codec = (meta['codec_type'] ?? '').toString().toLowerCase();
      // 字节编码两档的**真实含义**（2026-12-02 拆包 + 真机实证修正）：
      //
      //   bytevc1 → MP4 四字码 `hvc1` / `hev1`，就是 **HEVC**。
      //             libmpv 和 MDK 都能解，`hwdec=mediacodec-copy` 正常出帧。
      //   bytevc2 → MP4 四字码 `bvc2`，字节私有的 VVC/H.266 衍生。
      //             libmpv.so 与 MDK 的 libffmpeg.so 里 `bvc2` 字符串都是 **0 次**，
      //             只能报 `codec: none … unknown codec` → 解码器根本建不起来。
      //
      // 【2026-12-02 纠正旧注释】旧版这里写反了（「bytevc1 解不了、bytevc2 能解」），
      // 依据是 2026-11-26 一次「360x640 出画面」的观测 —— 那次多半是标签错、
      // 实际播的就是 HEVC。当天把手机上的 .so 抠出来逐字节验过：
      //   libmpv.so     : bvc2 = 0、vvc = 3、Lavf60.3.100（ffmpeg 6.x，无 VVC）
      //   libffmpeg.so  : bvc2 = 0、vvc = 11、h266 = 3（有 VVC，缺容器映射）
      // 取证与日志原文见 docs/PROBE-MDK-BVC2-20261202.md。
      //
      // 取流侧已改为 `device_level = 4`（上游给 bytevc1/HEVC），见本文件 fetch()。
      // 注意：下面这个变量名 `isBvc1` 是沿用旧命名，**语义已不是「解不了」**，
      // 它现在只是把 codec_type 归一到 `bytevc1` 标签；判生死请看 `playable`。
      final isBvc1 = codec.contains('bytevc1') || codec.contains('bvc2');
      final isHevc = codec.contains('265') || codec.contains('hevc');
      streams.add(PlaybackStream(
        definition: (meta['definition'] ?? '').toString(),
        url: u,
        size: int.tryParse('${meta['size'] ?? 0}') ?? 0,
        codec: isBvc1 ? 'bytevc1' : (isHevc ? 'hevc' : codec),
        // 下游 `_directUrlOf` 靠这个字段跳过解不了的档（已有逻辑：
        // 「确证不可播的不许进预取、不许被 q 选中」）。
        // 2026-11-29 五轮修正：**别再按编码标签拦档**。
        //
        // 四轮把它改成 `!isBvc1` 后真机立刻翻车：某部剧五档全是 `bytevc1`，
        // 于是「全部不可播」→ 退到最低 360p（画面糊）；另一部剧 1080p 是
        // `bytevc1`、其余是 `bytevc2`，跳过 1080p 后选中 720p，结果那条 CDN
        // 地址直接回 **403 的 HTML 页**，mpv 把 HTML 当「纯文本播放列表」读，
        // `pos=0 dur=0` 卡死 —— 比之前更糟。
        //
        // 实测结论：`bytevc1` 的 360p **能干净播**（mpv 日志零错误，位置正常前进），
        // 它并不是「解不了」，只是 1080p 那档软解跟不上。编码标签不足以判生死，
        // 真正的判据是**地址拿不拿得到媒体**（见 `PlaybackSession._probeMediaUrl`）。
        playable: true,
        codecReal: codec,
        width: int.tryParse('${meta['width'] ?? 0}') ?? 0,
        height: int.tryParse('${meta['height'] ?? 0}') ?? 0,
      ));
    }
    if (streams.isEmpty) return null;
    return PlaybackResult(
      ok: true,
      episodeId: ep,
      key: key,
      streams: streams,
      duration: (model['video_duration'] is num)
          ? (model['video_duration'] as num).toInt()
          : (int.tryParse('${model['video_duration'] ?? 0}') ?? 0),
      reason: PlaybackReason.ok,
    );
  }
}
