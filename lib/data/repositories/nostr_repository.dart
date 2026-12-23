import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../../core/constants.dart';
import '../../core/errors.dart';
import '../../core/feed_category.dart';
import '../../core/feed_identity.dart';
import '../../core/formatters.dart';
import '../../core/nostr_identifier.dart';
import '../database/app_database.dart';
import '../network/safe_network_client.dart';
import '../nostr/nostr_event.dart';

const _defaultNostrRelays = <String>[
  'wss://relay.damus.io',
  'wss://nos.lol',
  'wss://relay.primal.net',
];

final class NostrRepository {
  NostrRepository({
    required AppDatabase database,
    required SafeNetworkClient network,
  }) : _database = database,
       _network = network;

  final AppDatabase _database;
  final SafeNetworkClient _network;
  final Map<(String, DateTime), Future<bool>> _refreshes = {};

  Future<Episode> cacheAudioAttachment({
    required String articleId,
    required ArticleAttachment attachment,
  }) => _database.transaction(() async {
    final article = await _database.articleById(articleId);
    final attachments = _database.articleAttachments;
    final currentAttachment =
        await (_database.selectOnly(attachments)
              ..addColumns([attachments.id])
              ..where(
                attachments.id.equals(attachment.id) &
                    attachments.articleId.equals(articleId),
              ))
            .getSingleOrNull();
    if (article == null || currentAttachment == null) {
      throw const FeedParseException('This audio post is no longer available.');
    }
    final existing = await _database.episodeById(attachment.id);
    final now = DateTime.now().toUtc();
    await _database
        .into(_database.episodes)
        .insertOnConflictUpdate(
          EpisodesCompanion.insert(
            id: attachment.id,
            feedId: article.feedId,
            guid: Value('nostr-media:${article.id}'),
            title: article.title,
            description: Value(article.summary),
            enclosureUrl: attachment.url,
            mimeType: Value(attachment.mimeType),
            imageUrl: Value(attachment.previewUrl ?? article.imageUrl),
            publishedAt: Value(article.publishedAt),
            discoveredAt: existing?.discoveredAt ?? now,
            durationMs: Value(attachment.durationMs),
            explicit: const Value(false),
            played: Value(existing?.played ?? false),
            starred: Value(existing?.starred ?? false),
            automationApplied: const Value(true),
          ),
        );
    return (await _database.episodeById(attachment.id))!;
  });

  Future<Feed> subscribe(String rawAddress, {String? category}) async {
    final address = parseNostrProfile(rawAddress);
    final relays = _preferredRelays(
      address.relays.map((relay) => relay.toString()),
    );
    final now = DateTime.now().toUtc();
    final feed = await _database.transaction(() async {
      final existingProfile =
          await (_database.select(_database.nostrProfiles)
                ..where((row) => row.publicKey.equals(address.publicKey)))
              .getSingleOrNull();
      final existing = existingProfile == null
          ? null
          : await _database.feedById(existingProfile.feedId);
      // The public key identifies the profile, but a fully deleted feed must
      // not reuse the row ID of a refresh that can still be in flight.
      final feedId = existing?.id ?? const Uuid().v4();
      await _database
          .into(_database.feeds)
          .insertOnConflictUpdate(
            FeedsCompanion.insert(
              id: feedId,
              title: existing?.title ?? _abbreviatedKey(address.publicKey),
              description: Value(existing?.description),
              feedUrl: 'nostr:${address.displayAddress}',
              siteUrl: Value(existing?.siteUrl),
              imageUrl: Value(existing?.imageUrl),
              author: Value(existing?.author ?? encodeNpub(address.publicKey)),
              category: Value(
                normalizeFeedCategory(category) ?? existing?.category,
              ),
              kind: Value(FeedKind.reader.index),
              protocol: Value(FeedProtocol.nostr.index),
              subscribed: const Value(true),
              isPrivate: const Value(false),
              lastRefresh: Value(existing?.lastRefresh),
              refreshError: const Value(null),
              autoDownload: const Value(false),
              autoDownloadLimit: const Value(3),
              notifications: Value(existing?.notifications ?? false),
              introSkipMs: const Value(0),
              outroSkipMs: const Value(0),
              autoQueue: const Value(false),
              preferencesUpdatedMs: Value(
                FeedRevisions.forSubscription(
                  existing,
                  now,
                  normalizeFeedCategory(category),
                ),
              ),
              createdAt: existing?.createdAt ?? now,
              updatedAt: existing == null
                  ? now
                  : existing.nextFeedRevision(now),
            ),
          );
      await _database
          .into(_database.nostrProfiles)
          .insertOnConflictUpdate(
            NostrProfilesCompanion.insert(
              feedId: feedId,
              publicKey: address.publicKey,
            ),
          );
      await _replaceRelays(feedId, relays);
      return (await _database.feedById(feedId))!;
    });
    await refresh(feed);
    final current = await _database.feedById(feed.id);
    if (current == null || !current.subscribed) {
      throw const FeedParseException('This profile was removed.');
    }
    return current;
  }

