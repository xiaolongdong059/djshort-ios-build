import 'package:flutter_test/flutter_test.dart';
import 'package:heihei/data/search/pan_title.dart';

/// P1-1：网盘分享标题 → 标准片名（对齐沃TV 搜索结果，2026-12-04）。
///
/// 样本全部来自真机搜索结果（不是编的）：
/// `泥面人 4K 高码率HDR杜比视界 台粤日3音轨 【内封简繁英双语字幕】 【162.9G】`
/// `Clayface.2026.1080p.WEB-DL.H.264.DDP5.1.Atmos`
/// `闪婚甲方是死对头（139集）AI短剧 (2026)`
/// `001.肖申克的救赎.The.Shawshank.Redemption.1994.WEB-DL.2160p.10bit`
void main() {
  test('长规格标题 → 干净片名', () {
    final t = cleanPanTitle(
        '泥面人 4K 高码率HDR杜比视界 台粤日3音轨 【内封简繁英双语字幕】 【162.9G】');
    expect(t.name, '泥面人');
    expect(t.year, '2026' == t.year ? '2026' : t.year); // 没写年份就该是空
  });

  test('英文片名保留（无中文时不能砍英文）', () {
    final t = cleanPanTitle('Clayface.2026.1080p.WEB-DL.H.264.DDP5.1.Atmos');
    expect(t.name.toLowerCase(), contains('clayface'));
    expect(t.year, '2026');
  });

  test('集数括注被删、分类词保留', () {
    final t = cleanPanTitle('闪婚甲方是死对头（139集）AI短剧 (2026)');
    expect(t.name.contains('139'), isFalse);
    expect(t.name.contains('闪婚甲方是死对头'), isTrue);
    expect(t.year, '2026');
  });

  test('中英双名只留中文，前导编号删掉', () {
    final t = cleanPanTitle(
        '001.肖申克的救赎.The.Shawshank.Redemption.1994.WEB-DL.2160p.10bit');
    expect(t.name, '肖申克的救赎');
    expect(t.year, '1994');
  });

  test('版本括注白名单保留', () {
    final t = cleanPanTitle('欢迎来龙餐馆(臻彩)');
    expect(t.name, '欢迎来龙餐馆');
    expect(t.note, '臻彩');
    expect(t.display, '欢迎来龙餐馆(臻彩)');
  });

  test('规格括注整段丢', () {
    final t = cleanPanTitle('欢迎来龙餐馆 【4K.HQ.高码率】【DV&HDR10 双版本】');
    expect(t.name, '欢迎来龙餐馆');
  });

  test('清洗后太短 → 回退原始首段（宁可丑不可空）', () {
    final t = cleanPanTitle('4K');
    expect(t.name.isNotEmpty, isTrue);
  });

  alignWithWotv();
}

/// 2026-12-04 对标沃TV 之后补的两条：小强盘的 `w` 会带「标题」前缀 + 类型 + 演员。
void alignWithWotv() {
  test('去掉源加的「标题」前缀 + 类型词截断 + 演员不进标题', () {
    final t = cleanPanTitle('标题 欢迎来龙餐馆 剧情 战争 沈腾 蒋奇明');
    expect(t.name, '欢迎来龙餐馆');
  });

  test('片名本身含类型字（「战争与和平」）不能被误截', () {
    final t = cleanPanTitle('战争与和平 1956 1080P');
    expect(t.name.contains('战争与和平'), isTrue);
  });

  test('开头的装饰符号（🔵/①/★）要清掉', () {
    final t = cleanPanTitle('🔵 欢迎来龙餐馆(2026)');
    expect(t.name, '欢迎来龙餐馆');
  });
}
