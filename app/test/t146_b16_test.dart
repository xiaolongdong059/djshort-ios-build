// T146 · B16：在线专属剧不在内置 catalog 时，/api/j/play 仍应给出 hg:// 伪协议地址。
import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/local/local_source.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('hgPlayUrlOnlineOnly: 0-based ep → 1-based url', () {
    final r0 = LocalSource.hgPlayUrlOnlineOnly('7694610112064801854', 0);
    expect(r0['url'], 'hg://7694610112064801854/1');
    expect(r0['ep'], 1);
    expect(r0['source'], 'hongguo');
    final r3 = LocalSource.hgPlayUrlOnlineOnly('7694610112064801854', 3);
    expect(r3['url'], 'hg://7694610112064801854/3');
    expect(r3['ep'], 3);
    expect(LocalSource.hgPlayUrlOnlineOnly('not-a-sid', 0)['url'], '');
  });

  test('intercept /api/j/play: 在线专属剧不再返回空 url', () async {
    await LocalSource.warmup();
    final r = await LocalSource.intercept(
      '/api/j/play',
      <String, String>{'id': '7655691255661202457', 'ep': '0'},
    );
    expect(r, isA<Map>());
    expect((r as Map)['url'], 'hg://7655691255661202457/1');
    expect(r['ep'], 1);
  });

  test('intercept /api/j/play: catalog 内剧保持原行为', () async {
    await LocalSource.warmup();
    final r = await LocalSource.intercept(
      '/api/j/play',
      <String, String>{'id': '7671106504174357529', 'ep': '0'},
    );
    expect((r as Map)['url'], 'hg://7671106504174357529/1');
  });
}
