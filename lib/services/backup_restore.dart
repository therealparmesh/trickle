part of 'backup_service.dart';

/// Identity maps live for one atomic import, including secure-storage cleanup.
final class _BackupRestore {
  _BackupRestore(this._database, this._privateStore, this.archive);

  final AppDatabase _database;
  final PrivateFeedStore? _privateStore;
  final BackupArchive archive;
  final acceptedFeeds = <String, String>{};
  final olderSubscribedFeeds = <String>{};
  late final retainedEpisodes = _retainedEpisodeIds();
  final acceptedEpisodes = <String, String>{};
  final newerLocalFeeds = <String>{};
  final newEpisodes = <String>{};
  final articleIdentities = <String, Map<String, String>>{};
  final acceptedArticles = <String, String>{};
  final importedNostrKeys = <String, String>{};
  final feeds = <String, Feed>{};
  final backupFeedsWithEpisodes = <String>{};
  final importedAttachmentsById = <String, Map<String, Object?>>{};
  final importedArticlesById = <String, Map<String, Object?>>{};
  final newPrivateCredentials = <String>{};
  final newPrivateMedia = <String>{};
  final searchItems = <SearchIndexEntry>[];
  final retainedNostrFeeds = <String>{};
  final nostrDeletions = <String, Map<String, DateTime>>{};

  Future<BackupResult> run(
    Future<void> Function(Future<void> Function())? applyRestore,
    Future<void> Function()? onImported,
  ) async {
    await _readArchiveReferences();
    var committed = false;
    try {
      Future<void> apply() async {
        await _database.transaction(_restore);
        committed = true;
        await onImported?.call();
      }

      await (applyRestore?.call(apply) ?? apply());
    } on Object {
      if (committed) {
        throw const BackupException(
          'Backup restored, but playback state couldn’t reload. Restart trickle to finish.',
        );
      }
      for (final episodeId in newPrivateMedia) {
        try {
          await _privateStore?.deleteMediaUrl(episodeId);
        } on Object {
          // Keep the restore error if secure-storage cleanup also fails.
        }
      }
      for (final ref in newPrivateCredentials) {
        try {
          await _privateStore?.delete(ref);
        } on Object {
          // Keep the restore error if secure-storage cleanup also fails.
        }
      }
      rethrow;
    }
    return BackupResult(
      feeds: acceptedFeeds.values.toSet().length,
      episodes: acceptedEpisodes.values.toSet().length,
      articles: acceptedArticles.values.toSet().length,
    );
  }

  Future<void> _restore() async {
    await _database.mergePendingQueueAdditions();
    final existingQueue = await (_database.select(
      _database.queueEntries,
    )..orderBy([(row) => OrderingTerm.asc(row.sortKey)])).get();

    await _restoreFeeds();
    await _mergeNostrDeletions();
    await _restoreEpisodes();
    await _restoreArticles();
    await _restoreNostrProfiles();
    await _database.indexSearchItems(searchItems);
    await _restoreTranscripts();
    await _restorePlayback(existingQueue);
    await _restoreBookmarks();
    await _restoreSettings();
  }

  Future<void> _readArchiveReferences() async {
    await for (final json in archive.records('nostrProfiles')) {
      try {
        final profile = NostrProfile.fromJson(json);
        if (RegExp(r'^[0-9a-f]{64}$').hasMatch(profile.publicKey)) {
          importedNostrKeys.putIfAbsent(
            profile.feedId,
            () => profile.publicKey,
          );
        }
      } on Object {
        // Invalid child records are ignored without rejecting usable content.
      }
    }
    final nostrAudioIds = <String>{};
    await for (final episode in archive.records('episodes')) {
      if (episode['feedId'] case final String feedId) {
        backupFeedsWithEpisodes.add(feedId);
        if (importedNostrKeys.containsKey(feedId) && episode['id'] is String) {
          nostrAudioIds.add(episode['id']! as String);
        }
      }
    }
    final linkedArticleIds = <String>{};
    if (nostrAudioIds.isNotEmpty) {
      await for (final attachment in archive.records('articleAttachments')) {
        if (nostrAudioIds.contains(attachment['id'])) {
          importedAttachmentsById[attachment['id']! as String] = attachment;
          if (attachment['articleId'] case final String id) {
            linkedArticleIds.add(id);
          }
        }
      }
    }
    if (linkedArticleIds.isNotEmpty) {
      await for (final article in archive.records('articles')) {
        if (linkedArticleIds.contains(article['id'])) {
          importedArticlesById[article['id']! as String] = {...article}
            ..remove('contentHtml')
            ..remove('summary');
        }
      }
    }
  }

  Future<void> index(SearchIndexEntry item) async {
    searchItems.add(item);
    if (searchItems.length >= 100) {
      await _database.indexSearchItems(searchItems);
      searchItems.clear();
    }
  }

