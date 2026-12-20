import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import 'app/app_providers.dart';
import 'app/startup.dart';
import 'app/theme.dart';
import 'app/trickle_app.dart';
import 'data/database/app_database.dart';
import 'data/network/safe_network_client.dart';
import 'data/repositories/article_repository.dart';
import 'data/repositories/episode_extras_repository.dart';
import 'data/repositories/feed_repository.dart';
import 'data/repositories/image_cache.dart';
import 'data/repositories/nostr_repository.dart';
import 'data/repositories/playback_source_resolver.dart';
import 'data/repositories/podcast_search_repository.dart';
import 'data/repositories/settings_repository.dart';
import 'data/security/private_feed_store.dart';
import 'features/downloads/download_coordinator.dart';
import 'features/player/trickle_audio_handler.dart';
import 'services/background_refresh_service.dart';
import 'services/backup_service.dart';
import 'services/library_repair.dart';
import 'services/notification_service.dart';
import 'services/opml_service.dart';
import 'services/sync_coordinator.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  _registerBundledLicenses();
  runApp(const _TrickleBootstrap());
}

void _registerBundledLicenses() {
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(const [
      'Space Grotesk',
    ], await rootBundle.loadString('assets/fonts/OFL-SpaceGrotesk.txt'));
    yield LicenseEntryWithLineBreaks(const [
      'Chakra Petch',
    ], await rootBundle.loadString('assets/fonts/OFL-ChakraPetch.txt'));
    yield LicenseEntryWithLineBreaks(const [
      '@mozilla/readability',
    ], await rootBundle.loadString('assets/licenses/readability.txt'));
  });
}

final class _TrickleBootstrap extends StatefulWidget {
  const _TrickleBootstrap();

  @override
  State<_TrickleBootstrap> createState() => _TrickleBootstrapState();
}

final class _TrickleBootstrapState extends State<_TrickleBootstrap> {
  late Future<Widget> _app;

  @override
  void initState() {
    super.initState();
    _app = WidgetsBinding.instance.endOfFrame.then((_) => _createApp());
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Widget>(
      future: _app,
      builder: (context, snapshot) {
        if (snapshot.hasData) return snapshot.requireData;
        return MaterialApp(
          title: 'trickle',
          debugShowCheckedModeBanner: false,
          theme: TrickleTheme.dark,
          home: LaunchView(
            onRetry: snapshot.hasError
                ? () => setState(() {
                    _app = _createApp();
                  })
                : null,
          ),
        );
      },
    );
  }
}

Future<Widget> _createApp() async {
  final database = AppDatabase();
  SafeNetworkClient? network;
  TrickleAudioHandler? audio;
  DownloadCoordinator? downloads;
  StreamSubscription<Object?>? completionSubscription;
  Future<void> dispose() async {
    await completionSubscription?.cancel();
    await downloads?.dispose();
    await audio?.disposeHandler();
    network?.close();
    await database.close();
  }

  try {
    network = await SafeNetworkClient.create();
    final privateFeeds = PrivateFeedStore();
    await _prepareSecureStoreForInstall(privateFeeds);
    try {
      await mergeLegacyDuplicates(database, privateFeeds);
    } on Object {
      // This optional repair is atomic and can retry on the next launch.
      debugPrint('Library cleanup deferred until the next launch.');
    }
    final settings = SettingsRepository(database);
    final nostr = NostrRepository(database: database, network: network);
    final articles = ArticleRepository(database, network, privateFeeds);
    final feedRepository = FeedRepository(
      database: database,
      network: network,
      privateFeeds: privateFeeds,
      nostr: nostr,
      articleCache: articles.cache,
    );
    final imageCache = SafeImageCache(network);
    final sources = PlaybackSourceResolver(database, privateFeeds, network);
    final audioHandler = TrickleAudioHandler(
      database: database,
      settings: settings,
      sourceResolver: sources,
      artworkLoader: (uri, {headers}) => imageCache
          .get(uri.toString(), headers: headers ?? const {})
          .catchError((Object _) => null),
    );
    audio = audioHandler;
    downloads = DownloadCoordinator(
      database: database,
      sources: sources,
      settings: settings,
    );
    completionSubscription = audioHandler.customEvent.listen((event) {
      if (event case {'type': 'completed', 'episodeId': String()}) {
        unawaited(downloads!.cleanupPlayed().catchError((Object _) {}));
      }
    });
    final notifications = NotificationService();
    final search = PodcastSearchRepository(database, network);
    final extras = EpisodeExtrasRepository(database, network, privateFeeds);
    final backup = BackupService(
      database,
      privateFeeds: privateFeeds,
      applyRestore: audioHandler.restoreLibrary,
      onImported: () async {
        feedRepository.invalidatePrivateFeedIndex();
        await articles.cache.reconcile();
      },
    );
    final opml = OpmlService(database, feedRepository, privateFeeds);
    final sync = SyncCoordinator(
      database: database,
      feeds: feedRepository,
      downloads: downloads,
      audio: audio,
      notifications: notifications,
    );

    unawaited(
      feedRepository.pruneUnsubscribedFeeds().catchError((Object _) {}),
    );
    unawaited(imageCache.evict());

    unawaited(downloads.initialize().catchError((Object _) {}));
    unawaited(notifications.initialize().catchError((Object _) {}));
    unawaited(
      BackgroundRefreshService().initialize().catchError((Object _) {}),
    );
    await audio.reloadQueueFromDatabase();
    await audio.restoreLastPlayback();
    try {
      await audio.initialize();
    } on Object {
      // Keep the library usable. Play retries native audio setup.
      debugPrint('Audio setup deferred until playback.');
    }
    return ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(database),
        networkProvider.overrideWithValue(network),
        imageCacheProvider.overrideWithValue(imageCache),
        feedRepositoryProvider.overrideWithValue(feedRepository),
        nostrRepositoryProvider.overrideWithValue(nostr),
        privateFeedStoreProvider.overrideWithValue(privateFeeds),
        podcastSearchProvider.overrideWithValue(search),
        articleRepositoryProvider.overrideWithValue(articles),
        episodeExtrasProvider.overrideWithValue(extras),
        settingsRepositoryProvider.overrideWithValue(settings),
        audioHandlerProvider.overrideWithValue(audio),
        downloadCoordinatorProvider.overrideWithValue(downloads),
        backupServiceProvider.overrideWithValue(backup),
        notificationServiceProvider.overrideWithValue(notifications),
        opmlServiceProvider.overrideWithValue(opml),
        syncCoordinatorProvider.overrideWithValue(sync),
      ],
      child: TrickleApp(sync: sync, onDispose: dispose),
    );
  } on Object {
    await dispose();
    rethrow;
  }
}

Future<void> _prepareSecureStoreForInstall(PrivateFeedStore store) async {
  final directory = await getApplicationSupportDirectory();
  final sentinel = File('${directory.path}/.trickle-install');
  if (await sentinel.exists()) return;
  // iOS Keychain entries can survive uninstall. A sandbox file cannot, so its
  // absence identifies a fresh install and prevents old private-feed secrets
  // from silently carrying into it.
  await store.clearStaleInstallData();
  await sentinel.create(recursive: true);
  await sentinel.writeAsString('1', flush: true);
}
