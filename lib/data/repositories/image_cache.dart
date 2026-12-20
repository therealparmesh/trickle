import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/constants.dart';
import '../../core/errors.dart';
import '../../core/serial_operations.dart';
import '../cache_files.dart';
import '../network/safe_network_client.dart';

final class SafeImageCache {
  SafeImageCache(
    this._network, {
    Future<Directory> Function()? cacheDirectory,
    DateTime Function()? now,
    int maxFiles = 200,
    int maxBytes = 64 * 1024 * 1024,
  }) : _cacheDirectory = cacheDirectory,
       _now = now ?? DateTime.now,
       _maxFiles = maxFiles,
       _maxBytes = maxBytes;

  static const _maxAge = Duration(days: 30);
  static const _folder = 'image_cache';

  final SafeNetworkClient _network;
  final Future<Directory> Function()? _cacheDirectory;
  final DateTime Function() _now;
  final int _maxFiles;
  final int _maxBytes;
  final Map<String, Future<String?>> _inFlight = {};
  late final _writes = SerialOperations();
  Map<String, int>? _sizes;

  Future<Directory> _root() async {
    final base = await (_cacheDirectory?.call() ?? getTemporaryDirectory());
    return Directory(p.join(base.path, _folder));
  }

  // Hash URL and auth headers so credentials and source URLs stay out of paths.
  String _cacheKey(String url, Map<String, String> headers) {
    final headerEntries =
        [
          for (final entry in headers.entries)
            (key: entry.key.toLowerCase(), value: entry.value),
        ]..sort((left, right) {
          final keyOrder = left.key.compareTo(right.key);
          return keyOrder != 0 ? keyOrder : left.value.compareTo(right.value);
        });
    return sha256
        .convert(
          utf8.encode(
            '$url\n${headerEntries.map((entry) => '${entry.key}:${entry.value}').join('\n')}',
          ),
        )
        .toString();
  }

  /// Returns a cached local file path, refreshing expired entries through
  /// [SafeNetworkClient] and falling back to stale files when offline.
  Future<String?> get(String url, {Map<String, String> headers = const {}}) {
    final key = _cacheKey(url, headers);
    return _inFlight[key] ??= _load(url, headers, key).whenComplete(() {
      final _ = _inFlight.remove(key);
    });
  }

  Future<String?> _load(
    String url,
    Map<String, String> headers,
    String key,
  ) async {
    final target = File(p.join((await _root()).path, '$key.img'));
    String? stalePath;
    try {
      final stat = await target.stat();
      if (stat.type == FileSystemEntityType.file && stat.size > 0) {
        final now = _now();
        if (now.difference(stat.modified) < _maxAge) {
          try {
            await target.setLastAccessed(now);
          } on Object {
            // Best-effort LRU touch; restricted filesystems must not fail reads.
          }
          return target.path;
        }
        stalePath = target.path;
      }
    } on Object {
      // Cache read failures fall through to a controlled fetch.
    }
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    Future<String?> existingStale() async =>
        stalePath != null && await File(stalePath).exists() ? stalePath : null;
    try {
      final document = await _network.get(
        uri,
        headers: headers,
        maxBytes: AppConstants.imageLimitBytes,
        totalTimeout: AppConstants.contentRequestTimeout,
      );
      if (document.bytes.isEmpty) return await existingStale();
      final contentType = document
          .header('content-type')
          ?.split(';')
          .first
          .trim()
          .toLowerCase();
      // Some image CDNs use the generic binary type; decoding still verifies
      // the bytes and the artwork widget handles invalid images.
      if (contentType != null &&
          contentType != 'application/octet-stream' &&
          !contentType.startsWith('image/')) {
        return await existingStale();
      }
      return await _writes.run(() async {
        await writeCacheFile(target, document.bytes, timestamp: _now());
        final sizes = _sizes;
        if (sizes != null) sizes[key] = document.bytes.length;
        if (sizes == null ||
            sizes.length > _maxFiles ||
            sizes.values.fold<int>(0, (a, b) => a + b) > _maxBytes) {
          await _evictNow();
        }
        return await target.exists() ? target.path : null;
      });
    } on Object catch (error) {
      if (error is NetworkException && error.accessDenied) {
        await _writes.run(() async {
          await tryDeleteCacheFile(target);
          _sizes?.remove(key);
        });
        return null;
      }
      final fallback = await existingStale();
      if (fallback != null) return fallback;
      rethrow;
    }
  }

  Future<void> evict() => _writes.run(_evictNow);

  Future<void> _evictNow() async {
    try {
      _sizes = await trimCacheDirectory(
        await _root(),
        extension: '.img',
        maxFiles: _maxFiles,
        maxBytes: _maxBytes,
        unusedSince: _now().subtract(_maxAge),
      );
    } on Object {
      // A failed scan should not break artwork. Retry on the next write.
      _sizes = null;
    }
  }
}