  // Normalize old archive formats before matching against local accounts.
  // Only a verified offline placeholder may arrive marked private. Portable
  // credentials are validated as HTTPS URLs before moving to secure storage.
  Feed? _decodeFeed(Map<String, Object?> json) {
    final feed = Feed.fromJson({
      ...json,
      'protocol': json['protocol'] ?? FeedProtocol.syndication.index,
      'subscribed': json['subscribed'] ?? true,
    });
    if (feed.credentialRef != null || feed.kind < 0 || feed.kind > 2) {
      return null;
    }
    if (feed.protocol == FeedProtocol.nostr.index) {
      final key = importedNostrKeys[feed.id];
      if (feed.isPrivate ||
          feed.kind != FeedKind.reader.index ||
          key == null ||
          _nostrPublicKey(feed.feedUrl) != key) {
        return null;
      }
      return feed;
    }
    if (feed.isPrivate) {
      if (json['needsPrivateAccess'] != true ||
          feed.feedUrl != _offlineFeedAddress(feed.id)) {
        return null;
      }
    } else if (_https(feed.feedUrl) == null) {
      return null;
    }
    final kind = feed.kind == 2
        ? (backupFeedsWithEpisodes.contains(feed.id)
              ? FeedKind.podcast
              : FeedKind.reader)
        : FeedKind.values[feed.kind];
    return feed.copyWith(
      protocol: FeedProtocol.syndication.index,
      kind: kind.index,
      isPrivate:
          feed.isPrivate ||
          json['portablePrivate'] == true ||
          feedUrlMayContainCredentials(Uri.parse(feed.feedUrl)),
    );
  }

  Feed _preferredSettings(Feed imported, Feed? local) {
    if (local == null) return imported;
    if (imported.preferencesUpdatedMs == null &&
        local.preferencesUpdatedMs != null) {
      return local;
    }
    return local.preferenceRevision >= imported.preferenceRevision
        ? local
        : imported;
  }

