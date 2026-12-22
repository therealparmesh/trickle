import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:dio/dio.dart';
import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:drift/drift.dart' hide Column, isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:trickle/app/app_providers.dart';
import 'package:trickle/app/router.dart';
import 'package:trickle/app/startup.dart';
import 'package:trickle/app/theme.dart';
import 'package:trickle/core/constants.dart';
import 'package:trickle/core/content_filters.dart';
import 'package:trickle/core/feed_category.dart';
import 'package:trickle/data/database/app_database.dart';
import 'package:trickle/data/network/safe_network_client.dart';
import 'package:trickle/data/repositories/article_repository.dart';
import 'package:trickle/data/repositories/feed_repository.dart';
import 'package:trickle/data/repositories/episode_extras_repository.dart';
import 'package:trickle/data/repositories/settings_repository.dart';
import 'package:trickle/data/security/private_feed_store.dart';
import 'package:trickle/features/player/trickle_audio_handler.dart';
import 'package:trickle/data/repositories/playback_source_resolver.dart';
import 'package:trickle/presentation/app_shell.dart';
import 'package:trickle/presentation/pages/downloads_page.dart';
import 'package:trickle/presentation/pages/episode_page.dart';
import 'package:trickle/presentation/pages/feed_detail_page.dart';
import 'package:trickle/presentation/pages/home_page.dart';
import 'package:trickle/presentation/pages/player_page.dart';
import 'package:trickle/presentation/pages/podcasts_page.dart';
import 'package:trickle/presentation/pages/queue_page.dart';
import 'package:trickle/presentation/pages/reader_page.dart';
import 'package:trickle/presentation/pages/saved_page.dart';
import 'package:trickle/presentation/pages/settings_page.dart';
import 'package:trickle/presentation/widgets/common.dart';
import 'package:trickle/presentation/widgets/add_feed_dialog.dart';
import 'package:trickle/presentation/widgets/content_list_controls.dart';
import 'package:trickle/presentation/widgets/content_tiles.dart';
import 'package:trickle/presentation/widgets/design_system.dart';
import 'package:trickle/presentation/widgets/episode_playback_button.dart';
import 'package:trickle/presentation/widgets/navigation_glitch.dart';
import 'package:trickle/services/opml_service.dart';

import 'support/playback_harness.dart';

