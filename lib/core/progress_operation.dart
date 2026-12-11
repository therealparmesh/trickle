import 'dart:async';

typedef ProgressCallback = void Function(int completed, int total);

/// Callers joining an in-flight operation receive its latest progress and
/// the same result. A completed or failed operation can be started again.
final class ProgressOperation<T> {
  Future<T>? _active;
  final _listeners = <ProgressCallback>[];
  (int, int)? _latest;

  Future<T> run(
    Future<T> Function(ProgressCallback report) start, {
    ProgressCallback? onProgress,
  }) {
    if (onProgress != null) {
      _listeners.add(onProgress);
      if (_latest case (final completed, final total)) {
        onProgress(completed, total);
      }
    }
    final active = _active;
    if (active != null) return active;
    // Publish the future before start can synchronously report progress.
    final result = Completer<T>();
    final future = _active = result.future.whenComplete(() {
      _active = null;
      _latest = null;
      _listeners.clear();
    });
    result.complete(Future.sync(() => start(_report)));
    return future;
  }

  void _report(int completed, int total) {
    _latest = (completed, total);
    for (final listener in _listeners.toList()) {
      listener(completed, total);
    }
  }
}