  Future<void> _restoreFeeds() async {
    final links = _database.subscriptionLinks;
    final history = {
      for (final link in await _database.select(links).get())
        link.sourceKey: link,
    };
    Set<String>? retainedFeeds;
    final existingFeeds = await _database.select(_database.feeds).get();
    final existingFeedsById = {for (final feed in existingFeeds) feed.id: feed};
    final publicFeedsByKey = {
      for (final feed in existingFeeds)
        if (!feed.isPrivate) feed.subscriptionKey: feed.id,
    };

    // Match moved public feeds in either direction. Separate private accounts
    // can share a publisher, so only their original subscription ID qualifies.
    Feed? matchSubscription(Feed feed, String key, Object? mergedKeys) {
      if (feed.protocol != FeedProtocol.syndication.index) return null;
      final original = existingFeedsById[feed.id];
      if (original?.subscriptionKey == key) return original;
      if (feed.isPrivate) return null;
      var id = history[key]?.feedId;
      if (id == null && mergedKeys is List) {
        final matches = mergedKeys
            .whereType<String>()
            .map((key) => publicFeedsByKey[key])
            .nonNulls
            .toSet();
        if (matches.length == 1) id = matches.single;
      }
      final linked = existingFeedsById[id];
      if (linked == null ||
          linked.isPrivate ||
          linked.protocol != feed.protocol ||
          linked.kind != feed.kind) {
        return null;
      }
      return linked;
    }

    final existingFeedsByUrl = {
      for (final feed in existingFeeds) feedUrlIdentity(feed.feedUrl): feed,
    };
    if (_privateStore != null) {
      for (final feed in existingFeeds) {
        final url = await _portablePrivateFeedUrl(feed, _privateStore);
        if (url != null) {
          existingFeedsByUrl.putIfAbsent(feedUrlIdentity(url), () => feed);
        }
      }
    }
    final existingNostrFeedsByKey = <String, Feed>{};
    for (final profile
        in await _database.select(_database.nostrProfiles).get()) {
      final feed = existingFeedsById[profile.feedId];
      if (feed != null) existingNostrFeedsByKey[profile.publicKey] = feed;
    }
    await for (final json in archive.records('feeds')) {
      final feed = _decodeFeed(json);
      if (feed == null) continue;
      final protocol = FeedProtocol.values[feed.protocol];
      final importedKind = FeedKind.values[feed.kind];
      final addressKey = protocol == FeedProtocol.nostr
          ? importedNostrKeys[feed.id]
          : null;
      final offline =
          feed.isPrivate && feed.feedUrl == _offlineFeedAddress(feed.id);
      final identity = feedUrlIdentity(feed.feedUrl);
      final sameUrl =
          (addressKey == null ? null : existingNostrFeedsByKey[addressKey]) ??
          existingFeedsByUrl[identity];
      final idCollision = existingFeedsById[feed.id];
      final key = feed.subscriptionKey;
      final link = history[key];
      final subscription = matchSubscription(feed, key, json['mergedKeys']);
      final sameSubscription = subscription != null;
      final fallbackId = stableContentId('feed', identity);
      final fallback = existingFeedsById[fallbackId];
      final Feed? existing;
      if (feed.isPrivate && sameUrl != null && idCollision?.isPrivate != true) {
        // The destination already has this private account. Do not convert
        // another public subscription into a second copy of it.
        existing = sameUrl;
      } else if (sameSubscription) {
        existing = subscription;
      } else if (offline) {
        existing =
            fallback != null &&
                fallback.isPrivate &&
                fallback.kind == importedKind.index &&
                fallback.createdAt.isAtSameMomentAs(feed.createdAt)
            ? fallback
            : null;
      } else {
        existing = sameUrl;
      }
      final actualFeedId =
          existing?.id ?? (idCollision == null ? feed.id : fallbackId);
      if (existing == null && existingFeedsById.containsKey(actualFeedId)) {
        continue;
      }
      final existingKind = existing?.kind;
      final kind =
          existingKind != null &&
              existingKind >= 0 &&
              existingKind < FeedKind.values.length
          ? FeedKind.values[existingKind]
          : importedKind;
      final latest =
          existing != null && !feed.updatedAt.isAfter(existing.updatedAt)
          ? existing
          : feed;
      var preferences = _preferredSettings(feed, existing);
      final removed = link?.removedMs;
      if (existing == null &&
          removed != null &&
          (feed.preferencesUpdatedMs == null ||
              feed.preferenceRevision <= removed)) {
        // Recover saved items without recreating an empty feed or its credentials.
        retainedFeeds ??= await _feedsWithRetainedItems();
        if (!retainedFeeds.contains(feed.id)) continue;
        preferences = feed.copyWith(
          subscribed: false,
          autoQueue: false,
          autoDownload: false,
          notifications: false,
          preferencesUpdatedMs: Value(removed),
        );
      }
      if (feed.subscribed && !preferences.subscribed) {
        olderSubscribedFeeds.add(feed.id);
      }
      if (addressKey != null && identical(latest, existing)) {
        retainedNostrFeeds.add(actualFeedId);
      }
      final restorePrivate =
          feed.isPrivate &&
          (existing?.isPrivate != true ||
              (!offline && existing?.credentialRef == null));
      // A manual address edit outranks a refresh on another device. For
      // archives without an edit timestamp, keep the legacy refresh ordering.
      final incomingEdit = feed.addressUpdatedMs ?? 0;
      final localEdit = existing?.addressUpdatedMs ?? 0;
      final useImportedAddress =
          sameSubscription &&
          !feed.isPrivate &&
          !subscription.isPrivate &&
          (incomingEdit > localEdit ||
              (incomingEdit == localEdit && identical(latest, feed))) &&
          (sameUrl == null || sameUrl.id == actualFeedId);
      var credentialRef = existing?.credentialRef;
      if (restorePrivate) {
        if (_privateStore == null) {
          throw const BackupException('Couldn’t restore private feed access.');
        }
        if (!offline) {
          credentialRef = await _privateStore.save(
            PrivateFeedSecret(url: Uri.parse(identity), headers: const {}),
          );
          newPrivateCredentials.add(credentialRef);
        }
        if (existing != null && !existing.isPrivate) {
          final media = await _database.protectFeedItems(actualFeedId, kind);
          for (final entry in media.entries) {
            await _saveMissingMedia(entry.key, entry.value);
          }
        }
      }
      final storedUrl = switch (existing) {
        _ when restorePrivate && offline => _offlineFeedAddress(actualFeedId),
        _ when restorePrivate => 'private://$credentialRef',
        _ when useImportedAddress => identity,
        final local? => local.feedUrl,
        null => identity,
      };
      if (existing?.lastRefresh case final localRefresh?
          when feed.lastRefresh == null ||
              localRefresh.isAfter(feed.lastRefresh!)) {
        newerLocalFeeds.add(actualFeedId);
      }
      final importedSource =
          existing == null || restorePrivate || useImportedAddress;
      final sameSource = sameUrl?.id == actualFeedId;
      // Metadata and HTTP validators belong to the selected address.
      final source = sameSource || !sameSubscription
          ? latest
          : importedSource
          ? feed
          : existing;
      final keepRefreshState =
          (archive.version >= 4 ||
              existing != null ||
              kind != FeedKind.podcast) &&
          !(offline && importedSource);
      final sanitized = source.copyWith(
        id: actualFeedId,
        feedUrl: storedUrl,
        updatedAt: existing != null && existing.feedUrl != storedUrl
            ? existing.nextFeedRevision(latest.updatedAt)
            : latest.updatedAt,
        addressUpdatedMs: Value(
          importedSource ? feed.addressUpdatedMs : existing.addressUpdatedMs,
        ),
        kind: kind.index,
        protocol: protocol.index,
        createdAt: existing?.createdAt ?? feed.createdAt,
        preferencesUpdatedMs: Value(preferences.preferenceRevision),
        subscribed: preferences.subscribed,
        autoQueue: preferences.autoQueue,
        notifications: preferences.notifications,
        autoDownload: preferences.autoDownload,
        category: Value(
          kind == FeedKind.reader
              ? normalizeFeedCategory(preferences.category)
              : null,
        ),
        isPrivate: restorePrivate || existing?.isPrivate == true,
        credentialRef: Value(credentialRef),
        etag: Value(keepRefreshState ? source.etag : null),
        lastModified: Value(keepRefreshState ? source.lastModified : null),
        lastRefresh: Value(keepRefreshState ? source.lastRefresh : null),
        refreshError: Value(
          offline && restorePrivate
              ? 'Update private access in feed settings to refresh this subscription.'
              : keepRefreshState
              ? source.refreshError
              : null,
        ),
        siteUrl: Value(_https(source.siteUrl)),
        imageUrl: Value(_https(source.imageUrl)),
        autoDownloadLimit: preferences.autoDownloadLimit.clamp(1, 10),
        introSkipMs: preferences.introSkipMs.clamp(0, 600000),
        outroSkipMs: preferences.outroSkipMs.clamp(0, 600000),
      );
      await _database.into(_database.feeds).insertOnConflictUpdate(sanitized);
      if (key != sanitized.subscriptionKey && link?.feedId != actualFeedId) {
        await _database
            .into(links)
            .insert(
              SubscriptionLink(sourceKey: key, feedId: actualFeedId),
              mode: InsertMode.insertOrReplace,
            );
      }
      existingFeedsById[actualFeedId] = sanitized;
      if (existing != null && existing.feedUrl != storedUrl) {
        existingFeedsByUrl.remove(feedUrlIdentity(existing.feedUrl));
      }
      if (sanitized.isPrivate) {
        if (importedSource || sameSource) {
          existingFeedsByUrl[identity] = sanitized;
        }
      } else {
        existingFeedsByUrl[feedUrlIdentity(storedUrl)] = sanitized;
      }
      if (addressKey != null) {
        existingNostrFeedsByKey[addressKey] = sanitized;
      }
      acceptedFeeds[feed.id] = actualFeedId;
      feeds[actualFeedId] = sanitized;
      if (sanitized.subscribed) {
        await index(
          SearchIndexEntry(
            entityId: actualFeedId,
            kind: 'feed',
            title: sanitized.title,
            body:
                '${sanitized.author ?? ''} ${plainText(sanitized.description)}',
            feedTitle: sanitized.title,
          ),
        );
      } else {
        await _database.customStatement(
          "DELETE FROM search_documents WHERE kind = 'feed' AND entity_id = ?",
          [actualFeedId],
        );
      }
    }
  }

