import 'dart:math';
import 'dart:typed_data';
import '../lib/data/local/cenc.dart';

void main() {
  final rnd = Random(7);
  final key = List<int>.generate(16, (_) => rnd.nextInt(256));
  final iv = Uint8List.fromList(List<int>.generate(8, (_) => rnd.nextInt(256)));
  final plain = Uint8List.fromList(List<int>.generate(100000, (_) => rnd.nextInt(256)));

  // 整段加密（当作密文）
  final cipher = Uint8List(plain.length);
  final c1 = AesCtr(key);
  for (var off = 0; off < plain.length; off += 65536) {
    final n = min(65536, plain.length - off);
    c1.xorRange(plain, off, off, cipher, n, iv, off);
  }

  // 分片解密：各种奇怪的长度/偏移，应当还原出 plain
  final back = Uint8List(cipher.length);
  final c2 = AesCtr(key);
  var off = 0;
  final sizes = [1, 3, 15, 16, 17, 999, 4096, 4097, 65537];
  var k = 0;
  while (off < cipher.length) {
    final n = min(sizes[k % sizes.length], cipher.length - off);
    c2.xorRange(cipher, off, off, back, n, iv, off);
    off += n;
    k++;
  }
  var bad = 0;
  for (var i = 0; i < plain.length; i++) {
    if (back[i] != plain[i]) bad++;
  }
  print('len=${plain.length} mismatches=$bad slices=$k');
}
