import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

// Each cache serializes writes and cleanup within its own directory.
Future<void> writeCacheFile(
  File target,
  Uint8List bytes, {
  DateTime? timestamp,
}) async {
  await target.parent.create(recursive: true);
  final temp = File('${target.path}.tmp');
  try {
    await temp.writeAsBytes(bytes, flush: true);
    if (timestamp != null) {
      try {
        await temp.setLastModified(timestamp);
        await temp.setLastAccessed(timestamp);
      } on FileSystemException {
        // Some filesystems restrict timestamp changes.
      }
    }
    await temp.rename(target.path);
  } on Object {
    await tryDeleteCacheFile(temp);
    rethrow;
  }
}

Future<void> tryDeleteCacheFile(FileSystemEntity entity) async {
  try {
    await entity.delete(recursive: true);
  } on FileSystemException {
    // The OS can evict a file first. Retry remaining orphans on the next scan.
  }
}

/// Keep the newest entries within both limits. Images use their last access
/// time for eviction, independently of when they need a network refresh.
Future<Map<String, int>> trimCacheDirectory(
  Directory root, {
  required String extension,
  required int maxFiles,
  required int maxBytes,
  Set<String>? validKeys,
  DateTime? unusedSince,
}) async {
  final kept = <String, int>{};
  if (!await root.exists()) return kept;
  final entries = <({File file, String key, DateTime used, int size})>[];
  await for (final entity in root.list(followLinks: false)) {
    final key = p.basenameWithoutExtension(entity.path);
    if (entity is! File ||
        !entity.path.endsWith(extension) ||
        (validKeys != null && !validKeys.contains(key))) {
      await tryDeleteCacheFile(entity);
      continue;
    }
    final stat = await entity.stat();
    if (stat.type != FileSystemEntityType.file) continue;
    final used = unusedSince != null && stat.accessed.isAfter(stat.modified)
        ? stat.accessed
        : stat.modified;
    if (stat.size <= 0 || (unusedSince != null && !used.isAfter(unusedSince))) {
      await tryDeleteCacheFile(entity);
      continue;
    }
    entries.add((file: entity, key: key, used: used, size: stat.size));
  }
  entries.sort((a, b) => b.used.compareTo(a.used));
  var size = 0;
  for (final entry in entries) {
    size += entry.size;
    if (kept.length >= maxFiles || size > maxBytes) {
      await tryDeleteCacheFile(entry.file);
    } else {
      kept[entry.key] = entry.size;
    }
  }
  return kept;
}