  Future<void> _mergeNostrDeletions() async {
    await _restoreDeletions({
      for (final entry in importedNostrKeys.entries)
        if (feeds[acceptedFeeds[entry.key]]?.protocol ==
            FeedProtocol.nostr.index)
          entry.key: entry.value,
    });
    final nostrFeedIds = [
      for (final entry in feeds.entries)
        if (entry.value.protocol == FeedProtocol.nostr.index) entry.key,
    ];
    final deletions = _database.nostrDeletions;
    for (final chunk in AppDatabase.idBatches(nostrFeedIds)) {
      final rows = await (_database.select(
        deletions,
      )..where((row) => row.feedId.isIn(chunk))).get();
      for (final row in rows) {
        nostrDeletions.putIfAbsent(row.feedId, () => {})[row.target] =
            row.deletedAt;
      }
    }
  }

  bool wasDeleted(String feedId, Article article) {
    final deletions = nostrDeletions[feedId];
    return deletions != null &&
        isNostrPostDeleted(
          deletions,
          eventId: article.sourceEventId,
          address: article.sourceAddress,
          publishedAt: article.publishedAt,
        );
  }

  Future<Set<String>> _feedsWithRetainedItems() async {
    final ids = <String>{};
    final retained = await retainedEpisodes;
    for (final collection in ['articles', 'episodes']) {
      await for (final item in archive.records(collection)) {
        if (item['starred'] == true ||
            (collection == 'episodes' && retained.contains(item['id']))) {
          if (item['feedId'] case final String id) ids.add(id);
        }
      }
    }
    return ids;
  }

  Future<Set<String>> _retainedEpisodeIds() async {
    final retainedEpisodeIds = <String>{};
    await for (final json in archive.records('progress')) {
      final position = json['positionMs'];
      final id = json['episodeId'];
      if (position is int &&
          position > 0 &&
          json['completed'] != true &&
          id is String) {
        retainedEpisodeIds.add(id);
      }
    }
    await for (final json in archive.records('queue')) {
      if (json['episodeId'] case final String id) {
        retainedEpisodeIds.add(id);
      }
    }
    await for (final json in archive.records('bookmarks')) {
      final position = json['positionMs'];
      final id = json['episodeId'];
      if (position is int &&
          position >= 0 &&
          position <= _maxMediaDurationMs &&
          id is String) {
        retainedEpisodeIds.add(id);
      }
    }
    return retainedEpisodeIds;
  }

  Future<void> _saveMissingMedia(String id, Uri url) async {
    final store = _privateStore!;
    if (await store.readMediaUrl(id) != null) return;
    newPrivateMedia.add(id);
    await store.saveMediaUrl(id, url);
  }

