import 'package:drift/drift.dart';

import '../core/constants.dart';
import '../core/errors.dart';
import '../core/progress_operation.dart';
import '../core/serial_operations.dart';
import '../data/database/app_database.dart';
import '../data/repositories/feed_repository.dart';
import '../features/downloads/download_coordinator.dart';
import '../features/player/trickle_audio_handler.dart';
import 'notification_service.dart';

const backgroundDatabaseUpdatePort = 'trickle.background-database-updates';

final class SyncResult {
  const SyncResult({this.failedFeeds = 0});

  final int failedFeeds;
}

/// Runs foreground refresh work without requiring an account or server.
final class SyncCoordinator {
  SyncCoordinator({
    required AppDatabase database,
    required FeedRepository feeds,
    required DownloadCoordinator downloads,
    required TrickleAudioHandler audio,
    required NotificationService notifications,
  }) : _database = database,
       _feeds = feeds,
       _downloads = downloads,
       _audio = audio,
       _notifications = notifications;

  final AppDatabase _database;
  final FeedRepository _feeds;
  final DownloadCoordinator _downloads;
  final TrickleAudioHandler _audio;
  final NotificationService _notifications;

  final _refreshes = SerialOperations();
  final _fullRefresh = ProgressOperation<SyncResult>();
  bool _notifyRequested = false;

  Future<SyncResult> refresh({
    bool notify = false,
    ProgressCallback? onProgress,
  }) {
    _notifyRequested |= notify;
    return _fullRefresh.run(
      (report) => _refreshes
          .run(() => _runRefresh(report))
          .whenComplete(() => _notifyRequested = false),
      onProgress: onProgress,
    );
  }

  Future<SyncResult> refreshFeed(Feed feed) =>
      _refreshes.run(() => _runFeedRefresh(feed));

  Future<SyncResult> _runFeedRefresh(Feed feed) async {
    final refreshed = await _feeds.refreshFeed(feed);
    if (!refreshed) {
      return const SyncResult(failedFeeds: 1);
    }
    await _applyAutomation(feedIds: {feed.id});
    return const SyncResult();
  }

  Future<void> _applyAutomation({Set<String>? feedIds}) async {
    await applyPodcastAutomation(
      database: _database,
      feedIds: feedIds,
      onQueueStaged: _audio.reloadQueueFromDatabase,
      downloadEpisode: (id) => _downloads.startDownload(id, automatic: true),
    );
    await _downloads.cleanupPlayed();
  }

  Future<SyncResult> _runRefresh(ProgressCallback report) async {
    final refreshResult = await _feeds.refreshAll(onProgress: report);
    await _applyAutomation();
    if (_notifyRequested) {
      try {
        await _notifications.showNewItems(
          episodes: refreshResult.newEpisodes,
          articles: refreshResult.newArticles,
        );
      } on Object {
        // Notification permission or OS delivery must not fail synchronization.
      }
    }
    return SyncResult(failedFeeds: refreshResult.failedFeeds);
  }

  Future<void> resumeMaintenance() async {
    _database.notifyExternalChanges();
    await _refreshes.run(() async {
      await _audio.reloadQueueFromDatabase();
      await _downloads.cleanupPlayed();
    });
  }
}

