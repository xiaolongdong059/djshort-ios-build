Future<T?> waitForMediaValue<T>(
  Stream<T?> stream, {
  Duration timeout = const Duration(seconds: 12),
}) => stream
    .firstWhere((value) => value != null)
    .timeout(timeout)
    .catchError((Object error) => null);