  Future<void> _restoreEpisodes() async {
    final episodeIdentities = <String, Map<String, String>>{};
    final retainedEpisodeIds = olderSubscribedFeeds.isEmpty
        ? const <String>{}
        : await retainedEpisodes;
    await for (final json in archive.records('episodes')) {
      var episode = Episode.fromJson({
        ...json,
        'automationApplied': json['automationApplied'] ?? false,
        'queueAutomationApplied': json['queueAutomationApplied'] ?? false,
      });
      final enclosure = Uri.tryParse(episode.enclosureUrl);
      final actualFeedId = acceptedFeeds[episode.feedId];
      final missingMedia =
          feeds[actualFeedId]?.isPrivate == true &&
          episode.enclosureUrl == 'private-media://${episode.id}';
      if (actualFeedId == null ||
          (feeds[actualFeedId]?.kind != FeedKind.podcast.index &&
              feeds[actualFeedId]?.protocol != FeedProtocol.nostr.index) ||
          (!missingMedia &&
              (enclosure?.scheme != 'https' ||
                  enclosure!.host.isEmpty ||
                  enclosure.userInfo.isNotEmpty))) {
        continue;
      }
      String? linkedAttachmentId;
      if (feeds[actualFeedId]?.protocol == FeedProtocol.nostr.index) {
        final linked = await _resolveNostrAudio(actualFeedId, episode);
        if (linked == null) continue;
        (episode, linkedAttachmentId) = linked;
      }
      final private =
          _privateStore != null && feeds[actualFeedId]?.isPrivate == true;
      final identities = episodeIdentities[actualFeedId] ??=
          await _existingIdentities(actualFeedId, FeedKind.podcast);
      final identity = stableContentId(actualFeedId, _episodeIdentity(episode));
      // An offline backup may reference the ID replaced by a downloaded
      // copy. Its refresh alias still identifies the surviving row.
      String? offlineEpisodeId;
      if (missingMedia &&
          actualFeedId == episode.feedId &&
          !identities.containsKey(identity)) {
        final local =
            await (_database.select(_database.episodes)
                  ..where(
                    (row) =>
                        row.id.equals(episode.id) |
                        row.refreshId.equals(episode.id),
                  )
                  ..orderBy([
                    (row) => OrderingTerm.desc(row.id.equals(episode.id)),
                  ])
                  ..limit(1))
                .getSingleOrNull();
        if (local == null) {
          offlineEpisodeId = episode.id;
        } else if (local.feedId == actualFeedId) {
          identities[identity] = local.id;
        }
      }
      if (olderSubscribedFeeds.contains(episode.feedId) &&
          !episode.starred &&
          !retainedEpisodeIds.contains(episode.id) &&
          !identities.containsKey(identity)) {
        continue;
      }
      final actualEpisodeId =
          linkedAttachmentId ??
          identities[identity] ??
          offlineEpisodeId ??
          identity;
      if (!identities.containsKey(identity)) newEpisodes.add(actualEpisodeId);
      identities[identity] = actualEpisodeId;
      if (private && !missingMedia) {
        await _saveMissingMedia(actualEpisodeId, enclosure!);
      }
      final sanitized = episode.copyWith(
        id: actualEpisodeId,
        feedId: actualFeedId,
        refreshId: const Value(null),
        enclosureUrl: private ? 'private-media://$actualEpisodeId' : null,
        webpageUrl: Value(private ? null : _https(episode.webpageUrl)),
        imageUrl: Value(_https(episode.imageUrl)),
        chaptersUrl: Value(_https(episode.chaptersUrl)),
        fileSize: Value(
          (episode.fileSize ?? 0) > 0 && episode.fileSize! <= 0x7FFFFFFFFFFFFFFF
              ? episode.fileSize
              : null,
        ),
        durationMs: Value(
          (episode.durationMs ?? 0) > 0 &&
                  episode.durationMs! <= _maxMediaDurationMs
              ? episode.durationMs
              : null,
        ),
      );
      final merged = await _database
          .into(_database.episodes)
          .insertReturning(
            sanitized,
            onConflict: DoUpdate.withExcluded(
              (old, incoming) => EpisodesCompanion.custom(
                played: newEpisodes.contains(actualEpisodeId)
                    ? old.played | incoming.played
                    : old.played,
                webpageUrl: coalesce([old.webpageUrl, incoming.webpageUrl]),
                starred: old.starred | incoming.starred,
                automationApplied:
                    old.automationApplied | incoming.automationApplied,
                queueAutomationApplied:
                    old.queueAutomationApplied |
                    incoming.queueAutomationApplied,
              ),
            ),
          );
      acceptedEpisodes[episode.id] = actualEpisodeId;
      await index(
        SearchIndexEntry(
          entityId: actualEpisodeId,
          kind: 'episode',
          title: merged.title,
          body: plainText(merged.description),
          feedTitle: feeds[actualFeedId]?.title ?? '',
        ),
      );
    }
  }

  // A saved audio post can outlive its source article. Only link it to a
  // different revision if the same attachment is still present.
  Future<(Episode, String?)?> _resolveNostrAudio(
    String feedId,
    Episode episode,
  ) async {
    final attachmentJson = importedAttachmentsById[episode.id];
    final articleJson = importedArticlesById[attachmentJson?['articleId']];
    if (attachmentJson == null || articleJson == null) return (episode, null);
    final attachment = ArticleAttachment.fromJson(attachmentJson);
    final article = _decodeArticle(articleJson);
    final mediaUrl = _https(attachment.url);
    if (article.feedId != episode.feedId || mediaUrl == null) {
      return (episode, null);
    }
    if (wasDeleted(feedId, article)) return null;
    final identities = await _articleIds(feedId);
    final identity = stableContentId(feedId, _articleIdentity(article));
    final articleId = identities[identity] ??= identity;
    final id = stableContentId(
      articleId,
      '${attachment.position.clamp(0, 1000)}:$mediaUrl',
    );
    final articles = _database.articles;
    final revision =
        await (_database.selectOnly(articles)
              ..addColumns([articles.sourceEventId])
              ..where(articles.id.equals(articleId)))
            .getSingleOrNull();
    if (revision != null &&
        revision.read(articles.sourceEventId) != article.sourceEventId) {
      final attachments = _database.articleAttachments;
      final current =
          await (_database.selectOnly(attachments)
                ..addColumns([attachments.id])
                ..where(attachments.id.equals(id)))
              .getSingleOrNull();
      if (current == null) return null;
    }
    return (episode.copyWith(guid: Value('nostr-media:$articleId')), id);
  }

  Article _decodeArticle(Map<String, Object?> json) => Article.fromJson({
    ...json,
    'contentFormat': json['contentFormat'] ?? ArticleContentFormat.html.index,
    'mediaKind': json['mediaKind'] ?? ArticleMediaKind.none.index,
  });

  Future<Map<String, String>> _articleIds(String feedId) async =>
      articleIdentities[feedId] ??= await _existingIdentities(
        feedId,
        FeedKind.reader,
      );

