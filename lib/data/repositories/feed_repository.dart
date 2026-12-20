import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:uuid/uuid.dart';

import '../../core/constants.dart';
import '../../core/errors.dart';
import '../../core/feed_category.dart';
import '../../core/feed_identity.dart';
import '../../core/formatters.dart';
import '../../core/progress_operation.dart';
import '../../core/url_identity.dart';
import '../../core/youtube_support.dart';
import '../../domain/feed_models.dart';
import '../database/app_database.dart';
import '../database/stored_item.dart';
import '../network/safe_network_client.dart';
import '../parsing/feed_parser.dart';
import '../security/private_feed_store.dart';
import 'article_cache.dart';
import 'nostr_repository.dart';

const _maxDiscoveredFeedCandidates = 5;
const _privateAccessChanged = FeedParseException(
  'Private access changed while this request was running. Try again.',
);

final class RefreshAllResult {
  const RefreshAllResult({
    required this.failedFeeds,
    required this.newEpisodes,
    required this.newArticles,
  });

  final int newEpisodes;
  final int newArticles;

  final int failedFeeds;
}

final class FeedRepository {
  FeedRepository({
    required AppDatabase database,
    required SafeNetworkClient network,
    required PrivateFeedStore privateFeeds,
    NostrRepository? nostr,
    ArticleCache? articleCache,
  }) : _database = database,
       _network = network,
       _privateFeeds = privateFeeds,
       _nostr = nostr ?? NostrRepository(database: database, network: network),
       _articleCache = articleCache;

  final AppDatabase _database;
  final SafeNetworkClient _network;
  final PrivateFeedStore _privateFeeds;
  final NostrRepository _nostr;
  final ArticleCache? _articleCache;
  final Uuid _uuid = const Uuid();
  final Map<String, ({Future<List<String>> future, bool unconditional})>
  _feedDeletions = {};
  final Map<(String, DateTime), Future<bool>> _refreshes = {};
  final Map<String, Future<void>> _subscriptionWrites = {};
  Future<Map<String, Feed>>? _privateFeedsByIdentity;

  /// Loads and parses a podcast without creating or changing a subscription.
  Future<PodcastPreview> loadPodcastPreview(
    String rawAddress, {
    Duration totalTimeout = AppConstants.feedRefreshTimeout,
  }) async {
    final initial = _network.normalizeHttps(Uri.parse(rawAddress.trim()));
    final resolved = await _resolveFeedDocument(
      initial,
      const <String, String>{},
      totalTimeout,
      kind: FeedKind.podcast,
    );
    final feed = resolved.prepared.feed;
    if (!resolved.prepared.hasPodcastContent) {
      throw const FeedParseException('That address is not a podcast feed.');
    }
    final movedTo = resolved.document.permanentRedirectTarget;
    final url =
        movedTo != null &&
            await _feedByAddress(resolved.refreshUrl, const {}) == null
        ? movedTo
        : resolved.refreshUrl;
    return (feedUrl: url, feed: feed);
  }

  Future<Feed> subscribe(
    String rawAddress, {
    String? username,
    String? password,
    String? bearerToken,
    bool forcePrivate = false,
    FeedKind? expectedKind,
    String? category,
    Duration totalTimeout = AppConstants.feedRefreshTimeout,
  }) async {
    final initial = _network.normalizeHttps(Uri.parse(rawAddress.trim()));
    final headers = _authenticationHeaders(
      username: username,
      password: password,
      bearerToken: bearerToken,
    );
    // Query parameters frequently contain signed-feed credentials. Callers
    // can force the same treatment for credentials embedded in an opaque path.
    final requestedPrivate =
        forcePrivate ||
        headers.isNotEmpty ||
        feedUrlMayContainCredentials(initial);
    final resolved = await _resolveFeedDocument(
      initial,
      headers,
      totalTimeout,
      kind: expectedKind,
    );
    if (expectedKind == FeedKind.podcast &&
        !resolved.prepared.hasPodcastContent) {
      throw const FeedParseException('That address is not a podcast feed.');
    }
    final document = resolved.document;
    final redirectTarget = requestedPrivate
        ? null
        : document.permanentRedirectTarget;
    final identity = _subscriptionIdentity(
      redirectTarget ?? resolved.refreshUrl,
      resolved.refreshHeaders,
    );
    return _serializeSubscription(identity, () async {
      var storedUrl = feedUrlIdentity(
        (redirectTarget ?? resolved.refreshUrl).toString(),
      );
      final atDestination = redirectTarget == null
          ? null
          : await _database.feedByUrl(storedUrl);
      final existing =
          (await _feedByAddress(
            resolved.refreshUrl,
            resolved.refreshHeaders,
          )) ??
          atDestination;
      // Older backups could leave portable token URLs outside secure storage.
      final isPrivate =
          requestedPrivate ||
          existing?.isPrivate == true ||
          feedUrlMayContainCredentials(resolved.refreshUrl);
      var credentialRef = existing?.credentialRef;
      final needsCredential = isPrivate && credentialRef == null;
      if (needsCredential) {
        credentialRef = await _privateFeeds.save(
          PrivateFeedSecret(
            url: resolved.refreshUrl,
            headers: resolved.refreshHeaders,
          ),
        );
      }
      if (isPrivate) storedUrl = 'private://$credentialRef';

      final feedId = existing?.id ?? _uuid.v4();
      try {
        final existingKind = existing == null
            ? null
            : FeedKind.values[existing.kind];
        if (expectedKind != null &&
            existingKind != null &&
            expectedKind != existingKind) {
          throw FeedParseException(
            existingKind == FeedKind.podcast
                ? 'This address is already added as a podcast.'
                : 'This address is already added as a feed.',
          );
        }
        final prepared =
            existingKind != null && existingKind != resolved.prepared.feed.kind
            ? await _prepare(document, kind: existingKind)
            : resolved.prepared;
        await _storeParsedFeed(
          feedId: feedId,
          storedUrl: storedUrl,
          prepared: prepared,
          isPrivate: isPrivate,
          credentialRef: credentialRef,
          document: document,
          requestUrl: resolved.refreshUrl,
          operation: existing == null
              ? _FeedWrite.create
              : _FeedWrite.subscribe,
          expectedRevision: isPrivate ? existing?.updatedAt : null,
          initialCategory: normalizeFeedCategory(category),
        );
      } on Object catch (error, stackTrace) {
        if (needsCredential && credentialRef != null) {
          await _deleteCredential(credentialRef);
        }
        Error.throwWithStackTrace(error, stackTrace);
      }
      final storedFeed = await _database.feedById(feedId);
      if (storedFeed == null) throw const _FeedNoLongerExists();
      if (existing != null &&
          (existing.credentialRef != storedFeed.credentialRef ||
              existing.isPrivate != storedFeed.isPrivate)) {
        await _articleCache?.reconcile();
      }
      if (needsCredential && storedFeed.credentialRef == credentialRef) {
        (await _privateFeedIndex())[identity] = storedFeed;
      }
      return storedFeed;
    });
  }

