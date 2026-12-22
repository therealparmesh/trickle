import 'dart:async';
import 'dart:convert';

import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:audio_service_platform_interface/no_op_audio_service.dart';
import 'package:dio/dio.dart' hide ProgressCallback;
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:trickle/app/app_providers.dart';
import 'package:trickle/app/theme.dart';
import 'package:trickle/core/constants.dart';
import 'package:trickle/data/database/app_database.dart';
import 'package:trickle/data/network/safe_network_client.dart';
import 'package:trickle/data/repositories/article_cache.dart';
import 'package:trickle/data/repositories/article_repository.dart';
import 'package:trickle/data/repositories/feed_repository.dart';
import 'package:trickle/data/repositories/playback_source_resolver.dart';
import 'package:trickle/data/repositories/settings_repository.dart';
import 'package:trickle/data/security/private_feed_store.dart';
import 'package:trickle/features/player/trickle_audio_handler.dart';
import 'package:trickle/features/video/video_session.dart';
import 'package:trickle/presentation/pages/article_page.dart';
import 'package:trickle/presentation/pages/episode_page.dart';
import 'package:trickle/presentation/widgets/article_content.dart';
import 'package:trickle/presentation/widgets/article_image.dart';
import 'package:trickle/presentation/widgets/content_tiles.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import 'support/pump_until.dart';

