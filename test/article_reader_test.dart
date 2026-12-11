import 'dart:async';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:trickle/app/app_providers.dart';
import 'package:trickle/app/theme.dart';
import 'package:trickle/core/constants.dart';
import 'package:trickle/core/content_filters.dart';
import 'package:trickle/data/database/app_database.dart';
import 'package:trickle/data/network/safe_network_client.dart';
import 'package:trickle/data/repositories/article_repository.dart';
import 'package:trickle/data/repositories/feed_repository.dart';
import 'package:trickle/data/security/private_feed_store.dart';
import 'package:trickle/presentation/pages/article_page.dart';
import 'package:trickle/presentation/widgets/article_content.dart';

void main() {
  late AppDatabase database;
  late PrivateFeedStore secrets;
  late _PageAdapter adapter;
  late SafeNetworkClient network;
  late ArticleRepository repository;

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
  });

  tearDown(() async {
    network.close();
    await database.close();
  });

  test(
    'HTML5 articles extract and cache without losing offline feed content',
    () async {
      final article = await _seed(
        database,
        content: '<p>${List.filled(80, 'Feed summary').join(' ')}</p>',
      );
      adapter.body =
          '<!doctype html><html><head><title>Launch</title><body>'
          '<nav>Navigation</nav><article><h1>Launch</h1>'
          '<p>A short, complete article, with useful details and a conclusion.'
          '<p>Read the <a href="/more">follow-up</a>.'
          '<p><img src="/cover.jpg" alt="Launch artwork">'
          '</article><script>unsafe()</script></body></html>';
      final result = await repository.load(article);
      expect(result.status, ReaderStatus.content);
      expect(result.text, contains('A short, complete article'));
      expect(result.html, contains('https://publisher.test/more'));
      expect(result.html, contains('https://publisher.test/cover.jpg'));
      expect(result.html, isNot(contains('unsafe()')));
      expect(result.text, isNot(contains('Feed summary')));

      final stored = (await database.articleById(article.id))!;
      expect(stored.contentHtml, article.contentHtml);
      expect(stored.readerFetchedAt, isNotNull);
      adapter.statusCode = 503;
      expect((await repository.load(stored)).html, result.html);
      expect(adapter.requests, hasLength(1));
      for (final status in [503, 202]) {
        adapter.statusCode = status;
        adapter.body = '';
        final fallback = await repository.load(stored, forceRefresh: true);
        expect(fallback.html, result.html);
        expect(fallback.status, ReaderStatus.unavailable);
        expect(
          (await database.articleById(article.id))?.readerHtml,
          result.html,
        );
      }
    },
  );

  test(
    'saving from a list keeps the article before its offline copy downloads',
    () async {
      await _seed(database, content: '<p>Feed summary</p>');
      final row =
          (await database
                  .watchFilteredArticles(
                    limit: 1,
                    sort: ContentSort.newest,
                    filter: ArticleFeedFilter.all,
                  )
                  .first)
              .single;
      final started = Completer<void>();
      final respond = Completer<void>();
      adapter.beforeResponse = () {
        started.complete();
        return respond.future;
      };
      adapter.body =
          '<article><p>The full text should be available offline, '
          'even when the article is saved from a list without the body.</p></article>';
      final saving = repository.setSaved(
        row.id,
        saved: true,
        cacheForOffline: true,
      );
      final offlineCopy = database
          .watchArticleById(row.id)
          .firstWhere((article) => article?.readerHtml != null);
      try {
        await started.future.timeout(const Duration(seconds: 3));
        await saving.timeout(const Duration(seconds: 3));
        expect((await database.articleById(row.id))?.starred, isTrue);
      } finally {
        respond.complete();
      }
      final saved = (await offlineCopy.timeout(const Duration(seconds: 3)))!;
      adapter.statusCode = 503;
      expect((await repository.load(saved)).text, contains('The full text'));
      expect(adapter.requests, hasLength(1));

      await repository.setSaved(row.id, saved: false);
      expect((await database.articleById(row.id))?.starred, isFalse);
      expect(adapter.requests, hasLength(1));
    },
  );

  test(
    'late article responses cannot replace a changed source or deleted item',
    () async {
      final article = await _seed(database);
      adapter.body =
          '<article><p>This is a readable article, with enough text '
          'to preserve the useful content, even though it is short.</p></article>';
      adapter.beforeResponse = () async {
        await (database.update(
          database.articles,
        )..where((a) => a.id.equals(article.id))).write(
          const ArticlesCompanion(
            canonicalUrl: Value('https://publisher.test/new'),
          ),
        );
      };
      await repository.load(article);
      expect((await database.articleById(article.id))?.readerHtml, isNull);
      adapter.beforeResponse = () async {
        await (database.delete(
          database.articles,
        )..where((a) => a.id.equals(article.id))).go();
      };
      await repository.load(article);
      expect(await database.articleById(article.id), isNull);
      expect(await database.search('readable'), isEmpty);
    },
  );

  test('private reader requests keep credentials on their own origin and recover from non-HTML pages', () async {
    final article = await _seed(
      database,
      content: '<p>Offline feed text</p><script>unsafe()</script>',
    );
    final credential = await secrets.save(
      PrivateFeedSecret(
        url: Uri.parse('https://publisher.test/feed'),
        headers: const {'Authorization': 'Bearer private'},
      ),
    );
    await (database.update(
      database.feeds,
    )..where((f) => f.id.equals('feed'))).write(
      FeedsCompanion(
        isPrivate: const Value(true),
        credentialRef: Value(credential),
      ),
    );
    adapter.contentType = 'application/json';
    adapter.body = '{}';
    final fallback = await repository.load(article);
    expect(fallback.text, 'Offline feed text');
    expect(fallback.status, ReaderStatus.notArticle);
    expect(adapter.requests.single.headers['Authorization'], 'Bearer private');
    await repository.load(
      article.copyWith(canonicalUrl: const Value('https://other.test/page')),
    );
    expect(adapter.requests.last.headers.containsKey('Authorization'), isFalse);
    final feedOnly = await repository.load(
      article.copyWith(canonicalUrl: const Value(null)),
    );
    expect(feedOnly.text, 'Offline feed text');
    expect(feedOnly.status, ReaderStatus.content);
    expect(adapter.requests, hasLength(2));
    expect((await database.articleById(article.id))?.readerHtml, isNull);
  });

  test(
    'browser-only pages keep the feed link without caching an article',
    () async {
      final article = await _seed(
        database,
        content: '<a href="https://discussion.test/item/123">Comments</a>',
      );
      adapter.body = '<html><body><div id="app"></div><script src="/app.js"></script></body></html>';
      final result = await repository.load(article);
      expect(result.status, ReaderStatus.notArticle);
      expect(result.text, 'Comments');
      expect(result.html, contains('https://discussion.test/item/123'));
      expect(
        adapter.requests.single.headers['Accept'],
        startsWith('text/html'),
      );
      expect((await database.articleById(article.id))?.readerFetchedAt, isNull);
    },
  );

  test('preview discovery still deduplicates requests and stores publisher artwork', () async {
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
  });

  testWidgets('private article sharing omits access-bearing links', (
    tester,
  ) async {
    const url = 'https://publisher.test/story?token=example';
    final article = (await _seed(database, canonicalUrl: url)).copyWith(
      readerHtml: const Value('<p>Cached copy</p>'),
      readerFetchedAt: Value(DateTime.now()),
    );
    await database
        .update(database.feeds)
        .write(const FeedsCompanion(isPrivate: Value(true)));
    const channel = MethodChannel('dev.fluttercommunity.plus/share');
    final messenger = tester.binding.defaultBinaryMessenger;
    final shares = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      shares.add((call.arguments as Map)['text'] as String);
      return 'ok';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          articleProvider.overrideWith((_, _) => Stream.value(article)),
          articleRepositoryProvider.overrideWithValue(repository),
          feedRepositoryProvider.overrideWithValue(
            FeedRepository(
              database: database,
              network: network,
              privateFeeds: secrets,
            ),
          ),
          readerTextScaleProvider.overrideWith((_) => Stream.value(100)),
        ],
        child: MaterialApp(home: ArticlePage(articleId: article.id)),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('Share article'));
    await tester.pump();
    expect(shares, ['Launch']);
    await database
        .update(database.feeds)
        .write(const FeedsCompanion(isPrivate: Value(false)));
    await tester.tap(find.byTooltip('Share article'));
    await tester.pump();
    expect(shares.last, 'Launch\n$url');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('reader never shows the previous source under a new title', (
    tester,
  ) async {
    final original = await _seed(
      database,
      content: '<p>Original feed text</p>',
    );
    final changes = StreamController<Article>();
    final response = Completer<void>();
    adapter.statusCode = 503;
    adapter.beforeResponse = () async {
      if (adapter.requests.length > 1) await response.future;
    };
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          articleProvider.overrideWith((_, _) => changes.stream),
          articleRepositoryProvider.overrideWithValue(repository),
          feedRepositoryProvider.overrideWithValue(
            FeedRepository(
              database: database,
              network: network,
              privateFeeds: secrets,
            ),
          ),
          readerTextScaleProvider.overrideWith((_) => Stream.value(100)),
        ],
        child: MaterialApp(home: ArticlePage(articleId: original.id)),
      ),
    );
    addTearDown(() async {
      if (!response.isCompleted) response.complete();
      await changes.close();
    });
    Future<void> pumpUntil(Finder finder) async {
      for (
        var attempt = 0;
        attempt < 40 && finder.evaluate().isEmpty;
        attempt++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(finder, findsOneWidget);
    }

    changes.add(original);
    final oldText = find.text('Original feed text', findRichText: true);
    await pumpUntil(oldText);
    final corrected = original.copyWith(
      title: 'Corrected title',
      canonicalUrl: const Value('https://publisher.test/corrected'),
      contentHtml: const Value('<p>Corrected feed text</p>'),
    );
    changes.add(corrected);
    await tester.pump();
    expect(oldText, findsNothing);

    response.complete();
    await pumpUntil(find.text('Corrected feed text', findRichText: true));
    final updated = corrected.copyWith(
      contentHtml: const Value('<p>Updated at the same address</p>'),
    );
    changes.add(updated);
    final updatedText = find.text(
      'Updated at the same address',
      findRichText: true,
    );
    await pumpUntil(updatedText);
    final requests = adapter.requests.length;
    changes.add(updated.copyWith(starred: true));
    await tester.pump();
    expect(adapter.requests, hasLength(requests));
    expect(updatedText, findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'saving stays responsive and marking unread survives closing the reader',
    (tester) async {
      final readWrite = _DelayedReadWrite();
      await database.close();
      database = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(readWrite),
      );
      final article = await _seed(
        database,
        canonicalUrl: null,
        content: '<p>Feed text</p>',
      );
      await database
          .update(database.articles)
          .write(ArticlesCompanion(readAt: Value(article.discoveredAt)));
      readWrite.enabled = true;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(database),
            articleRepositoryProvider.overrideWithValue(
              ArticleRepository(database, network, secrets),
            ),
            feedRepositoryProvider.overrideWithValue(
              FeedRepository(
                database: database,
                network: network,
                privateFeeds: secrets,
              ),
            ),
            readerTextScaleProvider.overrideWith((_) => Stream.value(100)),
          ],
          child: MaterialApp(home: ArticlePage(articleId: article.id)),
        ),
      );
      try {
        final save = find.widgetWithText(FilledButton, 'Save');
        for (
          var attempt = 0;
          attempt < 40 && save.evaluate().isEmpty;
          attempt++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(readWrite.started, isTrue);
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect((await database.articleById(article.id))?.starred, isTrue);
        await tester.tap(find.widgetWithText(FilledButton, 'Mark unread'));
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

  testWidgets('PDF links offer the original document, not a reader retry', (
    tester,
  ) async {
    const url = 'https://publisher.test/paper.pdf';
    final article = await _seed(
      database,
      canonicalUrl: url,
      content: '<a href="https://discussion.test/item/123">Comments</a>',
    );
    adapter.contentType = 'application/pdf';
    // The response type must be recognized before applying the HTML size limit.
    adapter.contentLength = AppConstants.articleLimitBytes + 1;
    final opened = <String>[];
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'launch') opened.add(call.arguments['url'] as String);
      return true;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(database),
          articleProvider.overrideWith((_, _) => Stream.value(article)),
          articleRepositoryProvider.overrideWithValue(repository),
          feedRepositoryProvider.overrideWithValue(
            FeedRepository(
              database: database,
              network: network,
              privateFeeds: secrets,
            ),
          ),
          readerTextScaleProvider.overrideWith((_) => Stream.value(100)),
          remoteImagesProvider.overrideWith((_) => Stream.value(false)),
        ],
        child: MaterialApp(home: ArticlePage(articleId: article.id)),
      ),
    );
    final openPdf = find.widgetWithText(TextButton, 'Open PDF');
    for (
      var attempt = 0;
      attempt < 40 && openPdf.evaluate().isEmpty;
      attempt++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(
      find.text('PDF document'),
      findsOneWidget,
      reason:
          '${adapter.requests.length} requests; ${tester.widgetList<Text>(find.byType(Text)).map((text) => text.data)}',
    );
    expect(find.text('Comments', findRichText: true), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    await tester.tap(openPdf);
    await tester.pumpAndSettle();
    expect(opened, [url]);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  test(
    'HTML safety preserves article structure without publisher code or styling',
    () {
      final result = sanitizeArticleHtml('''
      <p>inter<strong>operable</strong> text <a href="javascript:bad()">unsafe link</a></p>
      <table style="background-image:url(https://tracker.test/pixel)"><tr><th>Item</th><td colspan="2">Value</td><td colspan="999999999" rowspan="-1">Malformed spans</td></tr></table>
      <ol start="10"><li>Outer<ul><li>Inner</li></ul></li></ol>
      <picture><source srcset="/small.jpg 1x, /large.jpg 2x"><img src="data:image/gif;base64,a" alt="Artwork"></picture>
      <img src="file:///private/key"><script>secret()</script><iframe>Tracking</iframe>
    ''', 'https://publisher.test/article');
      expect(result.html, contains('inter<strong>operable</strong>'));
      expect(
        result.html,
        contains('<table><tbody><tr><th>Item</th><td colspan="2">Value</td>'),
      );
      expect(result.html, contains('<ol start="10"><li>Outer<ul><li>Inner'));
      expect(result.html, contains('https://publisher.test/large.jpg'));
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
                    scale: 1,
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
            home: Scaffold(
              body: SingleChildScrollView(
                child: ArticleContent(
                  html:
                      '<a href="https://publisher.test/full"><img src="https://publisher.test/cover.jpg" width="320" height="180"></a>'
                      '<table><tr><td><img src="https://cdn.test/cover.jpg" width="-1" height="NaN"></td></tr></table><img src="file:///private/key">',
                  scale: 1,
                  privateSecret: PrivateFeedSecret(
                    url: Uri.parse('https://publisher.test/feed'),
                    headers: const {'Authorization': 'Bearer private'},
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
      expect(requests, hasLength(2));
      expect(requests.first.headers['Authorization'], 'Bearer private');
      expect(requests.last.headers, isEmpty);
      expect(find.text('Image unavailable'), findsNWidgets(2));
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

Future<Article> _seed(
  AppDatabase database, {
  String? content,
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
          contentHtml: Value(content),
          canonicalUrl: Value(canonicalUrl),
          discoveredAt: now,
        ),
      );
  return (await database.articleById('article'))!;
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
  int statusCode = 200;
  int? contentLength;
  Future<void> Function()? beforeResponse;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    await beforeResponse?.call();
    return ResponseBody.fromString(
      body,
      statusCode,
      headers: {
        Headers.contentTypeHeader: [contentType],
        if (contentLength != null)
          Headers.contentLengthHeader: ['$contentLength'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