  Future<bool> refresh(
    Feed requestedFeed, {
    void Function(int)? onNewItems,
    Duration totalTimeout = AppConstants.feedRefreshTimeout,
  }) async {
    final feed = await _database.feedById(requestedFeed.id);
    if (feed == null || !feed.subscribed) return true;
    if (feed.protocol != FeedProtocol.nostr.index) return false;
    final key = (feed.id, feed.updatedAt);
    final active = _refreshes[key];
    if (active != null) return active;
    final refresh = _refresh(feed, totalTimeout, onNewItems);
    _refreshes[key] = refresh;
    try {
      return await refresh;
    } finally {
      final _ = _refreshes.remove(key);
    }
  }

  Future<bool> _refresh(
    Feed feed,
    Duration totalTimeout,
    void Function(int)? onNewItems,
  ) async {
    final profile = await (_database.select(
      _database.nostrProfiles,
    )..where((row) => row.feedId.equals(feed.id))).getSingleOrNull();
    if (profile == null) {
      final current = await _database.feedById(feed.id);
      return current == null || !current.subscribed;
    }
    final storedRelays = await (_database.select(
      _database.nostrRelays,
    )..where((row) => row.feedId.equals(feed.id))).get();
    final relays = _preferredRelays(storedRelays.map((relay) => relay.url));
    try {
      final rawEvents = await _loadFromRelays(
        profile.publicKey,
        relays,
        totalTimeout,
      );
      final data = await compute(parseAndVerifyNostrEvents, {
        'publicKey': profile.publicKey,
        'events': rawEvents,
      });
      final added = await _persist(feed, profile.publicKey, relays, data);
      if (feed.notifications && added > 0) onNewItems?.call(added);
      return true;
    } on Object catch (error) {
      final updated =
          await (_database.update(_database.feeds)..where(
                (row) =>
                    row.id.equals(feed.id) &
                    row.subscribed.equals(true) &
                    row.updatedAt.equals(feed.updatedAt),
              ))
              .write(
                FeedsCompanion(
                  lastRefresh: Value(DateTime.now().toUtc()),
                  refreshError: Value(friendlyError(error)),
                ),
              );
      if (updated == 0) {
        final current = await _database.feedById(feed.id);
        if (current == null || !current.subscribed) return true;
      }
      return false;
    }
  }

  Future<List<Map<String, Object?>>> _loadFromRelays(
    String publicKey,
    List<Uri> relays,
    Duration totalTimeout,
  ) async {
    final stopwatch = Stopwatch()..start();
    final outcomes = await Future.wait(
      relays.map((relay) async {
        final remaining = totalTimeout - stopwatch.elapsed;
        if (remaining <= Duration.zero) return null;
        try {
          return await _loadRelay(publicKey, relay, remaining);
        } on Object {
          return null;
        }
      }),
    );
    final successful = outcomes
        .whereType<List<Map<String, Object?>>>()
        .toList();
    if (successful.isEmpty) {
      throw const NetworkException('Couldn’t reach this profile’s relays.');
    }
    final byPayload = <String, Map<String, Object?>>{};
    for (final events in successful) {
      for (final event in events) {
        final fingerprint = jsonEncode([
          event['id'],
          event['pubkey'],
          event['created_at'],
          event['kind'],
          event['tags'],
          event['content'],
          event['sig'],
        ]);
        byPayload.putIfAbsent(fingerprint, () => event);
      }
    }
    return byPayload.values.toList(growable: false);
  }