  Future<void> _restoreArticles() async {
    final newArticles = <String>{};
    final otherRevisionArticles = <String>{};
    await for (final json in archive.records('articles')) {
      final article = _decodeArticle(json);
      final actualFeedId = acceptedFeeds[article.feedId];
      if (actualFeedId == null ||
          feeds[actualFeedId]?.kind != FeedKind.reader.index ||
          wasDeleted(actualFeedId, article)) {
        continue;
      }
      final identities = await _articleIds(actualFeedId);
      final identity = stableContentId(actualFeedId, _articleIdentity(article));
      if (olderSubscribedFeeds.contains(article.feedId) &&
          !article.starred &&
          !identities.containsKey(identity)) {
        continue;
      }
      final actualArticleId = identities[identity] ?? identity;
      if (!identities.containsKey(identity)) newArticles.add(actualArticleId);
      identities[identity] = actualArticleId;
      final sanitized = article.copyWith(
        id: actualArticleId,
        feedId: actualFeedId,
        refreshId: const Value(null),
        canonicalUrl: Value(
          feeds[actualFeedId]?.protocol == FeedProtocol.nostr.index &&
                  Uri.tryParse(article.canonicalUrl ?? '')?.scheme == 'nostr'
              ? article.canonicalUrl
              : _https(article.canonicalUrl),
        ),
        imageUrl: Value(_https(article.imageUrl)),
        contentFormat: article.contentFormat.clamp(
          0,
          ArticleContentFormat.values.length - 1,
        ),
        mediaKind: article.mediaKind.clamp(
          0,
          ArticleMediaKind.values.length - 1,
        ),
      );
      final merged = await _database
          .into(_database.articles)
          .insertReturning(
            sanitized,
            onConflict: DoUpdate.withExcluded((old, incoming) {
              final useImportedReader =
                  incoming.readerHtml.isNotNull() &
                  old.canonicalUrl.isExp(incoming.canonicalUrl) &
                  (old.readerHtml.isNull() |
                      old.readerFetchedAt.isNull() |
                      incoming.readerFetchedAt.isBiggerThan(
                        old.readerFetchedAt,
                      ));
              return ArticlesCompanion.custom(
                // Across split archive rows, keep reading history. An explicit
                // unread choice on this device always takes precedence.
                readAt: newArticles.contains(actualArticleId)
                    ? coalesce([old.readAt, incoming.readAt])
                    : old.readAt,
                starred: old.starred | incoming.starred,
                readerHtml: CaseWhenExpression(
                  cases: [
                    CaseWhen(useImportedReader, then: incoming.readerHtml),
                  ],
                  orElse: old.readerHtml,
                ),
                readerFetchedAt: CaseWhenExpression(
                  cases: [
                    CaseWhen(useImportedReader, then: incoming.readerFetchedAt),
                  ],
                  orElse: old.readerFetchedAt,
                ),
              );
            }),
          );
      acceptedArticles[article.id] = actualArticleId;
      if (feeds[actualFeedId]?.protocol == FeedProtocol.nostr.index &&
          merged.sourceEventId != article.sourceEventId) {
        otherRevisionArticles.add(article.id);
      }
      await index(
        SearchIndexEntry(
          entityId: actualArticleId,
          kind: 'article',
          title: merged.title,
          body:
              '${merged.author ?? ''} ${plainText(merged.readerHtml ?? merged.contentHtml ?? merged.summary)}',
          feedTitle: feeds[actualFeedId]?.title ?? '',
        ),
      );
    }
    await for (final json in archive.records('articleAttachments')) {
      final attachment = ArticleAttachment.fromJson(json);
      final actualArticleId = acceptedArticles[attachment.articleId];
      final mediaUrl = _https(attachment.url);
      if (actualArticleId == null ||
          mediaUrl == null ||
          otherRevisionArticles.contains(attachment.articleId)) {
        continue;
      }
      await _database
          .into(_database.articleAttachments)
          .insert(
            attachment.copyWith(
              id: stableContentId(
                actualArticleId,
                '${attachment.position.clamp(0, 1000)}:$mediaUrl',
              ),
              articleId: actualArticleId,
              position: attachment.position.clamp(0, 1000),
              url: mediaUrl,
              previewUrl: Value(_https(attachment.previewUrl)),
              width: Value(attachment.width?.clamp(1, 100000)),
              height: Value(attachment.height?.clamp(1, 100000)),
              durationMs: Value(
                attachment.durationMs?.clamp(1, _maxMediaDurationMs),
              ),
              fallbackUrls: Value(_portableUrlList(attachment.fallbackUrls)),
            ),
            onConflict: DoNothing(target: const []),
          );
    }
  }

  Future<void> _restoreNostrProfiles() async {
    await for (final json in archive.records('nostrProfiles')) {
      NostrProfile profile;
      try {
        profile = NostrProfile.fromJson(json);
      } on Object {
        continue;
      }
      final actualFeedId = acceptedFeeds[profile.feedId];
      if (actualFeedId == null ||
          feeds[actualFeedId]?.protocol != FeedProtocol.nostr.index ||
          importedNostrKeys[profile.feedId] != profile.publicKey) {
        continue;
      }
      await _database
          .into(_database.nostrProfiles)
          .insertOnConflictUpdate(profile.copyWith(feedId: actualFeedId));
    }
    final relayCounts = <String, int>{};
    await for (final json in archive.records('nostrRelays')) {
      NostrRelay relay;
      try {
        relay = NostrRelay.fromJson(json);
      } on Object {
        continue;
      }
      final actualFeedId = acceptedFeeds[relay.feedId];
      final uri = normalizeNostrRelay(relay.url);
      if (actualFeedId == null ||
          feeds[actualFeedId]?.protocol != FeedProtocol.nostr.index ||
          retainedNostrFeeds.contains(actualFeedId) ||
          uri == null ||
          (relayCounts[actualFeedId] ?? 0) >= 4) {
        continue;
      }
      if (!relayCounts.containsKey(actualFeedId)) {
        await (_database.delete(
          _database.nostrRelays,
        )..where((row) => row.feedId.equals(actualFeedId))).go();
      }
      relayCounts[actualFeedId] = (relayCounts[actualFeedId] ?? 0) + 1;
      await _database
          .into(_database.nostrRelays)
          .insertOnConflictUpdate(
            relay.copyWith(feedId: actualFeedId, url: uri.toString()),
          );
    }
  }

