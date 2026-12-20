import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/constants.dart';
import '../../core/feed_identity.dart';
import '../../core/serial_operations.dart';
import '../cache_files.dart';
import '../database/app_database.dart';

typedef ArticleSource = ({
  String id,
  String feedId,
  String url,
  String? credentialRef,
});

ArticleSource articleSource(Article article, Feed feed) => (
  id: article.id,
  feedId: feed.id,
  url: article.canonicalUrl!,
  credentialRef: feed.credentialRef,
);

class ArticleFiles {
  const ArticleFiles({Future<Directory> Function()? cacheDirectory})
    : _cacheDirectory = cacheDirectory;

  static const _folder = 'article_cache';
  static const _maxTempFiles = 200;
  static const _maxTempBytes = 50 * 1024 * 1024;

  final Future<Directory> Function()? _cacheDirectory;

  Future<Directory> _root() async => Directory(
    p.join(
      (await (_cacheDirectory?.call() ?? getTemporaryDirectory())).path,
      _folder,
    ),
  );

  Future<File> _file(String key) async =>
      File(p.join((await _root()).path, '$key.html'));

  Future<String?> read(String key) async {
    final file = await _file(key);
    return await file.exists() ? file.readAsString() : null;
  }

  Future<void> write(String key, Uint8List bytes) async =>
      writeCacheFile(await _file(key), bytes);

  Future<void> remove(String key) async => tryDeleteCacheFile(await _file(key));

  Future<Set<String>> reconcile(Set<String> validKeys) async {
    final kept = await trimCacheDirectory(
      await _root(),
      extension: '.html',
      maxFiles: _maxTempFiles,
      maxBytes: _maxTempBytes,
      validKeys: validKeys,
    );
    return kept.keys.toSet();
  }
}

/// Only saved items need a durable copy. File eviction must never affect bookmarks.
final class ArticleCache {
  ArticleCache(this._db, this._files);

  static const _evictEveryWrites = 32;

  final AppDatabase _db;
  final ArticleFiles _files;
  late final _operations = SerialOperations();
  final _revoked = <String>{};
  int _writesSinceReconcile = 0;

  // Keep URLs and credentials out of file names and SQLite metadata.
  String _key(ArticleSource source) => stableContentId(
    'reader',
    jsonEncode([source.id, source.feedId, source.url, source.credentialRef]),
  );

  // A feed can change while a page loads or while the file is being written.
  Future<bool> isCurrent(ArticleSource source) async {
    final row = await _db
        .customSelect(
          '''
      SELECT 1 FROM articles a JOIN feeds f ON f.id = a.feed_id
      WHERE a.id = ? AND a.feed_id = ? AND a.canonical_url = ?
        AND f.credential_ref IS ? AND (NOT f.is_private OR f.credential_ref IS NOT NULL)
    ''',
          variables: [
            Variable(source.id),
            Variable(source.feedId),
            Variable(source.url),
            Variable<String>(source.credentialRef),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }

  Future<String?> read(ArticleSource source) => _operations.run(() async {
    try {
      final key = _key(source);
      final row = await _db
          .customSelect(
            '''
        SELECT html FROM saved_article_copies WHERE article_id = ? AND cache_key = ?
        UNION ALL SELECT NULL FROM article_cache_files WHERE article_id = ? AND cache_key = ?
        LIMIT 1
      ''',
            variables: [
              Variable(source.id),
              Variable(key),
              Variable(source.id),
              Variable(key),
            ],
          )
          .getSingleOrNull();
      if (row == null || _revoked.contains(key)) return null;
      final html = row.readNullable<String>('html') ?? await _files.read(key);
      return await isCurrent(source) && !_revoked.contains(key) ? html : null;
    } on Object {
      return null;
    }
  });

  Future<void> _write(Future<void> Function() action) =>
      _operations.run(action).catchError((Object _) {
        // Cache failures must not interrupt reading or changing a bookmark.
      });

  Future<void> store(ArticleSource source, String html) => _write(() async {
    final bytes = utf8.encode(html);
    if (bytes.length > AppConstants.discoveryLimitBytes ||
        !await isCurrent(source)) {
      return;
    }
    final key = _key(source);
    var written = false;
    try {
      await _files.write(key, bytes);
      written = true;
    } on Object {
      // Saved articles can still use SQLite when temporary storage fails.
    }
    await _db.transaction(() async {
      if (!await isCurrent(source)) return;
      if (written) {
        await _db.customStatement(
          'INSERT OR REPLACE INTO article_cache_files(article_id, cache_key) VALUES (?, ?)',
          [source.id, key],
        );
      }
      await _db.customStatement(
        '''
        INSERT OR REPLACE INTO saved_article_copies(article_id, cache_key, html)
        SELECT id, ?, ? FROM articles WHERE id = ? AND starred
        ''',
        [key, html, source.id],
      );
    });
    if (written && ++_writesSinceReconcile >= _evictEveryWrites) {
      await _reconcile();
    }
  });

  Future<void> retainSaved(String id) => _write(() async {
    final row = await _db
        .customSelect(
          '''
      SELECT cache_key FROM article_cache_files WHERE article_id = ?
    ''',
          variables: [Variable(id)],
        )
        .getSingleOrNull();
    if (row == null) return;
    final key = row.read<String>('cache_key');
    if (_revoked.contains(key)) return;
    final html = await _files.read(key);
    if (html == null) return;
    await _db.customStatement(
      '''
      INSERT OR IGNORE INTO saved_article_copies(article_id, cache_key, html)
      SELECT a.id, c.cache_key, ? FROM article_cache_files c JOIN articles a ON a.id = c.article_id
      WHERE a.id = ? AND a.starred AND c.cache_key = ?
    ''',
      [html, id, key],
    );
  });

  Future<void> forget(ArticleSource source) {
    final key = _key(source);
    _revoked.add(key);
    return _write(() async {
      try {
        await _discard(key);
      } finally {
        await _files.remove(key);
      }
    });
  }

  Future<void> _discard(String key) async {
    await _db.transaction(() async {
      await _db.customStatement(
        'DELETE FROM saved_article_copies WHERE cache_key = ?',
        [key],
      );
      await _db.customStatement(
        'DELETE FROM article_cache_files WHERE cache_key = ?',
        [key],
      );
    });
    _revoked.remove(key);
  }

  Future<void> reconcile() => _write(_reconcile);

  Future<void> _reconcile() async {
    _writesSinceReconcile = 0;
    for (final key in _revoked.toList()) {
      await _discard(key);
    }
    final rows = await _db
        .customSelect('SELECT cache_key FROM article_cache_files')
        .get();
    final validKeys = rows.map((row) => row.read<String>('cache_key')).toSet();
    final kept = await _files.reconcile(validKeys);
    if (kept.length != validKeys.length) {
      await _db.customStatement(
        'DELETE FROM article_cache_files WHERE cache_key NOT IN (SELECT value FROM json_each(?))',
        [jsonEncode(kept.toList())],
      );
    }
  }
}
