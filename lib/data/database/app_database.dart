import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/extensions/native.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/constants.dart';
import '../../core/content_filters.dart';
import '../../core/feed_identity.dart';
import '../../core/formatters.dart';
import '../parsing/transcript_document.dart';

part 'app_database.g.dart';

final class SearchIndexEntry {
  const SearchIndexEntry({
    required this.entityId,
    required this.kind,
    required this.title,
    required this.body,
    required this.feedTitle,
  });

  final String entityId;
  final String kind;
  final String title;
  final String body;
  final String feedTitle;
}

extension FeedRevisions on Feed {
  // Drift stores whole seconds. Advance at least one tick so a request for
  // the previous source cannot overwrite an edit made in the same second.
  DateTime nextFeedRevision(DateTime now) {
    final next = updatedAt.add(const Duration(seconds: 1));
    return now.isAfter(next) ? now : next;
  }

  // Distinguish a subscription from a reused ID without storing its address.
  String get subscriptionKey => stableContentId(
    'subscription',
    '$protocol|$kind|${createdAt.millisecondsSinceEpoch ~/ 1000}|$id',
  );

  int get preferenceRevision =>
      preferencesUpdatedMs ?? updatedAt.millisecondsSinceEpoch;
  static int forSubscription(Feed? existing, DateTime now, String? category) {
    if (existing == null) return now.millisecondsSinceEpoch;
    if (!existing.subscribed ||
        (category != null && existing.category != category)) {
      return existing.nextPreferenceRevision(now);
    }
    return existing.preferenceRevision;
  }

  int nextPreferenceRevision(DateTime now) =>
      _nextRevision(preferenceRevision, now);
  int nextAddressRevision(DateTime now) =>
      _nextRevision(addressUpdatedMs ?? 0, now);

  static int _nextRevision(int previous, DateTime now) {
    final stamp = now.millisecondsSinceEpoch;
    return stamp > previous ? stamp : previous + 1;
  }
}

class Feeds extends Table {
  TextColumn get id => text()();
  TextColumn get title => text()();
  TextColumn get description => text().nullable()();
  TextColumn get feedUrl => text()();
  TextColumn get siteUrl => text().nullable()();
  TextColumn get imageUrl => text().nullable()();
  TextColumn get author => text().nullable()();
  TextColumn get category => text().nullable()();
  IntColumn get kind => integer().withDefault(const Constant(1))();
  IntColumn get protocol => integer().withDefault(const Constant(0))();
  BoolColumn get subscribed => boolean().withDefault(const Constant(true))();
  BoolColumn get isPrivate => boolean().withDefault(const Constant(false))();
  TextColumn get credentialRef => text().nullable()();
  TextColumn get etag => text().nullable()();
  TextColumn get lastModified => text().nullable()();
  DateTimeColumn get lastRefresh => dateTime().nullable()();
  TextColumn get refreshError => text().nullable()();
  BoolColumn get autoDownload => boolean().withDefault(const Constant(false))();
  IntColumn get autoDownloadLimit => integer().withDefault(const Constant(3))();
  BoolColumn get notifications =>
      boolean().withDefault(const Constant(false))();
  IntColumn get introSkipMs => integer().withDefault(const Constant(0))();
  IntColumn get outroSkipMs => integer().withDefault(const Constant(0))();
  // User choices have their own clock. A refresh also advances updatedAt.
  IntColumn get preferencesUpdatedMs => integer().nullable()();
  IntColumn get addressUpdatedMs => integer().nullable()();
  BoolColumn get autoQueue => boolean().withDefault(const Constant(false))();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => {id};

  @override
  List<Set<Column<Object>>> get uniqueKeys => [
    {feedUrl},
  ];
}

// Local backup matches become removal records when the last item is deleted.
class SubscriptionLinks extends Table {
  TextColumn get sourceKey => text()();
  TextColumn get feedId => text().nullable()();
  IntColumn get removedMs => integer().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {sourceKey};
}