  Future<Episode> cachePodcastPreviewEpisode({
    required PodcastSearchResult podcast,
    required PodcastPreview preview,
    required ParsedEpisode episode,
  }) => _serializeSubscription(
    _subscriptionIdentity(preview.feedUrl, const {}),
    () async {
      final matched = await _feedByAddress(preview.feedUrl, const {});
      String? newCredential;
      try {
        return await _database.transaction(() async {
          final details = preview.feed;
          final storedUrl = feedUrlIdentity(preview.feedUrl.toString());
          final existingFeed = matched == null
              ? await _database.feedByUrl(storedUrl)
              : await _database.feedById(matched.id);
          if (matched != null &&
              (existingFeed == null ||
                  existingFeed.credentialRef != matched.credentialRef)) {
            throw const _FeedNoLongerExists();
          }
          if (existingFeed != null &&
              _feedDeletions.containsKey(existingFeed.id)) {
            throw const _FeedNoLongerExists();
          }
          if (existingFeed != null &&
              existingFeed.kind != FeedKind.podcast.index) {
            throw const FeedParseException(
              'This address is already added as a feed.',
            );
          }
          final private =
              existingFeed?.isPrivate ??
              (feedUrlMayContainCredentials(preview.feedUrl) ||
                  feedUrlMayContainCredentials(podcast.feedUrl));
          final feedId = existingFeed?.id ?? _uuid.v4();
          final (episodeId, existingEpisode) = (await _matchEpisodes(feedId, [
            episode,
          ], private)).single;
          if (existingEpisode != null) {
            if (existingFeed?.subscribed == false &&
                episode.transcripts.isNotEmpty) {
              await _storeTranscripts(existingEpisode.id, episode.transcripts);
            }
            return existingEpisode;
          }
          final now = DateTime.now().toUtc();
          if (existingFeed == null) {
            if (private) {
              newCredential = await _privateFeeds.save(
                PrivateFeedSecret(url: Uri.parse(storedUrl), headers: const {}),
              );
            }
            await _database
                .into(_database.feeds)
                .insert(
                  FeedsCompanion.insert(
                    id: feedId,
                    title: details.title,
                    description: Value(details.description),
                    feedUrl: private ? 'private://$newCredential' : storedUrl,
                    siteUrl: Value(details.siteUrl?.toString()),
                    imageUrl: Value(
                      (details.imageUrl ?? podcast.artworkUrl)?.toString(),
                    ),
                    author: Value(details.author ?? podcast.author),
                    category: const Value(null),
                    kind: Value(FeedKind.podcast.index),
                    protocol: Value(FeedProtocol.syndication.index),
                    subscribed: const Value(false),
                    isPrivate: Value(private),
                    credentialRef: Value(newCredential),
                    createdAt: now,
                    updatedAt: now,
                  ),
                );
          }
          final cached = await _database
              .into(_database.episodes)
              .insertReturning(
                EpisodesCompanion.insert(
                  id: episodeId,
                  feedId: feedId,
                  guid: Value(episode.guid),
                  title: episode.title,
                  description: Value(episode.description),
                  webpageUrl: Value(
                    private ? null : episode.webpageUrl?.toString(),
                  ),
                  enclosureUrl: private
                      ? 'private-media://$episodeId'
                      : episode.enclosureUrl.toString(),
                  mimeType: Value(episode.mimeType),
                  imageUrl: Value(
                    (episode.imageUrl ?? details.imageUrl ?? podcast.artworkUrl)
                        ?.toString(),
                  ),
                  chaptersUrl: Value(episode.chaptersUrl?.toString()),
                  publishedAt: Value(episode.publishedAt),
                  discoveredAt: now,
                  durationMs: Value(episode.duration?.inMilliseconds),
                  fileSize: Value(episode.fileSize),
                  explicit: Value(episode.explicit),
                  automationApplied: const Value(true),
                ),
              );
          await _storeTranscripts(episodeId, episode.transcripts);
          if (private) {
            await _writePrivateMedia(feedId, {episodeId: episode.enclosureUrl});
          }
          return cached;
        });
      } on Object {
        if (newCredential case final ref?) await _deleteCredential(ref);
        rethrow;
      } finally {
        if (newCredential != null) invalidatePrivateFeedIndex();
      }
    },
  );

  Future<void> updatePrivateAccess(
    String feedId,
    String rawAddress, {
    String? username,
    String? password,
    String? bearerToken,
    Duration totalTimeout = AppConstants.feedRefreshTimeout,
  }) async {
    final feed = await _database.feedById(feedId);
    if (feed == null || !feed.isPrivate) {
      throw const FormatException('This is not a private subscription.');
    }
    return _replaceSource(
      feed,
      rawAddress,
      headers: _authenticationHeaders(
        username: username,
        password: password,
        bearerToken: bearerToken,
      ),
      totalTimeout: totalTimeout,
    );
  }

  Future<void> _replaceSource(
    Feed feed,
    String rawAddress, {
    Map<String, String> headers = const {},
    Duration totalTimeout = AppConstants.feedRefreshTimeout,
    bool forcePrivate = false,
    Future<void> Function()? savePreferences,
  }) async {
    final raw = rawAddress.trim();
    final parsed = Uri.tryParse(raw);
    final address = parsed?.hasScheme == true
        ? parsed
        : Uri.tryParse('https://$raw');
    if (address == null ||
        address.userInfo.isNotEmpty ||
        address.host.isEmpty) {
      throw const FeedParseException(
        'Enter a feed URL without a username or password.',
      );
    }
    final initial = _network.normalizeHttps(address);
    final kind = FeedKind.values[feed.kind];
    final resolved = await _resolveFeedDocument(
      initial,
      headers,
      totalTimeout,
      kind: kind == FeedKind.podcast ? kind : null,
    );
    if (kind == FeedKind.podcast && !resolved.prepared.hasPodcastContent) {
      throw const FeedParseException('That address is not a podcast feed.');
    }
    if (resolved.prepared.feed.kind != kind) {
      throw const FeedParseException(
        'That address is a podcast. Use Add podcast instead.',
      );
    }
    final refresh = resolved.refreshUrl;
    final target = resolved.document.permanentRedirectTarget ?? refresh;
    final private =
        forcePrivate ||
        feed.isPrivate ||
        [initial, refresh, target].any(feedUrlMayContainCredentials);
    final identity = _subscriptionIdentity(
      private ? refresh : target,
      resolved.refreshHeaders,
    );
    return _serializeSubscription(identity, () async {
      for (final url in {initial, refresh, target}) {
        final duplicate = await _feedByAddress(url, resolved.refreshHeaders);
        if (duplicate != null && duplicate.id != feed.id) {
          throw const FeedParseException(
            'This feed is already in your library.',
          );
        }
      }
      // Keep the original secret live until the new source and settings commit.
      final credentialRef = private
          ? await _privateFeeds.save(
              PrivateFeedSecret(url: refresh, headers: resolved.refreshHeaders),
            )
          : null;
      try {
        await _database.transaction(() async {
          final current = await _database.feedById(feed.id);
          if (current == null ||
              !current.subscribed ||
              _feedDeletions.containsKey(feed.id)) {
            throw const _FeedNoLongerExists();
          }
          if (current.credentialRef != feed.credentialRef) {
            throw _privateAccessChanged;
          }
          if (current.feedUrl != feed.feedUrl) {
            throw const FeedParseException(
              'The feed URL changed. Reopen settings and try again.',
            );
          }
          await savePreferences?.call();
          await _storeParsedFeed(
            feedId: feed.id,
            storedUrl: private
                ? 'private://$credentialRef'
                : feedUrlIdentity(target.toString()),
            prepared: resolved.prepared,
            isPrivate: private,
            credentialRef: credentialRef,
            document: resolved.document,
            requestUrl: refresh,
            operation: _FeedWrite.replaceSource,
          );
        });
      } on Object {
        if (credentialRef != null) await _deleteCredential(credentialRef);
        rethrow;
      }
      if (private) invalidatePrivateFeedIndex();
      if (feed.credentialRef case final oldRef?) {
        await _deleteCredential(oldRef);
      }
      await _articleCache?.reconcile();
    });
  }

  // The same URLs can return different chapters and transcripts after a
  // sign-in change. Keep track links, playback state and downloads intact.
  Future<void> _discardPodcastExtras(String feedId) async {
    final episodes = _database.episodes;
    final ids = _database.selectOnly(episodes)
      ..addColumns([episodes.id])
      ..where(episodes.feedId.equals(feedId));
    await (_database.delete(
      _database.chapters,
    )..where((row) => row.episodeId.isInQuery(ids))).go();
    final tracks =
        await (_database.update(_database.transcripts)..where(
              (row) => row.episodeId.isInQuery(ids) & row.content.isNotNull(),
            ))
            .writeReturning(
              const TranscriptsCompanion(
                content: Value(null),
                fetchedAt: Value(null),
              ),
            );
    for (final id in tracks.map((track) => track.episodeId).toSet()) {
      await _database.indexEpisodeTranscript(id);
    }
  }

