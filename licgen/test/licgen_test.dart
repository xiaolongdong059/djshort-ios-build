import 'package:flutter_test/flutter_test.dart';
import 'package:licgen/main.dart';

void main() {
  test('与 Python / native 生成结果一致（v2）', () {
    // ops/_licv2_ref.py：EYZIRM5GS4 会员版 永久 → EYZI-RMYA-AAIM-D57C
    expect(makeCode('EYZIRM5GS4', 0), 'EYZI-RMYA-AAIM-D57C');
    // 带连字符 / 小写 / 空格的输入也要能识别
    expect(makeCode('eyzi-rmy5-gs4', 0), 'EYZI-RMYA-AAIM-D57C');
    // 免费版 永久
    expect(makeCode('EYZIRM5GS4', 0, edition: kEditionFree), 'EYZI-RMYA-ACII-A3OM');
  });

  test('设备码长度不足要报错', () {
    expect(() => makeCode('ABC', 0), throwsFormatException);
  });

  test('天数编码进码里', () {
    final a = makeCode('EYZIRM5GS4', 0);
    final b = makeCode('EYZIRM5GS4', 365);
    expect(a == b, isFalse);
  });

  test('有效期下拉预设与自定义天数', () {
    // 预选项直接用天数
    expect(resolveDays(0, ''), 0);
    expect(resolveDays(30, ''), 30);
    expect(resolveDays(365, ''), 365);
    // 自定义：读输入框
    expect(resolveDays(kCustomDays, ' 45 '), 45);
    expect(resolveDays(kCustomDays, '0'), 0);
    // 自定义没填 / 超范围要报错
    expect(() => resolveDays(kCustomDays, ''), throwsFormatException);
    expect(() => resolveDays(kCustomDays, '70000'), throwsFormatException);
    // 预设表齐全：永久 + 1月 + 1年 + 自定义
    expect(kDayPresets.any((p) => p.$2 == 0), isTrue);
    expect(kDayPresets.any((p) => p.$2 == 30), isTrue);
    expect(kDayPresets.any((p) => p.$2 == 365), isTrue);
    expect(kDayPresets.last.$2, kCustomDays);
  });

  test('版本下拉：免费版 / 会员版码互不通用', () {
    expect(kEditionPresets.map((p) => p.$2).toSet(),
        <int>{kEditionFree, kEditionVip});
    // 同一设备同一时长，免费版与会员版码不同
    final vip = makeCode('EYZIRM5GS4', 365, edition: kEditionVip);
    final free = makeCode('EYZIRM5GS4', 365, edition: kEditionFree);
    expect(vip, 'EYZI-RMYB-NUQG-IHYH');
    expect(free, 'EYZI-RMYB-NUII-QU76');
    expect(vip == free, isFalse);
  });

  // 2026-12-28：v2 不绑包版本号 —— App 升级新包不用换生成器
  test('v2 码与包版本号无关', () {
    // 同一个设备 + 免费版 + 永久，随时重算都是同一枚
    expect(makeCode('EYZIRM5GS4', 0, edition: kEditionFree),
        makeCode('EYZIRM5GS4', 0, edition: kEditionFree));
    // 旧协议（旧密钥）那枚码在新协议下不再出现
    expect(makeCode('EYZIRM5GS4', 0), isNot('EYZI-RMYA-ACVP-QU44'));
  });
}
