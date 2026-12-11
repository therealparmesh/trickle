part of 'backup_service.dart';

/// Identity maps live for one atomic import, including secure-storage cleanup.
final class _BackupRestore {
  _BackupRestore(this._database, this._privateStore, this.archive);

  final AppDatabase _database;
  final PrivateFeedStore? _privateStore;
  final BackupArchive archive;
  final acceptedFeeds = <String, String>{};
  final olderSubscribedFeeds = <String>{};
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
      feeds: acceptedFeeds.length,
      episodes: acceptedEpisodes.length,
      articles: acceptedArticles.length,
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
    await _restoreTranscripts(
      archive,
      acceptedEpisodes,
      newEpisodes,
      newerLocalFeeds,
    );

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

  Future<void> _restoreFeeds() async {
    final existingFeeds = await _database.select(_database.feeds).get();
    final existingFeedsById = {for (final feed in existingFeeds) feed.id: feed};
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
      final feed = Feed.fromJson({
        ...json,
        'protocol': json['protocol'] ?? FeedProtocol.syndication.index,
        'subscribed': json['subscribed'] ?? true,
      });
      final url = Uri.tryParse(feed.feedUrl);
      final protocol =
          feed.protocol >= 0 && feed.protocol < FeedProtocol.values.length
          ? FeedProtocol.values[feed.protocol]
          : FeedProtocol.syndication;
      final importedNostrKey = importedNostrKeys[feed.id];
      final addressKey = protocol == FeedProtocol.nostr
          ? _nostrPublicKey(feed.feedUrl)
          : null;
      final offline =
          json['needsPrivateAccess'] == true &&
          protocol == FeedProtocol.syndication &&
          feed.isPrivate &&
          feed.feedUrl == _offlineFeedAddress(feed.id);
      final validAddress = protocol == FeedProtocol.nostr
          ? feed.kind == FeedKind.reader.index &&
                importedNostrKey != null &&
                addressKey == importedNostrKey
          : url?.scheme == 'https' &&
                url?.host.isNotEmpty == true &&
                url?.userInfo.isEmpty == true;
      if ((!offline && (feed.isPrivate || !validAddress)) ||
          feed.credentialRef != null ||
          feed.kind < 0 ||
          feed.kind > 2) {
        continue;
      }
      final identity = feedUrlIdentity(feed.feedUrl);
      final sameUrl =
          (addressKey == null ? null : existingNostrFeedsByKey[addressKey]) ??
          existingFeedsByUrl[identity];
      final idCollision = existingFeedsById[feed.id];
      final importedKind = feed.kind == 2
          ? (backupFeedsWithEpisodes.contains(feed.id)
                ? FeedKind.podcast
                : FeedKind.reader)
          : FeedKind.values[feed.kind];
      // Public redirects preserve the ID and creation time. Match that
      // record before looking up an old URL that another feed may now use.
      final samePublicFeed =
          idCollision != null &&
          protocol == FeedProtocol.syndication &&
          idCollision.protocol == protocol.index &&
          idCollision.kind == importedKind.index &&
          idCollision.createdAt.isAtSameMomentAs(feed.createdAt) &&
          !idCollision.isPrivate &&
          json['portablePrivate'] != true &&
          !url!.hasQuery &&
          Uri.tryParse(idCollision.feedUrl)?.hasQuery == false;
      // Header credentials can distinguish two accounts at the same URL.
      // Only reconnect a saved private library to its original subscription.
      final fallbackId = stableContentId('feed', identity);
      final offlineMatch = [idCollision, existingFeedsById[fallbackId]]
          .whereType<Feed>()
          .where(
            (item) =>
                item.isPrivate &&
                item.kind == importedKind.index &&
                item.createdAt.isAtSameMomentAs(feed.createdAt),
          )
          .firstOrNull;
      final existing = offline
          ? offlineMatch
          : samePublicFeed
          ? idCollision
          : sameUrl;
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
      if (feed.subscribed && !latest.subscribed) {
        olderSubscribedFeeds.add(feed.id);
      }
      if (addressKey != null && identical(latest, existing)) {
        retainedNostrFeeds.add(actualFeedId);
      }
      final restorePrivate =
          existing == null &&
          protocol == FeedProtocol.syndication &&
          (offline ||
              json['portablePrivate'] == true ||
              feedUrlMayContainCredentials(url!));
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
      }
      final useImportedAddress =
          samePublicFeed &&
          identical(latest, feed) &&
          (sameUrl == null || sameUrl.id == actualFeedId);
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
      final keepRefreshState =
          (archive.version >= 4 ||
              existing != null ||
              kind != FeedKind.podcast) &&
          (!samePublicFeed || storedUrl == feedUrlIdentity(latest.feedUrl));
      final sanitized = latest.copyWith(
        id: actualFeedId,
        feedUrl: storedUrl,
        kind: kind.index,
        protocol: protocol.index,
        category: Value(
          kind == FeedKind.reader
              ? normalizeFeedCategory(latest.category)
              : null,
        ),
        isPrivate: restorePrivate || existing?.isPrivate == true,
        credentialRef: Value(credentialRef),
        etag: Value(keepRefreshState ? latest.etag : null),
        lastModified: Value(keepRefreshState ? latest.lastModified : null),
        lastRefresh: Value(keepRefreshState ? latest.lastRefresh : null),
        refreshError: Value(
          offline && existing == null
              ? 'Update private access in feed settings to refresh this subscription.'
              : keepRefreshState
              ? latest.refreshError
              : null,
        ),
        siteUrl: Value(_https(latest.siteUrl)),
        imageUrl: Value(_https(latest.imageUrl)),
        autoDownloadLimit: latest.autoDownloadLimit.clamp(1, 10),
        introSkipMs: latest.introSkipMs.clamp(0, 600000),
        outroSkipMs: latest.outroSkipMs.clamp(0, 600000),
      );
      await _database.into(_database.feeds).insertOnConflictUpdate(sanitized);
      existingFeedsById[actualFeedId] = sanitized;
      if (useImportedAddress && existing!.feedUrl != storedUrl) {
        existingFeedsByUrl.remove(feedUrlIdentity(existing.feedUrl));
      }
      existingFeedsByUrl[sanitized.isPrivate
              ? identity
              : feedUrlIdentity(storedUrl)] =
          sanitized;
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
    await _restoreDeletions(archive, acceptedFeeds, {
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
    for (
      var start = 0;
      start < nostrFeedIds.length;
      start += AppDatabase.safeVariableBatchSize
    ) {
      final end = (start + AppDatabase.safeVariableBatchSize).clamp(
        0,
        nostrFeedIds.length,
      );
      final rows =
          await (_database.select(deletions)..where(
                (row) => row.feedId.isIn(nostrFeedIds.sublist(start, end)),
              ))
              .get();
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

  Future<void> _restoreEpisodes() async {
    final episodeIdentities = <String, Map<String, String>>{};
    final retainedEpisodeIds = <String>{};
    if (olderSubscribedFeeds.isNotEmpty) {
      await for (final json in archive.records('progress')) {
        final position = json['positionMs'];
        final id = json['episodeId'];
        if (position is int && position > 0 && id is String) {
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
    }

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
        final attachmentJson = importedAttachmentsById[episode.id];
        final articleJson = attachmentJson == null
            ? null
            : importedArticlesById[attachmentJson['articleId']];
        if (attachmentJson != null && articleJson != null) {
          final attachment = ArticleAttachment.fromJson(attachmentJson);
          final article = Article.fromJson({
            ...articleJson,
            'contentFormat':
                articleJson['contentFormat'] ?? ArticleContentFormat.html.index,
            'mediaKind':
                articleJson['mediaKind'] ?? ArticleMediaKind.none.index,
          });
          final mediaUrl = _https(attachment.url);
          if (article.feedId == episode.feedId && mediaUrl != null) {
            if (wasDeleted(actualFeedId, article)) continue;
            var articleIds = articleIdentities[actualFeedId];
            if (articleIds == null) {
              articleIds = await _existingArticleIdentities(actualFeedId);
              articleIdentities[actualFeedId] = articleIds;
            }
            final articleIdentity = _articleIdentity(article);
            final actualArticleId =
                articleIds[articleIdentity] ??
                stableContentId(actualFeedId, articleIdentity);
            articleIds[articleIdentity] = actualArticleId;
            linkedAttachmentId = stableContentId(
              actualArticleId,
              '${attachment.position.clamp(0, 1000)}:$mediaUrl',
            );
            final articles = _database.articles;
            final revision =
                await (_database.selectOnly(articles)
                      ..addColumns([articles.sourceEventId])
                      ..where(articles.id.equals(actualArticleId)))
                    .getSingleOrNull();
            if (revision != null &&
                revision.read(articles.sourceEventId) !=
                    article.sourceEventId) {
              final attachments = _database.articleAttachments;
              final currentAttachment =
                  await (_database.selectOnly(attachments)
                        ..addColumns([attachments.id])
                        ..where(attachments.id.equals(linkedAttachmentId)))
                      .getSingleOrNull();
              if (currentAttachment == null) continue;
            }
            episode = episode.copyWith(
              guid: Value('nostr-media:$actualArticleId'),
            );
          }
        }
      }
      final private =
          _privateStore != null && feeds[actualFeedId]?.isPrivate == true;
      var identities = episodeIdentities[actualFeedId];
      if (identities == null) {
        final existing = await _database
            .customSelect(
              'SELECT id,feed_id,guid,title,enclosure_url,published_at,discovered_at,'
              'explicit,played,starred,automation_applied,queue_automation_applied '
              'FROM episodes WHERE feed_id = ?',
              variables: [Variable(actualFeedId)],
            )
            .asyncMap(_database.episodes.mapFromRow)
            .get();
        identities = {};
        for (var item in existing) {
          if (private && (item.guid?.trim().isEmpty ?? true)) {
            final media = await _privateStore.readMediaUrl(item.id);
            if (media != null) {
              item = item.copyWith(enclosureUrl: media.toString());
            }
          }
          final identity = _episodeIdentity(item);
          if (!identities.containsKey(identity) ||
              item.id == stableContentId(actualFeedId, identity)) {
            identities[identity] = item.id;
          }
        }
        episodeIdentities[actualFeedId] = identities;
      }
      final identity = _episodeIdentity(episode);
      if (olderSubscribedFeeds.contains(episode.feedId) &&
          !episode.starred &&
          !retainedEpisodeIds.contains(episode.id) &&
          !identities.containsKey(identity)) {
        continue;
      }
      // A lost secure-storage URL cannot reproduce the episode's original hash.
      // Keep the original ID so the next authenticated refresh can reuse it.
      String? offlineEpisodeId;
      if (missingMedia && actualFeedId == episode.feedId) {
        final local = await _database.episodeById(episode.id);
        if (local == null || local.feedId == actualFeedId) {
          offlineEpisodeId = episode.id;
        }
      }
      final actualEpisodeId =
          linkedAttachmentId ??
          identities[identity] ??
          offlineEpisodeId ??
          stableContentId(actualFeedId, identity);
      if (!identities.containsKey(identity)) newEpisodes.add(actualEpisodeId);
      identities[identity] = actualEpisodeId;
      if (private &&
          !missingMedia &&
          await _privateStore.readMediaUrl(actualEpisodeId) == null) {
        newPrivateMedia.add(actualEpisodeId);
        await _privateStore.saveMediaUrl(actualEpisodeId, enclosure!);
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

  Future<void> _restoreArticles() async {
    final otherRevisionArticles = <String>{};
    await for (final json in archive.records('articles')) {
      final article = Article.fromJson({
        ...json,
        'contentFormat':
            json['contentFormat'] ?? ArticleContentFormat.html.index,
        'mediaKind': json['mediaKind'] ?? ArticleMediaKind.none.index,
      });
      final actualFeedId = acceptedFeeds[article.feedId];
      if (actualFeedId == null ||
          feeds[actualFeedId]?.kind != FeedKind.reader.index ||
          wasDeleted(actualFeedId, article)) {
        continue;
      }
      var identities = articleIdentities[actualFeedId];
      if (identities == null) {
        identities = await _existingArticleIdentities(actualFeedId);
        articleIdentities[actualFeedId] = identities;
      }
      final identity = _articleIdentity(article);
      if (olderSubscribedFeeds.contains(article.feedId) &&
          !article.starred &&
          !identities.containsKey(identity)) {
        continue;
      }
      final actualArticleId =
          identities[identity] ?? stableContentId(actualFeedId, identity);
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

  Future<void> _restoreTranscripts(
    BackupArchive archive,
    Map<String, String> acceptedEpisodes,
    Set<String> newEpisodes,
    Set<String> newerLocalFeeds,
  ) async {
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

  Future<void> _restoreDeletions(
    BackupArchive archive,
    Map<String, String> acceptedFeeds,
    Map<String, String> publicKeys,
  ) async {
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

  Future<Map<String, String>> _existingArticleIdentities(String feedId) async {
    final rows = await _database
        .customSelect(
          'SELECT id,feed_id,guid,title,canonical_url,published_at,discovered_at,'
          'content_format,media_kind,starred FROM articles WHERE feed_id = ?',
          variables: [Variable(feedId)],
        )
        .asyncMap(_database.articles.mapFromRow)
        .get();
    final identities = <String, String>{};
    for (final article in rows) {
      final identity = _articleIdentity(article);
      if (!identities.containsKey(identity) ||
          article.id == stableContentId(feedId, identity)) {
        identities[identity] = article.id;
      }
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