  Future<void> _restorePlayback(List<QueueEntry> existingQueue) async {
    final existingQueueIds = existingQueue
        .map((entry) => entry.episodeId)
        .toSet();
    var nextQueueSortKey = existingQueue.isEmpty
        ? 0
        : existingQueue.last.sortKey + 1024;
    final restoredProgressIds = <String>{};
    await for (final json in archive.records('progress')) {
      final progress = PlaybackProgressesData.fromJson({
        ...json,
        'completedAt': json['completedAt'],
      });
      final actualEpisodeId = acceptedEpisodes[progress.episodeId];
      if (actualEpisodeId == null) continue;
      final sanitized = progress.copyWith(
        episodeId: actualEpisodeId,
        positionMs: progress.positionMs.clamp(0, _maxMediaDurationMs),
        durationMs: Value(progress.durationMs?.clamp(0, _maxMediaDurationMs)),
      );
      final updated = await _database
          .into(_database.playbackProgresses)
          .insertReturningOrNull(
            sanitized,
            onConflict: DoUpdate(
              (_) => sanitized,
              where: (old) =>
                  old.updatedAt.isSmallerThanValue(progress.updatedAt),
            ),
          );
      if (updated != null) {
        restoredProgressIds.add(actualEpisodeId);
        await (_database.update(_database.episodes)
              ..where((row) => row.id.equals(actualEpisodeId)))
            .write(EpisodesCompanion(played: Value(updated.completed)));
      }
    }
    await for (final json in archive.records('queue')) {
      final entry = QueueEntry.fromJson(json);
      final actualEpisodeId = acceptedEpisodes[entry.episodeId];
      if (actualEpisodeId == null) continue;
      if (!existingQueueIds.contains(actualEpisodeId)) {
        // Only local completion history can veto a restored queue entry.
        // A backup may intentionally contain an episode marked played.
        final inserted = await _database.customWriteReturning(
          'INSERT INTO queue_entries (id, episode_id, sort_key, added_at) '
          'SELECT ?, ?, ?, ? WHERE ? OR NOT EXISTS ('
          'SELECT 1 FROM playback_progresses WHERE episode_id = ? '
          'AND completed = 1 AND COALESCE(completed_at, updated_at) > ?) '
          'RETURNING episode_id',
          variables: [
            Variable(stableContentId('queue', actualEpisodeId)),
            Variable(actualEpisodeId),
            Variable(nextQueueSortKey),
            Variable(entry.addedAt),
            Variable(restoredProgressIds.contains(actualEpisodeId)),
            Variable(actualEpisodeId),
            Variable(entry.addedAt),
          ],
          updates: {_database.queueEntries},
          updateKind: UpdateKind.insert,
        );
        if (inserted.isEmpty) continue;
        existingQueueIds.add(actualEpisodeId);
        nextQueueSortKey += 1024;
      }
      await (_database.update(_database.episodes)..where(
            (row) =>
                row.id.equals(actualEpisodeId) &
                row.automationApplied.equals(false) &
                row.queueAutomationApplied.equals(false),
          ))
          .write(const EpisodesCompanion(queueAutomationApplied: Value(true)));
    }
  }

  Future<void> _restoreBookmarks() async {
    Map<String, Set<(int, int, String?)>>? bookmarkIdentities;
    await for (final json in archive.records('bookmarks')) {
      final bookmark = Bookmark.fromJson(json);
      final actualEpisodeId = acceptedEpisodes[bookmark.episodeId];
      if (actualEpisodeId == null ||
          bookmark.positionMs < 0 ||
          bookmark.positionMs > _maxMediaDurationMs) {
        continue;
      }
      bookmarkIdentities ??= await _existingBookmarkIdentities();
      final known = bookmarkIdentities.putIfAbsent(actualEpisodeId, () => {});
      if (known.add(_bookmarkIdentity(bookmark))) {
        await _database
            .into(_database.bookmarks)
            .insert(
              bookmark.copyWith(episodeId: actualEpisodeId),
              onConflict: DoNothing(),
            );
      }
    }
  }

  Future<void> _restoreSettings() async {
    await for (final json in archive.records('settings')) {
      final setting = AppSetting.fromJson(json);
      if (!_validSetting(setting)) continue;
      await _database
          .into(_database.appSettings)
          .insert(
            setting,
            onConflict: DoUpdate(
              (_) => setting,
              where: (old) =>
                  old.updatedAt.isSmallerThanValue(setting.updatedAt),
            ),
          );
    }
  }

