// 红果 CENC 解密（S2，2026-12-01）。
//
// ## 格式事实（S0-B 实测，样本 D:/tmp/hgtest/ep6_1080.mp4）
//
//   · scheme = `cenc`（ISO 23001-7），AES-128-**CTR**
//   · `tenc` v0：isProtected=1，**per-sample IV = 8 字节**，default_KID 16B
//   · `senc` 两轨都有（视频 22624B / 音频 38992B），moov 里**没有 pssh**
//     → 密钥由 play API 下发（32 hex = AES-128 key），不是 DRM 那套
//   · stsd 是 `encv`（frma=hvc1）/ `enca`
//
// ## 为什么自己解而不交给 ffmpeg
//
// 现在靠 mpv 的 `demuxer-lavf-o=decryption_key`：能播，但
//   ① 每次 open 才能落 key，切集/换实例都要重来；
//   ② 解密粒度被 ffmpeg 锁死，seek/预取做不细；
//   ③ 代理层拿到的是密文，S4 缓存也只能缓存密文。
// 自己解后：代理直接出明文，播放器路线与普通 MP4 完全一致。
//
// ## CTR 的可切片性（关键）
//
// AES-CTR 的密钥流只由 (key, IV, 块号) 决定，**与数据无关**：
//   计数器块 = IV(8B) ‖ be64(blockIndex)，blockIndex 从 sample 起点算。
// 所以任意字节区间都能单独解：定位块号 + 块内偏移即可，不需要整 sample。
// 这是 Range 友好的基础（S4 缓存 + 任意 seek 都受益）。
//
// ## 边界（v1 不做的）
//
//   · `cbcs`（CBC + pattern）不支持 —— 红果实测是 cenc/CTR；
//   · 子样本加密（senc flags & 0x2）按全样本加密处理，遇到就显式报错，
//     不静默解错；
//   · 只解析 moov 在文件头部的形态（红果实测如此）。
library;

import 'dart:typed_data';

import 'package:pointycastle/api.dart' show KeyParameter;
import 'package:pointycastle/block/aes.dart';

/// 一个待解密的 sample。
class SampleCrypt {
  SampleCrypt(this.off, this.size, this.iv);

  /// 密文在文件里的绝对偏移。
  final int off;

  /// 字节数（全样本加密时明密文等长）。
  final int size;

  /// 8 字节 IV（cenc 的 per-sample IV）。
  final Uint8List iv;

  int get end => off + size;
}

/// 一个文件解析出的解密表。
class CencInfo {
  CencInfo(this.samples, this.scheme, this.ivSize);

  /// 所有轨道（视频+音频）的 sample，**按文件偏移排序**。
  final List<SampleCrypt> samples;
  final String scheme;
  final int ivSize;

  bool get ok => samples.isNotEmpty && scheme == 'cenc';
}

class CencException implements Exception {
  CencException(this.msg);
  final String msg;
  @override
  String toString() => 'CencException: $msg';
}

/// MP4 box 读取小工具。
class _B {
  _B(this.d);
  final Uint8List d;

  int u8(int p) => d[p];
  int u16(int p) => (d[p] << 8) | d[p + 1];
  int u32(int p) =>
      (d[p] << 24) | (d[p + 1] << 16) | (d[p + 2] << 8) | d[p + 3];
  int u64(int p) => (u32(p) << 32) | u32(p + 4);
  String fourcc(int p) => String.fromCharCodes(d.sublist(p, p + 4));

  /// 遍历 [start, end) 内的 box：回调 (type, payloadStart, payloadSize, boxSize)。
  void boxes(
      int start,
      int end,
      void Function(String type, int payloadStart, int payloadSize, int boxSize)
          cb) {
    var p = start;
    while (p + 8 <= end) {
      var size = u32(p);
      final type = fourcc(p + 4);
      var header = 8;
      if (size == 1) {
        size = u64(p + 8);
        header = 16;
      } else if (size == 0) {
        size = end - p;
      }
      if (size < header || p + size > end) break;
      cb(type, p + header, size - header, size);
      p += size;
    }
  }

  _B view(int start, int end) => _B(Uint8List.sublistView(d, start, end));
}

