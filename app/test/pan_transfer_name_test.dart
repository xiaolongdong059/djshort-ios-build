import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/pan/pan_transfer_service.dart';
/// P0-3：转存命名（2026-12-04）。
///
/// 沃TV 转存后网盘里是「版本标签 + 原扩展名」（`4K HDR 高码率.mkv`），
/// 不是分享里的原始长文件名。这里只锁三条性质：
///   1. 扩展名保留、大小写归一
///   2. 引流尾巴（方括号里带网址）被砍掉
///   3. 非法字符被替换、超长被截断、空名有兜底
void main() {
  test('常见文件名原样保留', () {
    expect(PanTransferService.targetNameOf('2026.1080p中英字幕.mp4'),
        '2026.1080p中英字幕.mp4');
    expect(PanTransferService.targetNameOf('4K HDR 高码率.mkv'),
        '4K HDR 高码率.mkv');
    expect(PanTransferService.targetNameOf('E24.mp4'), 'E24.mp4');
  });

  test('扩展名归一 + 无扩展名兜底 mp4', () {
    expect(PanTransferService.targetNameOf('正片.MP4'), '正片.mp4');
    expect(PanTransferService.targetNameOf('正片'), '正片.mp4');
  });

  test('引流尾巴被砍', () {
    final n = PanTransferService.targetNameOf(
        '泥面人[更多高清 www.example.com].mp4');
    expect(n.contains('www.example.com'), isFalse);
    expect(n.startsWith('泥面人'), isTrue);
    expect(n.endsWith('.mp4'), isTrue);
  });

  test('非法字符替换 + 截断 + 空名兜底', () {
    expect(PanTransferService.targetNameOf('a/b:c*d?.mp4'), 'a b c d.mp4');
    final long = '${'长' * 200}.mp4';
    final n = PanTransferService.targetNameOf(long);
    expect(n.length, lessThanOrEqualTo(64)); // 60 字干 + '.' + ext
    expect(PanTransferService.targetNameOf('   .mp4'), '视频.mp4');
  });
}