  Future<bool> refreshFeed(
    Feed requestedFeed, {
    void Function(int)? onNewItems,
    Duration totalTimeout = AppConstants.feedRefreshTimeout,
  }) async {
    final feed = await _database.feedById(requestedFeed.id);
    if (feed == null || !feed.subscribed) return false;
    if (feed.protocol == FeedProtocol.nostr.index) {
      return _nostr.refresh(
        feed,
        totalTimeout: totalTimeout,
        onNewItems: onNewItems,
      );
    }
    final key = (feed.id, feed.updatedAt);
    final active = _refreshes[key];
    if (active != null) return active;
    final refresh = _refreshFeed(
      feed,
      totalTimeout: totalTimeout,
      onNewItems: onNewItems,
    );
    _refreshes[key] = refresh;
    try {
      return await refresh;
    } finally {
      final _ = _refreshes.remove(key);
    }
  }

  Future<bool> _refreshFeed(
    Feed feed, {
    required Duration totalTimeout,
    void Function(int)? onNewItems,
  }) async {
    final previousRevision = feed.updatedAt;
    final stopwatch = Stopwatch()..start();
    try {
      Uri url;
      Map<String, String> headers = {};
      if (feed.isPrivate) {
        final secret = await _privateFeeds
            .read(feed.credentialRef ?? '')
            .timeout(totalTimeout);
        if (secret == null) {
          throw const FeedParseException(
            'Update private access in feed settings to refresh this subscription.',
          );
        }
        url = secret.url;
        headers = Map<String, String>.of(secret.headers);
      } else {
        url = Uri.parse(feed.feedUrl);
      }
      if (feed.etag != null) headers['If-None-Match'] = feed.etag!;
      if (feed.lastModified != null) {
        headers['If-Modified-Since'] = feed.lastModified!;
      }
      final remaining = totalTimeout - stopwatch.elapsed;
      if (remaining <= Duration.zero) {
        throw const NetworkException('The request timed out.');
      }
      final document = await _network.get(
        url,
        headers: headers,
        maxBytes: AppConstants.feedLimitBytes,
        totalTimeout: remaining,
      );
      if (document.statusCode == 304) {
        final now = DateTime.now().toUtc();
        final updated =
            await (_database.update(_database.feeds)..where(
                  (row) =>
                      row.id.equals(feed.id) &
                      row.subscribed.equals(true) &
                      row.updatedAt.equals(previousRevision),
                ))
                .write(
                  FeedsCompanion(
                    lastRefresh: Value(now),
                    refreshError: const Value(null),
                    updatedAt: Value(feed.nextFeedRevision(now)),
                  ),
                );
        return updated > 0 ||
            (await _database.feedById(feed.id))?.subscribed == true;
      }
      final prepared = await _prepare(
        document,
        kind: FeedKind.values[feed.kind],
      );
      final movedTo = feed.isPrivate ? null : document.permanentRedirectTarget;
      final added = await _storeParsedFeed(
        feedId: feed.id,
        storedUrl: movedTo == null
            ? feed.feedUrl
            : feedUrlIdentity(movedTo.toString()),
        prepared: prepared,
        isPrivate: feed.isPrivate,
        credentialRef: feed.credentialRef,
        document: document,
        requestUrl: url,
        operation: _FeedWrite.refresh,
        expectedRevision: previousRevision,
      );
      if (feed.notifications && added > 0) onNewItems?.call(added);
      return true;
    } on _StaleFeedRefresh {
      // A newer refresh or settings write already won. Its state is the result
      // callers should observe, so the obsolete response is a successful no-op.
      return true;
    } on Object catch (error) {
      await _recordRefreshError(
        feed.id,
        error is TimeoutException
            ? 'The request timed out.'
            : friendlyError(error),
        previousRevision: previousRevision,
      );
      return false;
    }
  }

  Future<RefreshAllResult> refreshAll({
    Duration? budget,
    DateTime? dueAt,
    Duration? minimumAge,
    int maxConcurrent = 4,
    ProgressCallback? onProgress,
  }) async {
    if (maxConcurrent < 1 || maxConcurrent > 4) {
      throw ArgumentError.value(maxConcurrent, 'maxConcurrent');
    }
    if ((dueAt == null) != (minimumAge == null) ||
        (minimumAge != null && minimumAge <= Duration.zero)) {
      throw ArgumentError('dueAt and a positive minimumAge must be combined.');
    }
    final stopwatch = Stopwatch()..start();
    final query = _database.select(_database.feeds)
      ..where((row) => row.subscribed.equals(true));
    if (dueAt != null) {
      final refreshBefore = dueAt.subtract(minimumAge!);
      query.where(
        (row) =>
            row.lastRefresh.isNull() |
            row.lastRefresh.isSmallerOrEqualValue(refreshBefore) |
            row.lastRefresh.isBiggerThanValue(dueAt),
      );
    }
    query.orderBy([
      (row) => OrderingTerm.asc(row.lastRefresh),
      (row) => OrderingTerm.asc(row.id),
    ]);
    final feeds = await query.get();
    var next = 0;
    var completed = 0;
    var failed = 0;
    var newEpisodes = 0;
    var newArticles = 0;
    onProgress?.call(0, feeds.length);
    Future<void> worker() async {
      while (next < feeds.length) {
        final remaining = budget == null ? null : budget - stopwatch.elapsed;
        if (remaining != null && remaining <= Duration.zero) return;
        final feed = feeds[next++];
        final timeout =
            remaining == null || remaining > AppConstants.feedRefreshTimeout
            ? AppConstants.feedRefreshTimeout
            : remaining;
        try {
          // Only the request that commits new rows counts them. A coalesced
          // refresh, a stale worker, or an unrelated local write adds nothing.
          final success = await refreshFeed(
            feed,
            totalTimeout: timeout,
            onNewItems: (count) {
              if (feed.kind == FeedKind.podcast.index) {
                newEpisodes += count;
              } else {
                newArticles += count;
              }
            },
          );
          if (!success) failed++;
        } on Object {
          // A feed's storage or refresh failure must not stop the other feeds.
          failed++;
        }
        onProgress?.call(++completed, feeds.length);
      }
    }

    await Future.wait(
      List.generate(maxConcurrent.clamp(0, feeds.length), (_) => worker()),
    );
    return RefreshAllResult(
      failedFeeds: failed,
      newEpisodes: newEpisodes,
      newArticles: newArticles,
    );
  }

  Future<List<String>> deleteFeed(String feedId) => _deleteFeed(feedId);

  Future<List<String>> _deleteFeed(
    String feedId, {
    bool onlyIfUnsubscribed = false,
  }) async {
    final removed = <String>[];
    while (true) {
      final active = _feedDeletions[feedId];
      if (active != null) {
        if (onlyIfUnsubscribed || active.unconditional) {
          return removed.isEmpty
              ? active.future
              : [...removed, ...await active.future];
        }
        try {
          removed.addAll(await active.future);
        } on Object {
          // Proceed with the unconditional delete after a conditional prune.
        }
        continue;
      }
      final deletion = _deleteOrRetainFeed(
        feedId,
        onlyIfUnsubscribed: onlyIfUnsubscribed,
      );
      final entry = (future: deletion, unconditional: !onlyIfUnsubscribed);
      _feedDeletions[feedId] = entry;
      try {
        final result = await deletion;
        return removed.isEmpty ? result : [...removed, ...result];
      } finally {
        _feedDeletions.remove(feedId);
      }
    }
  }

  Future<void> pruneUnsubscribedFeeds() async {
    final feeds = _database.feeds;
    // A retained feed may still contain individual items that lost their
    // last bookmark, save or queue entry. Recheck each feed in its transaction.
    final ids =
        await (_database.selectOnly(feeds)
              ..addColumns([feeds.id])
              ..where(feeds.subscribed.equals(false)))
            .map((row) => row.read(feeds.id)!)
            .get();
    try {
      for (final id in ids) {
        await _deleteFeed(id, onlyIfUnsubscribed: true);
      }
    } finally {
      await _articleCache?.reconcile();
    }
  }

