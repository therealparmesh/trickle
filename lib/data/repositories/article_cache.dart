import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/constants.dart';
import '../../core/feed_identity.dart';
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
  static int _nonce = 0;

  final Future<Directory> Function()? _cacheDirectory;

  Future<Directory> _root() async => Directory(
    p.join(
      (await (_cacheDirectory?.call() ?? getTemporaryDirectory())).path,
      _folder,
    ),
  );

  Future<File> _file(String scope, String key) async =>
      File(p.join((await _root()).path, scope, '$key.html'));

  Future<String?> read(String scope, String key) async {
    final file = await _file(scope, key);
    return await file.exists() ? file.readAsString() : null;
  }

  Future<void> write(String scope, String key, Uint8List bytes) async {
    final target = await _file(scope, key);
    await target.parent.create(recursive: true);
    final temp = File('${target.path}.tmp.${++_nonce}');
    try {
      await temp.writeAsBytes(bytes, flush: true);
      await temp.rename(target.path);
    } on Object {
      await _tryDelete(temp);
      rethrow;
    }
  }

  Future<void> remove(String scope, String key) async {
    final file = await _file(scope, key);
    if (await file.exists()) await file.delete();
  }

  Future<void> removeScope(String scope) async {
    final directory = Directory(p.join((await _root()).path, scope));
    if (await directory.exists()) await directory.delete(recursive: true);
  }

  Future<void> reconcile(
    Set<String> validScopes, {
    required Future<Set<String>> Function(String scope) validKeysForScope,
  }) async {
    final root = await _root();
    if (!await root.exists()) return;
    final entries = <({File file, DateTime modified, int size})>[];
    await for (final entity in root.list(followLinks: false)) {
      final scope = p.basename(entity.path);
      if (entity is! Directory || !validScopes.contains(scope)) {
        await _tryDelete(entity);
        continue;
      }
      final files = <File>[];
      await for (final child in entity.list(followLinks: false)) {
        if (child is File && child.path.endsWith('.html')) {
          files.add(child);
        } else {
          await _tryDelete(child);
        }
      }
      if (files.isEmpty) {
        await _tryDelete(entity);
        continue;
      }
      final validKeys = await validKeysForScope(scope);
      var remaining = 0;
      for (final file in files) {
        if (!validKeys.contains(p.basenameWithoutExtension(file.path))) {
          await _tryDelete(file);
          continue;
        }
        final stat = await file.stat();
        entries.add((file: file, modified: stat.modified, size: stat.size));
        remaining++;
      }
      if (remaining == 0) await _tryDelete(entity);
    }
    entries.sort((left, right) => right.modified.compareTo(left.modified));
    var totalBytes = 0;
    for (var i = 0; i < entries.length; i++) {
      totalBytes += entries[i].size;
      if (i >= _maxTempFiles || totalBytes > _maxTempBytes) {
        await _tryDelete(entries[i].file);
      }
    }
  }

  Future<void> _tryDelete(FileSystemEntity entity) async {
    try {
      if (await entity.exists()) await entity.delete(recursive: true);
    } on Object {
      // Best-effort orphan cleanup; retried on the next reconciliation.
    }
  }
}

/// Only saved items need a durable copy. File eviction must never affect bookmarks.
final class ArticleCache {
  ArticleCache(this._db, this._files);

  static const _evictEveryWrites = 32;

  final AppDatabase _db;
  final ArticleFiles _files;
  late Future<void> _pending = Future.value();
  int _generation = 0;
  int _writesSinceReconcile = 0;
  final Set<(String, String?)> _failedDeletes = {};

  int get generation => _generation;

  // Keep credentials and publisher URLs out of the file cache's paths.
  String _key(ArticleSource source) => stableContentId(
    'reader',
    jsonEncode([source.id, source.feedId, source.url, source.credentialRef]),
  );

  String _scope(String feedId, String? credentialRef) =>
      stableContentId('reader-scope', jsonEncode([feedId, credentialRef]));

  bool _isBlocked(String scope, String key) =>
      _failedDeletes.contains((scope, null)) ||
      _failedDeletes.contains((scope, key));

  // Serialize file replacements with promotion from a list or the reader.
  Future<void> _write(Future<void> Function() action) =>
      _pending = _pending.then((_) => action()).catchError((Object _) {
        // A full disk or an evicted file must not interrupt reading or saving.
      });

  Future<void> _retryFailedDeletes() async {
    for (final entry in _failedDeletes.toList()) {
      final (scope, key) = entry;
      try {
        if (key == null) {
          await _files.removeScope(scope);
          _failedDeletes.removeWhere((item) => item.$1 == scope);
        } else {
          await _db.customStatement(
            'DELETE FROM saved_article_copies WHERE cache_key = ?',
            [key],
          );
          await _files.remove(scope, key);
          _failedDeletes.remove(entry);
        }
      } on Object {
        // Keep queued for a later write or reconciliation.
      }
    }
  }

  Future<String?> read(ArticleSource source) async {
    await _pending;
    try {
      final generation = _generation;
      final key = _key(source);
      final scope = _scope(source.feedId, source.credentialRef);
      if (_isBlocked(scope, key)) return null;
      final row = await _db
          .customSelect(
            '''
        SELECT copy.html FROM articles a JOIN feeds f ON f.id = a.feed_id
        LEFT JOIN saved_article_copies copy ON copy.article_id = a.id AND copy.cache_key = ?
        WHERE a.id = ? AND a.feed_id = ? AND a.canonical_url = ?
          AND f.credential_ref IS ? AND (NOT f.is_private OR f.credential_ref IS NOT NULL)
      ''',
            variables: [
              Variable(key),
              Variable(source.id),
              Variable(source.feedId),
              Variable(source.url),
              Variable<String>(source.credentialRef),
            ],
          )
          .getSingleOrNull();
      if (row == null) return null;
      final html =
          row.readNullable<String>('html') ?? await _files.read(scope, key);
      if (_generation != generation || _isBlocked(scope, key)) return null;
      return html;
    } on Object {
      return null;
    }
  }

