import 'dart:math';
import 'dart:typed_data';
import '../lib/data/local/cenc.dart';

void main() {
  final rnd = Random(1);
  final key = List<int>.generate(16, (_) => rnd.nextInt(256));
  final iv = Uint8List.fromList(List<int>.generate(8, (_) => rnd.nextInt(256)));
  final n = 8 * 1024 * 1024;
  final src = Uint8List.fromList(List<int>.filled(n, 7));
  final dst = Uint8List(n);
  final ctr = AesCtr(key);
  // 预热
  ctr.xorRange(src, 0, 0, dst, 1 << 20, iv, 0);
  final sw = Stopwatch()..start();
  for (var off = 0; off < n; off += 65536) {
    final len = min(65536, n - off);
    ctr.xorRange(src, off, off, dst, len, iv, off);
  }
  sw.stop();
  final mbps = n / 1048576 / (sw.elapsedMilliseconds / 1000);
  print('AES-CTR ${mbps.toStringAsFixed(1)} MB/s  (${sw.elapsedMilliseconds}ms for 8MB, JIT)');
}