  Future<List<String>> _deleteOrRetainFeed(
    String feedId, {
    bool onlyIfUnsubscribed = false,
  }) async {
    var removedEpisodeIds = const <String>[];
    var isPrivate = false;
    var deletedFeed = false;
    var removedArticles = 0;
    String? deletedCredential;
    await _database.transaction(() async {
      final feed = await _database.feedById(feedId);
      if (feed == null || (onlyIfUnsubscribed && feed.subscribed)) return;
      isPrivate = feed.isPrivate;
      final episodes = _database.episodes;
      final articles = _database.articles;
      final feedEpisodes = episodes.feedId.equals(feedId);
      final feedArticles = articles.feedId.equals(feedId);
      final removableEpisodes =
          feedEpisodes & _database.episodeHasLibraryState(episodes).not();
      final episodeIds = _database.selectOnly(episodes)
        ..addColumns([episodes.id]);
      removedEpisodeIds = await (episodeIds..where(removableEpisodes))
          .map((row) => row.read(episodes.id)!)
          .get();
      await _database.customStatement(
        "DELETE FROM search_documents WHERE (kind = 'feed' AND entity_id = ?) "
        "OR (kind = 'article' AND entity_id IN "
        '(SELECT id FROM articles WHERE feed_id = ? AND starred = 0))',
        [feedId, feedId],
      );
      if (removedEpisodeIds.isNotEmpty) {
        await _database.deleteSearchDocuments('episode', removedEpisodeIds);
        await (_database.delete(
          episodes,
        )..where((_) => removableEpisodes)).go();
      }
      removedArticles = await (_database.delete(
        articles,
      )..where((row) => feedArticles & row.starred.equals(false))).go();
      final hasEpisodes =
          await (_database.selectOnly(episodes)
                ..addColumns([episodes.id])
                ..where(feedEpisodes)
                ..limit(1))
              .getSingleOrNull();
      final hasArticles =
          await (_database.selectOnly(articles)
                ..addColumns([articles.id])
                ..where(feedArticles)
                ..limit(1))
              .getSingleOrNull();
      final now = DateTime.now().toUtc();
      final revision = onlyIfUnsubscribed
          ? feed.preferenceRevision
          : feed.nextPreferenceRevision(now);
      if (hasEpisodes == null && hasArticles == null) {
        final links = _database.subscriptionLinks;
        await (_database.update(
          links,
        )..where((row) => row.feedId.equals(feedId))).write(
          SubscriptionLinksCompanion(
            feedId: const Value(null),
            removedMs: Value(revision),
          ),
        );
        await _database
            .into(links)
            .insert(
              SubscriptionLink(
                sourceKey: feed.subscriptionKey,
                removedMs: revision,
              ),
              mode: InsertMode.insertOrReplace,
            );
        await (_database.delete(
          _database.feeds,
        )..where((row) => row.id.equals(feedId))).go();
        deletedFeed = true;
        deletedCredential = feed.credentialRef;
        return;
      }
      if (onlyIfUnsubscribed) return;
      await (_database.update(
        _database.feeds,
      )..where((row) => row.id.equals(feedId))).write(
        FeedsCompanion(
          preferencesUpdatedMs: Value(revision),
          subscribed: const Value(false),
          notifications: const Value(false),
          autoDownload: const Value(false),
          autoQueue: const Value(false),
          updatedAt: Value(feed.nextFeedRevision(now)),
        ),
      );
    });
    if (isPrivate) {
      for (final episodeId in removedEpisodeIds) {
        try {
          await _privateFeeds.deleteMediaUrl(episodeId);
        } on Object {
          // Secure storage cleanup is best effort after the commit.
        }
      }
      if (deletedCredential case final credential?) {
        invalidatePrivateFeedIndex();
        await _deleteCredential(credential);
      }
    }
    if (!onlyIfUnsubscribed && (deletedFeed || removedArticles > 0)) {
      await _articleCache?.reconcile();
    }
    return removedEpisodeIds;
  }

  Future<Feed> resubscribe(Feed feed) async {
    if (feed.subscribed) return feed;
    if (feed.protocol == FeedProtocol.nostr.index) {
      return _nostr.subscribe(feed.feedUrl);
    }
    if (!feed.isPrivate) return subscribe(feed.feedUrl);
    final updated = await _database.transaction(() async {
      final current = await _database.feedById(feed.id);
      if (current == null || _feedDeletions.containsKey(feed.id)) {
        throw const _FeedNoLongerExists();
      }
      if (current.subscribed) return current;
      final now = DateTime.now().toUtc();
      final changed = current.copyWith(
        subscribed: true,
        preferencesUpdatedMs: Value(current.nextPreferenceRevision(now)),
        etag: const Value(null),
        lastModified: const Value(null),
        updatedAt: current.nextFeedRevision(now),
      );
      await _database.update(_database.feeds).replace(changed);
      return changed;
    });
    await refreshFeed(updated);
    final current = await _database.feedById(feed.id);
    if (current == null || !current.subscribed) {
      throw const _FeedNoLongerExists();
    }
    return current;
  }

  Future<void> markArticleRead(String articleId, {required bool read}) {
    return (_database.update(
      _database.articles,
    )..where((row) => row.id.equals(articleId))).write(
      ArticlesCompanion(readAt: Value(read ? DateTime.now().toUtc() : null)),
    );
  }

  Future<void> markAllArticlesRead({String? feedId, String? category}) async {
    if (feedId != null && category != null) {
      throw ArgumentError('Choose a feed or category, not both.');
    }
    final categoryIdentity = feedCategoryIdentity(category);
    if (category != null && categoryIdentity == null) {
      throw ArgumentError.value(category, 'category', 'Category is empty');
    }
    if (feedId == null && categoryIdentity == null) {
      await _database.customUpdate(
        'UPDATE articles SET read_at = ? WHERE read_at IS NULL '
        'AND EXISTS (SELECT 1 FROM feeds WHERE feeds.id = articles.feed_id '
        'AND feeds.subscribed = 1)',
        variables: [Variable(DateTime.now().toUtc())],
        updates: {_database.articles},
      );
      return;
    }
    if (categoryIdentity != null) {
      await _database.transaction(() async {
        final feeds = _database.feeds;
        final labels =
            await (_database.selectOnly(feeds)
                  ..addColumns([feeds.id, feeds.category])
                  ..where(
                    feeds.subscribed.equals(true) &
                        feeds.kind.equals(FeedKind.reader.index),
                  ))
                .get();
        final ids = [
          for (final row in labels)
            if (matchesFeedCategory(row.read(feeds.category), categoryIdentity))
              row.read(feeds.id)!,
        ];
        if (ids.isEmpty) return;
        await _database.customUpdate(
          'UPDATE articles SET read_at = ? WHERE read_at IS NULL '
          'AND feed_id IN (SELECT value FROM json_each(?))',
          variables: [
            Variable(DateTime.now().toUtc()),
            Variable(jsonEncode(ids)),
          ],
          updates: {_database.articles},
        );
      });
      return;
    }
    final query = _database.update(_database.articles)
      ..where((row) {
        final unread = row.readAt.isNull();
        return unread & row.feedId.equals(feedId!);
      });
    await query.write(ArticlesCompanion(readAt: Value(DateTime.now().toUtc())));
  }

  Future<void> starEpisode(String episodeId, {required bool starred}) {
    return (_database.update(_database.episodes)
          ..where((row) => row.id.equals(episodeId)))
        .write(EpisodesCompanion(starred: Value(starred)));
  }