  Future<void> store(ArticleSource source, String html, {int? generation}) {
    final expected = generation ?? _generation;
    return _write(() async {
      await _retryFailedDeletes();
      if (_generation != expected) return;
      final bytes = utf8.encode(html);
      if (bytes.length > AppConstants.discoveryLimitBytes) return;
      final row = await _db
          .customSelect(
            '''
        SELECT a.starred FROM articles a JOIN feeds f ON f.id = a.feed_id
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
      if (row == null || _generation != expected) return;
      final key = _key(source);
      final scope = _scope(source.feedId, source.credentialRef);
      if (row.read<bool>('starred')) await _retain(source, html);
      if (_generation != expected) return;
      await _files.write(scope, key, bytes);
      if (_generation == expected) _failedDeletes.remove((scope, key));
      if (++_writesSinceReconcile >= _evictEveryWrites) await _reconcile();
    });
  }

  Future<void> retainSaved(String id) => _write(() async {
    await _retryFailedDeletes();
    final generation = _generation;
    final article = await _db.articleById(id);
    if (article == null || article.canonicalUrl == null || !article.starred) {
      return;
    }
    final uri = Uri.tryParse(article.canonicalUrl!);
    if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) return;
    final feed = await _db.feedById(article.feedId);
    if (feed == null || (feed.isPrivate && feed.credentialRef == null)) return;
    final source = articleSource(article, feed);
    final scope = _scope(source.feedId, source.credentialRef);
    final key = _key(source);
    if (_isBlocked(scope, key)) return;
    final html = await _files.read(scope, key);
    if (html != null && _generation == generation) await _retain(source, html);
  });

  // Recheck both the bookmark and its source at the instant of the write.
  Future<void> _retain(ArticleSource source, String html) =>
      _db.customStatement(
        '''
    INSERT OR REPLACE INTO saved_article_copies(article_id, cache_key, html)
    SELECT articles.id, ?, ? FROM articles JOIN feeds ON feeds.id = articles.feed_id
    WHERE articles.id = ? AND articles.starred AND articles.feed_id = ?
      AND articles.canonical_url = ? AND feeds.credential_ref IS ?
      AND (NOT feeds.is_private OR feeds.credential_ref IS NOT NULL)
  ''',
        [
          _key(source),
          html,
          source.id,
          source.feedId,
          source.url,
          source.credentialRef,
        ],
      );

  Future<void> forget(ArticleSource source) {
    final key = _key(source);
    final scope = _scope(source.feedId, source.credentialRef);
    _generation++;
    return _write(() async {
      var ok = true;
      try {
        await _db.customStatement(
          'DELETE FROM saved_article_copies WHERE article_id = ? AND cache_key = ?',
          [source.id, key],
        );
      } on Object {
        ok = false;
      }
      try {
        await _files.remove(scope, key);
      } on Object {
        ok = false;
      }
      if (ok) {
        _failedDeletes.remove((scope, key));
      } else {
        _failedDeletes.add((scope, key));
      }
    });
  }

  Future<void> purgeScope(String feedId, String? credentialRef) {
    final scope = _scope(feedId, credentialRef);
    _generation++;
    return _write(() async {
      try {
        await _files.removeScope(scope);
        _failedDeletes.removeWhere((entry) => entry.$1 == scope);
      } on Object {
        _failedDeletes.add((scope, null));
      }
    });
  }

  Future<void> reconcile() => _write(_reconcile);

  Future<void> _reconcile() async {
    _writesSinceReconcile = 0;
    await _retryFailedDeletes();
    final rows = await _db
        .customSelect(
          'SELECT id, credential_ref FROM feeds '
          'WHERE NOT is_private OR credential_ref IS NOT NULL',
        )
        .get();
    final scopes = <String, (String, String?)>{
      for (final row in rows)
        _scope(
          row.read<String>('id'),
          row.readNullable<String>('credential_ref'),
        ): (
          row.read<String>('id'),
          row.readNullable<String>('credential_ref'),
        ),
    };
    await _files.reconcile(
      scopes.keys.toSet(),
      validKeysForScope: (scope) {
        final target = scopes[scope];
        if (target == null) return Future.value(const <String>{});
        return _validKeysForFeed(target.$1, target.$2);
      },
    );
  }

  Future<Set<String>> _validKeysForFeed(
    String feedId,
    String? credentialRef,
  ) async {
    final rows = await _db
        .customSelect(
          '''
      SELECT a.id, a.canonical_url FROM articles a
      JOIN feeds f ON f.id = a.feed_id
      WHERE a.feed_id = ? AND a.canonical_url IS NOT NULL
        AND f.credential_ref IS ? AND (NOT f.is_private OR f.credential_ref IS NOT NULL)
    ''',
          variables: [Variable(feedId), Variable<String>(credentialRef)],
        )
        .get();
    return {
      for (final row in rows)
        _key((
          id: row.read<String>('id'),
          feedId: feedId,
          url: row.read<String>('canonical_url'),
          credentialRef: credentialRef,
        )),
    };
  }
}
