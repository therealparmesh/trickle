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
  late Future<_TrickleRuntime> _runtime;

  @override
  void initState() {
    super.initState();
    final firstFrame = Completer<_TrickleRuntime>();
    _runtime = firstFrame.future;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(
        Future<_TrickleRuntime>(_createRuntime)
            .then(firstFrame.complete, onError: firstFrame.completeError),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<_TrickleRuntime>(
      future: _runtime,
      builder: (context, snapshot) {
        final runtime = snapshot.data;
        if (runtime != null) return runtime.buildApp();
        return MaterialApp(
          title: 'trickle',
          debugShowCheckedModeBanner: false,
          theme: TrickleTheme.dark,
          home: LaunchView(
            onRetry: snapshot.hasError
                ? () => setState(
                    () => _runtime = Future<_TrickleRuntime>(_createRuntime),
                  )
                : null,
          ),
        );
      },
    );
  }
}

final class _TrickleRuntime {
  _TrickleRuntime({
    required this.database,
    required this.network,
    required this.imageCache,
    required this.audio,
    required this.downloads,
    required this.completionSubscription,
    required this.feedRepository,
    required this.nostr,
    required this.privateFeeds,
    required this.search,
    required this.articles,
    required this.extras,
    required this.settings,
    required this.backup,
    required this.notifications,
    required this.opml,
    required this.sync,
  });

  final AppDatabase database;
  final SafeNetworkClient network;
  final SafeImageCache imageCache;
  final TrickleAudioHandler audio;
  final DownloadCoordinator downloads;
  final StreamSubscription<Object?> completionSubscription;
  final FeedRepository feedRepository;
  final NostrRepository nostr;
  final PrivateFeedStore privateFeeds;
  final PodcastSearchRepository search;
  final ArticleRepository articles;
  final EpisodeExtrasRepository extras;
  final SettingsRepository settings;
  final BackupService backup;
  final NotificationService notifications;
  final OpmlService opml;
  final SyncCoordinator sync;
  bool _disposed = false;

  Widget buildApp() {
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
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await completionSubscription.cancel();
    await downloads.dispose();
    await audio.disposeHandler();
    network.close();
    await database.close();
  }
}

Future<_TrickleRuntime> _createRuntime() async {
  final database = AppDatabase();
  SafeNetworkClient? network;
  TrickleAudioHandler? audio;
  DownloadCoordinator? downloads;
  StreamSubscription<Object?>? completionSubscription;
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
      if (event is Map && event['type'] == 'completed') {
        if (event['episodeId'] != null) {
          unawaited(downloads!.cleanupPlayed().catchError((Object _) {}));
        }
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
      feedRepository
          .pruneUnsubscribedFeeds()
          .catchError((Object _) {})
          .whenComplete(() => articles.cache.reconcile()),
    );
    unawaited(imageCache.evict());

    unawaited(downloads.initialize().catchError((Object _) {}));
    unawaited(notifications.initialize().catchError((Object _) {}));
    unawaited(
      BackgroundRefreshService().initialize().catchError((Object _) {}),
    );
    await audio.reloadQueueFromDatabase();
    await audio.initialize();
    await audio.restoreLastPlayback();
    return _TrickleRuntime(
      database: database,
      network: network,
      imageCache: imageCache,
      audio: audio,
      downloads: downloads,
      completionSubscription: completionSubscription,
      feedRepository: feedRepository,
      nostr: nostr,
      privateFeeds: privateFeeds,
      search: search,
      articles: articles,
      extras: extras,
      settings: settings,
      backup: backup,
      notifications: notifications,
      opml: opml,
      sync: sync,
    );
  } on Object {
    await completionSubscription?.cancel();
    await downloads?.dispose();
    await audio?.disposeHandler();
    network?.close();
    await database.close();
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