/// 解析一个 MP4 头（必须包含完整 moov）。
///
/// [buf] 是文件前缀（从 0 开始），[fileSize] 用于校验。
/// 返回 null = 这个文件没有加密（正常 MP4）。
CencInfo? parseCenc(Uint8List buf) {
  final b = _B(buf);
  // 闭包捕获的变量不能走类型提升，所以用哨兵值而不是 int?
  var moovStart = -1;
  var moovEnd = -1;
  b.boxes(0, buf.length, (type, ps, psize, boxSize) {
    if (type == 'moov') {
      moovStart = ps;
      moovEnd = ps + psize;
    }
  });
  if (moovStart < 0) {
    throw CencException('moov not found in prefix (${buf.length}B)');
  }

  final all = <SampleCrypt>[];
  String? scheme;
  var ivSize = 0;

  b.boxes(moovStart, moovEnd, (type, ps, psize, _) {
    if (type != 'trak') return;
    var trakScheme = '';
    var trakIv = 0;
    final ivs = <Uint8List>[];
    final sizes = <int>[];
    final chunks = <int>[];
    final stsc = <List<int>>[];

    void walk(int start, int end) {
      b.boxes(start, end, (t, s2, size2, _) {
        switch (t) {
          // 容器：往下钻（trak→mdia→minf→stbl 少一层就永远拿不到 sample 表）
          case 'mdia':
          case 'minf':
          case 'stbl':
            walk(s2, s2 + size2);
          case 'stsd':
            // version(4) count(4) 然后 entry
            if (size2 >= 16) {
              final entryType = b.fourcc(s2 + 12);
              if (entryType != 'encv' && entryType != 'enca') return;
              final entrySize = b.u32(s2 + 8);
              final entryStart = s2 + 8;
              // 视觉 78B / 音频 28B 的固定头之后才是子 box
              final fixed = entryType == 'encv' ? 78 : 28;
              var p = entryStart + 8 + fixed;
              final entryEnd = entryStart + entrySize;
              while (p + 8 <= entryEnd && p + 8 <= b.d.length) {
                final bsz = b.u32(p);
                final bt = b.fourcc(p + 4);
                if (bsz < 8) break;
                if (bt == 'sinf') {
                  b.boxes(p + 8, p + bsz, (t2, s3, size3, _) {
                    if (t2 == 'schm') {
                      trakScheme = b.fourcc(s3 + 4);
                    } else if (t2 == 'schi') {
                      b.boxes(s3, s3 + size3, (t3, s4, size4, _) {
                        if (t3 == 'tenc') {
                          final n = size4;
                          if (n >= 24) {
                            trakIv = b.u8(s4 + n - 17);
                          }
                        }
                      });
                    }
                  });
                }
                p += bsz;
              }
            }
          case 'stsz':
            final fixed = b.u32(s2 + 4);
            final count = b.u32(s2 + 8);
            sizes.clear();
            if (fixed != 0) {
              for (var i = 0; i < count; i++) {
                sizes.add(fixed);
              }
            } else {
              for (var i = 0; i < count; i++) {
                sizes.add(b.u32(s2 + 12 + i * 4));
              }
            }
          case 'stsc':
            final n = b.u32(s2 + 4);
            stsc.clear();
            for (var i = 0; i < n; i++) {
              final p = s2 + 8 + i * 12;
              stsc.add([b.u32(p), b.u32(p + 4), b.u32(p + 8)]);
            }
          case 'stco':
            final n = b.u32(s2 + 4);
            chunks.clear();
            for (var i = 0; i < n; i++) {
              chunks.add(b.u32(s2 + 8 + i * 4));
            }
          case 'co64':
            final n = b.u32(s2 + 4);
            chunks.clear();
            for (var i = 0; i < n; i++) {
              chunks.add(b.u64(s2 + 8 + i * 8));
            }
          case 'senc':
            final flags = b.u32(s2) & 0xffffff;
            final count = b.u32(s2 + 4);
            var p = s2 + 8;
            // 子样本加密显式拒绝（v1）：senc 内会多出 per-sample 子样本表
            if (flags & 0x2 != 0) {
              throw CencException('subsample encryption not supported (v1)');
            }
            final ivsz = trakIv > 0 ? trakIv : 8;
            ivs.clear();
            for (var i = 0; i < count; i++) {
              if (p + ivsz > s2 + size2) break;
              ivs.add(Uint8List.fromList(b.d.sublist(p, p + ivsz)));
              p += ivsz;
            }
        }
      });
    }

    walk(ps, ps + psize);

    if (trakScheme.isEmpty || trakIv <= 0) return;
    if (ivs.isEmpty || sizes.isEmpty || chunks.isEmpty || stsc.isEmpty) return;
    if (ivs.length < sizes.length) return;

    // 组 sample 偏移：stsc 描述「每 chunk 里几个 sample」的分段
    var sampleIdx = 0;
    final nChunks = chunks.length;
    for (var ci = 0; ci < nChunks && sampleIdx < sizes.length; ci++) {
      final chunkNo = ci + 1; // stsc 的 chunk 号从 1 开始
      var per = 1;
      for (var si = 0; si < stsc.length; si++) {
        final first = stsc[si][0];
        final next = (si + 1 < stsc.length) ? stsc[si + 1][0] : 1 << 30;
        if (chunkNo >= first && chunkNo < next) {
          per = stsc[si][1];
          break;
        }
      }
      var off = chunks[ci];
      for (var k = 0; k < per && sampleIdx < sizes.length; k++) {
        final sz = sizes[sampleIdx];
        all.add(SampleCrypt(off, sz, ivs[sampleIdx]));
        off += sz;
        sampleIdx++;
      }
    }
    if (scheme == null || scheme!.isEmpty) scheme = trakScheme;
    ivSize = ivSize == 0 ? trakIv : ivSize;
  });

  if (all.isEmpty) return null;
  all.sort((x, y) => x.off.compareTo(y.off));
  return CencInfo(all, scheme ?? '?', ivSize);
}