  Future<void> _restoreTranscripts() async {
    final table = _database.transcripts;
    await for (final json in archive.records('transcripts')) {
      final incoming = Transcript.fromJson(json);
      final id = acceptedEpisodes[incoming.episodeId];
      final url = _https(incoming.url);
      if (id == null || url == null) continue;
      final key = stableContentId(id, url);
      final local = await (_database.select(
        table,
      )..where((row) => row.id.equals(key))).getSingleOrNull();
      if (local == null &&
          !newEpisodes.contains(id) &&
          newerLocalFeeds.isNotEmpty) {
        final episode = await _database.episodeById(id);
        if (newerLocalFeeds.contains(episode?.feedId)) continue;
      }
      if (local != null &&
          (incoming.content == null ||
              (local.content != null &&
                  (incoming.fetchedAt == null ||
                      (local.fetchedAt != null &&
                          !incoming.fetchedAt!.isAfter(local.fetchedAt!)))))) {
        continue;
      }
      await _database
          .into(table)
          .insertOnConflictUpdate(
            incoming.copyWith(id: key, episodeId: id, url: url),
          );
    }
    // A merge also reindexes episodes whose transcript was cached on this device.
    await _database.reindexCachedTranscripts(
      episodeIds: acceptedEpisodes.values.toSet(),
    );
  }

  Future<void> _restoreDeletions(Map<String, String> publicKeys) async {
    final table = _database.nostrDeletions;
    final affected = <String>{};
    final eventTarget = RegExp(r'^e:[0-9a-f]{64}$');
    await for (final json in archive.records('nostrDeletions')) {
      final deletion = NostrDeletion.fromJson(json);
      final feedId = acceptedFeeds[deletion.feedId];
      final key = publicKeys[deletion.feedId];
      if (feedId == null || key == null) continue;
      final target = deletion.target;
      final parts = target.split(':');
      final event = eventTarget.hasMatch(target);
      if (!event &&
          !(parts.length >= 4 &&
              parts.first == 'a' &&
              parts[2] == key &&
              int.tryParse(parts[1]) != null)) {
        continue;
      }
      await _database
          .into(table)
          .insert(
            deletion.copyWith(feedId: feedId),
            onConflict: DoUpdate(
              (_) =>
                  NostrDeletionsCompanion(deletedAt: Value(deletion.deletedAt)),
              where: (old) =>
                  old.deletedAt.isSmallerThanValue(deletion.deletedAt),
            ),
          );
      affected.add(feedId);
    }
    for (final feedId in affected) {
      final articles = _database.articles;
      final matches = _database.selectOnly(table)
        ..addColumns([table.target])
        ..where(
          table.feedId.equals(feedId) &
              (table.target.equalsExp(
                    const Constant('e:') + articles.sourceEventId,
                  ) |
                  (table.target.equalsExp(
                        const Constant('a:') + articles.sourceAddress,
                      ) &
                      (articles.publishedAt.isNull() |
                          table.deletedAt.isBiggerOrEqual(
                            articles.publishedAt,
                          )))),
        );
      final deleted = articles.feedId.equals(feedId) & existsQuery(matches);
      final ids =
          await (_database.selectOnly(articles)
                ..addColumns([articles.id])
                ..where(deleted))
              .map((row) => row.read(articles.id)!)
              .get();
      if (ids.isEmpty) continue;
      await _database.deleteSearchDocuments('article', ids);
      await (_database.delete(articles)..where((_) => deleted)).go();
      await _database.removeOrphanNostrAudio(feedId);
    }
  }

  String? _nostrPublicKey(String raw) {
    try {
      return parseNostrProfile(raw).publicKey;
    } on Object {
      return null;
    }
  }

  String? _portableUrlList(String? raw) {
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return null;
      final urls = decoded
          .whereType<String>()
          .map(_https)
          .whereType<String>()
          .take(10)
          .toList(growable: false);
      return urls.isEmpty ? null : jsonEncode(urls);
    } on Object {
      return null;
    }
  }

  Future<Map<String, String>> _existingIdentities(
    String feedId,
    FeedKind kind,
  ) async {
    final identities = <String, String>{};
    for (final item in await StoredItem.forFeed(_database, kind, feedId)) {
      if (kind == FeedKind.podcast && item.url == null) continue;
      final media = item.needsMediaUrl
          ? await _privateStore?.readMediaUrl(item.id)
          : null;
      // A missing keychain entry leaves only the indexed refresh ID. A
      // portable backup can restore that URL to the retained download.
      final identity = item.needsMediaUrl && media == null
          ? item.refreshId ?? item.id
          : stableContentId(feedId, item.identity(media: media));
      if (!identities.containsKey(identity) || item.id == identity) {
        identities[identity] = item.id;
      }
    }
    return identities;
  }

  String _episodeIdentity(Episode episode) {
    final uri = Uri.tryParse(episode.enclosureUrl);
    if (uri == null) return episode.enclosureUrl;
    return episodeIdentity(
      guid: episode.guid,
      enclosureUrl: uri,
      publishedAt: episode.publishedAt,
      title: episode.title,
    );
  }

  Future<Map<String, Set<(int, int, String?)>>>
  _existingBookmarkIdentities() async {
    final identities = <String, Set<(int, int, String?)>>{};
    await for (final bookmark in _rows(_database, _database.bookmarks)) {
      identities
          .putIfAbsent(bookmark.episodeId, () => {})
          .add(_bookmarkIdentity(bookmark));
    }
    return identities;
  }

  String _articleIdentity(Article article) {
    return articleIdentity(
      guid: article.guid,
      canonicalUrl: Uri.tryParse(article.canonicalUrl ?? ''),
      publishedAt: article.publishedAt,
      title: article.title,
    );
  }
}
