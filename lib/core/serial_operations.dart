import 'dart:async';

/// Errors reach the caller while later operations can still run. Keep a
/// separate completion for the caller so native callbacks dispatched by a
/// player command can run before the caller continues.
final class SerialOperations {
  Future<void> _tail = Future<void>.value();
  Future<void> get idle => _tail;

  Future<T> run<T>(Future<T> Function() operation) {
    final result = Completer<T>();
    final previous = _tail;
    _tail = () async {
      await previous;
      try {
        result.complete(await operation());
      } on Object catch (error, stackTrace) {
        result.completeError(error, stackTrace);
      }
    }();
    return result.future;
  }
}