  Future<void> updateFeedSettings(
    String feedId, {
    required bool autoDownload,
    required int autoDownloadLimit,
    required bool notifications,
    required int introSkipMs,
    required int outroSkipMs,
    required bool autoQueue,
    required String? category,
    ({String from, String to, bool forcePrivate})? addressChange,
  }) async {
    Future<void> savePreferences() async {
      final current = await _database.feedById(feedId);
      if (current == null) return;
      final normalizedCategory = current.kind == FeedKind.reader.index
          ? normalizeFeedCategory(category)
          : null;
      final downloadLimit = autoDownloadLimit.clamp(1, 10);
      final intro = introSkipMs.clamp(0, 600000);
      final outro = outroSkipMs.clamp(0, 600000);
      if (current.autoDownload == autoDownload &&
          current.autoDownloadLimit == downloadLimit &&
          current.notifications == notifications &&
          current.introSkipMs == intro &&
          current.outroSkipMs == outro &&
          current.autoQueue == autoQueue &&
          current.category == normalizedCategory) {
        return;
      }
      final now = DateTime.now().toUtc();
      await (_database.update(
        _database.feeds,
      )..where((row) => row.id.equals(feedId))).write(
        FeedsCompanion(
          autoDownload: Value(autoDownload),
          autoDownloadLimit: Value(downloadLimit),
          notifications: Value(notifications),
          introSkipMs: Value(intro),
          outroSkipMs: Value(outro),
          autoQueue: Value(autoQueue),
          category: Value(normalizedCategory),
          preferencesUpdatedMs: Value(current.nextPreferenceRevision(now)),
          updatedAt: Value(current.nextFeedRevision(now)),
        ),
      );
    }

    if (addressChange == null) return _database.transaction(savePreferences);
    final feed = await _database.feedById(feedId);
    if (feed == null ||
        !feed.subscribed ||
        feed.isPrivate ||
        feed.protocol != FeedProtocol.syndication.index ||
        feed.feedUrl != addressChange.from) {
      throw const FeedParseException(
        'This subscription changed. Reopen settings and try again.',
      );
    }
    return _replaceSource(
      feed,
      addressChange.to,
      forcePrivate: addressChange.forcePrivate,
      savePreferences: savePreferences,
    );
  }

  Future<int> updateFeedCategories(
    Iterable<String> feedIds,
    String? category,
  ) async {
    final ids = feedIds.toSet();
    if (ids.isEmpty) return 0;
    return _changeCategories(
      normalizeFeedCategory(category),
      (feed) => ids.contains(feed.id),
    );
  }

  Future<int> renameFeedCategory(String currentName, String newName) async {
    final identity = feedCategoryIdentity(currentName);
    final renamed = normalizeFeedCategory(newName);
    if (identity == null || renamed == null) return 0;
    return _changeCategories(
      renamed,
      (feed) => feedCategoryIdentity(feed.category) == identity,
    );
  }

  Future<int> _changeCategories(String? category, bool Function(Feed) matches) {
    return _database.transaction(() async {
      final readerFeeds = await (_database.select(
        _database.feeds,
      )..where((row) => row.kind.equals(FeedKind.reader.index))).get();
      final changes = readerFeeds
          .where((feed) => matches(feed) && feed.category != category)
          .toList();
      if (changes.isEmpty) return 0;
      final now = DateTime.now().toUtc();
      await _database.batch((batch) {
        for (final feed in changes) {
          batch.update(
            _database.feeds,
            FeedsCompanion(
              category: Value(category),
              preferencesUpdatedMs: Value(feed.nextPreferenceRevision(now)),
              updatedAt: Value(feed.nextFeedRevision(now)),
            ),
            where: (row) => row.id.equals(feed.id),
          );
        }
      });
      return changes.length;
    });
  }

  Future<_ResolvedFeed> _resolveFeedDocument(
    Uri address,
    Map<String, String> headers,
    Duration totalTimeout, {
    FeedKind? kind,
  }) async {
    final stopwatch = Stopwatch()..start();
    final directYouTubeFeed = directYouTubeFeedUri(address);
    final requestAddress = directYouTubeFeed ?? address;
    final requestHeaders = sameOrigin(address, requestAddress)
        ? headers
        : const <String, String>{};
    final document = await _network.get(
      requestAddress,
      headers: requestHeaders,
      maxBytes: AppConstants.feedLimitBytes,
      totalTimeout: totalTimeout,
    );
    try {
      final prepared = await _prepare(document, kind: kind);
      return _ResolvedFeed(document, requestAddress, requestHeaders, prepared);
    } on FeedParseException {
      final html = html_parser.parse(document.text);
      final base =
          resolveWebUri(
            html.querySelector('base')?.attributes['href'],
            document.url,
          ) ??
          document.url;
      final urls = <Uri>{};
      for (final link in html.querySelectorAll('link[rel][href]')) {
        final rel = link.attributes['rel']!.toLowerCase().split(RegExp(r'\s+'));
        final type = link.attributes['type']
            ?.split(';')
            .first
            .trim()
            .toLowerCase();
        if (!rel.contains('alternate') ||
            !const {
              'application/rss+xml',
              'application/atom+xml',
              'application/feed+json',
              'application/json',
            }.contains(type)) {
          continue;
        }
        final url = resolveWebUri(link.attributes['href'], base);
        if (url != null) urls.add(url);
      }
      final discoveredYouTubeFeed = discoverYouTubeFeedUri(
        document.url,
        document.text,
      );
      if (discoveredYouTubeFeed != null &&
          discoveredYouTubeFeed != requestAddress) {
        urls.add(discoveredYouTubeFeed);
      }
      urls.remove(requestAddress);
      if (urls.isEmpty) {
        throw const FeedParseException(
          'No RSS, Atom, or JSON Feed was found on that page.',
        );
      }
      TrickleException? firstFailure;
      for (final candidate in urls.take(_maxDiscoveredFeedCandidates)) {
        final remaining = totalTimeout - stopwatch.elapsed;
        if (remaining <= Duration.zero) {
          throw const NetworkException('The request timed out.');
        }
        final candidateHeaders = sameOrigin(requestAddress, candidate)
            ? requestHeaders
            : const <String, String>{};
        try {
          final feedDocument = await _network.get(
            candidate,
            headers: candidateHeaders,
            maxBytes: AppConstants.feedLimitBytes,
            totalTimeout: remaining,
          );
          final prepared = await _prepare(feedDocument, kind: kind);
          if (kind == FeedKind.podcast && !prepared.hasPodcastContent) {
            throw const FeedParseException(
              'That address is not a podcast feed.',
            );
          }
          return _ResolvedFeed(
            feedDocument,
            candidate,
            candidateHeaders,
            prepared,
          );
        } on TrickleException catch (error) {
          firstFailure ??= error;
        }
      }
      throw firstFailure!;
    }
  }

