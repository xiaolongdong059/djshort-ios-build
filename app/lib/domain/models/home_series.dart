class HomeSeriesItem {
  const HomeSeriesItem({
    required this.id,
    required this.name,
    this.cover = '',
    this.season = '',
    this.remark = '',
    this.tags = const [],
    this.isCurrent = false,
  });

  final int id;
  final String name;
  final String cover;
  final String season;
  final String remark;
  final List<String> tags;
  final bool isCurrent;

  static List<HomeSeriesItem> fromRecommendations(dynamic response) {
    if (response is! List) return const [];
    final seenIds = <int>{};
    final seenNames = <String>{};
    final members = <HomeSeriesItem>[];
    for (final raw in response.whereType<Map>()) {
      final id = int.tryParse('${raw['id']}') ?? 0;
      final name = '${raw['name'] ?? ''}'.trim();
      if (raw['isSeason'] != true ||
          id <= 0 ||
          name.isEmpty ||
          seenIds.contains(id) ||
          seenNames.contains(name)) {
        continue;
      }
      seenIds.add(id);
      seenNames.add(name);
      members.add(
        HomeSeriesItem(
          id: id,
          name: name,
          cover: '${raw['cover'] ?? ''}'.trim(),
          season: '${raw['season'] ?? ''}'.trim(),
          remark: '${raw['remark'] ?? ''}'.trim(),
          tags: (raw['tags'] is List ? raw['tags'] as List : const [])
              .map((tag) => '$tag'.trim())
              .where((tag) => tag.isNotEmpty)
              .toList(),
          isCurrent: raw['isCurrent'] == true,
        ),
      );
    }
    return members.length < 2 ? const [] : members;
  }
}