Future<void> applyPodcastAutomation({
  required AppDatabase database,
  required Future<void> Function(String episodeId) downloadEpisode,
  Future<void> Function()? onQueueStaged,
  Set<String>? feedIds,
  bool Function()? canStartDownload,
}) async {
  final query = database.select(database.feeds);
  query.where(
    (row) =>
        row.subscribed.equals(true) &
        (feedIds == null ? const Constant(true) : row.id.isIn(feedIds)),
  );
  final feeds = await query.get();
  if (feeds.isEmpty) return;
  final feedsById = {for (final feed in feeds) feed.id: feed};
  // The downloader can fail long after enqueue. Keep those transfers
  // eligible independently of first-discovery and queue automation.
  final episodes = database.episodes;
  final downloads = database.mediaDownloads;
  final retries = database.selectOnly(downloads)
    ..addColumns([downloads.episodeId])
    ..where(
      downloads.automatic.equals(true) &
          downloads.status.equals(DownloadState.failed.index),
    );
  final pendingQuery =
      database.select(episodes).join([
          leftOuterJoin(downloads, downloads.episodeId.equalsExp(episodes.id)),
        ])
        ..where(
          (episodes.automationApplied.equals(false) |
                  episodes.id.isInQuery(retries)) &
              (feedIds == null
                  ? const Constant(true)
                  : episodes.feedId.isIn(feedsById.keys)),
        )
        ..orderBy([
          OrderingTerm.asc(episodes.feedId),
          OrderingTerm.desc(episodes.publishedAt),
          OrderingTerm.desc(episodes.discoveredAt),
        ]);
  final pendingByFeed = <String, List<Episode>>{};
  final downloadsByEpisode = <String, MediaDownload>{};
  final appliedIds = <String>[];
  final retiredRetryTaskIds = <String>[];
  for (final row in await pendingQuery.get()) {
    final episode = row.readTable(episodes);
    final download = row.readTableOrNull(downloads);
    if (episode.played) {
      if (!episode.automationApplied) appliedIds.add(episode.id);
      if (download != null &&
          download.automatic &&
          download.status == DownloadState.failed.index) {
        retiredRetryTaskIds.add(download.taskId);
      }
      continue;
    }
    if (episode.automationApplied &&
        feedsById[episode.feedId]?.autoDownload != true) {
      continue;
    }
    pendingByFeed.putIfAbsent(episode.feedId, () => []).add(episode);
    if (download != null) {
      downloadsByEpisode[episode.id] = download;
    }
  }
  for (final chunk in AppDatabase.idBatches(retiredRetryTaskIds)) {
    await (database.update(downloads)..where(
          (row) =>
              row.taskId.isIn(chunk) &
              row.status.equals(DownloadState.failed.index),
        ))
        .write(const MediaDownloadsCompanion(automatic: Value(false)));
  }
  if (pendingByFeed.isNotEmpty) {
    final queueIds = [
      for (final feed in feeds)
        if (feed.autoQueue)
          for (final episode in pendingByFeed[feed.id] ?? const <Episode>[])
            if (!episode.automationApplied && !episode.queueAutomationApplied)
              episode.id,
    ];
    var queueSucceeded = true;
    if (queueIds.isNotEmpty) {
      try {
        await database.stageAutomaticQueueAdditions(queueIds);
      } on Object {
        queueSucceeded = false;
      }
      if (queueSucceeded && onQueueStaged != null) {
        try {
          await onQueueStaged();
        } on Object {
          // The staged queue is durable; a later reload can publish it.
        }
      }
    }
    for (final feed in feeds) {
      final pending = pendingByFeed[feed.id] ?? const <Episode>[];
      if (pending.isEmpty) continue;
      final limit = feed.autoDownloadLimit.clamp(1, 10);
      var newItems = 0;
      for (final episode in pending) {
        if (!episode.automationApplied) newItems++;
        if (!episode.automationApplied &&
            feed.autoQueue &&
            !episode.queueAutomationApplied &&
            !queueSucceeded) {
          continue;
        }
        final existing = downloadsByEpisode[episode.id];
        if (feed.autoDownload &&
            (existing != null || newItems <= limit) &&
            canAutoDownload(episode, existing)) {
          if (canStartDownload?.call() == false) continue;
          try {
            await downloadEpisode(episode.id);
          } on UnsupportedDownloadException {
            // A changed enclosure may no longer support a pending retry.
            if (existing != null) {
              await (database.update(
                downloads,
              )..where((row) => row.taskId.equals(existing.taskId))).write(
                const MediaDownloadsCompanion(automatic: Value(false)),
              );
            }
          } on Object {
            continue;
          }
        }
        if (!episode.automationApplied) appliedIds.add(episode.id);
      }
    }
  }
  for (final chunk in AppDatabase.idBatches(appliedIds)) {
    await (database.update(database.episodes)
          ..where((row) => row.id.isIn(chunk)))
        .write(const EpisodesCompanion(automationApplied: Value(true)));
  }
}