  Future<int> _storeParsedFeed({
    required String feedId,
    required String storedUrl,
    required _PreparedFeed prepared,
    required bool isPrivate,
    required String? credentialRef,
    required NetworkDocument document,
    required Uri requestUrl,
    required _FeedWrite operation,
    String? initialCategory,
    DateTime? expectedRevision,
  }) async {
    final parsed = prepared.feed;
    final now = DateTime.now().toUtc();
    var pruneArticleCache = false;
    final added = await _database.transaction(() async {
      final searchItems = <SearchIndexEntry>[
        SearchIndexEntry(
          entityId: feedId,
          kind: 'feed',
          title: parsed.title,
          body: prepared.feedBody,
          feedTitle: parsed.title,
        ),
      ];
      final effectiveFeed = await _database.feedById(feedId);
      if ((operation != _FeedWrite.create &&
              (_feedDeletions.containsKey(feedId) || effectiveFeed == null)) ||
          ((operation == _FeedWrite.refresh ||
                  operation == _FeedWrite.replaceSource) &&
              effectiveFeed?.subscribed != true)) {
        throw const _FeedNoLongerExists();
      }
      // A restore may have made this address private while a public request
      // was in flight, even if both feed timestamps are the same.
      if (!isPrivate && effectiveFeed?.isPrivate == true) {
        throw const _StaleFeedRefresh();
      }
      if (expectedRevision != null &&
          effectiveFeed?.updatedAt != expectedRevision) {
        throw const _StaleFeedRefresh();
      }
      if (operation == _FeedWrite.create &&
          effectiveFeed != null &&
          effectiveFeed.feedUrl != storedUrl) {
        throw const FeedParseException('This feed changed. Try again.');
      }
      if (effectiveFeed != null && effectiveFeed.kind != parsed.kind.index) {
        throw const FeedParseException('This feed changed. Try again.');
      }
      final kind = parsed.kind;
      // Don't merge separate library records if both URLs already exist.
      final existingAddress = !isPrivate && storedUrl != effectiveFeed?.feedUrl
          ? await _database.feedByUrl(storedUrl)
          : null;
      final conflict = existingAddress != null && existingAddress.id != feedId;
      if (conflict &&
          (operation == _FeedWrite.replaceSource || effectiveFeed == null)) {
        throw const FeedParseException('This feed is already in your library.');
      }
      final effectiveUrl = conflict ? effectiveFeed!.feedUrl : storedUrl;
      final validatorUrl = isPrivate
          ? feedUrlIdentity(requestUrl.toString())
          : effectiveUrl;
      final keepValidators =
          validatorUrl == feedUrlIdentity(document.url.toString());
      final updatedAt = effectiveFeed == null
          ? now
          : effectiveFeed.nextFeedRevision(now);
      final privateMedia = <String, Uri>{};
      if (isPrivate && effectiveFeed?.isPrivate == false) {
        privateMedia.addAll(await _database.protectFeedItems(feedId, kind));
      }
      if (kind == FeedKind.podcast &&
          effectiveFeed != null &&
          effectiveFeed.credentialRef != credentialRef) {
        await _discardPodcastExtras(feedId);
      }
      await _database
          .into(_database.feeds)
          .insertOnConflictUpdate(
            FeedsCompanion.insert(
              id: feedId,
              title: parsed.title,
              description: Value(parsed.description),
              feedUrl: effectiveUrl,
              addressUpdatedMs: operation == _FeedWrite.replaceSource
                  ? Value(effectiveFeed!.nextAddressRevision(now))
                  : const Value.absent(),
              siteUrl: Value(parsed.siteUrl?.toString()),
              imageUrl: Value(
                parsed.imageUrl?.toString() ??
                    (operation == _FeedWrite.replaceSource
                        ? null
                        : effectiveFeed?.imageUrl),
              ),
              author: Value(parsed.author),
              category: Value(
                kind == FeedKind.reader
                    ? initialCategory ?? effectiveFeed?.category
                    : null,
              ),
              kind: Value(kind.index),
              protocol: Value(
                effectiveFeed?.protocol ?? FeedProtocol.syndication.index,
              ),
              subscribed: const Value(true),
              isPrivate: Value(isPrivate),
              credentialRef: Value(credentialRef),
              etag: Value(keepValidators ? document.header('etag') : null),
              lastModified: Value(
                keepValidators ? document.header('last-modified') : null,
              ),
              lastRefresh: Value(now),
              refreshError: const Value(null),
              autoDownload: Value(effectiveFeed?.autoDownload ?? false),
              autoDownloadLimit: Value(effectiveFeed?.autoDownloadLimit ?? 3),
              notifications: Value(effectiveFeed?.notifications ?? false),
              introSkipMs: Value(effectiveFeed?.introSkipMs ?? 0),
              outroSkipMs: Value(effectiveFeed?.outroSkipMs ?? 0),
              autoQueue: Value(effectiveFeed?.autoQueue ?? false),
              preferencesUpdatedMs: Value(
                FeedRevisions.forSubscription(
                  effectiveFeed,
                  now,
                  initialCategory,
                ),
              ),
              createdAt: effectiveFeed?.createdAt ?? now,
              updatedAt: updatedAt,
            ),
          );
      if (kind == FeedKind.podcast) {
        await _database.customStatement(
          "DELETE FROM search_documents WHERE kind = 'article' AND entity_id "
          'IN (SELECT id FROM articles WHERE feed_id = ?)',
          [feedId],
        );
        final removed = await (_database.delete(
          _database.articles,
        )..where((row) => row.feedId.equals(feedId))).go();
        if (removed > 0) pruneArticleCache = true;
      } else {
        await _database.customStatement(
          "DELETE FROM search_documents WHERE kind = 'episode' AND entity_id "
          'IN (SELECT id FROM episodes WHERE feed_id = ?)',
          [feedId],
        );
        await (_database.delete(
          _database.episodes,
        )..where((row) => row.feedId.equals(feedId))).go();
      }

      final int added;
      if (kind == FeedKind.podcast) {
        added = await _storeEpisodes(
          feedId,
          prepared,
          isPrivate,
          now,
          privateMedia,
          searchItems,
          // A subscription or replacement URL establishes a baseline.
          automateNewEpisodes:
              operation == _FeedWrite.refresh &&
              (effectiveFeed?.autoDownload == true ||
                  effectiveFeed?.autoQueue == true),
        );
      } else {
        final stored = await _storeArticles(
          feedId,
          prepared,
          isPrivate,
          now,
          searchItems,
        );
        added = stored.added;
        if (stored.urlsChanged) pruneArticleCache = true;
      }
      await _database.indexSearchItems(searchItems);
      if (isPrivate) await _writePrivateMedia(feedId, privateMedia);
      return added;
    });
    if (pruneArticleCache && operation != _FeedWrite.replaceSource) {
      await _articleCache?.reconcile();
    }
    return added;
  }

  // Read only incoming IDs inside the write transaction. A direct match
  // wins over an alias regardless of batch or query order.
  Future<Map<String, T>> _existingItems<T>(
    String feedId,
    FeedKind kind,
    List<_ItemKeys> keys,
    Iterable<String> legacyIds,
    Future<List<T>> Function(List<String>) fetch,
    String Function(T) id,
    String? Function(T) alias,
  ) async {
    final stored = <String, T>{};
    Future<void> load(Set<String> incoming) async {
      for (final ids in AppDatabase.idBatches(incoming.toList())) {
        for (final item in await fetch(ids)) {
          if (alias(item) case final key?) stored.putIfAbsent(key, () => item);
          stored[id(item)] = item;
        }
      }
    }

    await load({...keys.expand((key) => key.ids), ...legacyIds});
    // The publisher may round a date differently after an upgrade. Only
    // inspect missing seconds and confirm the entire identity before reuse.
    final missing = <int>{
      for (final key in keys)
        if (key.second != null && !key.ids.any(stored.containsKey)) key.second!,
    };
    if (missing.isEmpty) return stored;
    final aliases = <String, String>{};
    for (final item in await StoredItem.unaliasedAt(
      _database,
      kind,
      feedId,
      missing,
    )) {
      final media = item.needsMediaUrl
          ? await _privateFeeds.readMediaUrl(item.id)
          : item.url;
      if (kind == FeedKind.podcast && media == null) continue;
      final key = stableContentId(feedId, item.identity(media: media));
      if (!stored.containsKey(key)) aliases[key] = item.id;
    }
    await load(aliases.values.toSet());
    for (final MapEntry(key: key, value: target) in aliases.entries) {
      if (stored[target] case final match?) stored[key] = match;
    }
    return stored;
  }

  // Previews and full refreshes must agree on which saved copy owns playback
  // state. Older private IDs ignored query parameters, so verify their URLs.
  Future<List<(String, Episode?)>> _matchEpisodes(
    String feedId,
    List<ParsedEpisode> parsedEpisodes,
    bool isPrivate,
  ) async {
    final keys = [
      for (final episode in parsedEpisodes) _episodeKeys(feedId, episode),
    ];
    final legacyEpisodeIds = [
      for (final episode in parsedEpisodes)
        isPrivate ? _legacyEpisodeId(feedId, episode) : null,
    ];
    final storedEpisodes = await _existingItems<Episode>(
      feedId,
      FeedKind.podcast,
      keys,
      legacyEpisodeIds.nonNulls,
      (ids) => (_database.select(
        _database.episodes,
      )..where((row) => row.id.isIn(ids) | row.refreshId.isIn(ids))).get(),
      (row) => row.id,
      (row) => row.refreshId,
    );
    final legacyMedia = <String, Uri?>{};
    final matches = <(String, Episode?)>[];
    for (final (index, episode) in parsedEpisodes.indexed) {
      final key = keys[index];
      var existing =
          storedEpisodes[key.current] ?? storedEpisodes[key.previous];
      final legacyId = legacyEpisodeIds[index];
      if (existing == null && legacyId != null) {
        final old = storedEpisodes[legacyId];
        if (old != null && old.refreshId == null) {
          if (!legacyMedia.containsKey(legacyId)) {
            legacyMedia[legacyId] = await _privateFeeds.readMediaUrl(legacyId);
          }
          final url = legacyMedia[legacyId];
          if (url != null &&
              credentialAgnosticUrl(url) ==
                  credentialAgnosticUrl(episode.enclosureUrl)) {
            existing = old;
          }
        }
      }
      matches.add((key.current, existing));
    }
    return matches;
  }