/// AES-128-CTR 解密器（按 cenc 的计数块布局）。
class AesCtr {
  AesCtr(List<int> key) : _aes = AESEngine() {
    _aes.init(true, KeyParameter(Uint8List.fromList(key)));
  }

  final AESEngine _aes;

  /// 解 [src] 里 `[srcOff, srcOff+len)` 这段到 [dst]（从 dstOff 起）。
  ///
  /// [iv8] = per-sample IV；[byteOffsetInSample] = 这段在 sample 内的字节偏移
  /// （决定块号与块内起点）——CTR 可切片的关键就在这里。
  /// 批量密钥流缓冲：一次算 [_ksBatch] 字节，减少循环与分配开销。
  static const int _ksBatch = 4096;
  final Uint8List _ctrBlock = Uint8List(16);
  final Uint8List _ks = Uint8List(_ksBatch);

  void xorRange(Uint8List src, int srcOff, int dstOff, Uint8List dst, int len,
      Uint8List iv8, int byteOffsetInSample) {
    if (len <= 0) return;
    final ctr = _ctrBlock;
    ctr.setRange(0, 8, iv8);
    final cbd = ByteData.view(ctr.buffer);
    var idx = byteOffsetInSample ~/ 16;
    var skip = byteOffsetInSample % 16;
    var done = 0;

    // ① 头部未对齐：先解掉当前块剩下的字节，后面就能按 16 字节整块走
    if (skip != 0) {
      cbd.setUint64(8, idx, Endian.big);
      _aes.processBlock(ctr, 0, _ks, 0);
      final n = (16 - skip) < len ? (16 - skip) : len;
      for (var i = 0; i < n; i++) {
        dst[dstOff + i] = src[srcOff + i] ^ _ks[skip + i];
      }
      done += n;
      idx++;
    }

    // ② 整块批量：一次生成 4KB 密钥流
    const int batchBlocks = _ksBatch ~/ 16;
    while (len - done >= 16) {
      var blocks = (len - done) ~/ 16;
      if (blocks > batchBlocks) blocks = batchBlocks;
      for (var b = 0; b < blocks; b++) {
        cbd.setUint64(8, idx + b, Endian.big);
        _aes.processBlock(ctr, 0, _ks, b * 16);
      }
      final int nBytes = blocks * 16;
      final int sAbs = src.offsetInBytes + srcOff + done;
      final int dAbs = dst.offsetInBytes + dstOff + done;
      // 4 字节对齐时走 Uint32 快路径（约 4~8 倍于逐字节）
      if ((sAbs & 3) == 0 && (dAbs & 3) == 0) {
        final s32 = Uint32List.view(src.buffer, sAbs, nBytes >> 2);
        final d32 = Uint32List.view(dst.buffer, dAbs, nBytes >> 2);
        final k32 = Uint32List.view(_ks.buffer, 0, nBytes >> 2);
        for (var i = 0; i < k32.length; i++) {
          d32[i] = s32[i] ^ k32[i];
        }
      } else {
        for (var i = 0; i < nBytes; i++) {
          dst[dstOff + done + i] = src[srcOff + done + i] ^ _ks[i];
        }
      }
      done += nBytes;
      idx += blocks;
    }

    // ③ 尾部 <16 字节
    if (done < len) {
      cbd.setUint64(8, idx, Endian.big);
      _aes.processBlock(ctr, 0, _ks, 0);
      var i = 0;
      while (done < len) {
        dst[dstOff + done] = src[srcOff + done] ^ _ks[i];
        done++;
        i++;
      }
    }
  }

}
