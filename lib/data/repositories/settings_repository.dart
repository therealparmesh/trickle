import '../../core/constants.dart';
import '../database/app_database.dart';

final class SettingsRepository {
  SettingsRepository(this._database);

  final AppDatabase _database;

  static const _speedKey = 'playback_speed';
  static const _autoDeleteKey = 'auto_delete';
  static const _refreshKey = 'refresh_interval';
  static const _remoteImagesKey = 'remote_images';
  static const _readerTextScaleKey = 'reader_text_scale';

  Stream<int> watchSpeed() => _watch(_speedKey).map(_parseSpeed);

  int _parseSpeed(String? value) {
    final parsed = int.tryParse(value ?? '');
    return AppConstants.allowedSpeeds.contains(parsed)
        ? parsed!
        : AppConstants.defaultSpeed;
  }

  Future<int> speed() async => _parseSpeed(await _read(_speedKey));

  Future<void> setSpeed(int value) async {
    if (!AppConstants.allowedSpeeds.contains(value)) {
      throw ArgumentError.value(value, 'value', 'Unsupported playback speed');
    }
    await _write(_speedKey, '$value');
  }

  Stream<AutoDeletePolicy> watchAutoDelete() =>
      _watch(_autoDeleteKey).map(_parseAutoDelete).distinct();

  Future<AutoDeletePolicy> autoDelete() async =>
      _parseAutoDelete(await _read(_autoDeleteKey));

  AutoDeletePolicy _parseAutoDelete(String? value) {
    final index = int.tryParse(value ?? '');
    if (index == null || index < 0 || index >= AutoDeletePolicy.values.length) {
      return AutoDeletePolicy.after1Day;
    }
    return AutoDeletePolicy.values[index];
  }

  Future<void> setAutoDelete(AutoDeletePolicy value) {
    return _write(_autoDeleteKey, '${value.index}');
  }

  Stream<RefreshInterval> watchRefreshInterval() =>
      _watch(_refreshKey).map(_parseRefreshInterval);

  Future<void> setRefreshInterval(RefreshInterval value) {
    return _write(_refreshKey, value.name);
  }

  Future<bool> remoteImages() async =>
      _parseBool(await _read(_remoteImagesKey), true);
  Stream<bool> watchRemoteImages() => _watchBool(_remoteImagesKey, true);
  Future<void> setRemoteImages(bool value) =>
      _write(_remoteImagesKey, '$value');

  Stream<int> watchReaderTextScale() =>
      _watch(_readerTextScaleKey).map(_parseReaderTextScale);

  Future<void> setReaderTextScale(int value) async {
    if (value < 80 || value > 150 || value % 10 != 0) {
      throw ArgumentError.value(value, 'value', 'Unsupported reader text size');
    }
    await _write(_readerTextScaleKey, '$value');
  }

  int _parseReaderTextScale(String? value) {
    final parsed = int.tryParse(value ?? '');
    return parsed != null && parsed >= 80 && parsed <= 150 && parsed % 10 == 0
        ? parsed
        : 100;
  }

  RefreshInterval _parseRefreshInterval(String? value) {
    return RefreshInterval.values.firstWhere(
      (interval) => interval.name == value,
      orElse: () => RefreshInterval.every4Hours,
    );
  }

  Future<RefreshInterval> refreshInterval() async =>
      _parseRefreshInterval(await _read(_refreshKey));

  Stream<String?> _watch(String key) {
    return (_database.select(_database.appSettings)
          ..where((row) => row.key.equals(key)))
        .watchSingleOrNull()
        .map((row) => row?.value);
  }

  Stream<bool> _watchBool(String key, bool fallback) {
    return _watch(key).map((value) => _parseBool(value, fallback));
  }

  Future<String?> _read(String key) async {
    final row = await (_database.select(
      _database.appSettings,
    )..where((candidate) => candidate.key.equals(key))).getSingleOrNull();
    return row?.value;
  }

  bool _parseBool(String? value, bool fallback) {
    return switch (value) {
      'true' => true,
      'false' => false,
      _ => fallback,
    };
  }

  Future<void> _write(String key, String value) {
    return _database
        .into(_database.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: key,
            value: value,
            updatedAt: DateTime.now().toUtc(),
          ),
        );
  }
}