void main() {
  setUpAll(() async {
    final font = FontLoader('SpaceGrotesk')
      ..addFont(rootBundle.load('assets/fonts/SpaceGrotesk-400.ttf'))
      ..addFont(rootBundle.load('assets/fonts/SpaceGrotesk-700.ttf'));
    await font.load();
  });

  testWidgets(
    'reopened Settings rejoins an import without another scope prompt',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final network = SafeNetworkClient.forTesting(
        Dio(),
        addressValidator: (_) async {},
      );
      final store = PrivateFeedStore();
      final picker = Completer<XFile?>();
      var picks = 0;
      final service = OpmlService(
        db,
        FeedRepository(database: db, network: network, privateFeeds: store),
        store,
        pickFile: () {
          picks++;
          return picker.future;
        },
      );
      addTearDown(network.close);
      addTearDown(db.close);
      final active = service.pickAndImport(scope: OpmlScope.podcasts);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            settingsRepositoryProvider.overrideWithValue(
              SettingsRepository(db),
            ),
            opmlServiceProvider.overrideWithValue(service),
          ],
          child: MaterialApp(
            theme: TrickleTheme.dark,
            home: const SettingsPage(),
          ),
        ),
      );
      final tile = find.text('Import OPML');
      await tester.scrollUntilVisible(
        tile,
        180,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(tile);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('What are you importing?'), findsNothing);
      expect(picks, 1);
      final row = find.ancestor(of: tile, matching: find.byType(ListTile));
      expect(tester.widget<ListTile>(row).onTap, isNull);
      picker.complete(null);
      await active;
      await tester.pumpAndSettle();
      expect(tester.widget<ListTile>(row).onTap, isNotNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets('OPML choices stay reachable in landscape at large text', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    await tester.binding.setSurfaceSize(const Size(700, 320));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsRepositoryProvider.overrideWithValue(SettingsRepository(db)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: const SettingsPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final export = find.text('Export OPML');
    await tester.scrollUntilVisible(
      export,
      180,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(export);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    final last = find.text('All subscriptions');
    await tester.ensureVisible(last);
    await tester.pump();
    expect(last.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    await db.close();
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'downloads keep actions accessible and retire completed progress bars',
    (tester) async {
      final now = DateTime.utc(2026, 10, 2);
      final episode = Episode(
        id: 'episode',
        feedId: 'feed',
        title: 'An episode with a longer title',
        enclosureUrl: 'https://example.test/episode.mp3',
        discoveredAt: now,
        explicit: false,
        played: false,
        starred: false,
        automationApplied: true,
        queueAutomationApplied: false,
      );
      final download = MediaDownload(
        episodeId: episode.id,
        taskId: 'task',
        status: DownloadState.complete.index,
        bytesDownloaded: 100,
        totalBytes: 100,
        automatic: false,
        keep: true,
        updatedAt: now,
      );
      await tester.binding.setSurfaceSize(const Size(320, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            downloadsProvider.overrideWith(
              (_) => Stream.value([
                download,
                download.copyWith(
                  episodeId: 'running',
                  taskId: 'second',
                  status: DownloadState.running.index,
                  bytesDownloaded: 50,
                ),
              ]),
            ),
            downloadedEpisodesProvider.overrideWith(
              (_) => Stream.value({episode.id: episode}),
            ),
            feedProvider.overrideWith((_, _) => Stream.value(null)),
            currentMediaProvider.overrideWith((_) => Stream.value(null)),
            playbackStateProvider.overrideWith(
              (_) => Stream.value(PlaybackState()),
            ),
            remoteImagesProvider.overrideWith((_) => Stream.value(false)),
          ],
          child: MaterialApp(
            theme: TrickleTheme.dark,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: const TextScaler.linear(2)),
              child: child!,
            ),
            home: const DownloadsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final menu = find.byTooltip('Download actions').first;
      expect(
        tester.getTopLeft(menu).dy,
        greaterThanOrEqualTo(
          tester.getBottomLeft(find.textContaining('Downloaded')).dy,
        ),
      );
      await tester.tap(menu);
      await tester.pumpAndSettle();
      expect(find.text('Allow automatic removal'), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        .5,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'search, filters and sort share the page edges and control height',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final search = TextEditingController();
      addTearDown(search.dispose);
      for (final count in [3, 4]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: TrickleTheme.dark,
            home: Scaffold(
              body: ContentListControls<int>(
                searchController: search,
                searchHint: 'Search',
                onSearchChanged: (_) {},
                filter: 0,
                filterOptions: [
                  for (var i = 0; i < count; i++)
                    AdaptiveFilterOption(i, 'Item $i'),
                ],
                onFilterChanged: (_) {},
                sort: ContentSort.newest,
                onSortChanged: (_) {},
              ),
            ),
          ),
        );
        final field = tester.getRect(find.byType(SearchBar));
        final filter = tester.getRect(find.byType(AdaptiveFilterControl<int>));
        final sort = tester.getRect(find.byTooltip('Sort items'));
        expect(field.left, AppSpacing.lg);
        expect(field.right, 390 - AppSpacing.lg);
        expect(filter.left, field.left);
        expect(sort.right, field.right);
        expect(filter.top - field.bottom, AppSpacing.sm);
        expect(sort.left - filter.right, AppSpacing.sm);
        expect(filter.height, greaterThanOrEqualTo(AppSizes.control));
        expect(filter.height, sort.height);
      }
    },
  );

  testWidgets('list controls remain operable at accessibility text sizes', (
    tester,
  ) async {
    final search = TextEditingController();
    addTearDown(search.dispose);
    var query = '';
    var sort = ContentSort.newest;
    await tester.pumpWidget(
      MaterialApp(
        theme: TrickleTheme.dark,
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(393, 852),
            textScaler: TextScaler.linear(2.2),
          ),
          child: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => SingleChildScrollView(
                child: ContentListControls<String>(
                  searchController: search,
                  searchHint: 'Search episodes…',
                  onSearchChanged: (value) => query = value,
                  filter: 'all',
                  filterOptions: const [
                    AdaptiveFilterOption('all', 'All'),
                    AdaptiveFilterOption('saved', 'Saved'),
                  ],
                  onFilterChanged: (_) {},
                  sort: sort,
                  onSortChanged: (value) => setState(() => sort = value),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.enterText(find.byType(EditableText), 'signal');
    expect(query, 'signal');
    await tester.tap(find.byTooltip('Sort items'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Oldest first'));
    await tester.pumpAndSettle();
    expect(find.text('Oldest'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('feed category options are normalized, unique, and ordered', () {
    expect(
      feedCategoryOptions(const [
        ' Technology ',
        'science',
        'Science',
        null,
        ' ',
        'Arts  &  Culture',
      ]),
      ['Arts & Culture', 'science', 'Technology'],
    );
  });

  testWidgets('buffering playback keeps Pause available', (tester) async {
    final episode = Episode(
      id: 'episode',
      feedId: 'feed',
      title: 'Buffering episode',
      enclosureUrl: 'https://example.test/audio.mp3',
      discoveredAt: DateTime.utc(2026, 7, 22),
      explicit: false,
      played: false,
      starred: false,
      automationApplied: false,
      queueAutomationApplied: false,
    );
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentMediaProvider.overrideWith(
            (_) => Stream.value(
              const MediaItem(id: 'episode', title: 'Buffering episode'),
            ),
          ),
          playbackStateProvider.overrideWith(
            (_) => Stream.value(
              PlaybackState(
                processingState: AudioProcessingState.buffering,
                playing: true,
              ),
            ),
          ),
          playbackProgressesProvider.overrideWith(
            (_) => Stream.value(const {}),
          ),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: Scaffold(body: EpisodePlaybackButton(episode: episode)),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
    final pause = tester.getSemantics(
      find.bySemanticsLabel('Pause Buffering episode'),
    );
    expect(pause.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentMediaProvider.overrideWith(
            (_) => Stream.value(
              const MediaItem(id: 'episode', title: 'Buffering episode'),
            ),
          ),
          playbackStateProvider.overrideWith(
            (_) => Stream.value(
              PlaybackState(processingState: AudioProcessingState.buffering),
            ),
          ),
          episodeProgressProvider.overrideWith((_, _) => Stream.value(null)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: Scaffold(
            body: EpisodePlaybackButton(episode: episode, expanded: true),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final spinner = tester.widget<CircularProgressIndicator>(
      find.byType(CircularProgressIndicator),
    );
    expect(spinner.color, AppConstants.background);
    expect(find.text('Buffering audio'), findsOneWidget);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('player error and progress remain clear at large text', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentMediaProvider.overrideWith(
            (_) => Stream.value(
              const MediaItem(
                id: 'episode',
                title: 'A complete playback title at accessibility sizes',
                album: 'Signal Podcast',
                duration: Duration(minutes: 10),
              ),
            ),
          ),
          playbackStateProvider.overrideWith(
            (_) => Stream.value(
              PlaybackState(processingState: AudioProcessingState.error),
            ),
          ),
          playbackPositionProvider.overrideWith(
            (_) => Stream.value(const Duration(minutes: 5)),
          ),
          playbackDurationProvider.overrideWith(
            (_) => Stream.value(const Duration(minutes: 10)),
          ),
          speedProvider.overrideWith((_) => Stream.value(100)),
          sleepTimerStatusProvider.overrideWith(
            (_) => Stream.value(const SleepTimerStatus.off()),
          ),
          episodeProvider.overrideWith((_, _) => Stream.value(null)),
          bookmarksProvider.overrideWith((_, _) => Stream.value(const [])),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: const MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(3.2)),
            child: PlayerPage(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(TrickleAudioHandler.playbackErrorMessage), findsOneWidget);
    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(
      slider.semanticFormatterCallback?.call(slider.value),
      '5:00 of 10:00',
    );
    expect(slider.semanticFormatterCallback?.call(0), '0:00 of 10:00');
    expect(tester.takeException(), isNull);
  });

  testWidgets('transcript controls reset when changing language or episode', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(500, 1700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final media = StreamController<MediaItem>();
    addTearDown(media.close);
    media.add(const MediaItem(id: 'episode', title: 'Example'));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentMediaProvider.overrideWith((_) => media.stream),
          playbackStateProvider.overrideWith(
            (_) => Stream.value(PlaybackState()),
          ),
          playbackPositionProvider.overrideWith(
            (_) => Stream.value(Duration.zero),
          ),
          playbackDurationProvider.overrideWith(
            (_) => Stream.value(const Duration(minutes: 10)),
          ),
          speedProvider.overrideWith((_) => Stream.value(100)),
          sleepTimerStatusProvider.overrideWith(
            (_) => Stream.value(const SleepTimerStatus.off()),
          ),
          episodeProvider.overrideWith((_, _) => Stream.value(null)),
          bookmarksProvider.overrideWith((_, _) => Stream.value(const [])),
          transcriptOptionsProvider.overrideWith(
            (_, _) => Stream.value(const [
              (id: 'en', label: 'en · VTT'),
              (id: 'fr', label: 'fr · SRT'),
            ]),
          ),
          transcriptProvider.overrideWith(
            (_, key) => Stream.value(
              TranscriptDocument([
                TranscriptSegment(text: key.$2 == 'fr' ? 'Bonjour' : 'Hello'),
              ]),
            ),
          ),
        ],
        child: MaterialApp(theme: TrickleTheme.dark, home: const PlayerPage()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Transcript'));
    await tester.pumpAndSettle();
    expect(find.text('Hello'), findsOneWidget);
    await tester.enterText(find.byType(SearchBar), 'Hello');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Automatic'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('2. fr · SRT').last);
    await tester.pumpAndSettle();
    expect(find.text('Bonjour'), findsOneWidget);
    expect(find.text('Hello'), findsNothing);
    media.add(const MediaItem(id: 'next', title: 'Next episode'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('Next episode'), findsOneWidget);
    expect(find.text('Loading transcript'), findsNothing);
    await tester.tap(find.text('Transcript'));
    await tester.pumpAndSettle();
    expect(find.text('Hello'), findsOneWidget);
  });

  testWidgets(
    'Saved keeps the last visible row while loading more feed items',
    (tester) async {
      final more = StreamController<List<Article>>();
      addTearDown(more.close);
      final items = List.generate(
        101,
        (i) => Article(
          id: 'item-$i',
          feedId: 'feed',
          title: 'Item $i',
          discoveredAt: DateTime.utc(2026),
          contentFormat: ArticleContentFormat.html.index,
          mediaKind: ArticleMediaKind.none.index,
          starred: true,
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            starredEpisodesPageProvider.overrideWith(
              (_, _) => Stream.value(const []),
            ),
            starredEpisodeCountProvider.overrideWith((_) => Stream.value(0)),
            starredArticleCountProvider.overrideWith(
              (_) => Stream.value(items.length),
            ),
            starredArticlesPageProvider.overrideWith(
              (_, limit) => limit < items.length
                  ? Stream.value(items.take(limit).toList())
                  : more.stream,
            ),
            feedSnapshotProvider.overrideWith((_, _) => null),
            remoteImagesProvider.overrideWith((_) => Stream.value(false)),
          ],
          child: MaterialApp(
            theme: TrickleTheme.dark,
            home: const SavedPage(initialTab: 1),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final load = find.textContaining('Load more');
      await tester.scrollUntilVisible(
        load,
        420,
        scrollable: find.byType(Scrollable).last,
        maxScrolls: 60,
      );
      await tester.pumpAndSettle();
      final last = find.text('Item 99');
      final top = tester.getTopLeft(last).dy;
      await tester.tap(load);
      await tester.pump();
      expect(tester.getTopLeft(last).dy, closeTo(top, 1));
      more.add(items);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(last).dy, closeTo(top, 1));
      expect(find.text('Item 100'), findsOneWidget);
    },
  );

  testWidgets('whitespace artwork URL remains a local placeholder', (
    tester,
  ) async {
    var imageRequests = 0;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          remoteImagesProvider.overrideWith((_) => Stream.value(true)),
          safeImageFileProvider.overrideWith((_, _) async {
            imageRequests++;
            return null;
          }),
        ],
        child: const MaterialApp(
          home: Scaffold(body: Artwork(url: '   ')),
        ),
      ),
    );
    await tester.pump();

    expect(imageRequests, 0);
    expect(find.byIcon(Icons.graphic_eq_rounded), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('wide artwork keeps its source ratio while decoding', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          remoteImagesProvider.overrideWith((_) => Stream.value(true)),
          safeImageFileProvider.overrideWith(
            (_, _) async => 'ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-76x76@2x.png',
          ),
        ],
        child: const MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(devicePixelRatio: 3),
            child: Scaffold(
              body: Artwork(
                url: 'https://example.test/wide.jpg',
                size: 120,
                aspectRatio: 16 / 9,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final image = tester.widget<Image>(find.byType(Image));
    final provider = image.image as ResizeImage;
    expect(provider.width, 360);
    expect(provider.height, 360);
    expect(provider.policy, ResizeImagePolicy.fit);
    expect(image.fit, BoxFit.cover);
  });

  testWidgets('artwork falls back after fetch and decode failures', (
    tester,
  ) async {
    for (final badPath in <String?>[null, 'README.md']) {
      final requests = <String>[];
      await tester.pumpWidget(
        ProviderScope(
          key: UniqueKey(),
          overrides: [
            remoteImagesProvider.overrideWith((_) => Stream.value(true)),
            safeImageFileProvider.overrideWith((_, request) async {
              requests.add(request.url);
              if (request.url.endsWith('bad.png')) {
                if (badPath == null) throw StateError('Image unavailable');
                return badPath;
              }
              return 'ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-76x76@2x.png';
            }),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: Artwork(
                url: 'https://example.test/bad.png',
                fallback: Artwork(url: 'https://example.test/good.png'),
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(() async {
        for (var i = 0; i < 10 && requests.length < 2; i++) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpAndSettle();
      expect(requests, [
        'https://example.test/bad.png',
        'https://example.test/good.png',
      ]);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
    'source artwork shares recent thumbnails and honors remote images',
    (tester) async {
      final feed = _testFeed(
        id: 'videos',
        title: 'Videos',
        category: null,
        now: DateTime.utc(2026, 9, 12),
      );
      var lookups = 0;
      final requests = <SafeImageRequest>[];
      final images = StreamController<bool>();
      addTearDown(images.close);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            remoteImagesProvider.overrideWith((_) => images.stream),
            recentFeedImageProvider.overrideWith((_, _) {
              lookups++;
              return Stream.value('https://example.test/video.png');
            }),
            safeImageFileProvider.overrideWith((_, request) async {
              requests.add(request);
              return 'ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-76x76@2x.png';
            }),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  FeedArtwork(feed: feed, size: 54),
                  FeedArtwork(feed: feed, size: 88),
                ],
              ),
            ),
          ),
        ),
      );
      images.add(false);
      await tester.pumpAndSettle();
      expect(lookups, 0);
      expect(requests, isEmpty);
      images.add(true);
      await tester.pumpAndSettle();
      expect(lookups, 1);
      expect(requests.map((request) => request.url), [
        'https://example.test/video.png',
      ]);
      expect(find.byType(Image), findsNWidgets(2));
      images.add(false);
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'private item artwork scopes headers separately for each fallback',
    (tester) async {
      final feed = _privateFeed().copyWith(
        imageUrl: const Value('https://cdn.example.test/feed.png'),
      );
      final article = Article(
        id: 'private-item',
        feedId: feed.id,
        title: 'Item',
        imageUrl: 'https://example.test/item.png',
        discoveredAt: DateTime.utc(2026),
        contentFormat: 0,
        mediaKind: 0,
        starred: false,
      );
      for (final hasSecret in [false, true]) {
        final requests = <SafeImageRequest>[];
        await tester.pumpWidget(
          ProviderScope(
            key: ValueKey(hasSecret),
            overrides: [
              feedSnapshotProvider.overrideWith((_, _) => feed),
              remoteImagesProvider.overrideWith((_) => Stream.value(true)),
              privateFeedSecretProvider.overrideWith(
                (_, _) async => hasSecret
                    ? PrivateFeedSecret(
                        url: Uri.parse('https://example.test/feed.xml'),
                        headers: const {'Authorization': 'test-secret'},
                      )
                    : null,
              ),
              safeImageFileProvider.overrideWith((_, request) async {
                requests.add(request);
                return null;
              }),
            ],
            child: MaterialApp(
              home: Scaffold(body: ArticleArtwork(article: article)),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (!hasSecret) {
          expect(requests, isEmpty);
          continue;
        }
        expect(requests.map((request) => request.url), [
          'https://example.test/item.png',
          'https://cdn.example.test/feed.png',
        ]);
        expect(requests.first.headers, {'Authorization': 'test-secret'});
        expect(requests.last.headers, isEmpty);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'startup reveals one settled layout and does not hide refreshes',
    (tester) async {
      final episodes = StreamController<List<Episode>>();
      final feeds = StreamController<List<Feed>>();
      final articles = StreamController<List<Article>>();
      final counts = StreamController<int>();
      final media = StreamController<MediaItem?>();
      var readyCalls = 0;
      addTearDown(episodes.close);
      addTearDown(feeds.close);
      addTearDown(articles.close);
      addTearDown(counts.close);
      addTearDown(media.close);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            recentEpisodesProvider.overrideWith((_) => episodes.stream),
            feedsProvider.overrideWith((_) => feeds.stream),
            recentArticlesProvider.overrideWith((_) => articles.stream),
            unreadArticleCountProvider.overrideWith((_) => counts.stream),
            currentMediaProvider.overrideWith((_) => media.stream),
          ],
          child: MaterialApp(
            theme: TrickleTheme.dark,
            home: MediaQuery(
              data: const MediaQueryData(
                padding: EdgeInsets.only(top: 60, bottom: 34),
              ),
              child: StartupGate(
                onReady: () {
                  expect(find.text('Home content'), findsOneWidget);
                  readyCalls++;
                },
                child: const Scaffold(body: Text('Home content')),
              ),
            ),
          ),
        ),
      );
      expect(find.text('Home content'), findsNothing);
      expect(tester.getCenter(find.byType(Image)), const Offset(400, 300));
      episodes.add([]);
      feeds.add([]);
      counts.add(0);
      media.add(null);
      await tester.pump();
      expect(find.byType(LaunchView), findsOneWidget);
      expect(readyCalls, 0);

      // A failed read must reveal the route's error UI, not strand the splash.
      articles.addError(StateError('read unavailable'));
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.text('Home content'), findsOneWidget);
      expect(find.byType(LaunchView), findsNothing);
      expect(readyCalls, 1);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(StartupGate)),
      );
      container.invalidate(recentEpisodesProvider);
      await tester.pump();
      expect(find.text('Home content'), findsOneWidget);
      expect(find.byType(LaunchView), findsNothing);
      expect(tester.takeException(), isNull);
      expect(readyCalls, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'podcast tabs keep the header fixed and restore their own scroll positions',
    (tester) async {
      final podcasts = List.generate(
        36,
        (index) => _testFeed(
          id: 'podcast-$index',
          title: 'Podcast $index',
          now: DateTime.utc(2026),
          kind: FeedKind.podcast,
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            feedsProvider.overrideWith((_) => Stream.value(podcasts)),
            podcastEpisodesProvider.overrideWith(
              (_, _) => Stream.value(const []),
            ),
            remoteImagesProvider.overrideWith((_) => Stream.value(false)),
          ],
          child: MaterialApp(
            theme: TrickleTheme.dark,
            home: const PodcastsPage(initialPodcasts: true),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final tabs = find.byType(AdaptiveTabBar);
      final before = tester.getRect(tabs);
      await tester.drag(
        find.byType(CustomScrollView).first,
        const Offset(0, -370),
      );
      await tester.pumpAndSettle();
      expect(tester.getRect(tabs), before);
      final anchor = find.text('Podcast 6');
      final position = tester.getTopLeft(anchor);
      await tester.tap(find.widgetWithText(Tab, 'Episodes'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(Tab, 'Podcasts'));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(anchor), position);
    },
  );

  testWidgets(
    'Home keeps the title, Search and Settings fixed while the library scrolls',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 460));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            recentEpisodesProvider.overrideWith((_) => Stream.value(const [])),
            feedsProvider.overrideWith((_) => Stream.value(const [])),
            newEpisodeCountProvider.overrideWith((_) => Stream.value(0)),
            unreadArticleCountProvider.overrideWith((_) => Stream.value(0)),
            recentArticlesProvider.overrideWith((_) => Stream.value(const [])),
          ],
          child: MaterialApp(theme: TrickleTheme.dark, home: const HomePage()),
        ),
      );
      await tester.pumpAndSettle();
      final controls = [
        find.text('trickle'),
        find.bySemanticsLabel('Search'),
        find.bySemanticsLabel('Settings'),
      ];
      final before = controls.map(tester.getRect).toList();
      final library = find.text('Library');
      final original = tester.getTopLeft(library).dy;
      await tester.drag(library, const Offset(0, -160));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(library).dy, lessThan(original));
      expect(controls.map(tester.getRect), orderedEquals(before));
      for (final control in controls.skip(1)) {
        expect(control.hitTestable(), findsOneWidget);
      }
    },
  );

  testWidgets(
    'home places its library grid between episodes and recent feed items at large text sizes',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(393, 3000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            recentEpisodesProvider.overrideWith((_) => Stream.value(const [])),
            feedsProvider.overrideWith((_) => Stream.value(const [])),
            newEpisodeCountProvider.overrideWith((_) => Stream.value(0)),
            unreadArticleCountProvider.overrideWith((_) => Stream.value(0)),
            recentArticlesProvider.overrideWith((_) => Stream.value(const [])),
          ],
          child: MaterialApp(
            theme: TrickleTheme.dark,
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(393, 3000),
                textScaler: TextScaler.linear(3.2),
              ),
              child: const HomePage(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('Up next'), findsOneWidget);
      expect(find.text('Downloads'), findsOneWidget);
      expect(find.text('Saved episodes'), findsOneWidget);
      expect(find.text('Library'), findsOneWidget);
      expect(find.text('Podcasts'), findsOneWidget);
      expect(find.text('Feeds'), findsOneWidget);
      expect(find.text('Add'), findsOneWidget);
      expect(find.text('Add YouTube feed'), findsNothing);
      expect(
        tester.getTopLeft(find.text('Library')).dy,
        greaterThan(
          tester
              .getBottomLeft(find.text('Find a podcast to start listening'))
              .dy,
        ),
      );
      expect(
        tester.getTopLeft(find.text('Feeds')).dy,
        greaterThan(tester.getBottomLeft(find.text('Podcasts')).dy),
      );
      await tester.scrollUntilVisible(
        find.text('Add a feed to start reading'),
        400,
        scrollable: find.byType(Scrollable).first,
      );
      expect(
        tester.getTopLeft(find.text('Add a feed to start reading')).dy,
        greaterThan(tester.getBottomLeft(find.text('Saved feed items')).dy),
      );
      expect(find.text('See all episodes'), findsNothing);
      expect(find.text('See all feed items'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('home keeps spacing, playback, and shelf position consistent', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.utc(2026, 7, 23);
    final feed = _testFeed(
      id: 'feed',
      title: 'Example Podcast',
      kind: FeedKind.podcast,
      now: now,
    );
    final episodes = List.generate(
      4,
      (index) => Episode(
        id: 'episode-$index',
        feedId: feed.id,
        title: 'Episode ${index + 1}',
        enclosureUrl: 'https://example.test/$index.mp3',
        discoveredAt: now.subtract(Duration(hours: index)),
        publishedAt: index == 0
            ? DateTime.now().subtract(const Duration(minutes: 11))
            : now.subtract(Duration(hours: index)),
        durationMs: 2520000,
        explicit: false,
        played: false,
        starred: false,
        automationApplied: false,
        queueAutomationApplied: false,
      ),
    );
    final readerFeed = feed.copyWith(
      id: 'reader-feed',
      title: 'Example Feed',
      feedUrl: 'https://example.test/articles.xml',
      kind: FeedKind.reader.index,
    );
    final article = Article(
      id: 'article',
      feedId: readerFeed.id,
      title: 'Home article',
      discoveredAt: now,
      contentFormat: ArticleContentFormat.html.index,
      mediaKind: ArticleMediaKind.none.index,
      starred: false,
    );
    final media = StreamController<MediaItem?>.broadcast();
    final states = StreamController<PlaybackState>.broadcast();
    final episodeUpdates = StreamController<List<Episode>>();
    final textScale = ValueNotifier(1.0);
    addTearDown(textScale.dispose);
    addTearDown(() async {
      await media.close();
      await states.close();
      await episodeUpdates.close();
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          recentEpisodesProvider.overrideWith((_) async* {
            yield episodes;
            yield* episodeUpdates.stream;
          }),
          feedsProvider.overrideWith((_) => Stream.value([feed, readerFeed])),
          recentArticlesProvider.overrideWith((_) => Stream.value([article])),
          unreadArticleCountProvider.overrideWith((_) => Stream.value(1)),
          newEpisodeCountProvider.overrideWith((_) => Stream.value(2)),
          currentMediaProvider.overrideWith((_) => media.stream),
          playbackStateProvider.overrideWith((_) => states.stream),
          feedSnapshotProvider.overrideWith((_, _) => feed),
          downloadForEpisodeProvider.overrideWith((_, _) => null),
          playbackProgressesProvider.overrideWith(
            (_) => Stream.value(const {}),
          ),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          builder: (context, child) => ValueListenableBuilder(
            valueListenable: textScale,
            builder: (context, scale, _) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
          ),
          home: const HomePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Finder card(String title) =>
        find.ancestor(of: find.text(title), matching: find.byType(SignalPanel));
    final first = tester.getTopLeft(card('Episode 1'));
    final second = tester.getTopLeft(card('Episode 2'));
    final third = tester.getTopLeft(card('Episode 3'));
    expect(second.dx, closeTo(first.dx, 1));
    expect(second.dy, greaterThan(first.dy));
    expect(third.dx, greaterThan(first.dx));
    expect(third.dy, closeTo(first.dy, 1));
    Rect action(String label) => tester.getRect(
      find.ancestor(
        of: find.text(label),
        matching: find.byWidgetPredicate((widget) => widget is TextButton),
      ),
    );
    final episodesAction = action('See all episodes');
    final libraryAction = action('Add');
    final articlesAction = action('See all feed items');
    final library = tester.getRect(find.byType(LibraryShortcutGrid));
    for (final (button, previousBottom, contentTop) in [
      (
        episodesAction,
        tester.getBottomRight(find.byType(GlassIconButton).last).dy,
        first.dy,
      ),
      (libraryAction, tester.getBottomLeft(card('Episode 2')).dy, library.top),
      (
        articlesAction,
        library.bottom,
        tester.getTopLeft(find.byType(ArticleTile)).dy,
      ),
    ]) {
      expect(button.top - previousBottom, closeTo(AppSpacing.lg, 0.01));
      expect(contentTop - button.bottom, closeTo(AppSpacing.sm, 0.01));
      expect(button.right, closeTo(episodesAction.right, 0.01));
      expect(button.height, greaterThanOrEqualTo(AppSizes.control));
    }
    expect(find.bySemanticsLabel('Podcasts, 2 new episodes'), findsOneWidget);
    expect(find.bySemanticsLabel('Up next, 1 item'), findsNothing);
    expect(find.bySemanticsLabel('Play Episode 1'), findsOneWidget);
    expect(find.textContaining('New ·'), findsWidgets);
    expect(
      find.textContaining(RegExp(r'^New · \d+m ago · 42m$')),
      findsOneWidget,
    );
    expect(find.text('Example Podcast'), findsWidgets);
    await tester.tap(find.byTooltip('Episode actions').first);
    await tester.pumpAndSettle();
    for (final action in [
      'Play next',
      'Add to Up next',
      'Download',
      'Save',
      'Mark played',
    ]) {
      expect(find.text(action), findsOneWidget);
    }
    episodeUpdates.add([
      for (var index = 0; index < 20; index++)
        episodes.first.copyWith(id: 'arrival-$index', title: 'Arrival $index'),
      ...episodes,
    ]);
    await tester.pump();
    await tester.pump();
    expect(find.text('Mark played'), findsOneWidget);
    episodeUpdates.add(episodes);
    await tester.pump();
    await tester.pump();
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    media.add(const MediaItem(id: 'episode-0', title: 'Episode 1'));
    for (final (processingState, playing, label) in [
      (AudioProcessingState.loading, false, 'Loading'),
      (AudioProcessingState.buffering, false, 'Buffering'),
      (AudioProcessingState.ready, true, 'Playing'),
      (AudioProcessingState.ready, false, 'Paused'),
      (AudioProcessingState.error, false, 'Playback error'),
    ]) {
      states.add(
        PlaybackState(processingState: processingState, playing: playing),
      );
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('$label ·'), findsOneWidget);
      if (label != 'Paused') {
        expect(find.textContaining('Paused ·'), findsNothing);
      }
    }

    await tester.drag(find.byType(GridView), const Offset(-340, 0));
    await tester.pumpAndSettle();
    final shelfX = tester.getTopLeft(card('Episode 3')).dx;
    episodeUpdates.add([
      for (var index = 0; index < 2; index++)
        episodes.first.copyWith(id: 'arrival-$index', title: 'Arrival $index'),
      ...episodes,
    ]);
    await tester.pump();
    await tester.pump();
    expect(tester.getTopLeft(card('Episode 3')).dx, closeTo(shelfX, 0.01));
    episodeUpdates.add(episodes);
    await tester.pump();
    await tester.pump();
    expect(tester.getTopLeft(card('Episode 3')).dx, closeTo(shelfX, 0.01));
    final shelf = tester.state<ScrollableState>(
      find.descendant(
        of: find.byType(GridView),
        matching: find.byType(Scrollable),
      ),
    );
    final drag = await tester.startGesture(
      tester.getCenter(find.byType(GridView)),
    );
    await drag.moveBy(const Offset(20, 0));
    await tester.pump();
    final draggingX = tester.getTopLeft(card('Episode 3')).dx;
    episodeUpdates.add([
      for (var index = 0; index < 2; index++)
        episodes.first.copyWith(id: 'arrival-$index', title: 'Arrival $index'),
      ...episodes,
    ]);
    await tester.pump();
    await tester.pump();
    expect(tester.getTopLeft(card('Episode 3')).dx, closeTo(draggingX, 0.01));
    expect(shelf.position.isScrollingNotifier.value, isTrue);
    await drag.up();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(card('Episode 3')).dx, closeTo(draggingX, 0.01));
    episodeUpdates.add(episodes);
    await tester.pump();
    await tester.pump();
    shelf.position.jumpTo(0);
    await tester.pumpAndSettle();

    await tester.binding.setSurfaceSize(const Size(320, 852));
    textScale.value = 3.2;
    await tester.pump();
    final largeFirst = tester.getTopLeft(card('Episode 1'));
    final largeSecond = tester.getTopLeft(card('Episode 2'));
    expect(largeSecond.dx, greaterThan(largeFirst.dx));
    expect(largeSecond.dy, closeTo(largeFirst.dy, 1));
    final largeMetadata = find.textContaining(
      RegExp(r'^Playback error · \d+m ago · 42m$'),
    );
    expect(
      tester.renderObject<RenderParagraph>(largeMetadata).didExceedMaxLines,
      isFalse,
    );
    expect(tester.takeException(), isNull);

    await tester.scrollUntilVisible(
      find.text('Feeds'),
      400,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.bySemanticsLabel('Feeds, 1 unread item'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Home article'),
      400,
      scrollable: find.byType(Scrollable).first,
    );
    expect(_dotWithColor(AppConstants.cyan), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('Unread article')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test(
    'home keeps the latest 20 items regardless of read or played state',
    () async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(database)],
      );
      addTearDown(() async {
        container.dispose();
        await database.close();
      });
      final now = DateTime.utc(2026, 9, 21);
      for (final kind in FeedKind.values) {
        await database
            .into(database.feeds)
            .insert(
              FeedsCompanion.insert(
                id: kind.name,
                title: kind.name,
                feedUrl: 'https://example.test/${kind.name}',
                kind: Value(kind.index),
                createdAt: now,
                updatedAt: now,
              ),
            );
      }
      await database.batch((batch) {
        batch.insertAll(database.episodes, [
          for (var index = 0; index < 25; index++)
            EpisodesCompanion.insert(
              id: 'episode-$index',
              feedId: FeedKind.podcast.name,
              title: 'Episode $index',
              enclosureUrl: 'https://example.test/$index.mp3',
              discoveredAt: now,
              publishedAt: Value(now.subtract(Duration(hours: index))),
              played: Value(index.isEven),
            ),
        ]);
        batch.insertAll(database.articles, [
          for (var index = 0; index < 25; index++)
            ArticlesCompanion.insert(
              id: 'article-$index',
              feedId: FeedKind.reader.name,
              title: 'Article $index',
              discoveredAt: now,
              publishedAt: Value(now.subtract(Duration(hours: index))),
              readAt: Value(index.isEven ? now : null),
            ),
        ]);
      });
      container.listen(recentEpisodesProvider, (_, _) {});
      container.listen(recentArticlesProvider, (_, _) {});
      final episodes = await container.read(recentEpisodesProvider.future);
      final articles = await container.read(recentArticlesProvider.future);
      expect(episodes.map((item) => item.id), [
        for (var index = 0; index < 20; index++) 'episode-$index',
      ]);
      expect(articles.map((item) => item.id), [
        for (var index = 0; index < 20; index++) 'article-$index',
      ]);
      await (database.update(database.articles)
            ..where((row) => row.id.equals('article-1')))
          .write(ArticlesCompanion(readAt: Value(now)));
      container.invalidate(recentArticlesProvider);
      final afterReading = await container.read(recentArticlesProvider.future);
      expect(
        afterReading.map((item) => item.id),
        articles.map((item) => item.id),
      );
      expect(afterReading[1].readAt?.toUtc(), now);
    },
  );

  testWidgets('home shortcuts and See all actions keep their destinations', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(393, 3000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.utc(2026, 9, 27);
    final episode = Episode(
      id: 'episode',
      feedId: 'podcast',
      title: 'Episode',
      enclosureUrl: 'https://example.test/episode.mp3',
      discoveredAt: now,
      explicit: false,
      played: false,
      starred: false,
      automationApplied: false,
      queueAutomationApplied: false,
    );
    final article = Article(
      id: 'article',
      feedId: 'reader',
      title: 'Article',
      discoveredAt: now,
      contentFormat: 0,
      mediaKind: 0,
      starred: false,
    );
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (_, _) => const HomePage()),
        GoRoute(
          path: '/reader',
          builder: (_, state) => Scaffold(body: Text(state.uri.toString())),
        ),
        GoRoute(
          path: '/podcasts',
          builder: (_, state) => Scaffold(body: Text(state.uri.toString())),
        ),
        for (final path in ['/queue', '/downloads', '/saved'])
          GoRoute(
            path: path,
            builder: (_, state) => Scaffold(body: Text(state.uri.toString())),
          ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          recentEpisodesProvider.overrideWith((_) => Stream.value([episode])),
          feedsProvider.overrideWith((_) => Stream.value(const [])),
          recentArticlesProvider.overrideWith((_) => Stream.value([article])),
          feedSnapshotProvider.overrideWith((_, _) => null),
          downloadForEpisodeProvider.overrideWith((_, _) => null),
          playbackProgressesProvider.overrideWith(
            (_) => Stream.value(const {}),
          ),
          currentMediaProvider.overrideWith((_) => Stream.value(null)),
          playbackStateProvider.overrideWith(
            (_) => Stream.value(PlaybackState()),
          ),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
          newEpisodeCountProvider.overrideWith((_) => Stream.value(1)),
          unreadArticleCountProvider.overrideWith((_) => Stream.value(1)),
        ],
        child: MaterialApp.router(
          theme: TrickleTheme.dark,
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Open'), findsNothing);
    await tester.tap(find.bySemanticsLabel('See all episodes'));
    await tester.pumpAndSettle();
    expect(find.text('/podcasts'), findsOneWidget);
    router.pop();
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('See all feed items'));
    await tester.pumpAndSettle();

    expect(find.text('/reader?filter=all'), findsOneWidget);
    router.pop();
    await tester.pumpAndSettle();
    for (final (label, path) in [
      ('Podcasts', '/podcasts?tab=podcasts'),
      ('Feeds', '/reader?tab=feeds'),
      ('Up next', '/queue'),
      ('Downloads', '/downloads'),
      ('Saved episodes', '/saved'),
      ('Saved feed items', '/saved?tab=articles'),
    ]) {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      expect(find.text(path), findsOneWidget);
      router.pop();
      await tester.pumpAndSettle();
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'home Add menu opens each flow and cancels cleanly at large text',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(393, 852));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const HomePage()),
          GoRoute(
            path: '/podcast-search',
            builder: (_, _) => const Scaffold(body: Text('Podcast search')),
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            recentEpisodesProvider.overrideWith((_) => Stream.value(const [])),
            recentArticlesProvider.overrideWith((_) => Stream.value(const [])),
            feedsProvider.overrideWith((_) => Stream.value(const [])),
            newEpisodeCountProvider.overrideWith((_) => Stream.value(0)),
            unreadArticleCountProvider.overrideWith((_) => Stream.value(0)),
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
      await tester.ensureVisible(find.text('Add'));
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.byType(HomePage), findsOneWidget);

      for (final label in [
        'Add podcast',
        'Add podcast URL',
        'Add feed',
        'Add YouTube feed',
      ]) {
        await tester.tap(find.text('Add'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text(label));
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsNothing);
        if (label == 'Add podcast') {
          expect(find.text('Podcast search'), findsOneWidget);
          router.pop();
        } else {
          final dialog = tester.widget<AddFeedDialog>(
            find.byType(AddFeedDialog),
          );
          expect(dialog.podcastIntent, label == 'Add podcast URL');
          expect(dialog.youtubeOnly, label == 'Add YouTube feed');
          await tester.tap(find.text('Cancel'));
        }
        await tester.pumpAndSettle();
        expect(find.byType(HomePage), findsOneWidget);
        expect(find.byType(AddFeedDialog), findsNothing);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets('reader sources group by category and leave podcasts out', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(393, 1800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.utc(2026, 8, 14);
    Feed source(String id, String title, String? category) =>
        _testFeed(id: id, title: title, category: category, now: now);
    final feeds = [
      source('space', 'Space Journal', 'Science and Emerging Technology'),
      source('lab', 'Lab Notes', 'science and emerging technology'),
      source('world', 'World News', 'News'),
      source('loose', 'Loose Feed', null),
      source(
        'podcast',
        'Podcast Must Stay Hidden',
        'Science and Emerging Technology',
      ).copyWith(kind: FeedKind.podcast.index),
    ];

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          feedsProvider.overrideWith((_) => Stream.value(feeds)),
          unreadArticleCountProvider.overrideWith((_) => Stream.value(0)),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: const ReaderPage(initialFeeds: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('News'), findsOneWidget);
    expect(find.text('Science and Emerging Technology'), findsOneWidget);
    expect(find.text('Uncategorized'), findsOneWidget);
    expect(find.text('Space Journal'), findsOneWidget);
    expect(find.text('Lab Notes'), findsOneWidget);
    expect(find.text('World News'), findsOneWidget);
    expect(find.text('Loose Feed'), findsOneWidget);
    expect(find.text('Podcast Must Stay Hidden'), findsNothing);
    expect(
      tester.getTopLeft(find.text('News')).dy,
      lessThan(
        tester.getTopLeft(find.text('Science and Emerging Technology')).dy,
      ),
    );
    expect(
      tester.getTopLeft(find.text('Science and Emerging Technology')).dy,
      lessThan(tester.getTopLeft(find.text('Uncategorized')).dy),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('reader category merge is explicit and updates matching feeds', (
    tester,
  ) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = SafeNetworkClient.forTesting(
      Dio(),
      addressValidator: (_) async {},
    );
    addTearDown(() async {
      network.close();
      await database.close();
    });
    final repository = FeedRepository(
      database: database,
      network: network,
      privateFeeds: PrivateFeedStore(),
    );
    final now = DateTime.utc(2026, 8, 15);
    final feeds = [
      _testFeed(
        id: 'science-one',
        title: 'First source',
        category: 'Science',
        now: now,
      ),
      _testFeed(
        id: 'science-two',
        title: 'Second source',
        category: 'science',
        now: now,
      ),
    ];
    feeds.add(
      feeds.first.copyWith(
        id: 'culture',
        title: 'Culture source',
        feedUrl: 'https://example.test/culture.xml',
        category: const Value('Culture'),
      ),
    );
    for (final feed in feeds) {
      await database.into(database.feeds).insert(feed);
    }

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          feedsProvider.overrideWith((_) => Stream.value(feeds)),
          feedRepositoryProvider.overrideWithValue(repository),
          unreadArticleCountProvider.overrideWith((_) => Stream.value(0)),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: const ReaderPage(initialFeeds: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.bySemanticsLabel('Rename Science'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Rename'))
          .onPressed,
      isNull,
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Science'),
      'Culture',
    );
    await tester.pump();
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Rename'))
          .onPressed,
      isNotNull,
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
    await tester.pumpAndSettle();

    expect(find.text('Merge categories?'), findsOneWidget);
    expect(
      find.text('Culture already exists. Move 2 feeds from Science into it?'),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Merge'));
    await tester.pumpAndSettle();

    expect((await database.feedById('science-one'))?.category, 'Culture');
    expect((await database.feedById('science-two'))?.category, 'Culture');
    expect(find.text('Merged 2 feeds into Culture'), findsOneWidget);
    expect(find.widgetWithText(Tab, 'Feeds'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reader category counts and bulk moves stay in the source flow', (
    tester,
  ) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = SafeNetworkClient.forTesting(
      Dio(),
      addressValidator: (_) async {},
    );
    final repository = FeedRepository(
      database: database,
      network: network,
      privateFeeds: PrivateFeedStore(),
    );
    final now = DateTime.utc(2026, 8, 20);
    final science = _testFeed(
      id: 'science',
      title: 'Science source',
      category: 'Science',
      now: now,
    );
    final news = science.copyWith(
      id: 'news',
      title: 'News source',
      feedUrl: 'https://example.test/news.xml',
      category: const Value('News'),
    );
    await database.batch((batch) {
      batch.insertAll(database.feeds, [science, news]);
      batch.insertAll(database.articles, [
        for (final (id, feedId) in const [
          ('science-one', 'science'),
          ('science-two', 'science'),
          ('news-one', 'news'),
        ])
          ArticlesCompanion.insert(
            id: id,
            feedId: feedId,
            title: id,
            discoveredAt: now,
          ),
      ]);
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          feedRepositoryProvider.overrideWithValue(repository),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(theme: TrickleTheme.dark, home: const ReaderPage()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('All feeds · 3 unread'), findsOneWidget);
    await tester.tap(find.text('All feeds · 3 unread'));
    await tester.pumpAndSettle();
    expect(find.text('Science · 2 unread'), findsOneWidget);
    expect(find.text('News · 1 unread'), findsOneWidget);
    await tester.tap(find.text('Science · 2 unread'));
    await tester.pumpAndSettle();

    final markCategory = find.widgetWithText(TextButton, 'Mark category read');
    expect(markCategory, findsOneWidget);
    await tester.enterText(find.byType(EditableText).first, 'science-one');
    await tester.pump();
    expect(markCategory, findsNothing);
    await tester.pump(AppConstants.localSearchDebounce);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ArticleTile, 'science-one'), findsOneWidget);
    expect(find.text('science-two'), findsNothing);
    expect(markCategory, findsNothing);
    await tester.tap(find.byTooltip('Clear search'));
    await tester.pump(AppConstants.localSearchDebounce);
    await tester.pumpAndSettle();
    expect(markCategory, findsOneWidget);
    await tester.tap(markCategory);
    await tester.pumpAndSettle();
    expect(find.text('Marking read…'), findsNothing);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Science · 2 unread'), findsOneWidget);
    await tester.tap(markCategory);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Mark category read'));
    await tester.pumpAndSettle();
    expect((await database.articleById('science-one'))?.readAt, isNotNull);
    expect((await database.articleById('science-two'))?.readAt, isNotNull);
    expect((await database.articleById('news-one'))?.readAt, isNull);

    await tester.tap(find.widgetWithText(Tab, 'Feeds'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Organize feeds'));
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
    await tester.tap(find.widgetWithText(CheckboxListTile, 'Science source'));
    await tester.pump();
    expect(find.text('1 selected'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'Culture');
    addTearDown(tester.view.resetViewInsets);
    tester.view.viewInsets = FakeViewPadding(
      bottom: 380 * tester.view.devicePixelRatio,
    );
    await tester.pumpAndSettle();
    expect(find.text('Culture'), findsOneWidget);
    expect(tester.takeException(), isNull);
    final moveButton = find.widgetWithText(FilledButton, 'Move');
    await tester.ensureVisible(moveButton);
    await tester.tap(moveButton);
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();

    expect((await database.feedById('science'))?.category, 'Culture');
    expect((await database.feedById('news'))?.category, 'News');
    expect(find.text('Moved 1 feed to Culture'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    network.close();
    await database.close();
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('feed category chip opens settings and reports a move', (
    tester,
  ) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = SafeNetworkClient.forTesting(
      Dio(),
      addressValidator: (_) async {},
    );
    final repository = FeedRepository(
      database: database,
      network: network,
      privateFeeds: PrivateFeedStore(),
    );
    final now = DateTime.utc(2026, 8, 20);
    final feed = _testFeed(
      id: 'reader',
      title: 'Signal source',
      category: 'Science',
      now: now,
    );
    await database.into(database.feeds).insert(feed);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          feedRepositoryProvider.overrideWithValue(repository),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: const FeedDetailPage(feedId: 'reader'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final category = find.bySemanticsLabel(
      'Category: Science. Change category',
    );
    expect(category, findsOneWidget);
    await tester.tap(category);
    await tester.pumpAndSettle();
    expect(find.text('Feed settings'), findsOneWidget);
    await tester.enterText(
      find.widgetWithText(TextField, 'Science'),
      'Culture',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Save settings'));
    await tester.pumpAndSettle();

    expect((await database.feedById('reader'))?.category, 'Culture');
    expect(find.text('Moved Signal source to Culture'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    network.close();
    await database.close();
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('feed drill-in keeps dates visible beside long bylines', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final now = DateTime.now();
    final year = now.year - 1;
    final feed = _testFeed(
      id: 'reader',
      title: 'A publisher with a long name',
      category: null,
      now: now,
    );
    const byline = 'A distinct author with a very long byline that must wrap';
    await database.into(database.feeds).insert(feed);
    for (final (day, author) in [(8, byline), (9, feed.title)]) {
      await database
          .into(database.articles)
          .insert(
            ArticlesCompanion.insert(
              id: 'article-$day',
              feedId: feed.id,
              title: 'Article $day',
              author: Value(author),
              publishedAt: Value(DateTime(year, 10, day, 12)),
              discoveredAt: now,
            ),
          );
    }
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: const FeedDetailPage(feedId: 'reader'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final short = find.text('Unread · Oct 9, $year');
    expect(short, findsOneWidget, reason: 'the feed name is already shown');
    final wrapped = find.text('Unread · Oct 8, $year · $byline');
    await tester.scrollUntilVisible(
      wrapped,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    final paragraph = tester.renderObject<RenderParagraph>(wrapped);
    expect(paragraph.didExceedMaxLines, isFalse);
    expect(
      tester.getSize(wrapped).height,
      greaterThan(tester.getSize(short).height),
    );
    final row = find.ancestor(of: wrapped, matching: find.byType(ArticleTile));
    final menu = find.descendant(
      of: row,
      matching: find.byTooltip('Article actions'),
    );
    expect(
      tester.getRect(wrapped).right,
      lessThanOrEqualTo(tester.getRect(menu).left),
    );
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    await database.close();
  });

  testWidgets('feed details keep the extra episode behind Load more', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());

    await db.customStatement(
      """
      INSERT INTO feeds(id, title, feed_url, kind, created_at, updated_at)
      VALUES ('feed', 'Podcast', 'https://example.test/feed', ?, 1, 1)
    """,
      [FeedKind.podcast.index],
    );
    await db.customStatement(
      """
      WITH RECURSIVE numbers(i) AS (
        SELECT 0 UNION ALL SELECT i + 1 FROM numbers WHERE i < ?
      )
      INSERT INTO episodes(id, feed_id, title, enclosure_url, discovered_at)
      SELECT 'e' || i, 'feed', 'Episode ' || i, 'https://example.test/' || i, 1000-i
      FROM numbers
    """,
      [contentPageSize],
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
          playbackUiSnapshotProvider.overrideWith(
            (_) => (mediaId: null, playing: false, processingState: null),
          ),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: const FeedDetailPage(feedId: 'feed'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final load = find.text('Load more episodes');
    await tester.scrollUntilVisible(
      load,
      520,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    final last = find.text('Episode $contentPageSize');
    expect(last, findsNothing);
    await tester.tap(load);
    await tester.pumpAndSettle();
    expect(last, findsOneWidget);
    expect(load, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    await db.close();
  });

  testWidgets('podcast episode filters keep their empty states distinct', (
    tester,
  ) async {
    final now = DateTime.utc(2026, 7, 29);
    final feed = _testFeed(
      id: 'podcast',
      title: 'Podcast',
      kind: FeedKind.podcast,
      now: now,
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          feedsProvider.overrideWith((_) => Stream.value([feed])),
          podcastEpisodesProvider.overrideWith(
            (_, _) => Stream.value(const []),
          ),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: const PodcastsPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('No episodes yet'), findsOneWidget);

    await tester.tap(find.text('New'));
    await tester.pumpAndSettle();
    expect(find.text('No new episodes'), findsOneWidget);

    await tester.tap(find.text('In progress'));
    await tester.pumpAndSettle();
    expect(find.text('Nothing in progress'), findsOneWidget);

    await tester.tap(find.text('All'));
    await tester.pumpAndSettle();
    expect(find.text('No episodes yet'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('section actions stay separated from long titles', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(393, 200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: TrickleTheme.dark,
        home: const Scaffold(
          body: SectionHeader('Podcasts', action: 'See all', onAction: _noop),
        ),
      ),
    );

    final titleRect = tester.getRect(find.text('Podcasts'));
    final actionRect = tester.getRect(find.text('See all'));
    expect(actionRect.left - titleRect.right, greaterThanOrEqualTo(8));
    expect(tester.takeException(), isNull);
  });

  testWidgets('content stays readable instead of stretching across a tablet', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const contentKey = ValueKey('content');
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: AppBackdrop(
            child: ColoredBox(key: contentKey, color: Colors.transparent),
          ),
        ),
      ),
    );

    expect(tester.getSize(find.byKey(contentKey)).width, 840);
    expect(tester.takeException(), isNull);
  });

  testWidgets('app bar chrome grows with large accessibility text', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: TrickleTheme.dark,
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(3.2),
          ),
          child: AdaptiveAppChrome(
            child: Scaffold(appBar: AppBar(title: const Text('Settings'))),
          ),
        ),
      ),
    );

    final appBarContext = tester.element(find.byType(AppBar));
    final toolbarHeight = Theme.of(appBarContext).appBarTheme.toolbarHeight!;
    expect(toolbarHeight, greaterThan(kToolbarHeight));
    expect(
      tester.getSize(find.text('Settings')).height,
      lessThan(toolbarHeight),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected glitches play on production routes', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final network = SafeNetworkClient.forTesting(
      Dio(),
      addressValidator: (_) async {},
    );
    final audio = TrickleAudioHandler(
      database: db,
      settings: SettingsRepository(db),
      sourceResolver: PlaybackSourceResolver(db, PrivateFeedStore(), network),
    );
    final random = _GlitchRandom();
    final router = createRouter(random: random);
    addTearDown(router.dispose);
    final glitch = find.byWidgetPredicate(
      (widget) =>
          widget is SnapshotWidget &&
          widget.controller.allowSnapshotting &&
          widget.mode == SnapshotMode.permissive,
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          audioHandlerProvider.overrideWithValue(audio),
          currentMediaProvider.overrideWith((_) => Stream.value(null)),
        ],
        child: MaterialApp.router(
          routerConfig: router,
          theme: TrickleTheme.dark.copyWith(platform: TargetPlatform.iOS),
        ),
      ),
    );
    await _pumpUntilGlitch(tester, glitch);
    expect(glitch, findsOneWidget);
    await tester.pumpAndSettle();
    for (final (path, roll) in [
      ('/search', 0),
      ('/podcasts', 2),
      ('/reader', 0),
      ('/player', 0),
    ]) {
      random.value = roll;
      final calls = random.calls;
      unawaited(router.push<void>(path));
      await tester.pump();
      if (roll == 0) {
        await _pumpUntilGlitch(tester, glitch);
        expect(glitch, findsOneWidget, reason: path);
      }
      expect(random.calls, calls + 1);
      await tester.pumpAndSettle();
      expect(glitch, findsNothing);
    }
    final beforeBack = random.calls;
    router.pop();
    await tester.pump();
    await _pumpUntilGlitch(tester, glitch);
    expect(glitch, findsOneWidget);
    expect(find.byType(ReaderPage), findsOneWidget);
    expect(random.calls, beforeBack + 1);
    await tester.pumpAndSettle();
    router.go('/');
    await tester.pump();
    await _pumpUntilGlitch(tester, glitch);
    expect(glitch, findsOneWidget);
    expect(find.byType(HomePage), findsOneWidget);
    expect(random.calls, beforeBack + 2);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    final disposal = audio.disposeHandler();
    await tester.pumpAndSettle();
    await disposal;
    network.close();
    await db.close();
  });

  testWidgets(
    'navigation glitch samples once and preserves lifecycle, state, and reduced motion',
    (tester) async {
      final glitch = find.byWidgetPredicate(
        (widget) =>
            widget is SnapshotWidget &&
            widget.controller.allowSnapshotting &&
            widget.mode == SnapshotMode.permissive,
      );
      final random = _GlitchRandom();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      addTearDown(() {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      });
      await tester.pumpWidget(
        MaterialApp(
          home: NavigationGlitch(
            random: random,
            child: const Scaffold(body: Text('Home')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(glitch, findsNothing);
      expect(find.text('Home'), findsOneWidget);
      expect(random.calls, 1);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _pumpUntilGlitch(tester, glitch);
      expect(glitch, findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(glitch, findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _pumpUntilGlitch(tester, glitch);
      expect(glitch, findsOneWidget);
      await tester.pumpAndSettle();
      expect(glitch, findsNothing);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(glitch, findsNothing);
      expect(find.text('Home'), findsOneWidget);
      expect(random.calls, 1);
      expect(tester.takeException(), isNull);

      for (final roll in [1, 2, 3]) {
        random.value = roll;
        final calls = random.calls;
        await tester.pumpWidget(
          MaterialApp(
            home: NavigationGlitch(
              key: UniqueKey(),
              random: random,
              child: const Scaffold(body: Text('Home')),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(glitch, findsNothing);
        expect(find.text('Home'), findsOneWidget);
        expect(random.calls, calls + 1);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        expect(glitch, findsNothing);
        expect(random.calls, calls + 1);
      }
      random.value = 0;
      await tester.pumpWidget(const SizedBox.shrink());
      final semantics = tester.ensureSemantics();
      final navigatorKey = GlobalKey<NavigatorState>();
      final pageKey = GlobalKey<_NavigationTestPageState>();

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigatorKey,
          theme: TrickleTheme.dark.copyWith(platform: TargetPlatform.iOS),
          home: NavigationGlitch(
            random: random,
            child: _NavigationTestPage(key: pageKey, title: 'Settings'),
          ),
        ),
      );
      final initialState = pageKey.currentState;

      await _pumpUntilGlitch(tester, glitch);
      expect(glitch, findsOneWidget);
      expect(find.bySemanticsLabel('Settings'), findsOneWidget);
      expect(find.text('Route content'), findsOneWidget);
      expect(
        find.ancestor(
          of: find.byType(_NavigationTestPage),
          matching: find.byType(NavigationGlitch),
        ),
        findsOneWidget,
      );

      await tester.pump(const Duration(milliseconds: 70));
      expect(glitch, findsOneWidget);

      await tester.pump(
        NavigationGlitch.duration - const Duration(milliseconds: 69),
      );
      expect(glitch, findsNothing);
      expect(pageKey.currentState, same(initialState));
      expect(find.bySemanticsLabel('Settings'), findsOneWidget);
      pageKey.currentState!.increment();
      await tester.pump();
      expect(find.text('Updates: 1'), findsOneWidget);

      final callsBeforePush = random.calls;
      unawaited(
        navigatorKey.currentState!.push(
          MaterialPageRoute<void>(
            allowSnapshotting: false,
            builder: (_) => NavigationGlitch(
              random: random,
              child: const Scaffold(body: Text('Second screen')),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(glitch, findsNothing);
      await _pumpUntilGlitch(tester, glitch);
      expect(glitch, findsOneWidget);
      expect(random.calls, callsBeforePush + 1);
      await tester.pumpAndSettle();
      expect(glitch, findsNothing);

      final canceledSwipe = await tester.startGesture(const Offset(1, 300));
      await canceledSwipe.moveBy(const Offset(100, 0));
      await tester.pump(const Duration(milliseconds: 100));
      await canceledSwipe.moveBy(const Offset(-100, 0));
      await canceledSwipe.up();
      await tester.pumpAndSettle();
      expect(find.text('Second screen'), findsOneWidget);
      expect(glitch, findsNothing);
      expect(random.calls, callsBeforePush + 1);

      await tester.dragFrom(const Offset(1, 300), const Offset(700, 0));
      await tester.pump();
      await _pumpUntilGlitch(tester, glitch);
      expect(glitch, findsOneWidget);
      expect(find.text('Second screen'), findsNothing);
      expect(pageKey.currentState, same(initialState));
      expect(random.calls, callsBeforePush + 2);

      unawaited(
        navigatorKey.currentState!.push(
          PageRouteBuilder<void>(
            transitionDuration: Duration.zero,
            pageBuilder: (_, _, _) => const Scaffold(body: Text('Next')),
          ),
        ),
      );
      await tester.pump();
      expect(glitch, findsNothing);

      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      for (final features in const [
        FakeAccessibilityFeatures(reduceMotion: true),
        FakeAccessibilityFeatures(disableAnimations: true),
      ]) {
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue();
        await tester.pumpWidget(
          MaterialApp(
            theme: TrickleTheme.dark,
            home: NavigationGlitch(
              key: UniqueKey(),
              random: random,
              child: _NavigationTestPage(title: 'Search'),
            ),
          ),
        );
        await _pumpUntilGlitch(tester, glitch);
        expect(glitch, findsOneWidget);

        tester.platformDispatcher.accessibilityFeaturesTestValue = features;
        await tester.pump();
        expect(glitch, findsNothing);
        expect(find.bySemanticsLabel('Search'), findsOneWidget);

        await tester.pumpWidget(
          MaterialApp(
            theme: TrickleTheme.dark,
            home: NavigationGlitch(
              key: UniqueKey(),
              random: random,
              child: _NavigationTestPage(title: 'Search'),
            ),
          ),
        );
        await _pumpUntilGlitch(tester, glitch);
        expect(glitch, findsNothing);
      }
      expect(tester.takeException(), isNull);
      semantics.dispose();
    },
  );

  testWidgets('adaptive tabs keep stable labels at large text', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: TrickleTheme.dark,
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(3.2),
          ),
          child: DefaultTabController(
            length: 2,
            child: Scaffold(
              appBar: AppBar(
                bottom: const AdaptiveTabBar(
                  tabs: [
                    Tab(text: 'Feed items'),
                    Tab(text: 'Feeds'),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final initialItems = tester.getSize(find.text('Feed items'));
    final initialFeeds = tester.getSize(find.text('Feeds'));
    expect(initialItems.height, initialFeeds.height);
    expect(initialItems.height, lessThan(kTextTabBarHeight));

    DefaultTabController.of(tester.element(find.byType(AdaptiveTabBar)))
        .animateTo(1);
    await tester.pumpAndSettle();

    expect(tester.getSize(find.text('Feed items')), initialItems);
    expect(tester.getSize(find.text('Feeds')), initialFeeds);
    expect(tester.takeException(), isNull);
  });

  testWidgets('empty states scroll instead of overflowing at large text', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: TrickleTheme.dark,
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 400),
            textScaler: TextScaler.linear(3.2),
          ),
          child: const Scaffold(
            body: EmptyState(
              icon: Icons.search_off_rounded,
              title: 'Enter at least two characters',
              message: 'Local search stays on your device. Podcast discovery queries Apple.',
              action: 'Try again',
              onAction: _noop,
            ),
          ),
        ),
      ),
    );

    expect(find.text('Enter at least two characters'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('feed and podcast settings expose the URL and confirm removal', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final now = DateTime.utc(2026, 7, 17);
    for (final entry in const [
      (id: 'podcast', title: 'Signal Podcast', kind: FeedKind.podcast),
      (id: 'reader', title: 'Signal Feed', kind: FeedKind.reader),
    ]) {
      await database
          .into(database.feeds)
          .insert(
            FeedsCompanion.insert(
              id: entry.id,
              title: entry.title,
              feedUrl: 'https://example.test/${entry.id}.xml',
              kind: Value(entry.kind.index),
              createdAt: now,
              updatedAt: now,
            ),
          );
    }

    for (final entry in const [
      (id: 'podcast', noun: 'podcast'),
      (id: 'reader', noun: 'feed'),
    ]) {
      await tester.pumpWidget(
        ProviderScope(
          key: ValueKey(entry.id),
          overrides: [
            databaseProvider.overrideWithValue(database),
            remoteImagesProvider.overrideWith((_) => Stream.value(false)),
          ],
          child: MaterialApp(
            theme: TrickleTheme.dark,
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(393, 852),
                textScaler: TextScaler.linear(1.8),
              ),
              child: FeedDetailPage(feedId: entry.id),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('Subscribed'), findsNothing);
      expect(find.text('Unsubscribe'), findsNothing);
      final settings = find.byTooltip(
        entry.noun == 'podcast' ? 'Podcast settings' : 'Feed settings',
      );
      expect(
        tester.getSize(settings).height,
        greaterThanOrEqualTo(AppSizes.control),
      );
      await tester.tap(settings);
      await tester.pumpAndSettle();
      final address = find.widgetWithText(TextField, 'Feed URL');
      expect(
        tester.widget<TextField>(address).controller!.text,
        'https://example.test/${entry.id}.xml',
      );
      expect(tester.widget<TextField>(address).readOnly, isFalse);
      await tester.ensureVisible(find.text('Unsubscribe'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Unsubscribe'));
      await tester.pumpAndSettle();
      expect(find.text('Unsubscribe from this ${entry.noun}?'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Unsubscribe'), findsOneWidget);

      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(await database.feedById(entry.id), isNotNull);
    }

    await tester.pumpWidget(
      ProviderScope(
        key: const ValueKey('large-subscription-control'),
        overrides: [
          databaseProvider.overrideWithValue(database),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(393, 852),
              textScaler: TextScaler.linear(3.2),
            ),
            child: const FeedDetailPage(feedId: 'podcast'),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byTooltip('Podcast settings'), findsOneWidget);
    expect(find.text('Signal Podcast'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    await database.close();
    await tester.pump(const Duration(milliseconds: 1));
    semantics.dispose();
  });

  testWidgets('speed selector shows only exact product speeds', (tester) async {
    int? selected;
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      MaterialApp(
        theme: TrickleTheme.dark,
        home: Scaffold(
          body: SizedBox(
            width: 320,
            child: PlaybackSpeedSelector(
              selected: 100,
              onSelected: (value) => selected = value,
            ),
          ),
        ),
      ),
    );

    for (final label in ['1x', '1.25x', '1.5x', '1.75x', '2x']) {
      expect(find.text(label), findsOneWidget);
    }
    final oneXSemantics = tester.getSemantics(find.text('1x'));
    expect(oneXSemantics.label, '1x playback speed');
    final target = tester.getSemantics(find.text('1.75x'));
    expect(target.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    tester.semantics.tap(find.semantics.byLabel('1.75x playback speed'));
    await tester.pump();
    expect(selected, 175);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('speed selector keeps 48 point targets at large text', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: TrickleTheme.dark,
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(3.2),
          ),
          child: Scaffold(
            body: SizedBox(
              width: 280,
              child: PlaybackSpeedSelector(selected: 100, onSelected: (_) {}),
            ),
          ),
        ),
      ),
    );

    final cells = find.byType(InkWell);
    for (var index = 0; index < cells.evaluate().length; index++) {
      expect(tester.getSize(cells.at(index)).height, greaterThanOrEqualTo(48));
    }
    expect(
      tester.getTopLeft(find.text('2x')).dy,
      greaterThan(tester.getTopLeft(find.text('1x')).dy),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('dropdown labels separate from values at large text', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: TrickleTheme.dark,
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(3.2),
          ),
          child: Scaffold(
            body: SizedBox(
              width: 280,
              child: AdaptiveDropdownField<int>(
                label: 'Remove played downloads',
                initialValue: 1,
                items: const [DropdownMenuItem(value: 1, child: Text('1 day'))],
                onChanged: (_) {},
              ),
            ),
          ),
        ),
      ),
    );

    expect(
      tester.getTopLeft(find.text('1 day')).dy,
      greaterThan(
        tester.getBottomLeft(find.text('Remove played downloads')).dy,
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('dropdown selection stays controlled until persistence updates', (
    tester,
  ) async {
    var persistedValue = 1;
    int? requestedValue;
    late StateSetter rebuild;
    await tester.pumpWidget(
      MaterialApp(
        theme: TrickleTheme.dark,
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return AdaptiveDropdownField<int>(
                label: 'Background refresh',
                initialValue: persistedValue,
                items: const [
                  DropdownMenuItem(value: 1, child: Text('1 hour')),
                  DropdownMenuItem(value: 2, child: Text('2 hours')),
                ],
                onChanged: (value) => requestedValue = value,
              );
            },
          ),
        ),
      ),
    );

    await tester.tap(find.byType(DropdownButton<int>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('2 hours').last);
    await tester.pumpAndSettle();

    expect(requestedValue, 2);
    expect(
      tester
          .widget<DropdownButton<int>>(find.byType(DropdownButton<int>))
          .value,
      1,
    );

    rebuild(() => persistedValue = 2);
    await tester.pump();
    expect(
      tester
          .widget<DropdownButton<int>>(find.byType(DropdownButton<int>))
          .value,
      2,
    );
  });

  testWidgets('Up next distinguishes loading and failure from an empty queue', (
    tester,
  ) async {
    final queue = StreamController<List<MediaItem>>();
    addTearDown(queue.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          queueProvider.overrideWith((_) => queue.stream),
          currentMediaProvider.overrideWith((_) => Stream.value(null)),
        ],
        child: MaterialApp(theme: TrickleTheme.dark, home: const QueuePage()),
      ),
    );

    expect(find.byType(LoadingView), findsOneWidget);
    expect(find.text('Up next is empty'), findsNothing);

    queue.addError(StateError('unavailable'));
    await tester.pump();
    await tester.pump();

    expect(find.text('Couldn’t load Up next'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('Up next is empty'), findsNothing);
  });

  testWidgets('Up next cancels a drag when the queue changes underneath it', (
    tester,
  ) async {
    final (harness, current, selected, other) = (await tester.runAsync(
      () async {
        final harness = createPlaybackHarness();
        addTearDown(() => disposePlaybackHarness(harness));
        final (current, selected, other) = await seedPlaybackQueue(harness);
        return (harness, current, selected, other);
      },
    ))!;
    final handler = harness.handler;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          audioHandlerProvider.overrideWithValue(handler),
          queuedEpisodesProvider.overrideWith((_) => Stream.value(const {})),
        ],
        child: MaterialApp(theme: TrickleTheme.dark, home: const QueuePage()),
      ),
    );
    await tester.pumpAndSettle();
    final row = find.byKey(ValueKey(selected.id));
    final handle = find
        .descendant(
          of: row,
          matching: find.byType(ReorderableDragStartListener),
        )
        .last;
    final gesture = await tester.startGesture(tester.getCenter(handle));
    await gesture.moveBy(const Offset(0, 105));
    await tester.pump();

    // Changing order without changing the item count does not cancel Flutter's
    // drag automatically.
    await tester.runAsync(
      () => handler.updateQueue([other, current, selected]),
    );
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    expect(handler.queue.value.map((item) => item.id), [
      other.id,
      current.id,
      selected.id,
    ]);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Up next keeps a swiped row when a backup blocks its removal', (
    tester,
  ) async {
    final (harness, selected, finish, restore) = (await tester.runAsync(
      () async {
        final harness = createPlaybackHarness();
        addTearDown(() => disposePlaybackHarness(harness));
        final entered = Completer<void>();
        final finish = Completer<void>();
        final (_, item, _) = await seedPlaybackQueue(harness);
        final restore = harness.handler.restoreLibrary(() async {
          entered.complete();
          await finish.future;
        });
        await entered.future;
        return (harness, item, finish, restore);
      },
    ))!;
    try {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            audioHandlerProvider.overrideWithValue(harness.handler),
            databaseProvider.overrideWithValue(harness.database),
            queuedEpisodesProvider.overrideWith((_) => Stream.value(const {})),
          ],
          child: MaterialApp(theme: TrickleTheme.dark, home: const QueuePage()),
        ),
      );
      await tester.pumpAndSettle();
      final row = find.byKey(ValueKey(selected.id));
      await tester.drag(row, const Offset(-550, 0));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove'));
      await tester.pumpAndSettle();
      expect(
        find.text('Wait for the backup to finish restoring.'),
        findsOneWidget,
      );
      expect(row, findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        finish.complete();
        await restore;
      });
    }
  });

  testWidgets('explicit badge leads a truncated title', (tester) async {
    const title =
        'A deliberately long episode title that cannot fit on one narrow line';
    await tester.pumpWidget(
      MaterialApp(
        theme: TrickleTheme.dark,
        home: const Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 180,
              child: EpisodeTitle(title: title, explicit: true, maxLines: 1),
            ),
          ),
        ),
      ),
    );

    expect(find.text('E'), findsOneWidget);
    expect(
      tester.getTopRight(find.text('E')).dx,
      lessThan(tester.getTopLeft(find.text(title)).dx),
    );
    expect(find.bySemanticsLabel('$title, explicit'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unbounded episode title wraps to show the complete title', (
    tester,
  ) async {
    const title =
        'A deliberately long episode title that should remain completely visible';
    await tester.pumpWidget(
      MaterialApp(
        theme: TrickleTheme.dark,
        home: const Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 180,
              child: EpisodeTitle(title: title, explicit: true, maxLines: null),
            ),
          ),
        ),
      ),
    );

    final titleText = tester.widget<Text>(find.text(title));
    expect(titleText.maxLines, isNull);
    expect(titleText.overflow, TextOverflow.visible);
    expect(tester.getSize(find.text(title)).height, greaterThan(30));
    expect(find.text('E'), findsOneWidget);
    expect(
      tester.getTopRight(find.text('E')).dx,
      lessThan(tester.getTopLeft(find.text(title)).dx),
    );
    expect(
      tester.getTopLeft(find.text('E')).dy,
      lessThan(tester.getCenter(find.text(title)).dy),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('compact controls expose useful semantics', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var pressed = false;
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      MaterialApp(
        theme: TrickleTheme.dark,
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(393, 852),
            textScaler: TextScaler.linear(3.2),
          ),
          child: Scaffold(
            body: Column(
              children: [
                GlassIconButton(
                  icon: Icons.search_rounded,
                  tooltip: 'Search',
                  onPressed: () => pressed = true,
                ),
                LibraryShortcutGrid(
                  children: [
                    LibraryShortcut(
                      icon: Icons.download_rounded,
                      label: 'Feeds',
                      badge: 1234,
                      onTap: _noop,
                    ),
                    LibraryShortcut(
                      icon: Icons.bookmark_outline_rounded,
                      label: 'Saved feed items',
                      badge: 0,
                      onTap: _noop,
                    ),
                  ],
                ),
                const LoadingView(),
              ],
            ),
          ),
        ),
      ),
    );

    expect(tester.getSize(find.byType(GlassIconButton)), const Size(48, 48));
    expect(find.bySemanticsLabel('Search'), findsOneWidget);
    expect(
      tester.getSemantics(find.bySemanticsLabel('Search')).label,
      'Search',
    );
    expect(
      tester
          .getSemantics(find.bySemanticsLabel('Search'))
          .getSemanticsData()
          .hasAction(SemanticsAction.tap),
      isTrue,
    );
    expect(find.bySemanticsLabel('Feeds, 1234 items'), findsOneWidget);
    expect(find.text('1234'), findsOneWidget);
    expect(find.text('0'), findsNothing);
    expect(
      tester.getTopLeft(find.text('Saved feed items')).dy,
      greaterThan(tester.getBottomLeft(find.text('Feeds')).dy),
    );
    expect(find.bySemanticsLabel('Loading'), findsOneWidget);
    final shortcut = tester.getSemantics(
      find.bySemanticsLabel('Feeds, 1234 items'),
    );
    expect(shortcut.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    await tester.tap(find.byType(GlassIconButton));
    expect(pressed, isTrue);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets(
    'library shortcuts stay aligned and readable across screen and text sizes',
    (tester) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      for (final (width, scale, columns) in [
        (320.0, 1.0, 1),
        (360.0, 1.0, 2),
        (375.0, 1.0, 2),
        (393.0, 1.3, 2),
        (393.0, 3.2, 1),
      ]) {
        await tester.binding.setSurfaceSize(Size(width, 852));
        var tapped = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: TrickleTheme.dark,
            home: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: Scaffold(
                body: SingleChildScrollView(
                  child: LibraryShortcutGrid(
                    children: [
                      for (final label in [
                        'Podcasts',
                        'Feeds',
                        'Up next',
                        'Downloads',
                        'Saved episodes',
                        'Saved feed items',
                      ])
                        LibraryShortcut(
                          icon: Icons.podcasts_rounded,
                          label: label,
                          badge: label == 'Feeds' ? 1234 : null,
                          onTap: () => tapped = true,
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        final shortcuts = find.byType(LibraryShortcut);
        final rects = [
          for (var i = 0; i < 6; i++) tester.getRect(shortcuts.at(i)),
        ];
        for (final rect in rects) {
          expect(rect.width, closeTo(rects.first.width, 0.01));
          expect(rect.height, greaterThanOrEqualTo(AppSizes.control));
        }
        expect(
          find.descendant(
            of: find.byType(LibraryShortcutGrid),
            matching: find.byType(Scrollable),
          ),
          findsNothing,
        );
        for (final rect in rects) {
          expect(rect.left, greaterThanOrEqualTo(16));
          expect(rect.right, lessThanOrEqualTo(width - 16));
        }
        expect(
          rects[columns].top - rects[0].bottom,
          closeTo(AppSpacing.sm, 0.01),
        );
        if (columns > 1) {
          expect(rects[0].top, rects[1].top);
          expect(rects[1].left - rects[0].right, closeTo(8, 0.01));
          for (var i = 0; i < rects.length; i += columns) {
            expect(rects[i].height, closeTo(rects[i + 1].height, 0.01));
          }
        }
        await tester.ensureVisible(find.text('Saved feed items'));
        await tester.pumpAndSettle();
        expect(find.text('Saved feed items').hitTestable(), findsOneWidget);
        for (final text
            in find
                .descendant(of: shortcuts, matching: find.byType(Text))
                .evaluate()) {
          final label = text.renderObject! as RenderParagraph;
          expect(
            label.didExceedMaxLines,
            isFalse,
            reason: 'width=$width scale=$scale text=${label.text}',
          );
        }
        await tester.tap(find.text('Saved feed items'));
        expect(tapped, isTrue);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  testWidgets('mini player separates open and playback actions', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final states = StreamController<PlaybackState>();
    addTearDown(states.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentMediaProvider.overrideWith(
            (_) => Stream.value(
              const MediaItem(id: 'episode', title: 'Episode title'),
            ),
          ),
          playbackStateProvider.overrideWith((_) => states.stream),
          playbackPositionProvider.overrideWith(
            (_) => Stream.value(const Duration(minutes: 2)),
          ),
          playbackDurationProvider.overrideWith(
            (_) => Stream.value(const Duration(minutes: 10)),
          ),
          episodeProvider.overrideWith((_, _) => Stream.value(null)),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: const MediaQuery(
            data: MediaQueryData(
              size: Size(393, 852),
              textScaler: TextScaler.linear(3.2),
            ),
            child: Scaffold(body: MiniPlayer()),
          ),
        ),
      ),
    );
    states.add(
      PlaybackState(playing: true, processingState: AudioProcessingState.ready),
    );
    await tester.pump();
    await tester.pump();

    final open = find.bySemanticsLabel(
      RegExp(r'^Open Now playing\. Episode title\.'),
    );
    final pause = find.bySemanticsLabel('Pause');
    expect(open, findsOneWidget);
    expect(pause, findsOneWidget);
    expect(
      tester
          .getSemantics(open)
          .getSemanticsData()
          .hasAction(SemanticsAction.tap),
      isTrue,
    );
    expect(
      tester
          .getSemantics(pause)
          .getSemanticsData()
          .hasAction(SemanticsAction.tap),
      isTrue,
    );
    expect(tester.takeException(), isNull);
    states.add(
      PlaybackState(
        playing: true,
        processingState: AudioProcessingState.buffering,
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
    expect(pause, findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    semantics.dispose();
  });

  testWidgets(
    'shared inline states remain usable at accessibility text sizes',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var retried = false;
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        MaterialApp(
          theme: TrickleTheme.dark,
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(3.2)),
            child: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    const InlineLoadingView(label: 'Loading transcript'),
                    InlineErrorView(
                      'The publisher could not be reached.',
                      title: 'Couldn’t load transcript',
                      onRetry: () => retried = true,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      expect(find.bySemanticsLabel('Loading transcript'), findsOneWidget);
      expect(find.text('Couldn’t load transcript'), findsOneWidget);
      expect(find.text('The publisher could not be reached.'), findsOneWidget);
      await tester.ensureVisible(find.text('Try again'));
      await tester.pump();
      await tester.tap(find.text('Try again'));
      expect(retried, isTrue);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    },
  );

  testWidgets('new markers share the metadata baseline', (tester) async {
    final semantics = tester.ensureSemantics();
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final now = DateTime.utc(2026, 7, 17);
    await database
        .into(database.feeds)
        .insert(
          FeedsCompanion.insert(
            id: 'feed',
            title: 'Signal',
            feedUrl: 'https://example.test/feed.xml',
            kind: Value(FeedKind.podcast.index),
            createdAt: now,
            updatedAt: now,
          ),
        );
    await database
        .into(database.episodes)
        .insert(
          EpisodesCompanion.insert(
            id: 'episode',
            feedId: 'feed',
            title: 'Episode title',
            enclosureUrl: 'https://example.test/audio.mp3',
            discoveredAt: now,
            durationMs: const Value(3600000),
            explicit: const Value(true),
          ),
        );
    await database
        .into(database.articles)
        .insert(
          ArticlesCompanion.insert(
            id: 'article',
            feedId: 'feed',
            title: 'Article title',
            author: const Value('Publisher'),
            discoveredAt: now,
          ),
        );
    final episode = (await database.episodeById('episode'))!;
    final article = (await database.articleById('article'))!;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
          currentMediaProvider.overrideWith((_) => Stream.value(null)),
          playbackStateProvider.overrideWith(
            (_) => Stream.value(
              PlaybackState(processingState: AudioProcessingState.ready),
            ),
          ),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: Scaffold(
            body: Column(
              children: [EpisodeTile(episode), ArticleTile(article)],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(
      tester.getCenter(_dotWithColor(AppConstants.magenta)).dy,
      closeTo(tester.getCenter(find.textContaining('1h')).dy, 1),
    );
    expect(
      tester.getCenter(_dotWithColor(AppConstants.cyan)).dy,
      closeTo(tester.getCenter(find.textContaining('Publisher')).dy, 1),
    );
    expect(find.text('Explicit'), findsNothing);
    expect(find.text('E'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp(r'Explicit')), findsOneWidget);
    for (final label in [
      RegExp(r'New episode Episode title'),
      RegExp(r'Unread article Article title'),
    ]) {
      final node = tester.getSemantics(find.bySemanticsLabel(label));
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    }
    expect(
      find.bySemanticsLabel('Play Episode title'),
      findsOneWidget,
      reason: 'opening details and starting playback must be separate actions',
    );
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    await database.close();
    await tester.pump(const Duration(milliseconds: 1));
    semantics.dispose();
  });

  testWidgets('partially played episodes show progress and Resume', (
    tester,
  ) async {
    final now = DateTime.utc(2026, 7, 24);
    final episode = Episode(
      id: 'partial',
      feedId: 'feed',
      title: 'Partially played episode',
      enclosureUrl: 'https://example.test/partial.mp3',
      durationMs: const Duration(minutes: 40).inMilliseconds,
      discoveredAt: now,
      explicit: false,
      played: false,
      starred: false,
      automationApplied: false,
      queueAutomationApplied: false,
    );
    final progress = PlaybackProgressesData(
      episodeId: episode.id,
      positionMs: const Duration(minutes: 10).inMilliseconds,
      durationMs: const Duration(minutes: 40).inMilliseconds,
      completed: false,
      updatedAt: now,
    );
    final semantics = tester.ensureSemantics();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          playbackProgressesProvider.overrideWith(
            (_) => Stream.value({episode.id: progress}),
          ),
          feedProvider.overrideWith((_, _) => Stream.value(null)),
          downloadsProvider.overrideWith((_) => Stream.value(const [])),
          currentMediaProvider.overrideWith((_) => Stream.value(null)),
          playbackStateProvider.overrideWith(
            (_) => Stream.value(
              PlaybackState(processingState: AudioProcessingState.ready),
            ),
          ),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: Scaffold(body: EpisodeTile(episode)),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.textContaining('In progress'), findsOneWidget);
    expect(
      find.bySemanticsLabel(
        RegExp(r'In progress episode Partially played episode'),
      ),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel('Resume Partially played episode'),
      findsOneWidget,
    );
    final indicator = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(indicator.value, 0.25);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('video rows use landscape artwork and video-specific actions', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.utc(2026, 7, 21);
    final feed = _testFeed(
      id: 'videos',
      title: 'Signal Videos',
      feedUrl: 'https://www.youtube.com/feeds/videos.xml?channel_id=UC_x5XG1OV2P6uZZ5FSM9Ttw',
      now: now,
    );
    final article = Article(
      id: 'video',
      feedId: feed.id,
      title: 'A useful video about building a calmer library and keeping it useful over time',
      canonicalUrl: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
      discoveredAt: now,
      contentFormat: ArticleContentFormat.html.index,
      mediaKind: ArticleMediaKind.none.index,
      starred: false,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          feedSnapshotProvider.overrideWith((_, _) => feed),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 640),
              textScaler: TextScaler.linear(3.2),
            ),
            child: Scaffold(
              body: SingleChildScrollView(child: ArticleTile(article)),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.getSize(find.byType(ArticleArtwork)), const Size(112, 63));
    final title = tester.renderObject<RenderParagraph>(
      find.text(article.title),
    );
    expect(title.didExceedMaxLines, isFalse);
    expect(
      find.bySemanticsLabel(RegExp(r'Unopened video A useful video')),
      findsOneWidget,
    );
    expect(find.byTooltip('Video actions'), findsOneWidget);
    await tester.tap(find.byTooltip('Video actions'));
    await tester.pumpAndSettle();
    expect(find.text('Mark opened'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('episode row opens details without starting playback', (
    tester,
  ) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final now = DateTime.utc(2026, 7, 17);
    await database
        .into(database.feeds)
        .insert(
          FeedsCompanion.insert(
            id: 'podcast',
            title: 'Signal Podcast',
            feedUrl: 'https://example.test/podcast.xml',
            kind: Value(FeedKind.podcast.index),
            createdAt: now,
            updatedAt: now,
          ),
        );
    await database
        .into(database.episodes)
        .insert(
          EpisodesCompanion.insert(
            id: 'episode',
            feedId: 'podcast',
            title: 'Browse before playing',
            enclosureUrl: 'https://example.test/audio.mp3',
            discoveredAt: now,
          ),
        );
    final episode = (await database.episodeById('episode'))!;
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => Scaffold(body: EpisodeTile(episode)),
        ),
        GoRoute(
          path: '/episode/:id',
          builder: (_, state) =>
              Scaffold(body: Text('Details ${state.pathParameters['id']}')),
        ),
      ],
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
          currentMediaProvider.overrideWith((_) => Stream.value(null)),
          playbackStateProvider.overrideWith(
            (_) => Stream.value(
              PlaybackState(processingState: AudioProcessingState.ready),
            ),
          ),
        ],
        child: MaterialApp.router(
          theme: TrickleTheme.dark,
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Browse before playing'));
    await tester.pumpAndSettle();

    expect(find.text('Details episode'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    router.dispose();
    await database.close();
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('episode details keep toolbar actions and reflow at large text', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final now = DateTime(DateTime.now().year - 1, 7, 17, 12);
    await database
        .into(database.feeds)
        .insert(
          FeedsCompanion.insert(
            id: 'podcast',
            title: 'Signal Podcast',
            feedUrl: 'https://example.test/podcast.xml',
            kind: Value(FeedKind.podcast.index),
            createdAt: now,
            updatedAt: now,
          ),
        );
    await database
        .into(database.episodes)
        .insert(
          EpisodesCompanion.insert(
            id: 'episode',
            feedId: 'podcast',
            title: 'A complete episode title',
            description: const Value('<p>Readable show notes.</p>'),
            enclosureUrl: 'https://example.test/audio.mp3',
            discoveredAt: now,
            publishedAt: Value(now),
            durationMs: const Value(3600000),
          ),
        );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
          currentMediaProvider.overrideWith((_) => Stream.value(null)),
          playbackStateProvider.overrideWith(
            (_) => Stream.value(
              PlaybackState(processingState: AudioProcessingState.ready),
            ),
          ),
          episodeShowNotesProvider.overrideWith(
            (_, _) async => const ExtractedArticle(
              html: '<p>Readable show notes.</p>',
              text: 'Readable show notes.',
            ),
          ),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: const MediaQuery(
            data: MediaQueryData(
              size: Size(320, 844),
              textScaler: TextScaler.linear(3.2),
            ),
            child: AdaptiveAppChrome(child: EpisodePage(episodeId: 'episode')),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('View podcast'), findsNothing);
    await database
        .update(database.feeds)
        .write(const FeedsCompanion(subscribed: Value(false)));
    await tester.pumpAndSettle();
    expect(find.text('View podcast'), findsOneWidget);
    expect(find.text('A complete episode title'), findsOneWidget);
    expect(find.text('Signal Podcast'), findsOneWidget);
    expect(find.text('Play'), findsOneWidget);
    expect(find.textContaining('Jul 17, ${now.year} · 1h'), findsOneWidget);
    expect(find.text('More'), findsNothing);
    final actions = find.byTooltip('Episode actions');
    expect(
      find.ancestor(of: actions, matching: find.byType(AppBar)),
      findsOneWidget,
    );
    await tester.tap(actions);
    await tester.pumpAndSettle();
    expect(find.text('Share link'), findsOneWidget);
    expect(find.text('Save'), findsOneWidget);
    expect(find.text('Mark played'), findsOneWidget);
    expect(find.text('Add to Up next'), findsOneWidget);
    await tester.tapAt(const Offset(4, 400));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Show notes'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('Show notes'), findsOneWidget);
    expect(
      find.text('Readable show notes.', findRichText: true),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    await database.close();
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('episode details handle a deleted episode', (tester) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());

    await tester.pumpWidget(
      ProviderScope(
        overrides: [databaseProvider.overrideWithValue(database)],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: const EpisodePage(episodeId: 'missing'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Episode unavailable'), findsOneWidget);
    expect(
      find.text('This episode is no longer on this device.'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    await database.close();
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('podcast tile exposes one actionable semantic node', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final now = DateTime.utc(2026, 7, 17);
    final feed = _testFeed(
      id: 'podcast',
      title: 'Signal',
      author: 'Publisher',
      kind: FeedKind.podcast,
      now: now,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: Scaffold(body: SubscriptionTile(feed)),
        ),
      ),
    );
    await tester.pump();

    final finder = find.semantics.byLabel('Podcast Signal. Publisher');
    expect(finder, findsOne);
    final node = finder.evaluate().single;
    expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets(
    'large text settings show feed categories or restored podcast limits',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final semantics = tester.ensureSemantics();
      final reader = _privateFeed().copyWith(
        id: 'reader',
        feedUrl: 'https://example.test/reader.xml',
        category: const Value('Technology'),
        kind: FeedKind.reader.index,
        isPrivate: false,
        credentialRef: const Value(null),
      );
      final science = reader.copyWith(
        id: 'science',
        feedUrl: 'https://example.test/science.xml',
        category: const Value('Science'),
      );
      final duplicateScience = reader.copyWith(
        id: 'science-duplicate',
        feedUrl: 'https://example.test/more-science.xml',
        category: const Value('science'),
      );
      final categorizedPodcast = _privateFeed().copyWith(
        category: const Value('Podcast category'),
      );

      Future<void> pumpSettings(Feed feed) async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              feedsProvider.overrideWith(
                (_) => Stream.value([
                  reader,
                  science,
                  duplicateScience,
                  categorizedPodcast,
                ]),
              ),
            ],
            child: MaterialApp(
              theme: TrickleTheme.dark,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: const TextScaler.linear(2)),
                child: child!,
              ),
              home: Scaffold(body: FeedSettingsSheet(feed: feed)),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await pumpSettings(reader);
      expect(find.text('Category'), findsOneWidget);
      expect(find.text('Technology'), findsOneWidget);
      expect(
        find.text('Optional. Choose a category or enter a new one.'),
        findsOneWidget,
      );
      expect(find.text('New feed item notifications'), findsOneWidget);
      expect(
        find.semantics.byLabel(
          'New feed item notifications. '
          'Alerts arrive when your device refreshes this feed.',
        ),
        findsOne,
      );
      expect(find.byType(AdaptiveSwitchTile), findsOneWidget);
      expect(find.byType(SwitchListTile), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.tap(find.widgetWithText(TextField, 'Technology'));
      await tester.pumpAndSettle();
      expect(find.text('Science'), findsOneWidget);
      expect(find.text('science'), findsNothing);
      expect(find.text('Podcast category'), findsNothing);
      await tester.enterText(
        find.widgetWithText(TextField, 'Technology'),
        'sci',
      );
      await tester.pumpAndSettle();
      expect(find.text('Science'), findsOneWidget);
      await tester.tap(find.text('Science'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextField, 'Science'), findsOneWidget);

      await tester.enterText(find.byType(TextField).first, 'Culture');
      expect(find.widgetWithText(TextField, 'Culture'), findsOneWidget);

      await pumpSettings(
        _privateFeed().copyWith(autoDownload: true, autoDownloadLimit: 4),
      );
      expect(find.text('4 episodes'), findsOneWidget);
      expect(find.text('Category'), findsNothing);
      expect(find.text('Technology'), findsNothing);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    },
  );

  testWidgets('busy feed settings remain dismissible', (tester) async {
    final secret = Completer<PrivateFeedSecret?>();
    final feed = _privateFeed();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          privateFeedSecretProvider.overrideWith((_, _) => secret.future),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: Builder(
            builder: (context) => Scaffold(
              body: FilledButton(
                onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  builder: (_) => FeedSettingsSheet(feed: feed),
                ),
                child: const Text('Open settings'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Update private access'));
    await tester.pump();

    expect(find.text('Updating access…'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(FeedSettingsSheet), findsNothing);

    secret.complete(null);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('private access read failures return the sheet to idle', (
    tester,
  ) async {
    final feed = _privateFeed();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          privateFeedSecretProvider.overrideWith(
            (_, _) => Future<PrivateFeedSecret?>.error(
              StateError('Secure storage unavailable'),
            ),
          ),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: Scaffold(body: FeedSettingsSheet(feed: feed)),
        ),
      ),
    );

    await tester.tap(find.text('Update private access'));
    await tester.pumpAndSettle();

    expect(find.text('Update private access'), findsOneWidget);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

final class _GlitchRandom extends Fake implements math.Random {
  int value = 0;
  int calls = 0;

  @override
  int nextInt(int max) {
    expect(max, 4);
    calls++;
    return value;
  }
}

final class _NavigationTestPage extends StatefulWidget {
  const _NavigationTestPage({required this.title, super.key});

  final String title;

  @override
  State<_NavigationTestPage> createState() => _NavigationTestPageState();
}

final class _NavigationTestPageState extends State<_NavigationTestPage> {
  int _updates = 0;

  void increment() => setState(() => _updates++);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: PageTitle(widget.title)),
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [const Text('Route content'), Text('Updates: $_updates')],
        ),
      ),
    );
  }
}

void _noop() {}

Future<void> _pumpUntilGlitch(WidgetTester tester, Finder glitch) async {
  for (var attempt = 0; attempt < 80 && glitch.evaluate().isEmpty; attempt++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
  if (glitch.evaluate().isNotEmpty) await tester.pump();
}

Feed _privateFeed() {
  final now = DateTime.utc(2026, 7, 17);
  return Feed(
    id: 'private-feed',
    title: 'Private signal',
    feedUrl: 'private://credential',
    kind: FeedKind.podcast.index,
    protocol: FeedProtocol.syndication.index,
    subscribed: true,
    isPrivate: true,
    credentialRef: 'credential',
    autoDownload: false,
    autoDownloadLimit: 3,
    notifications: false,
    introSkipMs: 0,
    outroSkipMs: 0,
    autoQueue: false,
    createdAt: now,
    updatedAt: now,
  );
}

Feed _testFeed({
  required String id,
  required String title,
  required DateTime now,
  FeedKind kind = FeedKind.reader,
  String? category,
  String? feedUrl,
  String? author,
}) {
  return Feed(
    id: id,
    title: title,
    feedUrl: feedUrl ?? 'https://example.test/$id.xml',
    author: author,
    category: category,
    kind: kind.index,
    protocol: FeedProtocol.syndication.index,
    subscribed: true,
    isPrivate: false,
    autoDownload: false,
    autoDownloadLimit: 3,
    notifications: false,
    introSkipMs: 0,
    outroSkipMs: 0,
    autoQueue: false,
    createdAt: now,
    updatedAt: now,
  );
}

Finder _dotWithColor(Color color) {
  return find.byWidgetPredicate((widget) {
    if (widget is! DecoratedBox) return false;
    final decoration = widget.decoration;
    return decoration is BoxDecoration &&
        decoration.shape == BoxShape.circle &&
        decoration.color == color;
  });
}