void main() {
  late AppDatabase database;
  late PrivateFeedStore secrets;
  late _PageAdapter adapter;
  late SafeNetworkClient network;
  late ArticleRepository repository;
  late _MemoryFiles files;
  late _FakeWebPlatform web;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    database = AppDatabase.forTesting(NativeDatabase.memory());
    secrets = PrivateFeedStore(storage: const FlutterSecureStorage());
    adapter = _PageAdapter();
    network = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = adapter,
      addressValidator: (_) async {},
    );
    files = _MemoryFiles();
    repository = ArticleRepository(database, network, secrets, files: files);
    web = _FakeWebPlatform();
    WebViewPlatform.instance = web;
  });

  tearDown(() async {
    network.close();
    await database.close();
  });

  Future<void> openArticle(WidgetTester tester, String articleId) =>
      tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(database),
            articleRepositoryProvider.overrideWithValue(repository),
            privateFeedStoreProvider.overrideWithValue(secrets),
            feedRepositoryProvider.overrideWithValue(
              FeedRepository(
                database: database,
                network: network,
                privateFeeds: secrets,
                articleCache: repository.cache,
              ),
            ),
            remoteImagesProvider.overrideWith((_) => Stream.value(false)),
          ],
          child: MaterialApp(
            theme: TrickleTheme.dark,
            home: ArticlePage(articleId: articleId),
          ),
        ),
      );

  Future<void> openEpisode(WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          articleRepositoryProvider.overrideWithValue(repository),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(
          theme: TrickleTheme.dark,
          home: const EpisodePage(episodeId: 'episode'),
        ),
      ),
    );
  }

  testWidgets(
    'web articles start in reader mode using vendored Readability and toggle to web view without reloading',
    (tester) async {
      final article = await _seed(database);
      await openArticle(tester, article.id);
      await tester.pump();
      await tester.pump();

      await pumpUntilCondition(tester, () => web.controller.scripts.isNotEmpty);
      final controller = web.controller;
      expect(controller.loadedUris, [
        Uri.parse('https://publisher.test/launch'),
      ]);
      expect(
        controller.scripts.any((s) => s.contains('__trickleReadability')),
        isTrue,
      );

      // Switching back before extraction finishes must reuse the pending result.
      await tester.tap(find.byTooltip('Show web page'));
      await tester.pump();
      await tester.tap(find.byTooltip('Show reader view'));
      await tester.pump();
      expect(controller.scripts.length, 1);

      final bodyText = List.filled(
        12,
        'Readable article paragraph content.',
      ).join(' ');
      controller.emitReader(
        ok: true,
        url: 'https://publisher.test/launch',
        title: 'Launch | Field Notes',
        android: true,
        byline: 'Mara Vale',
        siteName: 'Field Notes',
        content:
            '<article><h1>Launch</h1><p>$bodyText</p><script>bad()</script></article>',
      );
      await pumpUntil(tester, find.text(bodyText, findRichText: true));

      expect(find.byTooltip('Show web page'), findsOneWidget);
      expect(find.text('Launch'), findsOneWidget);
      expect(find.text('Launch | Field Notes'), findsNothing);

      await tester.tap(find.byTooltip('Show web page'));
      await tester.pump();
      expect(find.text(bodyText, findRichText: true), findsNothing);
      expect(find.byTooltip('Show reader view'), findsOneWidget);
      expect(controller.loadedUris, hasLength(1));

      await tester.tap(find.byTooltip('Show reader view'));
      await tester.pump();
      expect(find.text(bodyText, findRichText: true), findsOneWidget);
      expect(controller.loadedUris, hasLength(1));

      await tester.tap(find.byTooltip('Show web page'));
      await tester.pump();

      // Navigating while Reader View is off and then turning it back on for a
      // loaded page must not cover the page with the initial loading overlay.
      controller.scripts.clear();
      controller.navigateTo('https://x.com/aeonBTC/status/456');
      await tester.pump();
      await tester.tap(find.byTooltip('Show reader view'));
      await tester.pump();
      expect(find.text('Loading article'), findsNothing);
      await pumpUntilCondition(tester, () => controller.scripts.isNotEmpty);
      controller.emitReader(ok: false);
      await tester.pump();
      expect(find.byTooltip('Reader view unavailable'), findsOneWidget);

      // Cancelled navigations (e.g. policy handoffs) must not replace the page.
      controller.emitError(
        errorCode: -999,
        description: 'cancelled',
        errorType: WebResourceErrorType.unsupportedScheme,
      );
      await tester.pump();
      expect(find.text('Couldn’t load page'), findsNothing);

      // A real failure needs a way out even before there's a history stack.
      final opened = _recordExternalLinks(tester);
      controller.emitError(
        errorCode: -1001,
        description: 'timeout',
        errorType: WebResourceErrorType.timeout,
      );
      await tester.pump();
      expect(find.text('Try again'), findsOneWidget);
      await tester.tap(find.byTooltip('Open in browser'));
      await tester.pump();
      expect(opened, ['https://x.com/aeonBTC/status/456']);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'pages without readable content stay live and disable the reader toggle',
    (tester) async {
      final article = await _seed(
        database,
        canonicalUrl: 'https://x.com/aeonBTC/status/123',
      );
      await openArticle(tester, article.id);
      await tester.pump();
      await tester.pump();

      await pumpUntilCondition(tester, () => web.controller.scripts.isNotEmpty);
      web.controller.emitReader(ok: false);
      await tester.pump();

      final toggle = tester.widget<IconButton>(
        find.ancestor(
          of: find.byTooltip('Reader view unavailable'),
          matching: find.byType(IconButton),
        ),
      );
      expect(toggle.onPressed, isNull);
      expect(find.byKey(const ValueKey('article-webview')), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'in-page navigation reveals the web bar while header Back returns immediately to the list',
    (tester) async {
      final article = await _seed(database);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(database),
            articleRepositoryProvider.overrideWithValue(repository),
            feedRepositoryProvider.overrideWithValue(
              FeedRepository(
                database: database,
                network: network,
                privateFeeds: secrets,
                articleCache: repository.cache,
              ),
            ),
            remoteImagesProvider.overrideWith((_) => Stream.value(false)),
          ],
          child: MaterialApp(
            theme: TrickleTheme.dark,
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: FilledButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => ArticlePage(articleId: article.id),
                      ),
                    ),
                    child: const Text('Open item'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open item'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Previous page'), findsNothing);

      final controller = web.controller;
      final opened = _recordExternalLinks(tester);
      for (final url in [
        'file:///local',
        'unrelated-app:action',
        'mailto:editor@example.test',
      ]) {
        expect(
          await controller._navigation.request(
            NavigationRequest(url: url, isMainFrame: true),
          ),
          NavigationDecision.prevent,
        );
      }
      await tester.pump();
      expect(opened, ['mailto:editor@example.test']);

      controller.canBack = true;
      controller.navigateTo('https://other.test/linked');
      await tester.pump();
      controller.emitReader(
        ok: true,
        url: 'https://publisher.test/launch',
        content: '<p>${'Obsolete article. ' * 20}</p>',
      );
      controller.emitReader(ok: false);
      await tester.pump();
      expect(find.byTooltip('Reader view unavailable'), findsOneWidget);

      expect(find.byTooltip('Previous page'), findsOneWidget);
      expect(find.text('other.test'), findsOneWidget);

      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('Open item'), findsOneWidget);
      expect(find.byType(ArticlePage), findsNothing);
    },
  );

  testWidgets('Android opens a direct PDF once even when read state changes', (
    tester,
  ) async {
    const url = 'https://publisher.test/report.PDF?edition=1';
    final article = await _seed(database, canonicalUrl: url);
    final opened = _recordExternalLinks(tester);
    await openArticle(tester, article.id);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Mark unread'));
    await tester.pumpAndSettle();
    expect(opened, [url]);
    expect(find.byKey(const ValueKey('article-webview')), findsNothing);
    await tester.tap(find.text('Open PDF'));
    await tester.pump();
    expect(opened, [url, url]);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  Future<void> makePrivate(String? id) => database
      .update(database.feeds)
      .write(
        FeedsCompanion(isPrivate: const Value(true), credentialRef: Value(id)),
      );

  Future<Article> subscribe(
    WidgetTester tester,
    String feedUrl, {
    String? body,
  }) async {
    final repo = FeedRepository(
      database: database,
      network: network,
      privateFeeds: secrets,
    );
    adapter.contentType = 'application/rss+xml';
    adapter.body =
        '''
    <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">
      <channel><title>News</title><link>https://news.test/</link>
      <item><title>Launch</title><link>https://publisher.test/story</link>
      <description>Summary</description>
      ${body == null ? '' : '<content:encoded><![CDATA[$body]]></content:encoded>'}
      </item></channel>
    </rss>''';
    await tester.runAsync(() => repo.subscribe(feedUrl));
    return database.select(database.articles).getSingle();
  }

  testWidgets(
    'a feed query does not hide the live page or disable Readability',
    (tester) async {
      final article = await subscribe(tester, 'https://news.test/rss?sort=new');
      expect((await database.feedById(article.feedId))!.isPrivate, isTrue);
      await openArticle(tester, article.id);
      await pumpUntilCondition(
        tester,
        () => web.created > 0 && web.controller._results.isNotEmpty,
      );
      expect(web.controller.requests.single.headers, isEmpty);
      expect(web.controller.loadedUris.single.toString(), article.canonicalUrl);
      web.controller.emitReader(ok: false);
      await tester.pump();
      expect(find.byKey(const ValueKey('article-webview')), findsOneWidget);
      expect(find.byTooltip('Reader view unavailable'), findsOneWidget);
      expect(adapter.requests, hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'a private feed shows images in the offline copy of a public page',
    (tester) async {
      final article = await subscribe(tester, 'https://news.test/rss?sort=new');
      expect((await database.feedById(article.feedId))!.isPrivate, isTrue);
      await openArticle(tester, article.id);
      await pumpUntilCondition(
        tester,
        () => web.created > 0 && web.controller._results.isNotEmpty,
      );
      web.controller.emitReader(
        ok: true,
        url: article.canonicalUrl!,
        content:
            '<p>${'Public story ' * 24}</p>'
            '<img src="https://publisher.test/photo.jpg" alt="Photo">',
      );
      await pumpUntilCondition(tester, () => files.data.isNotEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));

      await openArticle(tester, article.id);
      await pumpUntilCondition(
        tester,
        () => web.created == 2 && web.controller._results.isNotEmpty,
      );
      web.controller.emitError(
        errorCode: -1009,
        description: 'Offline',
        errorType: WebResourceErrorType.connect,
      );
      await pumpUntil(tester, find.text('Offline copy'));
      expect(
        tester.widget<ArticleImage>(find.byType(ArticleImage)).allowed,
        isTrue,
      );
      web.controller.emitReader(ok: false);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'a subscriber story opens on the web and its feed copy is available without a reload',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final article = await subscribe(
        tester,
        'https://publisher.test/rss?token=personal',
        body: '<p>The complete story</p>',
      );
      await openArticle(tester, article.id);
      await pumpUntilCondition(
        tester,
        () => web.created > 0 && web.controller._results.isNotEmpty,
      );
      final controller = web.controller;
      expect(controller.requests.single.headers, isEmpty);
      expect(
        controller.loadedUris.single.toString(),
        'https://publisher.test/story',
      );
      controller.emitReader(ok: false);
      await tester.pumpAndSettle();
      final story = find.text('The complete story', findRichText: true);
      expect(story, findsNothing);
      await tester.tap(find.byTooltip('Article actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('View feed content'));
      await pumpUntil(tester, story);
      await tester.tap(find.text('Return to page'));
      await tester.pumpAndSettle();
      expect(story, findsNothing);
      expect(find.byTooltip('Reader view unavailable'), findsOneWidget);
      expect(web.created, 1);
      expect(controller.requests, hasLength(1));
      expect(adapter.requests, hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'missing credentials stay local, reconnect permits an ordinary link without headers',
    (tester) async {
      final article = await _seed(
        database,
        canonicalUrl: 'https://other.test/story',
        summary: 'Stored summary',
      );
      for (final id in [null, 'missing']) {
        await makePrivate(id);
        await openArticle(tester, article.id);
        await pumpUntil(
          tester,
          find.text('Stored summary', findRichText: true),
        );
        expect(find.textContaining('Update private access'), findsOneWidget);
        expect(
          tester
              .widget<ArticleContent>(find.byType(ArticleContent))
              .allowRemoteImages,
          isFalse,
        );
        expect(web.created, 0);
        if (id == null) await tester.pumpWidget(const SizedBox.shrink());
      }
      await makePrivate(
        await secrets.save(
          PrivateFeedSecret(
            url: Uri.parse('https://publisher.test/feed'),
            headers: const {'Authorization': 'Bearer example'},
          ),
        ),
      );
      await pumpUntilCondition(
        tester,
        () => web.created > 0 && web.controller._results.isNotEmpty,
      );
      final old = web.controller;
      expect(old.requests.single.headers, isEmpty);
      await makePrivate(null);
      await pumpUntil(tester, find.textContaining('Update private access'));
      old.emitReader(
        ok: true,
        url: article.canonicalUrl!,
        content: '<p>${'Old account ' * 30}</p>',
      );
      old.navigateTo('https://other.test/after');
      await tester.pumpAndSettle();
      expect(find.text('Stored summary', findRichText: true), findsOneWidget);
      expect(find.byKey(const ValueKey('article-webview')), findsNothing);
      expect(adapter.requests, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  Future<void> signIn(String authorization) async {
    await makePrivate(
      await secrets.save(
        PrivateFeedSecret(
          url: Uri.parse('https://publisher.test/feed'),
          headers: {'Authorization': authorization},
        ),
      ),
    );
  }

  testWidgets(
    'a signed-in article stays outside the WebView and falls back on denial',
    (tester) async {
      final article = await _seed(database, summary: 'Preview');
      await signIn('Basic example');
      adapter.body =
          '<base href="/library/"><p>Member story</p><script>unsafe()</script>'
          '<a href="next">Next</a>';
      await openArticle(tester, article.id);
      final story = find.text('Member story', findRichText: true);
      await pumpUntil(tester, story);
      expect(adapter.requests.single.headers['Authorization'], 'Basic example');
      final html = tester
          .widget<ArticleContent>(find.byType(ArticleContent))
          .html;
      expect(html, contains('https://publisher.test/library/next'));
      expect(html, isNot(contains('unsafe()')));
      await tester.tap(find.byTooltip('Article actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('View feed content'));
      await pumpUntil(tester, find.text('Preview', findRichText: true));
      await tester.tap(find.text('Return to page'));
      await pumpUntil(tester, story);
      expect(adapter.requests, hasLength(1));

      adapter.status = 401;
      await signIn('Bearer expired');
      await pumpUntil(tester, find.text('Preview', findRichText: true));
      await tester.pumpAndSettle();
      expect(story, findsNothing);
      expect(find.text('Open in browser'), findsOneWidget);
      expect(adapter.requests.last.headers['Authorization'], 'Bearer expired');
      expect(web.created, 0);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets('a late signed-in response cannot replace a different account', (
    tester,
  ) async {
    final article = await _seed(database, summary: 'Preview');
    await signIn('Bearer old');
    final pending = Completer<String>();
    adapter.pending = pending.future;
    await openArticle(tester, article.id);
    await pumpUntilCondition(tester, () => adapter.requests.isNotEmpty);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ArticlePage)),
      listen: false,
    );
    final oldSecret = container
        .read(privateFeedSecretProvider(article.feedId))
        .requireValue!;
    final previous = container.listen(
      signedInArticleProvider((
        articleSource(article, (await database.feedById(article.feedId))!),
        oldSecret,
      )),
      (_, _) {},
    );
    adapter.pending = null;
    adapter.body = '<main><p>New account</p></main>';
    await signIn('Bearer new');
    final current = find.text('New account', findRichText: true);
    await pumpUntil(tester, current);
    pending.complete('<main><p>Old account</p></main>');
    await pumpUntilCondition(tester, () => !previous.read().isLoading);
    expect(previous.read().requireValue, isNull);
    previous.close();
    await tester.pumpAndSettle();
    expect(current, findsOneWidget);
    expect(find.text('Old account', findRichText: true), findsNothing);
    expect(adapter.requests, hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  test(
    'signed-in redirects drop credentials and ignore a different site’s HTML',
    () async {
      adapter.redirect = 'https://other.test/login';
      adapter.body = '<article>Third party</article>';
      final result = await repository.signedInArticle(
        (
          id: 'article',
          feedId: 'feed',
          url: 'https://publisher.test/story',
          credentialRef: 'session',
        ),
        PrivateFeedSecret(
          url: Uri.parse('https://publisher.test/feed'),
          headers: const {'Authorization': 'Bearer example'},
        ),
      );
      expect(result, isNull);
      expect(adapter.requests.first.headers['Authorization'], 'Bearer example');
      expect(adapter.requests.last.uri.host, 'other.test');
      expect(
        adapter.requests.last.headers.containsKey('Authorization'),
        isFalse,
      );
    },
  );

  testWidgets(
    'protected PDFs require a tap and embedded passwords never leave the app',
    (tester) async {
      const url = 'https://publisher.test/report.pdf';
      final article = await _seed(
        database,
        canonicalUrl: url,
        summary: 'Saved text',
      );
      await signIn('Basic example');
      final opened = _recordExternalLinks(tester);
      await openArticle(tester, article.id);
      await pumpUntil(tester, find.text('Saved text', findRichText: true));
      expect(opened, isEmpty);
      await tester.tap(find.text('Open in browser'));
      await tester.pump();
      expect(opened, [url]);
      await database.transaction(() async {
        await database
            .update(database.feeds)
            .write(
              const FeedsCompanion(
                isPrivate: Value(false),
                credentialRef: Value(null),
              ),
            );
        await database
            .update(database.articles)
            .write(
              const ArticlesCompanion(
                canonicalUrl: Value(
                  'https://user:example@publisher.test/story',
                ),
              ),
            );
      });
      await pumpUntil(tester, find.textContaining('contains sign-in details'));
      expect(web.created, 0);
      expect(opened, [url]);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets('a signed link requires explicit browser handoff', (
    tester,
  ) async {
    const url = 'https://publisher.test/report.pdf?token=personal';
    final article = await _seed(database, canonicalUrl: url);
    final opened = _recordExternalLinks(tester);
    await openArticle(tester, article.id);
    await pumpUntil(tester, find.text('Open in browser'));
    expect(web.created, 0);
    expect(opened, isEmpty);
    expect(
      tester
          .widget<IconButton>(
            find.ancestor(
              of: find.byTooltip('Share link'),
              matching: find.byType(IconButton),
            ),
          )
          .onPressed,
      isNull,
    );
    await tester.tap(find.text('Open in browser'));
    await tester.pump();
    expect(opened, [url]);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'reader copies survive saving, eviction and retry without capturing followed links',
    (tester) async {
      final article = await _seed(database, summary: 'Preview');
      await openArticle(tester, article.id);
      await pumpUntilCondition(
        tester,
        () => web.created > 0 && web.controller._results.isNotEmpty,
      );
      final first = web.controller;
      final body = 'Original story ' * 24;
      first.emitReader(
        ok: true,
        url: article.canonicalUrl!,
        content: '<p>$body</p><script>unsafe()</script>',
      );
      await pumpUntilCondition(tester, () => files.data.isNotEmpty);
      expect(files.data.values.single, isNot(contains('unsafe()')));
      const other = 'https://other.test/next';
      first.navigateTo(other);
      await pumpUntilCondition(tester, () => first._results.isNotEmpty);
      first.emitReader(
        ok: true,
        url: other,
        content: '<p>${'Followed link ' * 24}</p>',
      );
      await pumpUntil(
        tester,
        find.textContaining('Followed link', findRichText: true),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      await repository.setSaved(article.id, saved: true);
      files.data.clear();
      await openArticle(tester, article.id);
      await pumpUntilCondition(
        tester,
        () => web.created == 2 && web.controller._results.isNotEmpty,
      );
      final second = web.controller;
      second.emitError(
        errorCode: -1009,
        description: 'Offline',
        errorType: WebResourceErrorType.connect,
      );
      await pumpUntil(tester, find.text('Offline copy'));
      expect(
        find.textContaining('Original story', findRichText: true),
        findsOneWidget,
      );
      expect(find.text('Preview', findRichText: true), findsNothing);
      second.emitReader(ok: false);
      await tester.tap(find.text('Retry loading page'));
      await pumpUntilCondition(tester, () => second._results.isNotEmpty);
      second.emitReader(
        ok: true,
        url: article.canonicalUrl!,
        content: '<p>${'Latest revision ' * 24}</p>',
      );
      await pumpUntil(
        tester,
        find.textContaining('Latest revision', findRichText: true),
      );
      expect(find.text('Offline copy'), findsNothing);
      final source = articleSource(
        article,
        (await database.feedById(article.feedId))!,
      );
      expect(await repository.cache.read(source), contains('Latest revision'));
      await repository.setSaved(article.id, saved: false);
      files.data.clear();
      expect(await repository.cache.read(source), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'an HTTP error cannot replace the article, and broken embeds do not hide it',
    (tester) async {
      final article = await _seed(database);
      final url = article.canonicalUrl!;
      await openArticle(tester, article.id);
      await pumpUntilCondition(
        tester,
        () => web.created > 0 && web.controller._results.isNotEmpty,
      );
      final controller = web.controller;
      final navigation = controller._navigation;
      final story = 'Original article content. ' * 12;
      controller.emitReader(ok: true, url: url, content: '<p>$story</p>');
      await pumpUntilCondition(tester, () => files.data.isNotEmpty);

      void httpError(int status, {String? request}) =>
          navigation.httpError?.call(
            HttpResponseError(
              request: request == null
                  ? null
                  : WebResourceRequest(uri: Uri.parse(request)),
              response: WebResourceResponse(uri: null, statusCode: status),
            ),
          );

      for (final android in [true, false]) {
        // Android can report the main response before onPageStarted.
        if (android) httpError(503, request: url);
        navigation.started!(url);
        if (!android) httpError(503);
        httpError(404, request: 'https://publisher.test/thumbnail.jpg');
        navigation.finished!(url);
        await pumpUntil(tester, find.text('Offline copy'));
        expect(
          find.textContaining('Original article', findRichText: true),
          findsOneWidget,
        );
        expect(controller._results, isEmpty);
      }

      httpError(403, request: url);
      navigation.started!(url);
      navigation.finished!(url);
      await tester.pump();
      expect(find.byTooltip('Reader view unavailable'), findsOneWidget);
      expect(find.text('Offline copy'), findsNothing);
      expect(controller._results, isEmpty);

      navigation.started!(url);
      httpError(404, request: 'https://publisher.test/favicon.ico');
      await navigation.request(
        const NavigationRequest(url: 'https://embed.test', isMainFrame: false),
      );
      httpError(503);
      navigation.finished!(url);
      await pumpUntilCondition(tester, () => controller._results.isNotEmpty);
      controller.emitReader(
        ok: true,
        url: url,
        content: '<p>${'Updated story ' * 24}</p>',
      );
      await pumpUntil(
        tester,
        find.textContaining('Updated story', findRichText: true),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'a failed initial page offers the feed copy and retries in place',
    (tester) async {
      final article = await _seed(database, summary: 'Feed copy');
      await openArticle(tester, article.id);
      await pumpUntilCondition(
        tester,
        () => web.created > 0 && web.controller._results.isNotEmpty,
      );
      final controller = web.controller;
      controller.emitReader(ok: false);
      await tester.pump();
      controller.emitError(
        errorCode: -1009,
        description: 'Offline',
        errorType: WebResourceErrorType.connect,
      );
      await pumpUntil(tester, find.text('Feed copy', findRichText: true));
      await tester.tap(find.text('Retry loading page'));
      await pumpUntilCondition(tester, () => controller._results.isNotEmpty);
      controller.emitReader(ok: false);
      await tester.pump();
      expect(controller.requests, hasLength(2));
      expect(find.text('Feed copy', findRichText: true), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  test(
    'preview work cannot start or persist across a change to private access',
    () async {
      final item = await _seed(database);
      for (final id in ['a', 'b']) {
        await database
            .into(database.articles)
            .insert(
              item.copyWith(
                id: id,
                canonicalUrl: Value('https://publisher.test/$id'),
              ),
            );
      }
      Future<String?> preview(String id, String? url) =>
          repository.previewImage((
            id: id,
            url: url,
            credentialRef: null,
          ), canceled: () => false);
      final barrier = Completer<String>();
      adapter.pending = barrier.future;
      final first = preview('a', 'https://publisher.test/a');
      final second = preview('b', 'https://publisher.test/b');
      await adapter.twoStarted.future.timeout(const Duration(seconds: 5));
      final waiting = preview(item.id, item.canonicalUrl);
      await makePrivate(null);
      barrier.complete('<meta property="og:image" content="/stale.png">');
      expect(await Future.wait([first, second, waiting]), everyElement(isNull));
      expect(adapter.requests, hasLength(2));
      expect((await database.articleById('a'))!.imageUrl, isNull);
    },
  );

  testWidgets(
    'article and episode headers share URLs only and disable sharing on private feeds',
    (tester) async {
      const articleUrl = 'https://publisher.test/story?edition=example';
      const episodeUrl = 'https://publisher.test/episodes/1';
      final article = await _seed(database, canonicalUrl: articleUrl);
      await _seedEpisode(database, episodeUrl: episodeUrl);

      const channel = MethodChannel('dev.fluttercommunity.plus/share');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <Map<Object?, Object?>>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(Map<Object?, Object?>.from(call.arguments as Map));
        return 'ok';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      await database
          .update(database.feeds)
          .write(const FeedsCompanion(isPrivate: Value(true)));
      await openArticle(tester, article.id);
      await tester.pump();
      await tester.pump();
      IconButton shareButton() => tester.widget<IconButton>(
        find.ancestor(
          of: find.byTooltip('Share link'),
          matching: find.byType(IconButton),
        ),
      );
      expect(shareButton().onPressed, isNull);

      await database
          .update(database.feeds)
          .write(const FeedsCompanion(isPrivate: Value(false)));
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byTooltip('Share link'));
      await tester.pump();
      expect(calls.last['text'], articleUrl);
      expect(calls.last['subject'], isNull);

      web.controller.emitReader(ok: false);
      await tester.pump();
      // Client-side navigation can change the URL without a page load.
      const nextUrl = 'https://publisher.test/another-story';
      web.controller.canBack = true;
      web.controller._navigation.urlChanged?.call(
        const UrlChange(url: nextUrl),
      );
      await tester.pump();
      await tester.tap(find.byTooltip('Share link'));
      await tester.pump();
      web.controller.emitReader(ok: false);
      await tester.pump();
      expect(calls.last['text'], nextUrl);
      web.controller._navigation.urlChanged?.call(
        const UrlChange(url: '$nextUrl#access_token=personal'),
      );
      await tester.pump();
      expect(shareButton().onPressed, isNull);
      expect(find.byTooltip('Previous page'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      await openEpisode(tester);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Share link'), findsOneWidget);
      expect(find.byTooltip('Save'), findsOneWidget);
      expect(find.byTooltip('Mark played'), findsOneWidget);
      await tester.tap(find.byTooltip('Share link'));
      await tester.pump();
      expect(calls.last['text'], episodeUrl);
      expect(calls.last['subject'], isNull);

      await database
          .update(database.episodes)
          .write(
            const EpisodesCompanion(
              webpageUrl: Value('$episodeUrl?token=personal'),
            ),
          );
      await tester.pumpAndSettle();
      expect(shareButton().onPressed, isNull);
      await database
          .update(database.episodes)
          .write(const EpisodesCompanion(webpageUrl: Value(null)));
      await database
          .update(database.feeds)
          .write(
            const FeedsCompanion(
              siteUrl: Value('https://publisher.test/?api_key=personal'),
            ),
          );
      await tester.pumpAndSettle();
      expect(shareButton().onPressed, isNull);

      await database
          .update(database.episodes)
          .write(const EpisodesCompanion(webpageUrl: Value(episodeUrl)));
      await database
          .update(database.feeds)
          .write(const FeedsCompanion(isPrivate: Value(true)));
      await tester.pumpAndSettle();
      expect(shareButton().onPressed, isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'header Save stays responsive and Mark unread survives closing while auto-read is pending',
    (tester) async {
      final readWrite = _DelayedReadWrite();
      await database.close();
      database = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(readWrite),
      );
      files = _MemoryFiles();
      repository = ArticleRepository(database, network, secrets, files: files);
      final article = await _seed(
        database,
        canonicalUrl: null,
        summary: 'Rates 5 < 10 & rising (https://example.test/rates).',
      );
      await database
          .update(database.articles)
          .write(ArticlesCompanion(readAt: Value(article.discoveredAt)));
      readWrite.enabled = true;
      await openArticle(tester, article.id);
      try {
        await pumpUntil(
          tester,
          find.text(
            'Rates 5 < 10 & rising (https://example.test/rates).',
            findRichText: true,
          ),
        );
        expect(
          tester.widget<ArticleContent>(find.byType(ArticleContent)).html,
          contains('href="https://example.test/rates"'),
        );
        expect(readWrite.started, isTrue);
        await tester.tap(find.byTooltip('Save'));
        await tester.pumpAndSettle();
        expect((await database.articleById(article.id))?.starred, isTrue);
        await tester.tap(find.byTooltip('Mark unread'));
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        readWrite.release.complete();
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect((await database.articleById(article.id))?.readAt, isNull);
    },
  );

  testWidgets('warned posts keep body-derived titles hidden until revealed', (
    tester,
  ) async {
    final article = await _seed(
      database,
      canonicalUrl: 'nostr:note1abc',
      summary: 'Launch details',
    );
    await database
        .update(database.articles)
        .write(
          const ArticlesCompanion(
            contentWarning: Value('Spoilers'),
            sourceEventId: Value('first'),
          ),
        );
    await database.indexSearchItem(
      entityId: article.id,
      kind: 'article',
      title: article.title,
      body: article.summary!,
      feedTitle: 'Signal',
    );
    final hit = (await database.search('Launch')).single;
    expect(hit.title, contains('Spoilers'));
    expect(hit.excerpt, isEmpty);
    final post = (await database.articleById(article.id))!;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [databaseProvider.overrideWithValue(database)],
        child: MaterialApp(home: Scaffold(body: ArticleTile(post))),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Spoilers'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('Launch')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await openArticle(tester, post.id);
    await pumpUntil(tester, find.text('Show content'));
    expect(find.text('Launch'), findsNothing);
    expect(find.byType(ArticleContent), findsNothing);
    await tester.tap(find.text('Show content'));
    await pumpUntil(tester, find.text('Launch details', findRichText: true));
    expect(find.text('Launch'), findsOneWidget);
    await database
        .update(database.articles)
        .write(
          const ArticlesCompanion(
            sourceEventId: Value('replacement'),
            summary: Value('Replacement text'),
          ),
        );
    await pumpUntil(tester, find.text('Show content'));
    expect(find.byType(ArticleContent), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'open show notes follow refreshed text and the current feed URL',
    (tester) async {
      await _seedEpisode(database, description: 'Original');
      await openEpisode(tester);
      await pumpUntil(tester, find.text('Original', findRichText: true));
      await database
          .update(database.episodes)
          .write(
            const EpisodesCompanion(
              description: Value('<a href="notes">Updated</a>'),
            ),
          );
      await pumpUntil(tester, find.text('Updated', findRichText: true));
      Finder notesLink(String url) => find.byWidgetPredicate(
        (widget) => widget is ArticleContent && widget.html.contains(url),
      );
      expect(notesLink('https://publisher.test/notes'), findsOneWidget);

      await database
          .update(database.feeds)
          .write(const FeedsCompanion(feedUrl: Value('https://new.test/feed')));
      await pumpUntil(tester, notesLink('https://new.test/notes'));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  test(
    'preview discovery deduplicates requests and stores publisher artwork',
    () async {
      final article = await _seed(database);
      adapter.body =
          '<head><meta property="og:image" content="/cover.jpg"></head>';
      final container = ProviderContainer.test(
        overrides: [articleRepositoryProvider.overrideWithValue(repository)],
      );
      final preview = articlePreviewImageProvider((
        id: article.id,
        url: article.canonicalUrl,
        credentialRef: null,
      ));
      final keepAlive = container.listen(preview, (_, _) {});
      final images = await Future.wait([
        container.read(preview.future),
        container.read(preview.future),
      ]);
      keepAlive.close();
      expect(images, everyElement('https://publisher.test/cover.jpg'));
      expect(adapter.requests, hasLength(1));
      expect((await database.articleById(article.id))?.imageUrl, images.first);
    },
  );

  test(
    'HTML safety preserves article structure without publisher code or styling',
    () {
      final result = sanitizeArticleHtml('''
      <p>inter<strong>operable</strong> text <a href="javascript:bad()">unsafe link</a></p>
      <table style="background-image:url(https://tracker.test/pixel)"><tr><th>Item</th><td colspan="2">Value</td><td colspan="999999999" rowspan="-1">Malformed spans</td></tr></table>
      <a href="https://publisher.test/article#note">See note</a>
      <a href="https://other.test/article#note">External</a><p id="note">Note</p>
      <ol start="10"><li>Outer<ul><li>Inner</li></ul></li></ol>
      <picture><source srcset="/small.jpg 1x, /large.jpg 2x"><img src="data:image/gif;base64,a" alt="Artwork"></picture>
      <picture><source type="image/avif" srcset="/cover.avif"><source type="image/webp" srcset="/cover.webp"><img src="/cover.jpg" alt="Cover"></picture>
      <picture><source type="image/avif" srcset="/only.avif"><img src="/only.jpg" alt="Only"></picture>
      <img srcset="/small.jpg 1x, /w_800,c_fill/photo.jpg 2x" alt="Photo">
      <img srcset="data:image/gif;base64,R0lGODlh 1x" src="/fallback.jpg">
      <img src="file:///private/key"><script>secret()</script><iframe>Tracking</iframe>
    ''', 'https://publisher.test/article');
      expect(result.html, contains('inter<strong>operable</strong>'));
      expect(
        result.html,
        contains('<table><tbody><tr><th>Item</th><td colspan="2">Value</td>'),
      );
      expect(result.html, contains('<ol start="10"><li>Outer<ul><li>Inner'));
      expect(result.html, contains('href="#note"'));
      expect(result.html, contains('href="https://other.test/article#note"'));
      expect(result.html, contains('https://publisher.test/large.jpg'));
      expect(result.html, contains('https://publisher.test/fallback.jpg'));
      expect(result.html, contains('https://publisher.test/cover.webp'));
      expect(result.html, contains('https://publisher.test/only.jpg'));
      expect(result.html, isNot(contains('.avif')));
      expect(
        result.html,
        contains('https://publisher.test/w_800,c_fill/photo.jpg'),
      );
      expect(result.html, contains('<td>Malformed spans</td>'));
      for (final unsafe in [
        'javascript:',
        'file:',
        'data:',
        '<script',
        '<iframe',
        'tracker.test',
        'secret()',
      ]) {
        expect(result.html, isNot(contains(unsafe)));
      }
    },
  );

  testWidgets('reader content stays scrollable and lazy at large text sizes', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: TrickleTheme.dark,
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(390, 844),
            textScaler: TextScaler.linear(2),
          ),
          child: Scaffold(
            body: SelectionArea(
              child: CustomScrollView(
                slivers: [
                  ArticleContent(
                    html:
                        '<article><div><h1>Page title</h1><p>Introduction</p>'
                        '<table><tr><th>Item</th><th>Value</th></tr><tr><td>Signal</td><td>42</td></tr></table>'
                        '<ol start="100"><li>Outer<ul><li>Inner</li></ul></li></ol>'
                        '${List.generate(100, (i) => '<p>Paragraph $i</p>').join()}</div></article>',
                    sliver: true,
                    leadingTitleToOmit: 'Page title',
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Page title', findRichText: true), findsNothing);
    expect(find.text('Introduction', findRichText: true), findsOneWidget);
    expect(find.text('Paragraph 99', findRichText: true), findsNothing);
    await tester.scrollUntilVisible(
      find.text('Paragraph 99', findRichText: true),
      500,
      scrollable: find.byType(Scrollable).first,
      maxScrolls: 100,
    );
    expect(find.text('Paragraph 99', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'reader images handle invalid dimensions and keep credentials on their host',
    (tester) async {
      final enabled = StreamController<bool>();
      addTearDown(enabled.close);
      final requests = <({String url, Map<String, String> headers})>[];
      final opened = _recordExternalLinks(tester);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            remoteImagesProvider.overrideWith((_) => enabled.stream),
            safeImageFileProvider.overrideWith((_, request) async {
              requests.add(request);
              return null;
            }),
          ],
          child: MaterialApp(
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(390, 844),
                textScaler: TextScaler.linear(3.2),
              ),
              child: Scaffold(
                body: SingleChildScrollView(
                  child: ArticleContent(
                    html:
                        '<a href="https://publisher.test/full"><img src="https://publisher.test/cover.jpg" width="320" height="180"></a>'
                        '<table><tr><td><img src="https://cdn.test/cover.jpg" width="-1" height="NaN"></td></tr></table><img src="file:///private/key">'
                        '<img src="https://cdn.test/avatar.jpg" width="64" height="64">',
                    privateSecret: PrivateFeedSecret(
                      url: Uri.parse('https://publisher.test/feed'),
                      headers: const {'Authorization': 'Bearer private'},
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      enabled.add(false);
      await tester.pumpAndSettle();
      expect(requests, isEmpty);
      enabled.add(true);
      await tester.pumpAndSettle();
      expect(requests, hasLength(3));
      for (final request in requests) {
        expect(
          request.headers,
          Uri.parse(request.url).host == 'publisher.test'
              ? {'Authorization': 'Bearer private'}
              : isEmpty,
        );
      }
      expect(find.text('Image unavailable'), findsWidgets);
      expect(
        find.descendant(
          of: find.byKey(
            const ValueKey('article-image:https://cdn.test/avatar.jpg'),
          ),
          matching: find.byIcon(Icons.broken_image_outlined),
        ),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(
          const ValueKey('article-image:https://publisher.test/cover.jpg'),
        ),
      );
      await tester.pumpAndSettle();
      expect(opened, ['https://publisher.test/full']);
      enabled.add(false);
      await tester.pumpAndSettle();
      expect(find.text('Image unavailable'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    're-opening a YouTube article expands its active mini-player without restarting',
    (tester) async {
      final audioPlatform = AudioServicePlatform.instance;
      AudioServicePlatform.instance = _UnavailableAudioService();
      addTearDown(() => AudioServicePlatform.instance = audioPlatform);
      final article = await _seed(
        database,
        canonicalUrl: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
      );
      final audio = TrickleAudioHandler(
        database: database,
        settings: SettingsRepository(database),
        sourceResolver: PlaybackSourceResolver(database, secrets, network),
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          articleRepositoryProvider.overrideWithValue(repository),
          privateFeedStoreProvider.overrideWithValue(secrets),
          feedRepositoryProvider.overrideWithValue(
            FeedRepository(
              database: database,
              network: network,
              privateFeeds: secrets,
              articleCache: repository.cache,
            ),
          ),
          audioHandlerProvider.overrideWithValue(audio),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
      );
      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: TrickleTheme.dark,
              home: Builder(
                builder: (context) => Scaffold(
                  body: FilledButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => ArticlePage(articleId: article.id),
                      ),
                    ),
                    child: const Text('Open video item'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open video item'));
        await tester.pumpAndSettle();
        await pumpUntilCondition(
          tester,
          () => container.read(videoSessionProvider) != null,
        );
        final first = container.read(videoSessionProvider)!;
        expect(first.articleId, article.id);
        expect(first.presentation, VideoPresentation.expanded);
        expect(first.attachmentId, isNull);

        container.read(videoSessionProvider.notifier).minimize();
        await tester.pump();
        expect(
          container.read(videoSessionProvider)?.presentation,
          VideoPresentation.minimized,
        );

        await tester.tap(find.byType(BackButton));
        await tester.pumpAndSettle();
        expect(find.byType(ArticlePage), findsNothing);

        await tester.tap(find.text('Open video item'));
        await tester.pumpAndSettle();
        await pumpUntilCondition(
          tester,
          () =>
              container.read(videoSessionProvider)?.presentation ==
              VideoPresentation.expanded,
        );

        final reopened = container.read(videoSessionProvider)!;
        expect(reopened.intentRevision, first.intentRevision);
        expect(reopened.playbackUri, first.playbackUri);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        final disposal = audio.disposeHandler();
        await tester.pump(const Duration(milliseconds: 1));
        await disposal;
      }
    },
  );
}

final class _UnavailableAudioService extends NoOpAudioService {
  @override
  Future<void> configure(ConfigureRequest request) async {
    throw StateError('No native audio in this test');
  }
}

List<String> _recordExternalLinks(WidgetTester tester) {
  final opened = <String>[];
  const channel = MethodChannel('plugins.flutter.io/url_launcher');
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
    call,
  ) async {
    if (call.method == 'launch') {
      opened.add(call.arguments['url'] as String);
    }
    return true;
  });
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      null,
    ),
  );
  return opened;
}

Future<void> _seedEpisode(
  AppDatabase database, {
  String? episodeUrl,
  String? description,
}) async {
  final now = DateTime.utc(2026, 10, 7);
  await database
      .into(database.feeds)
      .insert(
        FeedsCompanion.insert(
          id: 'podcast',
          title: 'Neon Dispatch',
          feedUrl: 'https://publisher.test/podcast.xml',
          siteUrl: const Value('https://publisher.test'),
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
          title: 'Episode 1',
          enclosureUrl: 'https://publisher.test/ep1.mp3',
          webpageUrl: Value(episodeUrl),
          description: Value(description),
          discoveredAt: now,
        ),
      );
}

Future<Article> _seed(
  AppDatabase database, {
  String? summary,
  String? canonicalUrl = 'https://publisher.test/launch',
}) async {
  final now = DateTime.utc(2026, 10, 7);
  await database
      .into(database.feeds)
      .insert(
        FeedsCompanion.insert(
          id: 'feed',
          title: 'Signal',
          feedUrl: 'https://publisher.test/feed',
          kind: Value(FeedKind.reader.index),
          createdAt: now,
          updatedAt: now,
        ),
      );
  await database
      .into(database.articles)
      .insert(
        ArticlesCompanion.insert(
          id: 'article',
          feedId: 'feed',
          title: 'Launch',
          summary: Value(summary),
          canonicalUrl: Value(canonicalUrl),
          discoveredAt: now,
        ),
      );
  return (await database.articleById('article'))!;
}

final class _MemoryFiles implements ArticleFiles {
  final data = <String, String>{};

  @override
  Future<String?> read(String key) async => data[key];

  @override
  Future<void> write(String key, Uint8List bytes) async {
    data[key] = utf8.decode(bytes);
  }

  @override
  Future<void> remove(String key) async => data.remove(key);

  @override
  Future<Set<String>> reconcile(Set<String> validKeys) async {
    data.removeWhere((entry, _) => !validKeys.contains(entry));
    return data.keys.toSet();
  }
}

final class _FakeWebPlatform extends WebViewPlatform {
  late _FakeWebController controller;
  int created = 0;

  @override
  PlatformWebViewController createPlatformWebViewController(
    PlatformWebViewControllerCreationParams params,
  ) {
    created++;
    return controller = _FakeWebController(params);
  }

  @override
  PlatformNavigationDelegate createPlatformNavigationDelegate(
    PlatformNavigationDelegateCreationParams params,
  ) => _FakeNavigationDelegate(params);

  @override
  PlatformWebViewWidget createPlatformWebViewWidget(
    PlatformWebViewWidgetCreationParams params,
  ) => _FakeWebWidget(params);
}

final class _FakeWebController extends PlatformWebViewController {
  _FakeWebController(super.params) : super.implementation();

  final _results = <Completer<Object>>[];
  late _FakeNavigationDelegate _navigation;
  final requests = <LoadRequestParams>[];
  Iterable<Uri> get loadedUris => requests.map((r) => r.uri);
  final scripts = <String>[];

  bool canBack = false;
  bool canForward = false;

  @override
  Future<void> setJavaScriptMode(JavaScriptMode mode) async {}

  @override
  Future<void> setPlatformNavigationDelegate(
    PlatformNavigationDelegate delegate,
  ) async {
    _navigation = delegate as _FakeNavigationDelegate;
  }

  @override
  Future<void> loadRequest(LoadRequestParams params) async {
    requests.add(params);
    navigateTo(params.uri.toString());
  }

  void navigateTo(String url) {
    _navigation.started?.call(url);
    _navigation.finished?.call(url);
  }

  @override
  Future<bool> canGoBack() async => canBack;

  @override
  Future<bool> canGoForward() async => canForward;

  @override
  Future<void> goBack() async {}

  @override
  Future<void> goForward() async {}

  @override
  Future<Object> runJavaScriptReturningResult(String javaScript) {
    scripts.add(javaScript);
    final result = Completer<Object>();
    _results.add(result);
    return result.future;
  }

  void emitReader({
    required bool ok,
    String url = '',
    String title = '',
    String byline = '',
    String siteName = '',
    String content = '',
    bool android = false,
  }) {
    final message = jsonEncode({
      'url': url,
      'title': title,
      'byline': byline,
      'siteName': siteName,
      'content': content,
    });
    _results
        .removeAt(0)
        .complete(ok ? (android ? jsonEncode(message) : message) : false);
  }

  void emitError({
    required int errorCode,
    required String description,
    WebResourceErrorType? errorType,
  }) {
    _navigation.error?.call(
      WebResourceError(
        errorCode: errorCode,
        description: description,
        errorType: errorType,
        isForMainFrame: true,
      ),
    );
  }
}

final class _FakeNavigationDelegate extends PlatformNavigationDelegate {
  _FakeNavigationDelegate(super.params) : super.implementation();

  PageEventCallback? started;
  PageEventCallback? finished;
  late NavigationRequestCallback request;
  UrlChangeCallback? urlChanged;
  WebResourceErrorCallback? error;
  HttpResponseErrorCallback? httpError;

  @override
  Future<void> setOnHttpError(HttpResponseErrorCallback callback) async {
    httpError = callback;
  }

  @override
  Future<void> setOnUrlChange(UrlChangeCallback callback) async {
    urlChanged = callback;
  }

  @override
  Future<void> setOnPageStarted(PageEventCallback callback) async {
    started = callback;
  }

  @override
  Future<void> setOnPageFinished(PageEventCallback callback) async {
    finished = callback;
  }

  @override
  Future<void> setOnProgress(ProgressCallback callback) async {}

  @override
  Future<void> setOnWebResourceError(WebResourceErrorCallback callback) async {
    error = callback;
  }

  @override
  Future<void> setOnNavigationRequest(
    NavigationRequestCallback callback,
  ) async {
    request = callback;
  }
}

final class _FakeWebWidget extends PlatformWebViewWidget {
  _FakeWebWidget(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

final class _DelayedReadWrite extends QueryInterceptor {
  final release = Completer<void>();
  bool enabled = false;
  bool started = false;

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (enabled && !started && statement.contains('"read_at"')) {
      started = true;
      await release.future;
    }
    return super.runUpdate(executor, statement, args);
  }
}

final class _PageAdapter implements HttpClientAdapter {
  String body = '';
  String contentType = 'text/html';
  int status = 200;
  String? redirect;
  Future<String>? pending;
  final twoStarted = Completer<void>();
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (requests.length == 2) twoStarted.complete();
    if (requests.length == 1 && redirect != null) {
      return ResponseBody.fromString(
        '',
        302,
        headers: {
          'location': [redirect!],
        },
      );
    }
    return ResponseBody.fromString(
      await pending ?? body,
      status,
      headers: {
        Headers.contentTypeHeader: [contentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