  Future<int> _storeEpisodes(
    String feedId,
    _PreparedFeed prepared,
    bool isPrivate,
    DateTime now,
    Map<String, Uri> privateMedia,
    List<SearchIndexEntry> searchItems, {
    required bool automateNewEpisodes,
  }) async {
    final added = <String>{};
    final parsed = prepared.feed;
    final parsedEpisodes = parsed.episodes;
    final matches = await _matchEpisodes(feedId, parsedEpisodes, isPrivate);
    for (final (episodeIndex, parsedEpisode) in parsedEpisodes.indexed) {
      final (refreshId, existing) = matches[episodeIndex];
      final id = existing?.id ?? refreshId;
      if (existing == null) added.add(id);
      if (isPrivate) privateMedia[id] = parsedEpisode.enclosureUrl;
      if (existing != null &&
          existing.chaptersUrl != parsedEpisode.chaptersUrl?.toString()) {
        await (_database.delete(
          _database.chapters,
        )..where((row) => row.episodeId.equals(id))).go();
      }
      final episodeUpdate = EpisodesCompanion.insert(
        id: id,
        refreshId: Value(id == refreshId ? null : refreshId),
        feedId: feedId,
        guid: Value(parsedEpisode.guid),
        title: parsedEpisode.title,
        description: Value(parsedEpisode.description),
        webpageUrl: Value(
          isPrivate ? null : parsedEpisode.webpageUrl?.toString(),
        ),
        enclosureUrl: isPrivate
            ? 'private-media://$id'
            : parsedEpisode.enclosureUrl.toString(),
        mimeType: Value(parsedEpisode.mimeType),
        imageUrl: Value(parsedEpisode.imageUrl?.toString()),
        chaptersUrl: Value(parsedEpisode.chaptersUrl?.toString()),
        publishedAt: Value(parsedEpisode.publishedAt),
        discoveredAt: existing?.discoveredAt ?? now,
        durationMs: Value(parsedEpisode.duration?.inMilliseconds),
        fileSize: Value(
          (parsedEpisode.fileSize ?? 0) > 0 ? parsedEpisode.fileSize : null,
        ),
        explicit: Value(parsedEpisode.explicit),
        played: Value(existing?.played ?? false),
        starred: Value(existing?.starred ?? false),
        automationApplied: Value(
          existing?.automationApplied ?? !automateNewEpisodes,
        ),
        queueAutomationApplied: Value(
          existing?.queueAutomationApplied ?? false,
        ),
      );
      if (existing == null ||
          existing.copyWithCompanion(episodeUpdate) != existing) {
        await _database
            .into(_database.episodes)
            .insertOnConflictUpdate(episodeUpdate);
      }
      await _storeTranscripts(id, parsedEpisode.transcripts);
      searchItems.add(
        SearchIndexEntry(
          entityId: id,
          kind: 'episode',
          title: parsedEpisode.title,
          body: parsedEpisode.transcripts.isEmpty
              ? prepared.episodeBodies[episodeIndex]
              : await _database.episodeSearchBody(
                  id,
                  prepared.episodeBodies[episodeIndex],
                ),
          feedTitle: parsed.title,
        ),
      );
    }
    return added.length;
  }

  Future<void> _storeTranscripts(
    String id,
    List<ParsedTranscript> transcripts,
  ) async {
    final transcriptIds = <String>[];
    for (final transcript in transcripts) {
      final transcriptId = stableContentId(id, transcript.url.toString());
      transcriptIds.add(transcriptId);
      await _database
          .into(_database.transcripts)
          .insertOnConflictUpdate(
            TranscriptsCompanion.insert(
              id: transcriptId,
              episodeId: id,
              url: transcript.url.toString(),
              mimeType: Value(transcript.mimeType),
              language: Value(transcript.language),
            ),
          );
    }
    final staleTranscripts = _database.delete(_database.transcripts)
      ..where(
        (row) =>
            row.episodeId.equals(id) &
            (transcriptIds.isEmpty
                ? const Constant(true)
                : row.id.isNotIn(transcriptIds)),
      );
    await staleTranscripts.go();
  }

  Future<({int added, bool urlsChanged})> _storeArticles(
    String feedId,
    _PreparedFeed prepared,
    bool isPrivate,
    DateTime now,
    List<SearchIndexEntry> searchItems,
  ) async {
    final added = <String>{};
    var urlsChanged = false;
    final parsed = prepared.feed;
    final parsedArticles = parsed.articles;
    final keys = [
      for (final article in parsedArticles) _articleKeys(feedId, article),
    ];
    final legacyArticleIds = [
      for (final article in parsedArticles)
        if (!isPrivate ||
            article.canonicalUrl == null ||
            article.guid?.trim().isNotEmpty == true)
          null
        else
          stableContentId(
            feedId,
            articleIdentity(
              guid: null,
              canonicalUrl: null,
              publishedAt: article.publishedAt,
              title: article.title,
              legacyMilliseconds: true,
            ),
          ),
    ];
    final storedArticles = await _existingItems<Article>(
      feedId,
      FeedKind.reader,
      keys,
      legacyArticleIds.nonNulls,
      (ids) => (_database.select(
        _database.articles,
      )..where((row) => row.id.isIn(ids) | row.refreshId.isIn(ids))).get(),
      (row) => row.id,
      (row) => row.refreshId,
    );
    for (final (articleIndex, parsedArticle) in parsedArticles.indexed) {
      final refreshId = keys[articleIndex].current;
      var existing =
          storedArticles[refreshId] ??
          storedArticles[keys[articleIndex].previous];
      if (existing == null && isPrivate) {
        final legacy = storedArticles[legacyArticleIds[articleIndex]];
        if (legacy != null &&
            legacy.refreshId == null &&
            _samePrivateArticleLink(
              legacy.canonicalUrl,
              parsedArticle.canonicalUrl,
            )) {
          existing = legacy;
        }
      }
      final id = existing?.id ?? refreshId;
      if (existing == null) added.add(id);
      final keepPreview =
          !isPrivate &&
          existing?.canonicalUrl == parsedArticle.canonicalUrl?.toString();
      final articleUpdate = ArticlesCompanion.insert(
        id: id,
        refreshId: Value(id == refreshId ? null : refreshId),
        feedId: feedId,
        guid: Value(parsedArticle.guid),
        title: parsedArticle.title,
        author: Value(parsedArticle.author),
        summary: Value(parsedArticle.summary),
        contentHtml: Value(parsedArticle.contentHtml),
        canonicalUrl: Value(parsedArticle.canonicalUrl?.toString()),
        imageUrl: Value(
          parsedArticle.imageUrl?.toString() ??
              (keepPreview ? existing?.imageUrl : null),
        ),
        publishedAt: Value(parsedArticle.publishedAt),
        discoveredAt: existing?.discoveredAt ?? now,
        readAt: Value(existing?.readAt),
        starred: Value(existing?.starred ?? false),
      );
      if (existing == null ||
          existing.copyWithCompanion(articleUpdate) != existing) {
        if (existing != null &&
            existing.canonicalUrl != parsedArticle.canonicalUrl?.toString()) {
          urlsChanged = true;
        }
        await _database
            .into(_database.articles)
            .insertOnConflictUpdate(articleUpdate);
      }
      searchItems.add(
        SearchIndexEntry(
          entityId: id,
          kind: 'article',
          title: parsedArticle.title,
          body: prepared.articleBodies[articleIndex],
          feedTitle: parsed.title,
        ),
      );
    }
    return (added: added.length, urlsChanged: urlsChanged);
  }