  Future<List<Map<String, Object?>>> _loadRelay(
    String publicKey,
    Uri relay,
    Duration timeout,
  ) async {
    final stopwatch = Stopwatch()..start();
    final connection = await _network.connectWebSocket(
      relay,
      totalTimeout: timeout,
    );
    final remaining = timeout - stopwatch.elapsed;
    if (remaining <= Duration.zero) {
      _closeRelay(connection);
      throw const NetworkException('The relay request timed out.');
    }
    final subscription = 'trickle-${DateTime.now().microsecondsSinceEpoch}';
    final events = <Map<String, Object?>>[];
    final bucketCounts = <_RelayEventBucket, int>{};
    var receivedBytes = 0;
    final done = Completer<_RelayCompletion>();
    late final StreamSubscription<Object?> stream;
    final timer = Timer(remaining, () {
      if (!done.isCompleted) done.complete(_RelayCompletion.timedOut);
    });
    stream = connection.messages.listen(
      (message) {
        if (done.isCompleted || message is! String) return;
        receivedBytes += utf8.encode(message).length;
        if (receivedBytes > 2 * 1024 * 1024) {
          done.complete(_RelayCompletion.limitReached);
          return;
        }
        try {
          final decoded = jsonDecode(message);
          if (decoded is! List ||
              decoded.length < 2 ||
              decoded[1] != subscription) {
            return;
          }
          if (decoded.first == 'EOSE') {
            done.complete(_RelayCompletion.endOfStoredEvents);
          } else if (decoded.first == 'EVENT' &&
              decoded.length >= 3 &&
              decoded[2] is Map) {
            final event = (decoded[2] as Map).cast<String, Object?>();
            final bucket = _RelayEventBucket.forKind(event['kind']);
            if (bucket != null) {
              final count = bucketCounts[bucket] ?? 0;
              if (count < bucket.limit) {
                bucketCounts[bucket] = count + 1;
                events.add(event);
              }
            }
          } else if (decoded.first == 'CLOSED') {
            done.complete(_RelayCompletion.closed);
          }
        } on Object {
          // Ignore malformed relay messages; verified events remain usable.
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!done.isCompleted) done.completeError(error, stackTrace);
      },
      onDone: () {
        if (!done.isCompleted) done.complete(_RelayCompletion.disconnected);
      },
      cancelOnError: false,
    );
    try {
      connection.add(
        jsonEncode([
          'REQ',
          subscription,
          // Relays apply each limit across its filter's kinds, so recent posts
          // must not crowd out the profile, relay list, or deletions.
          {
            'authors': [publicKey],
            'kinds': [0],
            'limit': 1,
          },
          {
            'authors': [publicKey],
            'kinds': [10002],
            'limit': 1,
          },
          {
            'authors': [publicKey],
            'kinds': [5],
            'limit': 200,
          },
          {
            'authors': [publicKey],
            'kinds': [...nostrPostKinds],
            'limit': 200,
          },
        ]),
      );
      final completion = await done.future;
      if (completion != _RelayCompletion.endOfStoredEvents) {
        throw NetworkException(switch (completion) {
          _RelayCompletion.timedOut => 'The relay request timed out.',
          _RelayCompletion.limitReached =>
            'The relay response exceeded the safety limit.',
          _ => 'The relay closed before completing its response.',
        });
      }
      try {
        connection.add(jsonEncode(['CLOSE', subscription]));
      } on Object {
        // Valid events remain usable when the relay has already closed.
      }
      return events;
    } finally {
      timer.cancel();
      unawaited(stream.cancel().catchError((Object _) {}));
      _closeRelay(connection);
    }
  }

  void _closeRelay(NetworkWebSocket connection) {
    // A stalled closing handshake must not extend the refresh deadline.
    unawaited(connection.close().catchError((Object _) {}));
  }

