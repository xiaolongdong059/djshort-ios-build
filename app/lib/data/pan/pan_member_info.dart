/// 会员 / 容量快照（2026-12-05）。「我的」页账号卡用。
class PanMemberInfo {
  const PanMemberInfo({
    required this.type,
    required this.expireAt,
    required this.total,
    required this.used,
  });

  /// `SUPER_VIP` / `VIP` / 空。
  final String type;

  /// 到期时间，毫秒时间戳（可能是 int / String / null）。
  final dynamic expireAt;

  /// 总容量 / 已用容量（字节）。
  final num total;
  final num used;

  bool get hasSpace => total > 0;

  String get usedText => _gb(used);
  String get totalText => _gb(total);
  String get freeText => _gb((total - used).clamp(0, total));

  /// 0~1
  double get ratio => total <= 0 ? 0 : (used / total).clamp(0.0, 1.0);

  /// `2026-12-22 00:00`；拿不到给空串。
  String get expireText {
    final v = expireAt;
    if (v == null) return '';
    int? ms;
    if (v is num) ms = v.toInt();
    if (v is String) ms = int.tryParse(v);
    if (ms == null || ms <= 0) return '';
    // 夸克给的是毫秒；万一是秒就补三位
    if (ms < 100000000000) ms *= 1000;
    final d = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} '
        '${two(d.hour)}:${two(d.minute)}';
  }

  static String _gb(num bytes) {
    if (bytes <= 0) return '--';
    const tb = 1024 * 1024 * 1024 * 1024;
    const gb = 1024 * 1024 * 1024;
    if (bytes >= tb) return '${(bytes / tb).toStringAsFixed(1)} TB';
    return '${(bytes / gb).toStringAsFixed(1)} GB';
  }
}
