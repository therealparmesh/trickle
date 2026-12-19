import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show Uint8List;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/constants.dart';
import '../network/safe_network_client.dart';

final class SafeImageCache {
  SafeImageCache(
    this._network, {
    Future<Directory> Function()? cacheDirectory,
    DateTime Function()? now,
    int maxFiles = defaultMaxFiles,
    int maxBytes = defaultMaxBytes,
    Duration maxAge = defaultMaxAge,
  }) : _cacheDirectory = cacheDirectory,
       _now = now ?? DateTime.now,
       _maxFiles = maxFiles,
       _maxBytes = maxBytes,
       _maxAge = maxAge;

  static const defaultMaxFiles = 200;
  static const defaultMaxBytes = 64 * 1024 * 1024;
  static const defaultMaxAge = Duration(days: 30);
  static const _folder = 'image_cache';
  static int _nonce = 0;

  final SafeNetworkClient _network;
  final Future<Directory> Function()? _cacheDirectory;
  final DateTime Function() _now;
  final int _maxFiles;
  final int _maxBytes;
  final Duration _maxAge;
  final Map<String, Future<String?>> _inFlight = {};
  final Set<String> _activeTemps = {};
  Future<void> _eviction = Future<void>.value();
  int? _cachedFiles;
  int? _cachedBytes;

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
      await _write(target, document.bytes);
      return target.path;
    } on Object {
      final fallback = await existingStale();
      if (fallback != null) return fallback;
      rethrow;
    }
  }

  Future<void> _write(File target, Uint8List bytes) async {
    final existed = await target.exists();
    await target.parent.create(recursive: true);
    final temp = File('${target.path}.tmp.${++_nonce}');
    _activeTemps.add(temp.path);
    try {
      await temp.writeAsBytes(bytes, flush: true);
      final now = _now();
      try {
        await temp.setLastModified(now);
        await temp.setLastAccessed(now);
      } on Object {
        // Ignore timestamp errors on restricted filesystems.
      }
      await temp.rename(target.path);
    } on Object {
      try {
        if (await temp.exists()) await temp.delete();
      } on Object {
        // Ignore secondary cleanup failure for a failed temp write.
      }
      rethrow;
    } finally {
      _activeTemps.remove(temp.path);
    }
    if (_cachedFiles != null && _cachedBytes != null) {
      if (!existed) _cachedFiles = _cachedFiles! + 1;
      _cachedBytes = _cachedBytes! + bytes.length;
    }
    if (_cachedFiles == null ||
        _cachedBytes == null ||
        _cachedFiles! > _maxFiles ||
        _cachedBytes! > _maxBytes) {
      await evict();
    }
  }

  Future<void> evict() =>
      _eviction = _eviction.then((_) => _evictNow()).catchError((Object _) {});

  Future<void> _evictNow() async {
    final root = await _root();
    if (!await root.exists()) {
      _cachedFiles = 0;
      _cachedBytes = 0;
      return;
    }
    final now = _now();
    final entries = <({File file, DateTime lastUsed, int size})>[];
    await for (final entity in root.list(followLinks: false)) {
      if (_activeTemps.contains(entity.path)) continue;
      if (entity is! File || !entity.path.endsWith('.img')) {
        await _tryDelete(entity);
        continue;
      }
      final stat = await entity.stat();
      final lastUsed = stat.accessed.isAfter(stat.modified)
          ? stat.accessed
          : stat.modified;
      if (stat.size <= 0 || now.difference(lastUsed) >= _maxAge) {
        await _tryDelete(entity);
        continue;
      }
      entries.add((file: entity, lastUsed: lastUsed, size: stat.size));
    }
    entries.sort((left, right) => right.lastUsed.compareTo(left.lastUsed));
    var keptFiles = 0;
    var keptBytes = 0;
    var evicting = false;
    for (final entry in entries) {
      if (evicting ||
          keptFiles >= _maxFiles ||
          keptBytes + entry.size > _maxBytes) {
        evicting = true;
        await _tryDelete(entry.file);
        continue;
      }
      keptFiles++;
      keptBytes += entry.size;
    }
    _cachedFiles = keptFiles;
    _cachedBytes = keptBytes;
  }

  Future<void> _tryDelete(FileSystemEntity entity) async {
    try {
      if (await entity.exists()) await entity.delete(recursive: true);
    } on Object {
      // Best-effort eviction; retried on the next eviction pass.
    }
  }
}
