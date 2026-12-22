import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:trickle/app/app_providers.dart';
import 'package:trickle/app/theme.dart';
import 'package:trickle/core/constants.dart';
import 'package:trickle/data/database/app_database.dart';
import 'package:trickle/data/network/safe_network_client.dart';
import 'package:trickle/data/repositories/feed_repository.dart';
import 'package:trickle/data/repositories/podcast_search_repository.dart';
import 'package:trickle/data/repositories/playback_source_resolver.dart';
import 'package:trickle/data/repositories/settings_repository.dart';
import 'package:trickle/data/security/private_feed_store.dart';
import 'package:trickle/domain/feed_models.dart';
import 'package:trickle/features/downloads/download_coordinator.dart';
import 'package:trickle/features/player/trickle_audio_handler.dart';
import 'package:trickle/presentation/widgets/add_feed_dialog.dart';
import 'package:trickle/presentation/pages/feed_detail_page.dart';
import 'package:trickle/presentation/pages/search_page.dart';
import 'package:trickle/services/opml_service.dart';

import 'support/pump_until.dart';
import 'support/unused_downloader.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('catalog matching keeps token-distinct feeds separate', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final privateFeeds = PrivateFeedStore(
      storage: const FlutterSecureStorage(),
    );
    final searchNetwork = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = _CatalogAdapter(),
      addressValidator: (_) async {},
    );
    final feedNetwork = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = _ImmediateFeedAdapter(),
      addressValidator: (_) async {},
    );
    final repository = FeedRepository(
      database: database,
      network: feedNetwork,
      privateFeeds: privateFeeds,
    );
    addTearDown(() async {
      searchNetwork.close();
      feedNetwork.close();
      await database.close();
    });
    final result = await tester.runAsync(
      () => importOpmlSubscriptions(
        '''
        <opml version="2.0"><body>
          <outline
            type="rss"
            text="Explicit Signal"
            xmlUrl="HTTP://EXAMPLE.TEST/feed.xml?token=secret#catalog"
          />
        </body></opml>
        ''',
        subscribe: (subscription) async {
          await repository.subscribe(subscription.feedUrl);
        },
      ),
    );
    expect(result, isNotNull);
    expect(result!.imported, 1);
    expect(result.failed, 0);
    final imported = (await database.select(database.feeds).get()).single;
    expect(imported.kind, FeedKind.podcast.index);
    expect(imported.isPrivate, isTrue);
    expect(imported.feedUrl, startsWith('private://'));
    await tester.runAsync(
      () => repository.subscribe(
        'https://example.test/feed.xml',
        bearerToken: 'different-account',
      ),
    );

    final router = GoRouter(
      initialLocation: '/search',
      routes: [
        GoRoute(path: '/search', builder: (_, _) => const SearchPage.catalog()),
      ],
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          podcastSearchProvider.overrideWithValue(
            PodcastSearchRepository(database, searchNetwork),
          ),
          feedRepositoryProvider.overrideWithValue(repository),
          privateFeedStoreProvider.overrideWithValue(privateFeeds),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp.router(
          theme: TrickleTheme.dark,
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), 'signal');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();

    final importedRow = find.ancestor(
      of: find.text('Explicit Signal'),
      matching: find.byType(ListTile),
    );
    expect(
      find.descendant(of: importedRow, matching: find.text('Subscribed')),
      findsNothing,
    );
    await tester.tap(
      find.descendant(of: importedRow, matching: find.text('Subscribe')),
    );
    await pumpUntil(
      tester,
      find.descendant(of: importedRow, matching: find.text('Subscribed')),
    );
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    router.dispose();
  });

  testWidgets(
    'catalog subscription affects only its row and keeps search usable',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final searchNetwork = SafeNetworkClient.forTesting(
        Dio()..httpClientAdapter = _CatalogAdapter(),
        addressValidator: (_) async {},
      );
      final feedAdapter = _BlockingFeedAdapter();
      final feedNetwork = SafeNetworkClient.forTesting(
        Dio()..httpClientAdapter = feedAdapter,
        addressValidator: (_) async {},
      );
      final repository = FeedRepository(
        database: database,
        network: feedNetwork,
        privateFeeds: PrivateFeedStore(storage: const FlutterSecureStorage()),
      );
      final now = DateTime.utc(2026, 7, 18);
      await database
          .into(database.feeds)
          .insert(
            FeedsCompanion.insert(
              id: 'existing',
              title: 'Existing Signal',
              feedUrl: 'http://existing.test/feed.xml#catalog',
              kind: Value(FeedKind.podcast.index),
              createdAt: now,
              updatedAt: now,
            ),
          );
      final router = GoRouter(
        initialLocation: '/search',
        routes: [
          GoRoute(
            path: '/search',
            builder: (_, _) => const SearchPage.catalog(),
          ),
          GoRoute(
            path: '/feed/:id',
            builder: (_, _) => const Scaffold(body: Text('Podcast detail')),
          ),
          GoRoute(
            path: '/podcast-preview',
            builder: (_, _) => const Scaffold(body: Text('Podcast preview')),
          ),
        ],
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(database),
            podcastSearchProvider.overrideWithValue(
              PodcastSearchRepository(database, searchNetwork),
            ),
            feedRepositoryProvider.overrideWithValue(repository),
            remoteImagesProvider.overrideWith((_) => Stream.value(false)),
          ],
          child: MaterialApp.router(
            theme: TrickleTheme.dark,
            routerConfig: router,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(EditableText), 'signal');
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();

      expect(find.text('Explicit Signal'), findsOneWidget);
      expect(find.text('Second Signal'), findsOneWidget);
      expect(find.text('Existing Signal'), findsOneWidget);
      expect(find.text('E'), findsOneWidget);
      final firstRow = find.ancestor(
        of: find.text('Explicit Signal'),
        matching: find.byType(ListTile),
      );
      final secondRow = find.ancestor(
        of: find.text('Second Signal'),
        matching: find.byType(ListTile),
      );
      final existingRow = find.ancestor(
        of: find.text('Existing Signal'),
        matching: find.byType(ListTile),
      );
      expect(
        find.descendant(of: existingRow, matching: find.text('Subscribed')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: existingRow, matching: find.byType(TextButton)),
        findsNothing,
      );
      await tester.tap(find.text('Second Signal'));
      await tester.pumpAndSettle();
      expect(find.text('Podcast preview'), findsOneWidget);
      router.pop();
      await tester.pumpAndSettle();

      await tester.tap(
        find.descendant(of: firstRow, matching: find.text('Subscribe')),
      );
      for (
        var attempt = 0;
        attempt < 10 && !feedAdapter.started.isCompleted;
        attempt++
      ) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(feedAdapter.started.isCompleted, isTrue);
      expect(
        find.descendant(
          of: firstRow,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      final firstButton = tester.widget<TextButton>(
        find.descendant(of: firstRow, matching: find.byType(TextButton)),
      );
      expect(firstButton.onPressed, isNull);
      expect(
        find.descendant(of: firstRow, matching: find.text('Subscribe')),
        findsNothing,
      );
      final secondButton = tester.widget<TextButton>(
        find.descendant(of: secondRow, matching: find.byType(TextButton)),
      );
      expect(secondButton.onPressed, isNotNull);
      expect(
        find.descendant(of: secondRow, matching: find.text('Subscribe')),
        findsOneWidget,
      );

      feedAdapter.release.complete();
      await pumpUntil(
        tester,
        find.descendant(of: firstRow, matching: find.text('Subscribed')),
      );
      expect(find.text('Add podcast'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      router.dispose();
      searchNetwork.close();
      feedNetwork.close();
      await database.close();
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets('a redirected catalog subscription clears after removal', (
    tester,
  ) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final searchNetwork = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = _CatalogAdapter(),
      addressValidator: (_) async {},
    );
    final feedNetwork = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = _MovedFeedAdapter(),
      addressValidator: (_) async {},
    );
    final repository = FeedRepository(
      database: database,
      network: feedNetwork,
      privateFeeds: PrivateFeedStore(),
    );
    addTearDown(() async {
      searchNetwork.close();
      feedNetwork.close();
      await database.close();
    });
    final router = GoRouter(
      initialLocation: '/search',
      routes: [
        GoRoute(path: '/search', builder: (_, _) => const SearchPage.catalog()),
      ],
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          podcastSearchProvider.overrideWithValue(
            PodcastSearchRepository(database, searchNetwork),
          ),
          feedRepositoryProvider.overrideWithValue(repository),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp.router(
          theme: TrickleTheme.dark,
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), 'signal');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();

    final row = find.ancestor(
      of: find.text('Second Signal'),
      matching: find.byType(ListTile),
    );
    await tester.tap(
      find.descendant(of: row, matching: find.text('Subscribe')),
    );
    await pumpUntil(
      tester,
      find.descendant(of: row, matching: find.text('Subscribed')),
    );
    final feed = (await tester.runAsync(
      () => database.select(database.feeds).getSingle(),
    ))!;
    expect(feed.feedUrl, 'https://moved.test/feed.xml');

    await tester.runAsync(() => repository.deleteFeed(feed.id));
    await pumpUntil(
      tester,
      find.descendant(of: row, matching: find.text('Subscribe')),
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    router.dispose();
  });

  testWidgets(
    'a retained unsubscribed redirected feed clears Subscribed from a null snapshot',
    (tester) async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final searchNetwork = SafeNetworkClient.forTesting(
        Dio()..httpClientAdapter = _CatalogAdapter(),
        addressValidator: (_) async {},
      );
      final feedNetwork = SafeNetworkClient.forTesting(
        Dio()..httpClientAdapter = _MovedFeedAdapter(),
        addressValidator: (_) async {},
      );
      final repository = FeedRepository(
        database: database,
        network: feedNetwork,
        privateFeeds: PrivateFeedStore(),
      );
      addTearDown(() async {
        searchNetwork.close();
        feedNetwork.close();
        await database.close();
      });
      final snapshots = StreamController<Feed?>.broadcast();
      final snapshotProvider = StreamProvider<Feed?>((_) => snapshots.stream);
      final router = GoRouter(
        initialLocation: '/search',
        routes: [
          GoRoute(
            path: '/search',
            builder: (_, _) => const SearchPage.catalog(),
          ),
        ],
      );
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(database),
              podcastSearchProvider.overrideWithValue(
                PodcastSearchRepository(database, searchNetwork),
              ),
              feedRepositoryProvider.overrideWithValue(repository),
              feedSnapshotProvider.overrideWith(
                (ref, _) => ref.watch(snapshotProvider).value,
              ),
              remoteImagesProvider.overrideWith((_) => Stream.value(false)),
            ],
            child: MaterialApp.router(
              theme: TrickleTheme.dark,
              routerConfig: router,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(EditableText), 'signal');
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pumpAndSettle();

        final row = find.ancestor(
          of: find.text('Second Signal'),
          matching: find.byType(ListTile),
        );
        await tester.tap(
          find.descendant(of: row, matching: find.text('Subscribe')),
        );
        await pumpUntil(
          tester,
          find.descendant(of: row, matching: find.text('Subscribed')),
        );
        final feed = (await tester.runAsync(
          () => database.select(database.feeds).getSingle(),
        ))!;
        expect(feed.feedUrl, 'https://moved.test/feed.xml');

        await tester.runAsync(() async {
          await database
              .update(database.episodes)
              .write(const EpisodesCompanion(starred: Value(true)));
          await repository.deleteFeed(feed.id);
        });
        final retained = (await tester.runAsync(
          () => database.feedById(feed.id),
        ))!;
        expect(retained.subscribed, isFalse);

        snapshots.add(retained);
        await pumpUntil(
          tester,
          find.descendant(of: row, matching: find.text('Subscribe')),
        );
        expect(
          find.descendant(of: row, matching: find.text('Subscribed')),
          findsNothing,
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
        await snapshots.close();
        router.dispose();
      }
    },
  );

  testWidgets('catalog keeps results only for equivalent queries', (
    tester,
  ) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final adapter = _CatalogAdapter();
    final network = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = adapter,
      addressValidator: (_) async {},
    );
    final router = GoRouter(
      initialLocation: '/search',
      routes: [
        GoRoute(path: '/search', builder: (_, _) => const SearchPage.catalog()),
      ],
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          podcastSearchProvider.overrideWithValue(
            PodcastSearchRepository(database, network),
          ),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp.router(
          theme: TrickleTheme.dark,
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(EditableText), 'joe');
    await tester.pump(const Duration(milliseconds: 500));
    await pumpUntil(tester, find.text('Explicit Signal'));
    expect(adapter.requests, 1);

    await tester.enterText(find.byType(EditableText), 'Joe');
    await tester.pump();
    expect(find.text('Explicit Signal'), findsOneWidget);
    expect(find.text('Searching'), findsNothing);
    await tester.pump(const Duration(milliseconds: 500));
    expect(adapter.requests, 1);

    await tester.enterText(find.byType(EditableText), 'other');
    await tester.pump();
    expect(find.text('Explicit Signal'), findsNothing);
    await tester.enterText(find.byType(EditableText), ' ');
    await tester.pump();
    await tester.tap(find.byTooltip('Clear search'));
    await tester.pump();
    expect(find.byTooltip('Clear search'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    router.dispose();
    network.close();
    await database.close();
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('catalog rows preserve titles and actions at large text', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(430, 932));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = _CatalogAdapter(),
      addressValidator: (_) async {},
    );
    final router = GoRouter(
      initialLocation: '/search',
      routes: [
        GoRoute(path: '/search', builder: (_, _) => const SearchPage.catalog()),
      ],
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          podcastSearchProvider.overrideWithValue(
            PodcastSearchRepository(database, network),
          ),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp.router(
          theme: TrickleTheme.dark,
          routerConfig: router,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(3.2)),
            child: child!,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(EditableText), 'signal');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();

    final title = tester.widget<Text>(find.text('Explicit Signal'));
    expect(title.maxLines, 4);
    expect(find.text('Subscribe'), findsNWidgets(2));
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    router.dispose();
    network.close();
    await database.close();
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('podcast detail can unsubscribe and resubscribe in place', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = _ImmediateFeedAdapter(),
      addressValidator: (_) async {},
    );
    final repository = FeedRepository(
      database: database,
      network: network,
      privateFeeds: PrivateFeedStore(storage: const FlutterSecureStorage()),
    );
    final settings = SettingsRepository(database);
    final sources = PlaybackSourceResolver(
      database,
      PrivateFeedStore(),
      network,
    );
    final audio = TrickleAudioHandler(
      database: database,
      settings: settings,
      sourceResolver: sources,
    );
    final downloads = DownloadCoordinator(
      downloader: UnusedDownloader(),
      database: database,
      settings: settings,
      sources: sources,
    );
    final now = DateTime.utc(2026, 7, 22);
    await database
        .into(database.feeds)
        .insert(
          FeedsCompanion.insert(
            id: 'podcast',
            title: 'Signal Podcast',
            description: const Value('Stored show description'),
            feedUrl: 'https://resubscribe.test/feed.xml',
            kind: Value(FeedKind.podcast.index),
            createdAt: now,
            updatedAt: now,
          ),
        );
    await database
        .into(database.episodes)
        .insert(
          EpisodesCompanion.insert(
            id: 'stored-episode',
            feedId: 'podcast',
            title: 'Stored episode',
            description: const Value('<p>Stored episode notes.</p>'),
            enclosureUrl: 'https://resubscribe.test/stored.mp3',
            discoveredAt: now,
          ),
        );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          feedRepositoryProvider.overrideWithValue(repository),
          audioHandlerProvider.overrideWithValue(audio),
          downloadCoordinatorProvider.overrideWithValue(downloads),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: const FeedDetailPage(feedId: 'podcast'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Podcast settings'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Unsubscribe'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Unsubscribe'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Unsubscribe'));
    await tester.pump();

    expect(find.text('Subscription unavailable'), findsNothing);
    expect(find.text('Stored show description'), findsOneWidget);
    expect(find.text('Stored episode'), findsOneWidget);

    await tester.pumpAndSettle();

    expect(find.text('Subscribe'), findsOneWidget);
    expect(find.text('Stored show description'), findsOneWidget);
    expect(find.text('Stored episode'), findsOneWidget);
    expect(find.text('Stored episode notes.'), findsOneWidget);

    await tester.tap(find.text('Subscribe'));
    await pumpUntil(tester, find.byTooltip('Podcast settings'));
    await pumpUntil(tester, find.text('First episode'));
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    final disposal = audio.disposeHandler();
    await tester.pumpAndSettle();
    await disposal;
    await downloads.dispose();
    network.close();
    await database.close();
  });

  testWidgets('removing a private podcast works without its saved credential', (
    tester,
  ) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = SafeNetworkClient.forTesting(
      Dio(),
      addressValidator: (_) async {
        throw StateError('Unsubscribing should not make a network request');
      },
    );
    FlutterSecureStorage.setMockInitialValues({
      'private-feed:broken': 'invalid JSON',
    });
    final privateFeeds = PrivateFeedStore(
      storage: const FlutterSecureStorage(),
    );
    final repository = FeedRepository(
      database: database,
      network: network,
      privateFeeds: privateFeeds,
    );
    final audio = TrickleAudioHandler(
      database: database,
      settings: SettingsRepository(database),
      sourceResolver: PlaybackSourceResolver(database, privateFeeds, network),
    );
    final now = DateTime.utc(2026, 7, 22);
    await database
        .into(database.feeds)
        .insert(
          FeedsCompanion.insert(
            id: 'private-show',
            title: 'Private podcast',
            feedUrl: 'private://broken',
            kind: Value(FeedKind.podcast.index),
            isPrivate: const Value(true),
            credentialRef: const Value('broken'),
            createdAt: now,
            updatedAt: now,
          ),
        );
    final router = GoRouter(
      initialLocation: '/feed',
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(body: Text('Library')),
        ),
        GoRoute(
          path: '/feed',
          builder: (_, _) => const FeedDetailPage(feedId: 'private-show'),
        ),
      ],
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          feedRepositoryProvider.overrideWithValue(repository),
          privateFeedStoreProvider.overrideWithValue(privateFeeds),
          audioHandlerProvider.overrideWithValue(audio),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Podcast settings'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Unsubscribe'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Unsubscribe'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Unsubscribe'));
    await tester.pumpAndSettle();
    expect(await database.feedById('private-show'), isNull);
    expect(find.text('Library'), findsOneWidget);
    expect(find.text('Subscribe'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    router.dispose();
    await tester.pump(const Duration(milliseconds: 1));
    final disposal = audio.disposeHandler();
    await tester.pumpAndSettle();
    await disposal;
    network.close();
    await database.close();
  });

  testWidgets('catalog podcast loads real metadata without subscribing', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = _ImmediateFeedAdapter(),
      addressValidator: (_) async {},
    );
    final repository = FeedRepository(
      database: database,
      network: network,
      privateFeeds: PrivateFeedStore(storage: const FlutterSecureStorage()),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          feedRepositoryProvider.overrideWithValue(repository),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: FeedDetailPage.catalog(
            podcast: PodcastSearchResult(
              name: 'Catalog title',
              author: 'Catalog author',
              feedUrl: Uri.parse('https://resubscribe.test/feed.xml'),
              artworkUrl: null,
              genre: 'Technology',
              episodeCount: 1,
              explicit: false,
            ),
          ),
        ),
      ),
    );

    await pumpUntil(tester, find.text('First episode'));
    expect(find.text('Signal Podcast'), findsWidgets);
    expect(find.text('Actual show description'), findsOneWidget);
    expect(find.text('Episode preview notes.'), findsOneWidget);
    expect(find.text('Subscribe'), findsOneWidget);
    await tester.ensureVisible(find.byTooltip('Play episode'));
    await tester.pumpAndSettle();
    final play = tester.getSemantics(
      find.bySemanticsLabel('Play First episode'),
    );
    expect(play.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    expect(await database.select(database.feeds).get(), isEmpty);
    expect(await database.select(database.episodes).get(), isEmpty);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    network.close();
    await database.close();
  });

  testWidgets(
    'manual adds explain a type mismatch and use the correct collection',
    (tester) async {
      for (final podcastIntent in [false, true]) {
        FlutterSecureStorage.setMockInitialValues({});
        final database = AppDatabase.forTesting(NativeDatabase.memory());
        final network = SafeNetworkClient.forTesting(
          Dio()..httpClientAdapter = _ImmediateFeedAdapter(),
          addressValidator: (_) async {},
        );
        final repository = FeedRepository(
          database: database,
          network: network,
          privateFeeds: PrivateFeedStore(storage: const FlutterSecureStorage()),
        );
        final router = GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (context, _) => Scaffold(
                body: FilledButton(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => podcastIntent
                        ? const AddFeedDialog.podcast()
                        : const AddFeedDialog(),
                  ),
                  child: const Text('Add subscription'),
                ),
              ),
            ),
            GoRoute(
              path: '/feed/:id',
              builder: (_, state) => Scaffold(
                body: Text('Details: ${state.pathParameters['id']}'),
              ),
            ),
          ],
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(database),
              feedRepositoryProvider.overrideWithValue(repository),
            ],
            child: MaterialApp.router(
              theme: TrickleTheme.dark,
              routerConfig: router,
            ),
          ),
        );
        await tester.tap(find.text('Add subscription'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byType(EditableText).first,
          podcastIntent
              ? 'https://example.test/reader.xml'
              : 'https://example.test/feed.xml',
        );
        await tester.tap(find.text('Subscribe'));
        await pumpUntilCondition(
          tester,
          () => find.byType(AddFeedDialog).evaluate().isEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));
        final feed = (await database.select(database.feeds).get()).single;
        expect(
          feed.kind,
          (podcastIntent ? FeedKind.reader : FeedKind.podcast).index,
        );
        expect(find.text('Details: ${feed.id}'), findsOneWidget);
        expect(
          find.text(
            podcastIntent
                ? 'This is a feed. Added to Feeds.'
                : 'This is a podcast. Added to Podcasts.',
          ),
          findsOneWidget,
        );
        expect(
          await database.select(database.episodes).get(),
          hasLength(podcastIntent ? 0 : 1),
        );
        expect(
          await database.select(database.articles).get(),
          hasLength(podcastIntent ? 1 : 0),
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
        router.dispose();
        network.close();
        await database.close();
      }
    },
  );

  testWidgets('add feed rejects malformed addresses before subscribing', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [feedsProvider.overrideWith((_) => Stream.value(const []))],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: const Scaffold(body: AddFeedDialog()),
        ),
      ),
    );

    await tester.enterText(
      find.byType(EditableText).first,
      'ftp://example.com/feed',
    );
    await tester.tap(find.text('Subscribe'));
    await tester.pump();
    expect(find.text('Use an HTTP or HTTPS address.'), findsOneWidget);

    await tester.enterText(
      find.byType(EditableText).first,
      'https://user:password@example.com/feed',
    );
    await tester.tap(find.text('Subscribe'));
    await tester.pump();
    expect(
      find.text(
        'Remove the username and password from the URL. Use the Private feed fields instead.',
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('add YouTube feed uses focused copy and rejects other hosts', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [feedsProvider.overrideWith((_) => Stream.value(const []))],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: const Scaffold(body: AddFeedDialog.youtube()),
        ),
      ),
    );

    expect(find.text('Add YouTube feed'), findsOneWidget);
    expect(
      find.text(
        'Paste a public YouTube channel or playlist. trickle finds its feed automatically.',
      ),
      findsOneWidget,
    );
    expect(find.text('Private feed'), findsNothing);

    await tester.enterText(
      find.byType(EditableText).first,
      'https://example.com/channel',
    );
    await tester.tap(find.text('Subscribe'));
    await tester.pump();
    expect(
      find.text('Enter a YouTube channel, playlist, or YouTube Atom feed URL.'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('add YouTube feed accepts http:// YouTube handle URLs', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final adapter = _YouTubeFeedAdapter();
    final network = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = adapter,
      addressValidator: (_) async {},
    );
    final repository = FeedRepository(
      database: database,
      network: network,
      privateFeeds: PrivateFeedStore(storage: const FlutterSecureStorage()),
    );
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (context, _) => Scaffold(
            body: FilledButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => const AddFeedDialog.youtube(),
              ),
              child: const Text('Add YouTube'),
            ),
          ),
        ),
        GoRoute(
          path: '/feed/:id',
          builder: (_, state) =>
              Scaffold(body: Text('Details: ${state.pathParameters['id']}')),
        ),
      ],
    );
    addTearDown(() async {
      router.dispose();
      network.close();
      await database.close();
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          feedRepositoryProvider.overrideWithValue(repository),
        ],
        child: MaterialApp.router(
          theme: TrickleTheme.dark,
          routerConfig: router,
        ),
      ),
    );
    await tester.tap(find.text('Add YouTube'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(EditableText).first,
      'http://youtube.com/@channel',
    );
    await tester.tap(find.text('Subscribe'));
    await pumpUntilCondition(
      tester,
      () => find.byType(AddFeedDialog).evaluate().isEmpty,
    );
    await tester.pump(const Duration(milliseconds: 300));

    final feed = (await database.select(database.feeds).get()).single;
    expect(
      feed.feedUrl,
      'https://www.youtube.com/feeds/videos.xml?channel_id=UC_x5XG1OV2P6uZZ5FSM9Ttw',
    );
    expect(feed.kind, FeedKind.reader.index);
    expect(adapter.requestedSchemes, everyElement('https'));
    expect(find.text('Details: ${feed.id}'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('feed subscription leaves the add dialog dismissible', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final adapter = _BlockingFeedAdapter();
    final network = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = adapter,
      addressValidator: (_) async {},
    );
    final repository = FeedRepository(
      database: database,
      network: network,
      privateFeeds: PrivateFeedStore(storage: const FlutterSecureStorage()),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          feedRepositoryProvider.overrideWithValue(repository),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: Builder(
            builder: (context) => Scaffold(
              body: FilledButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => const AddFeedDialog(),
                ),
                child: const Text('Open add feed'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open add feed'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(EditableText).first,
      'https://example.test/feed.xml',
    );
    await tester.tap(find.text('Subscribe'));
    for (
      var attempt = 0;
      attempt < 10 && !adapter.started.isCompleted;
      attempt++
    ) {
      await tester.pump(const Duration(milliseconds: 10));
    }

    expect(find.text('Subscribing…'), findsOneWidget);
    final cancel = tester.widget<TextButton>(
      find.widgetWithText(TextButton, 'Close'),
    );
    expect(cancel.onPressed, isNotNull);
    await tester.tap(find.widgetWithText(TextButton, 'Close'));
    await tester.pumpAndSettle();
    expect(find.byType(AddFeedDialog), findsNothing);

    adapter.release.complete();
    await pumpUntilCondition(
      tester,
      () async => (await database.select(database.feeds).get()).isNotEmpty,
    );
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    network.close();
    await database.close();
    await tester.pump(const Duration(milliseconds: 1));
  });
}

final class _CatalogAdapter implements HttpClientAdapter {
  int requests = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests++;
    return ResponseBody.fromString(
      '''
      {
        "results": [
          {
            "collectionName": "Explicit Signal",
            "artistName": "trickle tests",
            "feedUrl": "https://example.test/feed.xml",
            "trackCount": 12,
            "collectionExplicitness": "explicit"
          },
          {
            "collectionName": "Second Signal",
            "artistName": "trickle tests",
            "feedUrl": "https://second.test/feed.xml",
            "trackCount": 4,
            "collectionExplicitness": "cleaned"
          },
          {
            "collectionName": "Existing Signal",
            "artistName": "trickle tests",
            "feedUrl": "https://existing.test/feed.xml",
            "trackCount": 8,
            "collectionExplicitness": "cleaned"
          }
        ]
      }
      ''',
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _BlockingFeedAdapter implements HttpClientAdapter {
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (!started.isCompleted) started.complete();
    await release.future;
    return ResponseBody.fromString(
      '''
      <rss version="2.0">
        <channel>
          <title>Explicit Signal</title>
          <item>
            <guid>episode-1</guid>
            <title>First episode</title>
            <enclosure
              url="https://example.test/audio.mp3"
              type="audio/mpeg"
            />
          </item>
        </channel>
      </rss>
      ''',
      200,
      headers: {
        Headers.contentTypeHeader: ['application/rss+xml'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Permanently moves the second catalog feed to another host.
final class _MovedFeedAdapter implements HttpClientAdapter {
  final _feed = _ImmediateFeedAdapter();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.uri.host == 'second.test') {
      return ResponseBody.fromString(
        '',
        301,
        headers: {
          'location': ['https://moved.test/feed.xml'],
        },
      );
    }
    return _feed.fetch(options, requestStream, cancelFuture);
  }

  @override
  void close({bool force = false}) {}
}

final class _ImmediateFeedAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString(
      options.uri.path == '/reader.xml'
          ? '''
      <rss version="2.0"><channel><title>Signal Feed</title>
        <item><guid>article-1</guid><title>Article</title>
          <link>https://example.test/article</link></item>
      </channel></rss>
      '''
          : '''
      <rss version="2.0"
        xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
        <channel>
          <title>Signal Podcast</title>
          <description>Actual show description</description>
          <item>
            <guid>episode-1</guid>
            <title>First episode</title>
            <description><![CDATA[<p>Episode preview notes.</p>]]></description>
            <itunes:duration>42:30</itunes:duration>
            <enclosure
              url="https://resubscribe.test/audio.mp3"
              type="audio/mpeg"
            />
          </item>
        </channel>
      </rss>
      ''',
      200,
      headers: {
        Headers.contentTypeHeader: ['application/rss+xml'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _YouTubeFeedAdapter implements HttpClientAdapter {
  final requestedSchemes = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requestedSchemes.add(options.uri.scheme);
    if (options.uri.path == '/@channel') {
      return ResponseBody.fromString(
        '<html><head><meta itemprop="channelId" content="UC_x5XG1OV2P6uZZ5FSM9Ttw"></head></html>',
        200,
        headers: {
          Headers.contentTypeHeader: ['text/html'],
        },
      );
    }
    return ResponseBody.fromString(
      '''
      <feed xmlns="http://www.w3.org/2005/Atom">
        <title>Signal Channel</title>
        <entry>
          <id>yt:video:dQw4w9WgXcQ</id>
          <title>Demo video</title>
          <link rel="alternate" href="https://www.youtube.com/watch?v=dQw4w9WgXcQ"/>
        </entry>
      </feed>
      ''',
      200,
      headers: {
        Headers.contentTypeHeader: ['application/atom+xml'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
