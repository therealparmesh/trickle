import 'dart:async';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/widgets.dart';
import 'package:workmanager/workmanager.dart';

import '../core/constants.dart';
import '../data/database/app_database.dart';
import '../data/network/safe_network_client.dart';
import '../data/repositories/feed_repository.dart';
import '../data/repositories/playback_source_resolver.dart';
import '../data/repositories/settings_repository.dart';
import '../data/security/private_feed_store.dart';
import '../features/downloads/download_coordinator.dart';
import 'notification_service.dart';
import 'sync_coordinator.dart';

const backgroundRefreshTask = 'com.parmscript.trickle.feed-refresh';
const _backgroundRefreshCadence = Duration(hours: 1);

@pragma('vm:entry-point')
void backgroundCallbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    WidgetsFlutterBinding.ensureInitialized();
    final database = AppDatabase();
    SafeNetworkClient? network;
    DownloadCoordinator? downloads;
    try {
      network = await SafeNetworkClient.create();
      final privateFeeds = PrivateFeedStore();
      final repository = FeedRepository(
        database: database,
        network: network,
        privateFeeds: privateFeeds,
      );
      final settings = SettingsRepository(database);
      final startedAt = DateTime.now().toUtc();
      final notifications = await RefreshNotificationWindow.open(
        database,
        now: startedAt,
      );
      final interval = await settings.refreshInterval();
      final stopwatch = Stopwatch()..start();
      Duration remaining() =>
          AppConstants.backgroundRefreshBudget - stopwatch.elapsed;
      // Feed revisions make a foreground refresh that overlaps this task a
      // safe no-op instead of making either isolate wait on a process lock.
      await repository.refreshAll(
        budget: remaining(),
        dueAt: startedAt,
        minimumAge: interval.duration,
        maxConcurrent: 2,
      );
      final sources = PlaybackSourceResolver(database, privateFeeds, network);
      downloads = DownloadCoordinator(
        database: database,
        sources: sources,
        settings: settings,
        recoverInterruptedDownloads: false,
      );
      await downloads.initialize();
      await applyPodcastAutomation(
        database: database,
        canStartDownload: () => remaining() > Duration.zero,
        downloadEpisode: (episodeId) => downloads!.startDownload(
          episodeId,
          automatic: true,
          remainingNetworkTime: remaining,
        ),
      );
      await downloads.cleanupPlayed();
      try {
        final counts = await notifications.counts();
        await NotificationService()
            .showNewItems(episodes: counts.episodes, articles: counts.articles)
            .timeout(AppConstants.shortOperationTimeout);
      } on Object {
        // A denied notification permission must not fail feed refresh.
      }
      return true;
    } on Object {
      return false;
    } finally {
      try {
        await downloads?.dispose();
      } finally {
        network?.close();
        try {
          await database.close();
        } finally {
          IsolateNameServer.lookupPortByName(backgroundDatabaseUpdatePort)
              ?.send(true);
        }
      }
    }
  });
}

final class BackgroundRefreshService {
  Future<void> initialize() async {
    await Workmanager().initialize(backgroundCallbackDispatcher);
    await Workmanager().registerPeriodicTask(
      backgroundRefreshTask,
      backgroundRefreshTask,
      frequency: _backgroundRefreshCadence,
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
      backoffPolicy: BackoffPolicy.exponential,
      backoffPolicyDelay: const Duration(minutes: 15),
      tag: 'feed-refresh',
    );
  }
}
