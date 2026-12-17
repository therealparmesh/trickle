import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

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
  const ArticleFiles();

  Future<String?> read(String key) async {
    final entry = await DefaultCacheManager().getFileFromCache(key);
    return entry?.file.readAsString();
  }

  Future<void> write(String key, Uint8List bytes) async {
    await DefaultCacheManager().putFile(key, bytes, fileExtension: 'html');
  }

  Future<void> remove(String key) => DefaultCacheManager().removeFile(key);
}

/// Only saved items need a durable copy. File eviction must never affect bookmarks.
final class ArticleCache {
  ArticleCache(this._db, this._files);

  final AppDatabase _db;
  final ArticleFiles _files;
  late Future<void> _pending = Future.value();

  // Keep credentials and publisher URLs out of the file cache's metadata.
  String _key(ArticleSource source) => stableContentId(
    'reader',
    jsonEncode([source.id, source.feedId, source.url, source.credentialRef]),
  );

  // Serialize file replacements with promotion from a list or the reader.
  Future<void> _write(Future<void> Function() action) =>
      _pending = _pending.then((_) => action()).catchError((Object _) {
        // A full disk or an evicted file must not interrupt reading or saving.
      });

  Future<String?> read(ArticleSource source) async {
    await _pending;
    try {
      final key = _key(source);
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
      return row.readNullable<String>('html') ?? await _files.read(key);
    } on Object {
      return null;
    }
  }

  Future<void> store(ArticleSource source, String html) => _write(() async {
    final bytes = utf8.encode(html);
    if (bytes.length > AppConstants.discoveryLimitBytes) return;
    await _retain(source, html);
    await _files.write(_key(source), bytes);
  });

  Future<void> retainSaved(String id) => _write(() async {
    final article = await _db.articleById(id);
    if (article == null || article.canonicalUrl == null || !article.starred) {
      return;
    }
    final uri = Uri.tryParse(article.canonicalUrl!);
    if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) return;
    final feed = await _db.feedById(article.feedId);
    if (feed == null || (feed.isPrivate && feed.credentialRef == null)) return;
    final source = articleSource(article, feed);
    final html = await _files.read(_key(source));
    if (html != null) await _retain(source, html);
  });

  // Recheck both the bookmark and its source at the instant of the write.
  Future<void> _retain(ArticleSource source, String html) =>
      _db.customStatement(
        '''
    INSERT OR REPLACE INTO saved_article_copies(article_id, cache_key, html)
    SELECT articles.id, ?, ? FROM articles JOIN feeds ON feeds.id = articles.feed_id
    WHERE articles.id = ? AND articles.starred AND articles.feed_id = ?
      AND articles.canonical_url = ? AND feeds.credential_ref IS ?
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

  Future<void> forget(ArticleSource source) => _write(() async {
    await _db.customStatement(
      'DELETE FROM saved_article_copies WHERE article_id = ? AND cache_key = ?',
      [source.id, _key(source)],
    );
    await _files.remove(_key(source));
  });
}