class Episodes extends Table {
  TextColumn get id => text()();
  TextColumn get refreshId => text().nullable()();
  TextColumn get feedId =>
      text().references(Feeds, #id, onDelete: KeyAction.cascade)();
  TextColumn get guid => text().nullable()();
  TextColumn get title => text()();
  TextColumn get description => text().nullable()();
  TextColumn get enclosureUrl => text()();
  TextColumn get webpageUrl => text().nullable()();
  TextColumn get mimeType => text().nullable()();
  TextColumn get imageUrl => text().nullable()();
  TextColumn get chaptersUrl => text().nullable()();
  DateTimeColumn get publishedAt => dateTime().nullable()();
  DateTimeColumn get discoveredAt => dateTime()();
  IntColumn get durationMs => integer().nullable()();
  IntColumn get fileSize => integer().nullable()();
  BoolColumn get explicit => boolean().withDefault(const Constant(false))();
  BoolColumn get played => boolean().withDefault(const Constant(false))();
  BoolColumn get starred => boolean().withDefault(const Constant(false))();
  BoolColumn get automationApplied =>
      boolean().withDefault(const Constant(false))();
  BoolColumn get queueAutomationApplied =>
      boolean().withDefault(const Constant(false))();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

class Articles extends Table {
  TextColumn get id => text()();
  TextColumn get refreshId => text().nullable()();
  TextColumn get feedId =>
      text().references(Feeds, #id, onDelete: KeyAction.cascade)();
  TextColumn get guid => text().nullable()();
  TextColumn get title => text()();
  TextColumn get author => text().nullable()();
  TextColumn get summary => text().nullable()();
  TextColumn get contentHtml => text().nullable()();
  TextColumn get canonicalUrl => text().nullable()();
  TextColumn get imageUrl => text().nullable()();
  IntColumn get contentFormat => integer().withDefault(const Constant(0))();
  TextColumn get contentWarning => text().nullable()();
  TextColumn get sourceEventId => text().nullable()();
  TextColumn get sourceAddress => text().nullable()();
  IntColumn get mediaKind => integer().withDefault(const Constant(0))();
  DateTimeColumn get publishedAt => dateTime().nullable()();
  DateTimeColumn get discoveredAt => dateTime()();
  DateTimeColumn get readAt => dateTime().nullable()();
  BoolColumn get starred => boolean().withDefault(const Constant(false))();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

class NostrProfiles extends Table {
  TextColumn get feedId =>
      text().references(Feeds, #id, onDelete: KeyAction.cascade)();
  TextColumn get publicKey => text().unique()();

  @override
  Set<Column<Object>> get primaryKey => {feedId};
}

class NostrRelays extends Table {
  TextColumn get feedId =>
      text().references(Feeds, #id, onDelete: KeyAction.cascade)();
  TextColumn get url => text()();

  @override
  Set<Column<Object>> get primaryKey => {feedId, url};
}

class NostrDeletions extends Table {
  TextColumn get feedId =>
      text().references(Feeds, #id, onDelete: KeyAction.cascade)();
  TextColumn get target => text()();
  DateTimeColumn get deletedAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => {feedId, target};
}

class ArticleAttachments extends Table {
  TextColumn get id => text()();
  TextColumn get articleId =>
      text().references(Articles, #id, onDelete: KeyAction.cascade)();
  IntColumn get position => integer()();
  TextColumn get url => text()();
  TextColumn get mimeType => text().nullable()();
  TextColumn get previewUrl => text().nullable()();
  TextColumn get alt => text().nullable()();
  IntColumn get width => integer().nullable()();
  IntColumn get height => integer().nullable()();
  IntColumn get durationMs => integer().nullable()();
  TextColumn get fallbackUrls => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {id};

  @override
  List<Set<Column<Object>>> get uniqueKeys => [
    {articleId, position},
  ];
}

class PlaybackProgresses extends Table {
  TextColumn get episodeId =>
      text().references(Episodes, #id, onDelete: KeyAction.cascade)();
  IntColumn get positionMs => integer().withDefault(const Constant(0))();
  IntColumn get durationMs => integer().nullable()();
  BoolColumn get completed => boolean().withDefault(const Constant(false))();
  DateTimeColumn get completedAt => dateTime().nullable()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => {episodeId};
}

class QueueEntries extends Table {
  TextColumn get id => text()();
  TextColumn get episodeId =>
      text().unique().references(Episodes, #id, onDelete: KeyAction.cascade)();
  IntColumn get sortKey => integer()();
  DateTimeColumn get addedAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

class PendingQueueAdds extends Table {
  TextColumn get episodeId =>
      text().references(Episodes, #id, onDelete: KeyAction.cascade)();
  IntColumn get sortKey => integer()();
  DateTimeColumn get addedAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => {episodeId};
}

class MediaDownloads extends Table {
  TextColumn get episodeId =>
      text().references(Episodes, #id, onDelete: KeyAction.cascade)();
  TextColumn get taskId => text().unique()();
  IntColumn get status => integer().withDefault(const Constant(0))();
  TextColumn get filePath => text().nullable()();
  IntColumn get bytesDownloaded => integer().withDefault(const Constant(0))();
  IntColumn get totalBytes => integer().nullable()();
  BoolColumn get automatic => boolean().withDefault(const Constant(false))();
  BoolColumn get keep => boolean().withDefault(const Constant(false))();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => {episodeId};
}

class Chapters extends Table {
  TextColumn get id => text()();
  TextColumn get episodeId =>
      text().references(Episodes, #id, onDelete: KeyAction.cascade)();
  IntColumn get startMs => integer()();
  TextColumn get title => text()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

class Transcripts extends Table {
  TextColumn get language => text().nullable()();
  TextColumn get id => text()();
  TextColumn get episodeId =>
      text().references(Episodes, #id, onDelete: KeyAction.cascade)();
  TextColumn get url => text()();
  TextColumn get mimeType => text().nullable()();
  TextColumn get content => text().nullable()();
  DateTimeColumn get fetchedAt => dateTime().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

class Bookmarks extends Table {
  TextColumn get id => text()();
  TextColumn get episodeId =>
      text().references(Episodes, #id, onDelete: KeyAction.cascade)();
  IntColumn get positionMs => integer()();
  TextColumn get note => text().nullable()();
  DateTimeColumn get createdAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

class AppSettings extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => {key};
}

class SearchCaches extends Table {
  TextColumn get key => text()();
  TextColumn get payload => text()();
  DateTimeColumn get expiresAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => {key};
}

@DriftDatabase(
  tables: [
    Feeds,
    SubscriptionLinks,
    Episodes,
    Articles,
    NostrProfiles,
    NostrRelays,
    NostrDeletions,
    ArticleAttachments,
    PlaybackProgresses,
    QueueEntries,
    PendingQueueAdds,
    MediaDownloads,
    Chapters,
    Transcripts,
    Bookmarks,
    AppSettings,
    SearchCaches,
  ],
)
class AppDatabase extends _$AppDatabase {
  /// Keep bound parameters below SQLite's limit, including queries that
  /// match IDs against both the original and canonical columns.
  static Iterable<List<String>> idBatches(List<String> ids) sync* {
    const size = 400;
    for (var start = 0; start < ids.length; start += size) {
      yield ids.sublist(start, (start + size).clamp(0, ids.length));
    }
  }

  AppDatabase() : super(_openConnection());

  AppDatabase.forTesting(super.executor);

  void notifyExternalChanges() {
    notifyUpdates({for (final table in allTables) TableUpdate.onTable(table)});
  }

  Future<void> removeOrphanNostrAudio(String feedId) async {
    final orphan =
        episodes.feedId.equals(feedId) &
        episodes.guid.like('nostr-media:%') &
        existsQuery(
          selectOnly(articleAttachments)
            ..addColumns([articleAttachments.id])
            ..where(articleAttachments.id.equalsExp(episodes.id)),
        ).not() &
        episodeHasLibraryState(episodes).not();
    final ids =
        await (selectOnly(episodes)
              ..addColumns([episodes.id])
              ..where(orphan))
            .map((row) => row.read(episodes.id)!)
            .get();
    if (ids.isEmpty) return;
    await deleteSearchDocuments('episode', ids);
    await (delete(episodes)..where((_) => orphan)).go();
  }

  Future<void> deleteSearchDocuments(String kind, List<String> ids) =>
      customStatement(
        'DELETE FROM search_documents WHERE kind = ? '
        'AND entity_id IN (SELECT CAST(value AS TEXT) FROM json_each(?))',
        [kind, jsonEncode(ids)],
      );

  @override
  int get schemaVersion => 16;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (migrator) async {
      await migrator.createAll();
      await _createIndexes();
      await _createRefreshIdentityIndexes();
      await _createSearchIndex();
    },
    onUpgrade: (migrator, from, to) async {
      if (from < 1 || from >= schemaVersion || to != schemaVersion) {
        throw StateError('Unsupported database migration from $from to $to.');
      }
      if (from == 15) return;
      if (from >= 7) {
        final articleColumns = (await customSelect(
          'PRAGMA table_info(articles)',
        ).get()).map((row) => row.read<String>('name')).toSet();
        if (articleColumns.contains('reader_html')) {
          await _restoreFeedSearchBodies();
          await customStatement('ALTER TABLE articles DROP COLUMN reader_html');
        }
        if (articleColumns.contains('reader_fetched_at')) {
          await customStatement(
            'ALTER TABLE articles DROP COLUMN reader_fetched_at',
          );
        }
      }
      await customStatement(
        "DELETE FROM app_settings WHERE key = 'reader_text_scale'",
      );
      if (from >= 14) return;
      await migrator.createTable(subscriptionLinks);
      if (from >= 13) return;
      await migrator.addColumn(feeds, feeds.addressUpdatedMs);
      if (from >= 12) return;
      if (from < 3) {
        await customStatement('DROP INDEX IF EXISTS idx_articles_unread');
        await customStatement('DROP INDEX IF EXISTS idx_episodes_automation');
        await customStatement('DROP INDEX IF EXISTS idx_feeds_last_refresh');
        await migrator.addColumn(feeds, feeds.protocol);
        await migrator.addColumn(feeds, feeds.subscribed);
        await migrator.addColumn(articles, articles.contentFormat);
        await migrator.addColumn(articles, articles.contentWarning);
        await migrator.addColumn(articles, articles.sourceEventId);
        await migrator.addColumn(articles, articles.sourceAddress);
        await migrator.addColumn(articles, articles.mediaKind);
        await migrator.createTable(nostrProfiles);
        await migrator.createTable(nostrRelays);
        await migrator.createTable(articleAttachments);
      }
      if (from < 4) await migrator.addColumn(feeds, feeds.category);
      if (from < 5) await migrator.createTable(pendingQueueAdds);
      if (from < 6) {
        await _createSearchDocuments();
        await customStatement(
          'INSERT OR IGNORE INTO search_documents '
          '(entity_id, kind, title, body, feed_title) '
          'SELECT entity_id, kind, title, body, feed_title FROM search_index',
        );
        await customStatement('DROP TABLE search_index');
        await _createSearchIndex();
        await customStatement(
          "INSERT INTO search_index(search_index) VALUES ('rebuild')",
        );
        await _repairLegacyMixedFeeds();
        for (final name in const [
          'idx_episodes_feed_date',
          'idx_episodes_global_date',
          'idx_articles_feed_date',
          'idx_articles_global_date',
          'idx_articles_unread_date',
          'idx_episodes_starred',
          'idx_articles_starred',
        ]) {
          await customStatement('DROP INDEX IF EXISTS $name');
        }
        await _createIndexes();
      }
      if (from < 8) {
        await transaction(() async {
          await migrator.addColumn(episodes, episodes.queueAutomationApplied);
          // A download could still be pending after the older app queued it.
          await customStatement(
            'UPDATE episodes SET queue_automation_applied = 1 '
            'WHERE automation_applied = 0 AND (id IN '
            '(SELECT episode_id FROM queue_entries) OR id IN '
            '(SELECT episode_id FROM pending_queue_adds))',
          );
        });
      }
      if (from < 9) {
        await transaction(() async {
          await migrator.addColumn(episodes, episodes.refreshId);
          await migrator.addColumn(articles, articles.refreshId);
          await _createRefreshIdentityIndexes();
        });
      }
      if (from < 10) await migrator.createTable(nostrDeletions);
      await transaction(() async {
        await migrator.addColumn(feeds, feeds.preferencesUpdatedMs);
        await migrator.addColumn(mediaDownloads, mediaDownloads.automatic);
        await migrator.addColumn(transcripts, transcripts.language);
        await customStatement(
          'UPDATE feeds SET preferences_updated_ms = updated_at * 1000',
        );
      });
      if (from >= 11) return;
      await migrator.addColumn(episodes, episodes.webpageUrl);
      await reindexCachedTranscripts();
      await customStatement(
        'UPDATE feeds SET etag = NULL, last_modified = NULL '
        'WHERE kind = ? AND is_private = 0 AND protocol = ?',
        [FeedKind.podcast.index, FeedProtocol.syndication.index],
      );
    },
    beforeOpen: (details) async {
      await customStatement('PRAGMA foreign_keys = ON');
      if (details.wasCreated || details.hadUpgrade) await _createSavedCopies();
      await customStatement(
        'PRAGMA busy_timeout = '
        '${AppConstants.databaseLockTimeout.inMilliseconds}',
      );
    },
  );

  // Keep large page bodies out of article queries, search and ZIP exports.
  Future<void> _createSavedCopies() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS saved_article_copies (
        article_id TEXT PRIMARY KEY REFERENCES articles(id) ON DELETE CASCADE,
        cache_key TEXT NOT NULL,
        html TEXT NOT NULL
      )
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS discard_article_copy
      AFTER UPDATE OF starred, canonical_url, feed_id ON articles
      WHEN (OLD.starred AND NOT NEW.starred) OR OLD.canonical_url IS NOT NEW.canonical_url
        OR OLD.feed_id != NEW.feed_id
      BEGIN DELETE FROM saved_article_copies WHERE article_id = OLD.id; END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS discard_feed_copies
      AFTER UPDATE OF credential_ref, is_private ON feeds
      WHEN OLD.credential_ref IS NOT NEW.credential_ref OR OLD.is_private != NEW.is_private
      BEGIN
        DELETE FROM saved_article_copies WHERE article_id IN
          (SELECT id FROM articles WHERE feed_id = OLD.id);
      END
    ''');
  }

  // Older readers also copied the extracted page into the search index.
  // Restore only those articles, keeping large libraries out of memory.
  Future<void> _restoreFeedSearchBodies() async {
    var after = 0;
    while (true) {
      final rows = await customSelect(
        'SELECT rowid, id, author, coalesce(content_html, summary) AS content '
        'FROM articles WHERE reader_html IS NOT NULL AND rowid > ? '
        'ORDER BY rowid LIMIT 100',
        variables: [Variable(after)],
      ).get();
      if (rows.isEmpty) return;
      await batch((batch) {
        for (final row in rows) {
          final author = row.readNullable<String>('author') ?? '';
          final body = plainText(row.readNullable<String>('content'));
          batch.customStatement(
            "UPDATE search_documents SET body = ? WHERE kind = 'article' AND entity_id = ?",
            ['$author $body', row.read<String>('id')],
          );
        }
      });
      after = rows.last.read<int>('rowid');
    }
  }

  Future<void> _createRefreshIdentityIndexes() async {
    for (final name in [episodes.actualTableName, articles.actualTableName]) {
      await customStatement(
        'CREATE UNIQUE INDEX idx_${name}_refresh_id '
        'ON $name(refresh_id) WHERE refresh_id IS NOT NULL',
      );
    }
  }

  Future<void> _repairLegacyMixedFeeds() async {
    // Version 1 stored mixed feeds as kind 2 and surfaced them in both
    // libraries. Preserve their playable side, remove the accidental article
    // copies, and normalize the subscription to one library.
    await customStatement(
      "DELETE FROM search_documents WHERE kind = 'article' AND entity_id IN ("
      'SELECT articles.id FROM articles INNER JOIN feeds '
      'ON feeds.id = articles.feed_id WHERE feeds.kind = 2 '
      'AND EXISTS (SELECT 1 FROM episodes WHERE episodes.feed_id = feeds.id))',
    );
    await customStatement(
      'DELETE FROM articles WHERE feed_id IN ('
      'SELECT feeds.id FROM feeds WHERE feeds.kind = 2 '
      'AND EXISTS (SELECT 1 FROM episodes WHERE episodes.feed_id = feeds.id))',
    );
    await customStatement(
      'UPDATE feeds SET kind = 0 WHERE kind = 2 '
      'AND EXISTS (SELECT 1 FROM episodes WHERE episodes.feed_id = feeds.id)',
    );
    await customStatement('UPDATE feeds SET kind = 1 WHERE kind = 2');
  }

  Future<void> _createIndexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_feeds_last_refresh '
      'ON feeds(subscribed, last_refresh)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_feeds_protocol '
      'ON feeds(subscribed, protocol, kind)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_episodes_feed_date '
      'ON episodes(feed_id, published_at DESC, discovered_at DESC, id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_episodes_global_date '
      'ON episodes(published_at DESC, discovered_at DESC, id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_articles_feed_date '
      'ON articles(feed_id, published_at DESC, discovered_at DESC, id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_articles_global_date '
      'ON articles(published_at DESC, discovered_at DESC, id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_articles_unread_date '
      'ON articles(read_at, published_at DESC, discovered_at DESC, id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_episodes_starred '
      'ON episodes(starred, published_at DESC, discovered_at DESC, id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_articles_starred '
      'ON articles(starred, published_at DESC, discovered_at DESC, id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_article_attachments '
      'ON article_attachments(article_id, position)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_articles_source_event '
      'ON articles(source_event_id) WHERE source_event_id IS NOT NULL',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_articles_unread_feed '
      'ON articles(read_at, feed_id) WHERE read_at IS NULL',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_nostr_relays_feed '
      'ON nostr_relays(feed_id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_episodes_pending_automation '
      'ON episodes(feed_id, published_at DESC, discovered_at DESC) '
      'WHERE automation_applied = 0',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_downloads_status '
      'ON media_downloads(status, updated_at DESC)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_progress_completed '
      'ON playback_progresses(completed, updated_at DESC)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_chapters_episode '
      'ON chapters(episode_id, start_ms)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_transcripts_episode '
      'ON transcripts(episode_id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_queue_sort ON queue_entries(sort_key)',
    );
  }

  Future<void> _createSearchDocuments() => customStatement(
    'CREATE TABLE IF NOT EXISTS search_documents ('
    'rowid INTEGER PRIMARY KEY, entity_id TEXT NOT NULL, kind TEXT NOT NULL, '
    'title TEXT NOT NULL, body TEXT NOT NULL, feed_title TEXT NOT NULL, '
    'UNIQUE(kind, entity_id))',
  );

  Future<void> _createSearchIndex() async {
    await _createSearchDocuments();
    await customStatement(
      "CREATE VIRTUAL TABLE IF NOT EXISTS search_index USING fts5("
      "entity_id UNINDEXED, kind UNINDEXED, title, body, feed_title, "
      "content='search_documents', content_rowid='rowid', "
      "tokenize='unicode61 remove_diacritics 2')",
    );
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS search_documents_insert AFTER INSERT ON search_documents BEGIN
        INSERT INTO search_index(rowid, entity_id, kind, title, body, feed_title)
        VALUES (new.rowid, new.entity_id, new.kind, new.title, new.body, new.feed_title);
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS search_documents_delete AFTER DELETE ON search_documents BEGIN
        INSERT INTO search_index(search_index, rowid, entity_id, kind, title, body, feed_title)
        VALUES ('delete', old.rowid, old.entity_id, old.kind, old.title, old.body, old.feed_title);
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS search_documents_update AFTER UPDATE ON search_documents BEGIN
        INSERT INTO search_index(search_index, rowid, entity_id, kind, title, body, feed_title)
        VALUES ('delete', old.rowid, old.entity_id, old.kind, old.title, old.body, old.feed_title);
        INSERT INTO search_index(rowid, entity_id, kind, title, body, feed_title)
        VALUES (new.rowid, new.entity_id, new.kind, new.title, new.body, new.feed_title);
      END
    ''');
  }

  Stream<List<Feed>> watchFeeds() {
    return (select(feeds)
          ..where((row) => row.subscribed.equals(true))
          ..orderBy([
            (row) => OrderingTerm.asc(row.title),
            (row) => OrderingTerm.asc(row.id),
          ]))
        .watch();
  }

  Stream<List<Feed>> watchAllFeeds() {
    return (select(feeds)..orderBy([
          (row) => OrderingTerm.asc(row.title),
          (row) => OrderingTerm.asc(row.id),
        ]))
        .watch();
  }

  Stream<String?> watchRecentFeedImage(String feedId) {
    // Bound work for text-only sources; the existing feed/date index serves
    // this query without loading article bodies or scanning old history.
    return customSelect(
      '''
      SELECT image_url FROM (
        SELECT image_url, content_warning, published_at, discovered_at, id
        FROM articles WHERE feed_id = ?
        ORDER BY published_at DESC, discovered_at DESC, id
        LIMIT 20
      )
      WHERE length(trim(coalesce(image_url, ''))) > 0
        AND length(trim(coalesce(content_warning, ''))) = 0
      ORDER BY published_at DESC, discovered_at DESC, id
      LIMIT 1
      ''',
      variables: [Variable(feedId)],
      readsFrom: {articles},
    ).watch().map((rows) => rows.firstOrNull?.read<String>('image_url'));
  }

  Stream<List<Episode>> watchRecentEpisodes({int limit = 50}) {
    return (select(episodes)
          ..where((_) => _podcastEpisode())
          ..orderBy([
            (row) => OrderingTerm.desc(row.publishedAt),
            (row) => OrderingTerm.desc(row.discoveredAt),
            (row) => OrderingTerm.asc(row.id),
          ])
          ..limit(limit))
        .watch();
  }

  Expression<bool> _podcastEpisode({bool subscribedOnly = true}) => existsQuery(
    selectOnly(feeds)
      ..addColumns([feeds.id])
      ..where(
        feeds.id.equalsExp(episodes.feedId) &
            (subscribedOnly
                ? feeds.subscribed.equals(true)
                : const Constant(true)) &
            feeds.kind.equals(FeedKind.podcast.index),
      ),
  );

  Stream<List<Episode>> watchNewEpisodes({int limit = 50}) {
    return (select(episodes)
          ..where((_) => _newEpisode())
          ..orderBy([
            (row) => OrderingTerm.desc(row.publishedAt),
            (row) => OrderingTerm.desc(row.discoveredAt),
            (row) => OrderingTerm.asc(row.id),
          ])
          ..limit(limit))
        .watch();
  }

  Expression<bool> _newEpisode() =>
      _podcastEpisode() &
      episodes.played.equals(false) &
      notExistsQuery(
        selectOnly(playbackProgresses)
          ..addColumns([playbackProgresses.episodeId])
          ..where(
            playbackProgresses.episodeId.equalsExp(episodes.id) &
                (playbackProgresses.completed.equals(true) |
                    playbackProgresses.positionMs.isBiggerThanValue(0)),
          ),
      );

  Stream<int> watchNewEpisodeCount() {
    final count = episodes.id.count();
    return (selectOnly(episodes)
          ..addColumns([count])
          ..where(_newEpisode()))
        .watchSingle()
        .map((row) => row.read(count) ?? 0);
  }

  Expression<bool> _unplayedEpisode() =>
      episodes.played.equals(false) &
      notExistsQuery(
        selectOnly(playbackProgresses)
          ..addColumns([playbackProgresses.episodeId])
          ..where(
            playbackProgresses.episodeId.equalsExp(episodes.id) &
                playbackProgresses.completed.equals(true),
          ),
      );

  Stream<List<Episode>> watchInProgressEpisodes({int limit = 50}) {
    final query =
        select(episodes).join([
            innerJoin(
              playbackProgresses,
              playbackProgresses.episodeId.equalsExp(episodes.id),
              useColumns: false,
            ),
          ])
          ..where(
            _podcastEpisode(subscribedOnly: false) &
                episodes.played.equals(false) &
                playbackProgresses.completed.equals(false) &
                playbackProgresses.positionMs.isBiggerThanValue(0),
          )
          ..orderBy([
            OrderingTerm.desc(playbackProgresses.updatedAt),
            OrderingTerm.desc(episodes.publishedAt),
            OrderingTerm.desc(episodes.discoveredAt),
            OrderingTerm.asc(episodes.id),
          ])
          ..limit(limit);
    return query.watch().map(
      (rows) => rows.map((row) => row.readTable(episodes)).toList(),
    );
  }

  Stream<List<Article>> watchStarredArticles({required int limit}) {
    return customSelect(
      'SELECT $_articleListColumns FROM articles WHERE starred = 1 '
      'ORDER BY published_at DESC, discovered_at DESC, id ASC LIMIT ?',
      variables: [Variable(limit)],
      readsFrom: {articles},
    ).asyncMap(articles.mapFromRow).watch();
  }

  Stream<int> watchUnreadArticleCount() {
    return customSelect(
      'SELECT COUNT(*) AS count FROM articles WHERE read_at IS NULL '
      'AND feed_id IN (SELECT id FROM feeds WHERE subscribed = 1)',
      readsFrom: {articles, feeds},
    ).watchSingle().map((row) => row.read<int>('count'));
  }

  Stream<Map<String, int>> watchUnreadArticleCountsByFeed() {
    return customSelect(
      'SELECT feed_id, COUNT(*) AS count FROM articles WHERE read_at IS NULL '
      'AND feed_id IN (SELECT id FROM feeds WHERE subscribed = 1) GROUP BY feed_id',
      readsFrom: {articles, feeds},
    ).watch().map(
      (rows) => {
        for (final row in rows)
          row.read<String>('feed_id'): row.read<int>('count'),
      },
    );
  }

  Stream<int> watchStarredArticleCount() {
    final count = articles.id.count();
    return (selectOnly(articles)
          ..addColumns([count])
          ..where(articles.starred.equals(true)))
        .watchSingle()
        .map((row) => row.read(count) ?? 0);
  }

  Stream<int> watchStarredEpisodeCount() {
    final count = episodes.id.count();
    return (selectOnly(episodes)
          ..addColumns([count])
          ..where(episodes.starred.equals(true)))
        .watchSingle()
        .map((row) => row.read(count) ?? 0);
  }

  Stream<List<Episode>> watchStarredEpisodes({required int limit}) {
    final query = select(episodes)
      ..where((row) => row.starred.equals(true))
      ..orderBy([
        (row) => OrderingTerm.desc(row.publishedAt),
        (row) => OrderingTerm.desc(row.discoveredAt),
        (row) => OrderingTerm.asc(row.id),
      ]);
    query.limit(limit);
    return query.watch();
  }

  Stream<List<MediaDownload>> watchDownloads() {
    return (select(mediaDownloads)..orderBy([
          (row) => OrderingTerm.desc(row.updatedAt),
          (row) => OrderingTerm.asc(row.episodeId),
        ]))
        .watch();
  }

  Future<void> markDownloadFileUnavailable(MediaDownload download) async {
    // Keep the path so removing or retrying the download also removes the
    // unusable file. Do not touch a replacement task or a newer file.
    await (update(mediaDownloads)..where(
          (row) =>
              row.taskId.equals(download.taskId) &
              row.status.equals(DownloadState.complete.index) &
              row.filePath.equalsNullable(download.filePath) &
              row.updatedAt.equals(download.updatedAt),
        ))
        .write(
          MediaDownloadsCompanion(
            status: Value(DownloadState.failed.index),
            bytesDownloaded: const Value(0),
            totalBytes: const Value(null),
            updatedAt: Value(DateTime.now().toUtc()),
          ),
        );
  }

  Stream<List<Episode>> watchDownloadedEpisodes() {
    final query = select(episodes).join([
      innerJoin(
        mediaDownloads,
        mediaDownloads.episodeId.equalsExp(episodes.id),
      ),
    ]);
    return query.watch().map(
      (rows) => rows.map((row) => row.readTable(episodes)).toList(),
    );
  }

  Stream<List<Episode>> watchQueuedEpisodes() {
    final query = select(episodes).join([
      innerJoin(queueEntries, queueEntries.episodeId.equalsExp(episodes.id)),
    ])..orderBy([OrderingTerm.asc(queueEntries.sortKey)]);
    return query.watch().map(
      (rows) => rows.map((row) => row.readTable(episodes)).toList(),
    );
  }

  Expression<bool> episodeHasLibraryState(Episodes episode) {
    return episode.starred.equals(true) |
        existsQuery(
          selectOnly(playbackProgresses)
            ..addColumns([playbackProgresses.episodeId])
            ..where(
              playbackProgresses.episodeId.equalsExp(episode.id) &
                  episode.played.equals(false) &
                  playbackProgresses.completed.equals(false) &
                  playbackProgresses.positionMs.isBiggerThanValue(0),
            ),
        ) |
        existsQuery(
          selectOnly(queueEntries)
            ..addColumns([queueEntries.episodeId])
            ..where(queueEntries.episodeId.equalsExp(episode.id)),
        ) |
        existsQuery(
          selectOnly(pendingQueueAdds)
            ..addColumns([pendingQueueAdds.episodeId])
            ..where(pendingQueueAdds.episodeId.equalsExp(episode.id)),
        ) |
        existsQuery(
          selectOnly(mediaDownloads)
            ..addColumns([mediaDownloads.episodeId])
            ..where(mediaDownloads.episodeId.equalsExp(episode.id)),
        ) |
        episode.id.isInQuery(
          selectOnly(bookmarks)..addColumns([bookmarks.episodeId]),
        );
  }

  Future<void> stageAutomaticQueueAdditions(Iterable<String> episodeIds) async {
    final requested = episodeIds.toSet().toList(growable: false);
    if (requested.isEmpty) return;
    await transaction(() async {
      final maxSortKey = pendingQueueAdds.sortKey.max();
      final row = await (selectOnly(
        pendingQueueAdds,
      )..addColumns([maxSortKey])).getSingle();
      var sortKey = row.read(maxSortKey) ?? -1024;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      const eligible =
          'episodes.id = ? AND episodes.automation_applied = 0 '
          'AND episodes.queue_automation_applied = 0 AND EXISTS '
          '(SELECT 1 FROM feeds WHERE feeds.id = episodes.feed_id '
          'AND feeds.subscribed = 1 AND feeds.auto_queue = 1)';
      await batch((batch) {
        for (final episodeId in requested) {
          sortKey += 1024;
          batch.customStatement(
            'INSERT OR IGNORE INTO pending_queue_adds (episode_id, sort_key, added_at) '
            'SELECT episodes.id, ?, ? FROM episodes WHERE $eligible AND NOT EXISTS '
            '(SELECT 1 FROM queue_entries WHERE queue_entries.episode_id = episodes.id)',
            [sortKey, now, episodeId],
            [
              TableUpdate(
                pendingQueueAdds.actualTableName,
                kind: UpdateKind.insert,
              ),
            ],
          );
          batch.customStatement(
            'UPDATE episodes SET queue_automation_applied = 1 WHERE $eligible',
            [episodeId],
            [TableUpdate(episodes.actualTableName, kind: UpdateKind.update)],
          );
        }
      });
    });
  }

  Future<Set<String>> replaceQueue(
    List<String> episodeIds, {
    required bool clearPending,
  }) {
    return transaction(() async {
      final requested = jsonEncode(episodeIds);
      if (clearPending) {
        await delete(pendingQueueAdds).go();
      } else {
        // A queued episode no longer needs its staged add, even if this edit
        // is removing it from Up next.
        await customUpdate(
          'DELETE FROM pending_queue_adds WHERE episode_id IN '
          '(SELECT episode_id FROM queue_entries UNION ALL '
          'SELECT value FROM json_each(?))',
          variables: [Variable(requested)],
          updates: {pendingQueueAdds},
          updateKind: UpdateKind.delete,
        );
      }
      await delete(queueEntries).go();
      if (episodeIds.isEmpty) return <String>{};
      // Join against the library so a stale episode ID cannot fail the write.
      final inserted = await customWriteReturning(
        'INSERT INTO queue_entries (id, episode_id, sort_key, added_at) '
        "SELECT 'queue:' || episodes.id, episodes.id, CAST(requested.key AS INTEGER) * 1024, ? "
        'FROM json_each(?) AS requested JOIN episodes ON episodes.id = requested.value '
        'RETURNING episode_id',
        variables: [Variable(DateTime.now().toUtc()), Variable(requested)],
        updates: {queueEntries},
        updateKind: UpdateKind.insert,
      );
      return {for (final row in inserted) row.read<String>('episode_id')};
    });
  }

  Future<List<(Episode, Feed)>> loadQueue() {
    return transaction(() async {
      await mergePendingQueueAdditions();
      final query = select(queueEntries).join([
        innerJoin(episodes, episodes.id.equalsExp(queueEntries.episodeId)),
        innerJoin(feeds, feeds.id.equalsExp(episodes.feedId)),
      ])..orderBy([OrderingTerm.asc(queueEntries.sortKey)]);
      return [
        for (final row in await query.get())
          (row.readTable(episodes), row.readTable(feeds)),
      ];
    });
  }

  Future<void> removeFinishedQueueEpisode(String id) async {
    await batch((batch) {
      batch.deleteWhere(queueEntries, (row) => row.episodeId.equals(id));
      batch.deleteWhere(pendingQueueAdds, (row) => row.episodeId.equals(id));
    });
  }

  // Call inside the transaction that reads or appends to the visible queue.
  Future<void> mergePendingQueueAdditions() async {
    final pending =
        await (select(pendingQueueAdds)..orderBy([
              (row) => OrderingTerm.asc(row.sortKey),
              (row) => OrderingTerm.asc(row.episodeId),
            ]))
            .get();
    if (pending.isEmpty) return;
    final queued = await select(queueEntries).get();
    final queuedIds = queued.map((entry) => entry.episodeId).toSet();
    var sortKey = queued.fold(
      -1024,
      (maximum, entry) => entry.sortKey > maximum ? entry.sortKey : maximum,
    );
    await batch((batch) {
      for (final entry in pending) {
        if (queuedIds.add(entry.episodeId)) {
          sortKey += 1024;
          batch.insert(
            queueEntries,
            QueueEntriesCompanion.insert(
              id: stableContentId('queue', entry.episodeId),
              episodeId: entry.episodeId,
              sortKey: sortKey,
              addedAt: entry.addedAt,
            ),
            mode: InsertMode.insertOrIgnore,
          );
        }
      }
    });
    await delete(pendingQueueAdds).go();
  }

  Stream<List<Bookmark>> watchBookmarksForEpisode(String episodeId) {
    return (select(bookmarks)
          ..where((row) => row.episodeId.equals(episodeId))
          ..orderBy([(row) => OrderingTerm.asc(row.positionMs)]))
        .watch();
  }

  Stream<PlaybackProgressesData?> watchPlaybackProgressForEpisode(
    String episodeId,
  ) {
    return (select(
      playbackProgresses,
    )..where((row) => row.episodeId.equals(episodeId))).watchSingleOrNull();
  }

  Stream<List<PlaybackProgressesData>> watchEpisodeStatusProgresses() {
    return (select(playbackProgresses).join([
          innerJoin(
            episodes,
            episodes.id.equalsExp(playbackProgresses.episodeId),
            useColumns: false,
          ),
        ])..where(
          episodes.played.equals(false) &
              (playbackProgresses.positionMs.isBiggerThanValue(0) |
                  playbackProgresses.completed.equals(true)),
        ))
        .watch()
        .map(
          (rows) =>
              rows.map((row) => row.readTable(playbackProgresses)).toList(),
        );
  }

  Future<Feed?> feedById(String id) {
    return (select(feeds)..where((row) => row.id.equals(id))).getSingleOrNull();
  }

  Stream<Feed?> watchFeedById(String id) {
    return (select(
      feeds,
    )..where((row) => row.id.equals(id))).watchSingleOrNull();
  }

  Future<Feed?> feedByUrl(String url) {
    return (select(
      feeds,
    )..where((row) => row.feedUrl.equals(url))).getSingleOrNull();
  }

  Future<Episode?> episodeById(String id) {
    return (select(
      episodes,
    )..where((row) => row.id.equals(id))).getSingleOrNull();
  }

  Stream<Episode?> watchEpisodeById(String id) {
    return (select(
      episodes,
    )..where((row) => row.id.equals(id))).watchSingleOrNull();
  }

  Future<Article?> articleById(String id) {
    return (select(
      articles,
    )..where((row) => row.id.equals(id))).getSingleOrNull();
  }

  Stream<Article?> watchArticleById(String id) {
    return (select(
      articles,
    )..where((row) => row.id.equals(id))).watchSingleOrNull();
  }

  Stream<List<ArticleAttachment>> watchArticleAttachments(String articleId) {
    return (select(articleAttachments)
          ..where((row) => row.articleId.equals(articleId))
          ..orderBy([
            (row) => OrderingTerm.asc(row.position),
            (row) => OrderingTerm.asc(row.id),
          ]))
        .watch();
  }

  Selectable<Episode> _episodesForFeedQuery(
    String feedId, {
    required int limit,
  }) {
    final query = select(episodes)
      ..where((row) => row.feedId.equals(feedId))
      ..orderBy([
        (row) => OrderingTerm.desc(row.publishedAt),
        (row) => OrderingTerm.desc(row.discoveredAt),
        (row) => OrderingTerm.asc(row.id),
      ]);
    query.limit(limit);
    return query;
  }

  Future<List<Episode>> episodesForFeed(String feedId, {required int limit}) {
    return _episodesForFeedQuery(feedId, limit: limit).get();
  }

  List<Join> _episodeJoins(EpisodeFeedFilter filter) => [
    if (filter == EpisodeFeedFilter.inProgress)
      innerJoin(
        playbackProgresses,
        playbackProgresses.episodeId.equalsExp(episodes.id),
        useColumns: false,
      ),
    if (filter == EpisodeFeedFilter.downloaded)
      innerJoin(
        mediaDownloads,
        mediaDownloads.episodeId.equalsExp(episodes.id),
        useColumns: false,
      ),
  ];

  Stream<List<Episode>> watchFilteredEpisodesForFeed({
    required String feedId,
    required int limit,
    required ContentSort sort,
    required EpisodeFeedFilter filter,
    String query = '',
  }) {
    final statement = select(episodes).join(_episodeJoins(filter))
      ..where(_episodeFilter(feedId, filter, query));
    statement
      ..orderBy([
        sort == ContentSort.newest
            ? OrderingTerm.desc(episodes.publishedAt)
            : OrderingTerm.asc(episodes.publishedAt),
        sort == ContentSort.newest
            ? OrderingTerm.desc(episodes.discoveredAt)
            : OrderingTerm.asc(episodes.discoveredAt),
        OrderingTerm.asc(episodes.id),
      ])
      ..limit(limit);
    return statement.watch().map(
      (rows) => rows.map((row) => row.readTable(episodes)).toList(),
    );
  }

  Stream<int> watchFilteredEpisodeCountForFeed({
    required String feedId,
    required EpisodeFeedFilter filter,
    String query = '',
  }) {
    final count = episodes.id.count();
    final statement = selectOnly(episodes).join(_episodeJoins(filter))
      ..addColumns([count])
      ..where(_episodeFilter(feedId, filter, query));
    return statement.watchSingle().map((row) => row.read(count) ?? 0);
  }

  Expression<bool> _episodeFilter(
    String feedId,
    EpisodeFeedFilter filter,
    String query,
  ) {
    var selection = episodes.feedId.equals(feedId);
    final normalizedQuery = query.trim().toLowerCase();
    if (normalizedQuery.isNotEmpty) {
      selection =
          selection &
          (episodes.title.containsCase(normalizedQuery) |
              episodes.description.containsCase(normalizedQuery));
    }
    return selection &
        (switch (filter) {
          EpisodeFeedFilter.all => const Constant(true),
          EpisodeFeedFilter.unplayed => _unplayedEpisode(),
          EpisodeFeedFilter.inProgress =>
            episodes.played.equals(false) &
                playbackProgresses.completed.equals(false) &
                playbackProgresses.positionMs.isBiggerThanValue(0),
          EpisodeFeedFilter.saved => episodes.starred.equals(true),
          EpisodeFeedFilter.downloaded => mediaDownloads.status.equals(
            DownloadState.complete.index,
          ),
        });
  }

  Stream<List<Article>> watchFilteredArticles({
    String? feedId,
    String? categoryFeedIdsJson,
    required int limit,
    required ContentSort sort,
    required ArticleFeedFilter filter,
    String query = '',
  }) {
    final selection = _articleFilter(
      feedId,
      categoryFeedIdsJson,
      filter,
      query,
    );
    final direction = sort == ContentSort.newest ? 'DESC' : 'ASC';
    // List rows do not need feed HTML bodies. EXISTS keeps SQLite on the
    // ordered article index instead of joining and sorting every feed's items.
    return customSelect(
      'SELECT $_articleListColumns FROM articles WHERE ${selection.sql} '
      'ORDER BY published_at $direction, discovered_at $direction, id ASC LIMIT ?',
      variables: [...selection.variables, Variable(limit)],
      readsFrom: {articles, feeds},
    ).asyncMap(articles.mapFromRow).watch();
  }

  String get _articleListColumns => articles.$columns
      .where((column) => column != articles.contentHtml)
      .map((column) => 'articles.${column.$name}')
      .join(', ');

  Stream<int> watchFilteredArticleCount({
    String? feedId,
    String? categoryFeedIdsJson,
    required ArticleFeedFilter filter,
    String query = '',
  }) {
    final selection = _articleFilter(
      feedId,
      categoryFeedIdsJson,
      filter,
      query,
    );
    return customSelect(
      'SELECT COUNT(*) AS count FROM articles WHERE ${selection.sql}',
      variables: selection.variables,
      readsFrom: {articles, feeds},
    ).watchSingle().map((row) => row.read<int>('count'));
  }

  ({String sql, List<Variable> variables}) _articleFilter(
    String? feedId,
    String? categoryFeedIdsJson,
    ArticleFeedFilter filter,
    String query,
  ) {
    final clauses = <String>[];
    final variables = <Variable>[];
    final feedClauses = ['feeds.id = articles.feed_id'];
    if (feedId == null) {
      feedClauses.add('feeds.subscribed = 1');
    } else {
      clauses.add('articles.feed_id = ?');
      variables.add(Variable(feedId));
    }
    if (categoryFeedIdsJson != null) {
      clauses.add('articles.feed_id IN (SELECT value FROM json_each(?))');
      variables.add(Variable(categoryFeedIdsJson));
    }
    clauses.add(
      'EXISTS (SELECT 1 FROM feeds WHERE ${feedClauses.join(' AND ')})',
    );
    final normalized = query.trim().toLowerCase();
    if (normalized.isNotEmpty) {
      clauses.add(
        '(moor_contains(title, ?) OR moor_contains(summary, ?) OR moor_contains(author, ?))',
      );
      variables.addAll(List.generate(3, (_) => Variable(normalized)));
    }
    if (filter == ArticleFeedFilter.unread) clauses.add('read_at IS NULL');
    if (filter == ArticleFeedFilter.saved) clauses.add('starred = 1');
    return (sql: clauses.join(' AND '), variables: variables);
  }

  Future<String> episodeSearchBody(String episodeId, String description) async {
    final rows =
        await (select(transcripts)
              ..where(
                (row) =>
                    row.episodeId.equals(episodeId) & row.content.isNotNull(),
              )
              ..orderBy([(row) => OrderingTerm.asc(row.id)]))
            .get();
    return [
      description,
      for (final row in rows)
        if (decodeCachedTranscript(row.content)?.plainText case final text?
            when text.isNotEmpty)
          text,
    ].join(' ');
  }

  Future<void> reindexCachedTranscripts({Set<String>? episodeIds}) async {
    final ids =
        await (selectOnly(transcripts, distinct: true)
              ..addColumns([transcripts.episodeId])
              ..where(transcripts.content.isNotNull()))
            .map((row) => row.read(transcripts.episodeId)!)
            .get();
    for (final id in ids) {
      if (episodeIds == null || episodeIds.contains(id)) {
        await indexEpisodeTranscript(id);
      }
    }
  }

  Future<void> indexEpisodeTranscript(String id) async {
    final row = await (select(episodes).join([
      innerJoin(feeds, feeds.id.equalsExp(episodes.feedId)),
    ])..where(episodes.id.equals(id))).getSingleOrNull();
    if (row == null) return;
    final episode = row.readTable(episodes);
    await indexSearchItem(
      entityId: id,
      kind: 'episode',
      title: episode.title,
      body: await episodeSearchBody(id, plainText(episode.description)),
      feedTitle: row.readTable(feeds).title,
    );
  }

  Future<void> indexSearchItem({
    required String entityId,
    required String kind,
    required String title,
    required String body,
    required String feedTitle,
  }) {
    return indexSearchItems([
      SearchIndexEntry(
        entityId: entityId,
        kind: kind,
        title: title,
        body: body,
        feedTitle: feedTitle,
      ),
    ]);
  }

  Future<void> indexSearchItems(Iterable<SearchIndexEntry> items) async {
    final entries = <String, SearchIndexEntry>{};
    for (final item in items) {
      entries['${item.kind}\u0000${item.entityId}'] = item;
    }
    if (entries.isEmpty) return;
    final values = entries.values.toList(growable: false);
    // Keep large backup imports from building one enormous platform message.
    for (var start = 0; start < values.length; start += 500) {
      final end = (start + 500).clamp(0, values.length);
      await batch((batch) {
        for (final item in values.sublist(start, end)) {
          batch.customStatement(
            'INSERT INTO search_documents'
            '(entity_id, kind, title, body, feed_title) '
            'VALUES (?, ?, ?, ?, ?) '
            'ON CONFLICT(kind, entity_id) DO UPDATE SET '
            'title = excluded.title, body = excluded.body, feed_title = excluded.feed_title '
            'WHERE title IS NOT excluded.title OR body IS NOT excluded.body '
            'OR feed_title IS NOT excluded.feed_title',
            [item.entityId, item.kind, item.title, item.body, item.feedTitle],
          );
        }
      });
    }
  }

  Future<List<SearchHit>> search(String rawQuery, {int limit = 50}) async {
    final tokens = rawQuery
        .trim()
        .split(RegExp(r'\s+'))
        .where((token) => token.isNotEmpty)
        .map((token) => '"${token.replaceAll('"', '""')}"*')
        .join(' ');
    if (tokens.isEmpty) return const [];
    final rows = await customSelect(
      "SELECT entity_id, kind, title, feed_title, "
      "CASE WHEN kind = 'article' THEN (SELECT content_warning FROM articles "
      "WHERE id = search_index.entity_id) END AS warning, "
      "snippet(search_index, 3, '', '', ' … ', 16) AS excerpt "
      "FROM search_index WHERE search_index MATCH ? "
      "ORDER BY bm25(search_index) LIMIT ?",
      variables: [Variable(tokens), Variable(limit)],
      readsFrom: const {},
    ).get();
    return rows
        .map((row) {
          final warning = contentWarningLabel(
            row.readNullable<String>('warning'),
          );
          return SearchHit(
            entityId: row.read<String>('entity_id'),
            kind: row.read<String>('kind'),
            title: warning ?? row.read<String>('title'),
            feedTitle: row.read<String>('feed_title'),
            excerpt: warning == null ? row.read<String>('excerpt') : '',
          );
        })
        .toList(growable: false);
  }
}

final class SearchHit {
  const SearchHit({
    required this.entityId,
    required this.kind,
    required this.title,
    required this.feedTitle,
    required this.excerpt,
  });

  final String entityId;
  final String kind;
  final String title;
  final String feedTitle;
  final String excerpt;
}

LazyDatabase _openConnection() {
  return LazyDatabase(() async {
    final directory = await getApplicationSupportDirectory();
    final file = File(p.join(directory.path, 'trickle.sqlite'));
    return NativeDatabase.createInBackground(
      file,
      setup: (database) {
        database.execute('PRAGMA journal_mode = WAL');
        database.execute('PRAGMA synchronous = NORMAL');
      },
    );
  });
}
