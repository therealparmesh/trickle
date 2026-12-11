import 'dart:convert';

import 'package:drift/drift.dart';

import '../../core/constants.dart';
import '../../core/feed_identity.dart';
import 'app_database.dart';

/// Just the fields needed to match a stored item, without article bodies,
/// transcripts or descriptions. Private enclosures are resolved by the caller.
final class StoredItem {
  StoredItem._(this.kind, QueryRow row)
    : id = row.read<String>('id'),
      feedId = row.read<String>('feed_id'),
      refreshId = row.readNullable<String>('refresh_id'),
      guid = row.readNullable<String>('guid'),
      title = row.read<String>('title'),
      publishedAt = row.readNullable<DateTime>('published_at'),
      url = Uri.tryParse(row.readNullable<String>('url') ?? '');

  final FeedKind kind;
  final String id;
  final String feedId;
  final String? refreshId;
  final String? guid;
  final String title;
  final DateTime? publishedAt;
  final Uri? url;

  bool get needsMediaUrl =>
      kind == FeedKind.podcast &&
      url?.scheme == 'private-media' &&
      (guid?.trim().isEmpty ?? true);

  String identity({Uri? media}) => switch (kind) {
    FeedKind.podcast => episodeIdentity(
      guid: guid,
      enclosureUrl: media ?? url!,
      publishedAt: publishedAt,
      title: title,
    ),
    FeedKind.reader => articleIdentity(
      guid: guid,
      canonicalUrl: url,
      publishedAt: publishedAt,
      title: title,
    ),
  };

  static Future<List<StoredItem>> forFeed(
    AppDatabase db,
    FeedKind kind,
    String feedId,
  ) => _select(db, kind, 'feed_id = ?', [Variable(feedId)]);

  // A fractional date can only split rows in the same feed and stored
  // second, without publisher IDs. Narrow the scan before keychain access.
  static Future<List<StoredItem>> possibleDuplicates(
    AppDatabase db,
    FeedKind kind,
  ) => _select(
    db,
    kind,
    '''
        feed_id IN (SELECT id FROM feeds WHERE protocol = ?)
        AND COALESCE(TRIM(guid), '') = ''
        AND (feed_id, published_at) IN (
          SELECT feed_id, published_at FROM ${_table(kind)}
          WHERE published_at IS NOT NULL AND COALESCE(TRIM(guid), '') = ''
          GROUP BY feed_id, published_at HAVING COUNT(*) > 1
        )
        ORDER BY discovered_at, id
      ''',
    [Variable(FeedProtocol.syndication.index)],
  );

  static Future<List<StoredItem>> unaliasedAt(
    AppDatabase db,
    FeedKind kind,
    String feedId,
    Set<int> seconds,
  ) => _select(
    db,
    kind,
    """
    feed_id = ? AND refresh_id IS NULL AND COALESCE(TRIM(guid), '') = ''
    AND published_at IN (SELECT value FROM json_each(?))
  """,
    [Variable(feedId), Variable(jsonEncode(seconds.toList()))],
  );

  static String _table(FeedKind kind) =>
      kind == FeedKind.podcast ? 'episodes' : 'articles';

  static Future<List<StoredItem>> _select(
    AppDatabase db,
    FeedKind kind,
    String where,
    List<Variable> variables,
  ) {
    final link = kind == FeedKind.podcast ? 'enclosure_url' : 'canonical_url';
    return db
        .customSelect(
          'SELECT id, refresh_id, feed_id, guid, title, published_at, $link AS url '
          'FROM ${_table(kind)} WHERE $where',
          variables: variables,
        )
        .map((row) => StoredItem._(kind, row))
        .get();
  }
}

extension PrivateFeedItems on AppDatabase {
  /// The caller saves the original media URLs in secure storage and handles
  /// rollback while the same database transaction is still open.
  Future<Map<String, Uri>> protectFeedItems(
    String feedId,
    FeedKind kind,
  ) async {
    final media = <String, Uri>{};
    // Keep row IDs stable for saved state, active playback, and offline files.
    // Only an unambiguous private identity may point at a different row ID.
    final aliases = <String, String?>{};
    for (final item in await StoredItem.forFeed(this, kind, feedId)) {
      if (kind == FeedKind.podcast) {
        final url = item.url;
        if (url == null || url.scheme != 'https' || url.host.isEmpty) continue;
        media[item.id] = url;
      }
      final key = stableContentId(feedId, item.identity());
      aliases[key] = aliases.containsKey(key) || key == item.id
          ? null
          : item.id;
    }
    if (kind == FeedKind.podcast) {
      final refreshIds = {
        for (final MapEntry(key: alias, value: id) in aliases.entries)
          ?id: alias,
      };
      await batch((batch) {
        for (final id in media.keys) {
          batch.update(
            episodes,
            EpisodesCompanion(
              enclosureUrl: Value('private-media://$id'),
              webpageUrl: const Value(null),
              refreshId: Value(refreshIds[id]),
            ),
            where: (row) => row.id.equals(id),
          );
        }
      });
    } else {
      await batch((batch) {
        for (final MapEntry(key: alias, value: id) in aliases.entries) {
          if (id == null) continue;
          batch.update(
            articles,
            ArticlesCompanion(refreshId: Value(alias)),
            where: (row) => row.id.equals(id),
          );
        }
      });
    }
    return media;
  }
}