  Future<void> _writePrivateMedia(String feedId, Map<String, Uri> media) async {
    // The SQLite write transaction already owns the feed revision. Another
    // refresh cannot commit its media or have its URLs reverted by this one.
    final previous = <String, Uri?>{};
    try {
      for (final MapEntry(key: id, value: url) in media.entries) {
        if (_feedDeletions.containsKey(feedId)) {
          throw const _FeedNoLongerExists();
        }
        final stored = await _privateFeeds.readMediaUrl(id);
        if (stored == url) continue;
        previous[id] = stored;
        await _privateFeeds.saveMediaUrl(id, url);
      }
      if (_feedDeletions.containsKey(feedId)) throw const _FeedNoLongerExists();
    } on Object catch (error, stackTrace) {
      for (final MapEntry(key: id, value: url) in previous.entries) {
        try {
          if (url == null) {
            await _privateFeeds.deleteMediaUrl(id);
          } else {
            await _privateFeeds.saveMediaUrl(id, url);
          }
        } on Object {
          // Continue restoring other media entries before rolling back SQLite.
        }
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  Future<void> _recordRefreshError(
    String feedId,
    String message, {
    required DateTime previousRevision,
  }) async {
    await (_database.update(_database.feeds)..where(
          (row) =>
              row.id.equals(feedId) &
              row.subscribed.equals(true) &
              row.updatedAt.equals(previousRevision),
        ))
        .write(
          FeedsCompanion(
            lastRefresh: Value(DateTime.now().toUtc()),
            refreshError: Value(message),
          ),
        );
  }

  Future<Feed?> _feedByAddress(Uri url, Map<String, String> headers) async {
    if (headers.isEmpty) {
      final publicFeed = await _database.feedByUrl(
        feedUrlIdentity(url.toString()),
      );
      if (publicFeed != null) return publicFeed;
    }
    final indexed =
        (await _privateFeedIndex())[_subscriptionIdentity(url, headers)];
    if (indexed == null) return null;
    final current = await _database.feedById(indexed.id);
    return current?.credentialRef == indexed.credentialRef ? current : null;
  }

  Future<Map<String, Feed>> _privateFeedIndex() async {
    final active = _privateFeedsByIdentity;
    if (active != null) return active;
    final load = _loadPrivateFeedIndex();
    _privateFeedsByIdentity = load;
    try {
      return await load;
    } on Object {
      if (identical(_privateFeedsByIdentity, load)) {
        _privateFeedsByIdentity = null;
      }
      rethrow;
    }
  }

  void invalidatePrivateFeedIndex() => _privateFeedsByIdentity = null;

  Future<Map<String, Feed>> _loadPrivateFeedIndex() async {
    final privateFeeds = await (_database.select(
      _database.feeds,
    )..where((row) => row.isPrivate.equals(true))).get();
    final result = <String, Feed>{};
    for (final feed in privateFeeds) {
      try {
        final secret = await _privateFeeds.read(feed.credentialRef ?? '');
        if (secret == null) continue;
        result.putIfAbsent(
          _subscriptionIdentity(secret.url, secret.headers),
          () => feed,
        );
      } on FormatException {
        // This one subscription can be repaired without hiding the others.
      } on TypeError {
        // Invalid credential records are equivalent to missing credentials.
      }
    }
    return result;
  }

  Future<void> _deleteCredential(String credentialRef) async {
    try {
      await _privateFeeds.delete(credentialRef);
    } on Object {
      // A credential not referenced by a feed is no longer usable by the app.
    }
  }

  Future<T> _serializeSubscription<T>(
    String identity,
    Future<T> Function() operation,
  ) async {
    final previous = _subscriptionWrites[identity];
    final done = Completer<void>();
    _subscriptionWrites[identity] = done.future;
    try {
      await previous;
      return await operation();
    } finally {
      done.complete();
      if (identical(_subscriptionWrites[identity], done.future)) {
        unawaited(_subscriptionWrites.remove(identity));
      }
    }
  }

  String _subscriptionIdentity(Uri url, Map<String, String> headers) {
    final headerEntries = headers.entries.toList()
      ..sort((left, right) {
        final keyOrder = left.key.compareTo(right.key);
        return keyOrder != 0 ? keyOrder : left.value.compareTo(right.value);
      });
    return stableContentId(
      'private-feed',
      jsonEncode([
        feedUrlIdentity(url.toString()),
        for (final entry in headerEntries) [entry.key, entry.value],
      ]),
    );
  }

  Map<String, String> _authenticationHeaders({
    String? username,
    String? password,
    String? bearerToken,
  }) {
    if (username?.isNotEmpty == true) {
      return {
        'Authorization':
            'Basic ${base64Encode(utf8.encode('$username:${password ?? ''}'))}',
      };
    }
    if (bearerToken?.isNotEmpty == true) {
      return {'Authorization': 'Bearer ${bearerToken!.trim()}'};
    }
    return <String, String>{};
  }

  Future<_PreparedFeed> _prepare(NetworkDocument document, {FeedKind? kind}) {
    return compute(_parseAndPrepareFeed, (
      source: document.text,
      url: document.url.toString(),
      kind: kind,
    ));
  }
}

final class _FeedNoLongerExists implements Exception {
  const _FeedNoLongerExists();
}

final class _StaleFeedRefresh implements Exception {
  const _StaleFeedRefresh();
}

final class _ResolvedFeed {
  const _ResolvedFeed(
    this.document,
    this.refreshUrl,
    this.refreshHeaders,
    this.prepared,
  );

  final NetworkDocument document;
  final Uri refreshUrl;
  final Map<String, String> refreshHeaders;
  final _PreparedFeed prepared;
}

enum _FeedWrite { create, subscribe, replaceSource, refresh }

final class _PreparedFeed {
  const _PreparedFeed({
    required this.feed,
    required this.feedBody,
    required this.episodeBodies,
    required this.articleBodies,
  });

  final ParsedFeed feed;
  final String feedBody;
  final List<String> episodeBodies;
  final List<String> articleBodies;

  bool get hasPodcastContent =>
      feed.episodes.isNotEmpty || feed.hasPodcastMetadata;
}

_PreparedFeed _parseAndPrepareFeed(
  ({String source, String url, FeedKind? kind}) input,
) {
  final feed = const FeedParser().parse(
    input.source,
    Uri.parse(input.url),
    kind: input.kind,
  );
  return _PreparedFeed(
    feed: feed,
    feedBody: '${feed.author ?? ''} ${plainText(feed.description)}',
    episodeBodies: [
      for (final episode in feed.episodes) plainText(episode.description),
    ],
    articleBodies: [
      for (final article in feed.articles)
        '${article.author ?? ''} ${plainText(article.contentHtml ?? article.summary)}',
    ],
  );
}

final class _ItemKeys {
  _ItemKeys(
    String feedId,
    String? guid,
    DateTime? date,
    String Function(bool) identity,
  ) : second = date != null && (guid?.trim().isEmpty ?? true)
          ? date.millisecondsSinceEpoch ~/ 1000
          : null,
      current = stableContentId(feedId, identity(false)),
      previous = (guid?.trim().isEmpty ?? true) && (date?.millisecond ?? 0) != 0
          ? stableContentId(feedId, identity(true))
          : null;
  final int? second;
  final String current;
  final String? previous;
  Iterable<String> get ids => [current, ?previous];
}

_ItemKeys _episodeKeys(String feedId, ParsedEpisode episode) => _ItemKeys(
  feedId,
  episode.guid,
  episode.publishedAt,
  (legacy) => episodeIdentity(
    legacyMilliseconds: legacy,
    guid: episode.guid,
    enclosureUrl: episode.enclosureUrl,
    publishedAt: episode.publishedAt,
    title: episode.title,
  ),
);

String? _legacyEpisodeId(String feedId, ParsedEpisode episode) =>
    episode.guid?.trim().isNotEmpty == true
    ? null
    : stableContentId(
        feedId,
        legacyPrivateEpisodeIdentity(
          enclosureUrl: episode.enclosureUrl,
          publishedAt: episode.publishedAt,
          title: episode.title,
        ),
      );

_ItemKeys _articleKeys(String feedId, ParsedArticle article) => _ItemKeys(
  feedId,
  article.guid,
  article.publishedAt,
  (legacy) => articleIdentity(
    legacyMilliseconds: legacy,
    guid: article.guid,
    canonicalUrl: article.canonicalUrl,
    publishedAt: article.publishedAt,
    title: article.title,
  ),
);

bool _samePrivateArticleLink(String? previous, Uri? current) {
  if (previous == null || current == null) return false;
  final old = Uri.tryParse(previous);
  return old != null &&
      credentialAgnosticUrl(old) == credentialAgnosticUrl(current);
}
