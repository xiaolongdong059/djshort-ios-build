Duration feedResumeTarget(Duration saved, Duration duration) {
  if (duration > Duration.zero && saved >= duration - const Duration(seconds: 3)) {
    return Duration.zero;
  }
  return saved;
}

Future<void> startPreparedPlayback({
  required Future<void> Function() play,
  required Future<void> Function(Duration) seek,
  required Duration Function() position,
  required Duration target,
  Duration? preparedAt,
}) async {
  await play();
  if (preparedAt == target) return;
  if ((position() - target).abs() > const Duration(milliseconds: 250)) {
    await seek(target);
  }
}
