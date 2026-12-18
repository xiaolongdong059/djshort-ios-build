/// 播放历史条目（本地存储，不上云）
class HistoryItem {
  /// 片 id（后端 gid 编码后的 id，可直接喂给 /api/j/play）
  final int id;
  final String name;
  final String cover;

  /// 第几集（该线路内的下标，0 起）
  final int epIndex;
  final String epTitle;

  /// 播放线路名；为空表示当时用的是默认线路
  final String? source;

  final int positionMs;
  final int durationMs;

  /// 毫秒时间戳，排序用
  final int updatedAt;

  /// **内部字段**（2026-12-08 修「切源瞬间旧会话把进度写进新源桶」）。
  ///
  /// 记录**产生时**所属的播放源（`hg` / `hy` / `cms` / `pan`）。
  /// 只存不显示：不进 UI、不做标签、不参与任何展示逻辑，唯一用途是
  /// [HistoryStore] 写盘时决定这条记录该进哪个桶。
  ///
  /// 老数据没有这个字段 → 读成 null，null 时按原桶归属（内存里的
  /// `_boundSource`）处理，不做迁移脚本。
  final String? src;

  /// 网盘那条分享的分享编号（2026-12-09）——**只存不认人**。
  ///
  /// 网盘的 id 已经改成「按剧名算」（`panDramaId`），分享编号不再参与判等；
  /// 留着它是给「以后从记录直接回跳到那条分享」用。其它三个源不写这个字段
  /// （null）⇒ JSON 里也就不出现，形状与老记录一致（同 [src] 那套）。
  final String? shareId;

  HistoryItem({
    required this.id,
    required this.name,
    this.cover = '',
    required this.epIndex,
    this.epTitle = '',
    this.source,
    required this.positionMs,
    this.durationMs = 0,
    required this.updatedAt,
    this.src,
    this.shareId,
  });

  /// 观看进度 0~1；没拿到总时长时返回 0
  double get progress {
    if (durationMs <= 0) return 0;
    final p = positionMs / durationMs;
    return p.clamp(0.0, 1.0);
  }

  /// ≥95% 视为看完：不显示在「继续观看」，但历史里保留
  bool get finished => progress >= 0.95;

  /// 一部剧只占一条记录（对齐河豚 `playRecords` box 的 `drama_<id>` 键）。
  ///
  /// 真机取证（`artifacts/rrr_hetun/hetun_playrecords.hive`，河豚 7.0.0.2）：
  /// 60 帧 / 13 个唯一键，键形一律 `drama_<dramaId>` —— **不含集数、不含线路**，
  /// 同剧重复写走覆盖（Hive 只追加新帧，旧帧留着但读出来是最后一条）。
  ///
  /// 原键 `'${id}_${source ?? "-"}_$epIndex'` 只要线路号变了就换一条：
  /// 97 条历史里「小城良方 第01集」独占 3 条（`lzm3u8` / `lzm3u8|4K·本站` /
  /// `ffm3u8`），列表里就是三张一模一样的卡片。
  ///
  /// 代价：同剧不再「每集各留一条」，只记最后看的那一集 —— 与河豚一致。
  /// [HistoryStore.find] 的同 id 同 epIndex 判据不受影响：它比的是字段，
  /// 不是键。
  String get key => 'drama_$id';

  /// 跨线路归一用的键：河豚的服务端 id 全局唯一，我们不同源会给出不同 id
  ///（「小城良方」占 1629132 / 850200 / 729881 三个），只能靠片名 + 集数
  /// 兜底认人。片名为空时退回 id，避免把无关片子并到一起。
  String get identityKey => name.isEmpty ? 'id:$id' : 'name:${name.trim()}';

  HistoryItem copyWith({
    String? cover,
    int? positionMs,
    int? durationMs,
    int? updatedAt,
  }) =>
      HistoryItem(
        id: id,
        name: name,
        // 2026-12-06：cover 原来不能 copy，`HistoryStore.save` 补封面时改不了。
        cover: cover ?? this.cover,
        epIndex: epIndex,
        epTitle: epTitle,
        source: source,
        positionMs: positionMs ?? this.positionMs,
        durationMs: durationMs ?? this.durationMs,
        updatedAt: updatedAt ?? this.updatedAt,
        // 盖章必须跟着记录走：补封面 / 换签名都用 copyWith，丢了 src 就丢了归属。
        src: src,
        // 分享编号同理：只存不判等，copyWith 不得丢。
        shareId: shareId,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'cover': cover,
        'epIndex': epIndex,
        'epTitle': epTitle,
        'source': source,
        'positionMs': positionMs,
        'durationMs': durationMs,
        'updatedAt': updatedAt,
        // src 为空（老数据）时不写这个键，旧记录的 JSON 形状保持原样。
        if (src != null) 'src': src,
        // 分享编号非空才写：其它三个源、以及网盘的老记录都不会多出这个键。
        if (shareId != null && shareId!.isNotEmpty) 'shareId': shareId,
      };

  factory HistoryItem.fromJson(Map<String, dynamic> j) => HistoryItem(
        id: (j['id'] as num?)?.toInt() ?? 0,
        name: (j['name'] ?? '').toString(),
        cover: (j['cover'] ?? '').toString(),
        epIndex: (j['epIndex'] as num?)?.toInt() ?? 0,
        epTitle: (j['epTitle'] ?? '').toString(),
        source: (j['source'] == null || j['source'] == '')
            ? null
            : j['source'].toString(),
        positionMs: (j['positionMs'] as num?)?.toInt() ?? 0,
        durationMs: (j['durationMs'] as num?)?.toInt() ?? 0,
        updatedAt: (j['updatedAt'] as num?)?.toInt() ?? 0,
        // 老数据没这个键 → null（交给存储层按原桶归属）。
        src: (j['src'] == null || j['src'] == '')
            ? null
            : j['src'].toString(),
        // 同上：空串归一成 null，JSON 里就不带这个键。
        shareId: (j['shareId'] == null || j['shareId'] == '')
            ? null
            : j['shareId'].toString(),
      );
}
