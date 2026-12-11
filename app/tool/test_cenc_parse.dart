import 'dart:io';
import '../lib/data/local/cenc.dart';

void main() {
  final f = File('D:/tmp/hgtest/ep6_1080.mp4');
  final buf = f.readAsBytesSync();
  final info = parseCenc(buf);
  if (info == null) {
    print('no cenc');
    return;
  }
  print('scheme=${info.scheme} ivSize=${info.ivSize} samples=${info.samples.length}');
  for (final s in info.samples.take(3)) {
    print('  off=${s.off} size=${s.size} iv=${s.iv.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}');
  }
  final last = info.samples.last;
  print('  last off=${last.off} size=${last.size} end=${last.end} fileLen=${buf.length}');
  // 抽样校验：offset 是否落在 mdat 内；size 是否与 stsz 平均一致
  final inside = info.samples.where((s) => s.off >= 158654 && s.end <= buf.length).length;
  print('  inside mdat: $inside/${info.samples.length}');
}
