import 'dart:async';
import 'dart:convert';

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
import 'package:trickle/data/repositories/article_repository.dart';
import 'package:trickle/data/repositories/feed_repository.dart';
import 'package:trickle/data/security/private_feed_store.dart';
import 'package:trickle/presentation/pages/article_page.dart';
import 'package:trickle/presentation/pages/episode_page.dart';
import 'package:trickle/presentation/widgets/article_content.dart';
import 'package:trickle/presentation/widgets/content_tiles.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

void main() {
  late AppDatabase database;
  late PrivateFeedStore secrets;
  late _PageAdapter adapter;
  late SafeNetworkClient network;
  late ArticleRepository repository;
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
    repository = ArticleRepository(database, network, secrets);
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

      await _pumpUntilCondition(
        tester,
        () => web.controller.scripts.isNotEmpty,
      );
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
      await _pumpUntil(tester, find.text(bodyText, findRichText: true));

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
      await _pumpUntilCondition(tester, () => controller.scripts.isNotEmpty);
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

      await _pumpUntilCondition(
        tester,
        () => web.controller.scripts.isNotEmpty,
      );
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

  testWidgets(
    'private reader requests wait for credentials and keep them on the feed origin',
    (tester) async {
      final article = await _seed(database);
      final secret = PrivateFeedSecret(
        url: Uri.parse('https://publisher.test/feed'),
        headers: const {'Authorization': 'Bearer example'},
      );
      final id = await secrets.save(secret);
      await database
          .update(database.feeds)
          .write(
            FeedsCompanion(
              isPrivate: const Value(true),
              credentialRef: Value(id),
            ),
          );
      await openArticle(tester, article.id);
      await _pumpUntil(tester, find.byKey(const ValueKey('article-webview')));
      await _pumpUntilCondition(
        tester,
        () => web.controller.scripts.isNotEmpty,
      );
      final controller = web.controller;
      for (final host in ['publisher.test', 'other.test']) {
        controller.emitReader(
          ok: true,
          url: controller.loadedUris.last.toString(),
          content:
              '<p><a href="https://$host/next">Visit $host</a></p>'
              '<p>${'Readable article content. ' * 10}</p>',
        );
        final link = find.text('Visit $host', findRichText: true);
        await _pumpUntil(tester, link);
        await tester.tapAt(tester.getTopLeft(link) + const Offset(15, 12));
        await _pumpUntilCondition(tester, () => controller._results.isNotEmpty);
        expect(controller.loadedUris.last.host, host);
      }
      controller.emitReader(ok: false);
      await tester.pump();
      expect(controller.requests.map((r) => r.headers), [
        secret.headers,
        secret.headers,
        isEmpty,
      ]);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'article and episode headers share URLs only and disable sharing on private feeds',
    (tester) async {
      const articleUrl = 'https://publisher.test/story?token=example';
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
      repository = ArticleRepository(database, network, secrets);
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
        await _pumpUntil(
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
    await _pumpUntil(tester, find.text('Show content'));
    expect(find.text('Launch'), findsNothing);
    expect(find.byType(ArticleContent), findsNothing);
    await tester.tap(find.text('Show content'));
    await _pumpUntil(tester, find.text('Launch details', findRichText: true));
    expect(find.text('Launch'), findsOneWidget);
    await database
        .update(database.articles)
        .write(
          const ArticlesCompanion(
            sourceEventId: Value('replacement'),
            summary: Value('Replacement text'),
          ),
        );
    await _pumpUntil(tester, find.text('Show content'));
    expect(find.byType(ArticleContent), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'open show notes follow refreshed text and the current feed URL',
    (tester) async {
      await _seedEpisode(database, description: 'Original');
      await openEpisode(tester);
      await _pumpUntil(tester, find.text('Original', findRichText: true));
      await database
          .update(database.episodes)
          .write(
            const EpisodesCompanion(
              description: Value('<a href="notes">Updated</a>'),
            ),
          );
      await _pumpUntil(tester, find.text('Updated', findRichText: true));
      Finder notesLink(String url) => find.byWidgetPredicate(
        (widget) => widget is ArticleContent && widget.html.contains(url),
      );
      expect(notesLink('https://publisher.test/notes'), findsOneWidget);

      await database
          .update(database.feeds)
          .write(const FeedsCompanion(feedUrl: Value('https://new.test/feed')));
      await _pumpUntil(tester, notesLink('https://new.test/notes'));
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
      final images = await Future.wait([
        repository.previewImageById(article.id),
        repository.previewImageById(article.id),
      ]);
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

Future<void> _pumpUntil(WidgetTester tester, Finder finder) async {
  await _pumpUntilCondition(tester, () => finder.evaluate().isNotEmpty);
  expect(finder, findsOneWidget);
}

Future<void> _pumpUntilCondition(
  WidgetTester tester,
  FutureOr<bool> Function() condition,
) async {
  for (var attempt = 0; attempt < 40; attempt++) {
    if (await condition()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 10));
  }
  expect(await condition(), isTrue);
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

final class _FakeWebPlatform extends WebViewPlatform {
  late _FakeWebController controller;

  @override
  PlatformWebViewController createPlatformWebViewController(
    PlatformWebViewControllerCreationParams params,
  ) => controller = _FakeWebController(params);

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
  Future<void> setBackgroundColor(Color color) async {}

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
  UrlChangeCallback? urlChanged;
  WebResourceErrorCallback? error;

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
  ) async {}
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
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return ResponseBody.fromString(
      body,
      200,
      headers: const {
        Headers.contentTypeHeader: ['text/html'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
