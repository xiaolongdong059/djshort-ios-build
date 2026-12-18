class RetainedPlaybackCache<T> {
  RetainedPlaybackCache({required this.capacity});

  final int capacity;
  final Map<String, T> _entries = {};

  Iterable<T> get values => _entries.values;

  bool contains(String url) => _entries.containsKey(url);

  T? take(String url) => _entries.remove(url);

  List<T> put(String url, T entry) {
    final evicted = <T>[];
    final previous = _entries.remove(url);
    if (previous != null && !identical(previous, entry)) evicted.add(previous);
    _entries[url] = entry;
    while (_entries.length > capacity) {
      evicted.add(_entries.remove(_entries.keys.first) as T);
    }
    return evicted;
  }

  List<T> drain() {
    final entries = _entries.values.toList();
    _entries.clear();
    return entries;
  }
}