  Future<int> _persist(
    Feed feed,
    String publicKey,
    List<Uri> requestedRelays,
    NostrRefreshData data,
  ) async {
    final now = DateTime.now().toUtc();
    final profile = data.profile;
    final relays = _preferredRelays([
      ...data.advertisedRelays,
      ...requestedRelays.map((relay) => relay.toString()),
    ]);
    return _database.transaction(() async {
      final added = <String>{};
      final current = await _database.feedById(feed.id);
      if (current == null ||
          !current.subscribed ||
          current.protocol != FeedProtocol.nostr.index ||
          current.updatedAt != feed.updatedAt) {
        return 0;
      }
      final title = profile?.name ?? current.title;
      final description = profile?.about ?? current.description;
      await (_database.update(
        _database.feeds,
      )..where((row) => row.id.equals(feed.id))).write(
        FeedsCompanion(
          title: Value(title),
          description: Value(description),
          imageUrl: Value(profile?.picture ?? current.imageUrl),
          author: Value(encodeNpub(publicKey)),
          lastRefresh: Value(now),
          refreshError: const Value(null),
          updatedAt: Value(current.nextFeedRevision(now)),
        ),
      );
      await _replaceRelays(feed.id, relays);

      final existing = <String, Article>{};
      final ids = {
        for (final post in data.posts)
          stableContentId(feed.id, post.address ?? post.eventId),
        for (final address in data.deletedAddresses.keys)
          stableContentId(feed.id, address),
      }.toList();
      final deletedEvents = data.deletedEvents.keys.toList();
      for (final (column, values) in [
        (_database.articles.id, ids),
        (_database.articles.sourceEventId, deletedEvents),
      ]) {
        for (final chunk in AppDatabase.idBatches(values)) {
          final rows =
              await (_database.select(_database.articles)..where(
                    (row) => row.feedId.equals(feed.id) & column.isIn(chunk),
                  ))
                  .get();
          for (final article in rows) {
            existing[article.id] = article;
          }
        }
      }
      final deletions = await _rememberDeletions(
        feed.id,
        data,
        existing.values,
      );
      final deletedArticleIds = {
        for (final article in existing.values)
          if (isNostrPostDeleted(
            deletions,
            eventId: article.sourceEventId,
            address: article.sourceAddress,
            createdAt: article.sourceCreatedAt ?? article.publishedAt,
          ))
            article.id,
      };
      if (deletedArticleIds.isNotEmpty) {
        final ids = deletedArticleIds.toList();
        await _database.deleteSearchDocuments('article', ids);
        for (final chunk in AppDatabase.idBatches(ids)) {
          await (_database.delete(
            _database.articles,
          )..where((row) => row.id.isIn(chunk))).go();
        }
        for (final id in ids) {
          existing.remove(id);
        }
      }
      final searchItems = <SearchIndexEntry>[
        SearchIndexEntry(
          entityId: feed.id,
          kind: 'feed',
          title: title,
          body: '${description ?? ''} ${encodeNpub(publicKey)}',
          feedTitle: title,
        ),
      ];
      for (final post in data.posts) {
        final identity = post.address ?? post.eventId;
        final id = stableContentId(feed.id, identity);
        final stored = existing[id];
        if (isNostrPostDeleted(
          deletions,
          eventId: post.eventId,
          address: post.address,
          createdAt: post.createdAt,
        )) {
          continue;
        }
        final storedAt = stored?.sourceCreatedAt ?? stored?.publishedAt;
        final storedEventId = stored?.sourceEventId;
        if (storedAt != null &&
            (storedAt.isAfter(post.createdAt) ||
                (storedAt.isAtSameMomentAs(post.createdAt) &&
                    storedEventId != null &&
                    storedEventId.compareTo(post.eventId) < 0))) {
          continue;
        }
        if (stored == null) added.add(id);
        final primaryImage = post.attachments
            .where((attachment) => attachment.kind == ArticleMediaKind.image)
            .firstOrNull;
        await _database
            .into(_database.articles)
            .insertOnConflictUpdate(
              ArticlesCompanion.insert(
                id: id,
                feedId: feed.id,
                guid: Value(identity),
                title: post.title,
                author: Value(title),
                summary: Value(post.summary),
                contentHtml: Value(post.content),
                canonicalUrl: Value('nostr:${encodeNote(post.eventId)}'),
                imageUrl: Value(primaryImage?.previewUrl ?? primaryImage?.url),
                contentFormat: Value(post.contentFormat.index),
                contentWarning: Value(post.contentWarning),
                sourceEventId: Value(post.eventId),
                sourceAddress: Value(post.address),
                mediaKind: Value(post.mediaKind.index),
                publishedAt: Value(post.publishedAt),
                sourceCreatedAt: Value(post.createdAt),
                discoveredAt: stored?.discoveredAt ?? now,
                readAt: Value(stored?.readAt),
                starred: Value(stored?.starred ?? false),
              ),
            );
        await (_database.delete(
          _database.articleAttachments,
        )..where((row) => row.articleId.equals(id))).go();
        for (var index = 0; index < post.attachments.length; index++) {
          final attachment = post.attachments[index];
          await _database
              .into(_database.articleAttachments)
              .insert(
                ArticleAttachmentsCompanion.insert(
                  id: stableContentId(id, '$index:${attachment.url}'),
                  articleId: id,
                  position: index,
                  url: attachment.url,
                  mimeType: Value(attachment.mimeType),
                  previewUrl: Value(attachment.previewUrl),
                  alt: Value(attachment.alt),
                  width: Value(attachment.width),
                  height: Value(attachment.height),
                  durationMs: Value(attachment.durationMs),
                  fallbackUrls: Value(
                    attachment.fallbackUrls.isEmpty
                        ? null
                        : jsonEncode(attachment.fallbackUrls),
                  ),
                ),
              );
        }
        searchItems.add(
          SearchIndexEntry(
            entityId: id,
            kind: 'article',
            title: post.title,
            body: '${post.summary ?? ''} ${plainText(post.content)}',
            feedTitle: title,
          ),
        );
      }
      await _database.removeOrphanNostrAudio(feed.id);
      await _database.indexSearchItems(searchItems);
      return added.length;
    });
  }

  Future<Map<String, DateTime>> _rememberDeletions(
    String feedId,
    NostrRefreshData data,
    Iterable<Article> existing,
  ) async {
    final table = _database.nostrDeletions;
    final incoming = {
      for (final entry in data.deletedEvents.entries)
        'e:${entry.key}': entry.value,
      for (final entry in data.deletedAddresses.entries)
        'a:${entry.key}': entry.value,
    };
    final targets = {
      ...incoming.keys,
      for (final post in data.posts) ...[
        'e:${post.eventId}',
        if (post.address case final address?) 'a:$address',
      ],
      for (final article in existing) ...[
        if (article.sourceEventId case final event?) 'e:$event',
        if (article.sourceAddress case final address?) 'a:$address',
      ],
    }.toList();
    final known = <String, DateTime>{};
    for (final chunk in AppDatabase.idBatches(targets)) {
      final rows =
          await (_database.select(table)..where(
                (row) => row.feedId.equals(feedId) & row.target.isIn(chunk),
              ))
              .get();
      for (final row in rows) {
        known[row.target] = row.deletedAt;
      }
    }
    final updates = <NostrDeletionsCompanion>[
      for (final entry in incoming.entries)
        if (known[entry.key]?.isBefore(entry.value) ?? true)
          NostrDeletionsCompanion.insert(
            feedId: feedId,
            target: entry.key,
            deletedAt: entry.value,
          ),
    ];
    if (updates.isNotEmpty) {
      await _database.batch(
        (batch) => batch.insertAllOnConflictUpdate(table, updates),
      );
      for (final row in updates) {
        known[row.target.value] = row.deletedAt.value;
      }
    }
    return known;
  }

  Future<void> _replaceRelays(String feedId, Iterable<Uri> relays) async {
    await (_database.delete(
      _database.nostrRelays,
    )..where((row) => row.feedId.equals(feedId))).go();
    for (final relay in relays) {
      await _database
          .into(_database.nostrRelays)
          .insert(
            NostrRelaysCompanion.insert(feedId: feedId, url: relay.toString()),
          );
    }
  }

  List<Uri> _preferredRelays(Iterable<String> candidates) {
    final result = <Uri>[];
    for (final raw in [...candidates, ..._defaultNostrRelays]) {
      final relay = normalizeNostrRelay(raw);
      if (relay != null && !result.contains(relay)) result.add(relay);
      if (result.length == 4) break;
    }
    return result;
  }

  String _abbreviatedKey(String publicKey) {
    final npub = encodeNpub(publicKey);
    return '${npub.substring(0, 12)}…${npub.substring(npub.length - 6)}';
  }
}

enum _RelayEventBucket {
  profile(5),
  relays(5),
  deletions(200),
  posts(200);

  const _RelayEventBucket(this.limit);

  final int limit;

  static _RelayEventBucket? forKind(Object? kind) => switch (kind) {
    0 => profile,
    10002 => relays,
    5 => deletions,
    final int value when nostrPostKinds.contains(value) => posts,
    _ => null,
  };
}

enum _RelayCompletion {
  endOfStoredEvents,
  closed,
  disconnected,
  limitReached,
  timedOut,
}
