import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart' hide ProgressCallback;
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:trickle/data/database/app_database.dart';
import 'package:trickle/data/network/safe_network_client.dart';
import 'package:trickle/data/repositories/article_cache.dart';
import 'package:trickle/data/repositories/article_repository.dart';
import 'package:trickle/data/repositories/feed_repository.dart';
import 'package:trickle/data/security/private_feed_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late Directory cacheRoot;
  late File dbFile;
  late AppDatabase db;
  late _PausePruneFeedLookup dbInterceptor;
  late PrivateFeedStore secrets;
  late _BarrierAdapter adapter;
  late SafeNetworkClient network;
  late _FailingArticleFiles files;
  late ArticleRepository articles;
  late FeedRepository feeds;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    tempRoot = Directory.systemTemp.createTempSync('trickle-cache-test-');
    cacheRoot = Directory(p.join(tempRoot.path, 'cache'))
      ..createSync(recursive: true);
    dbFile = File(p.join(tempRoot.path, 'trickle.sqlite'));
    dbInterceptor = _PausePruneFeedLookup();
    db = AppDatabase.forTesting(
      NativeDatabase(dbFile).interceptWith(dbInterceptor),
    );
    secrets = PrivateFeedStore(storage: const FlutterSecureStorage());
    adapter = _BarrierAdapter();
    network = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = adapter,
      addressValidator: (_) async {},
    );
    files = _FailingArticleFiles(cacheRoot);
    articles = ArticleRepository(db, network, secrets, files: files);
    feeds = FeedRepository(
      database: db,
      network: network,
      privateFeeds: secrets,
      articleCache: articles.cache,
    );
  });

  tearDown(() async {
    network.close();
    await db.close();
    if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
  });

  List<File> htmlFiles() {
    final dir = Directory(p.join(cacheRoot.path, 'article_cache'));
    if (!dir.existsSync()) return const [];
    return dir
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => file.path.endsWith('.html'))
        .toList(growable: false);
  }

  Future<int> savedCopyCount() async {
    final rows = await db
        .customSelect('SELECT COUNT(*) AS c FROM saved_article_copies')
        .get();
    return rows.single.read<int>('c');
  }

  Future<ArticleSource> currentSource(String articleId) async {
    final article = (await db.articleById(articleId))!;
    final feed = (await db.feedById(article.feedId))!;
    return articleSource(article, feed);
  }

  Future<Feed> subscribePrivate(
    String token, {
    String feedUrl = 'https://publisher.test/feed',
    String articleUrl = 'https://publisher.test/story',
    String guid = 'story-1',
  }) async {
    adapter.onRequest = (_) async => _rssResponse(
      title: 'Private Dispatch',
      articleUrl: articleUrl,
      guid: guid,
    );
    return feeds.subscribe(feedUrl, bearerToken: token);
  }

  test('account switch, unsubscribe, and 403 physically remove cached files without affecting unrelated accounts', () async {
    final feedA = await subscribePrivate(
      'token-a',
      feedUrl: 'https://a.test/feed',
      articleUrl: 'https://a.test/story',
    );
    final feedB = await subscribePrivate(
      'token-b',
      feedUrl: 'https://b.test/feed',
      articleUrl: 'https://b.test/story',
    );
    adapter.onRequest = (_) async => _rssResponse(
      title: 'Public Feed',
      articleUrl: 'https://c.test/story',
      guid: 'c-1',
    );
    final feedC = await feeds.subscribe('https://c.test/feed');

    final rows = await db.select(db.articles).get();
    final artA = rows.firstWhere((a) => a.feedId == feedA.id);
    final artB = rows.firstWhere((a) => a.feedId == feedB.id);
    final artC = rows.firstWhere((a) => a.feedId == feedC.id);

    await articles.setSaved(artA.id, saved: true);
    await articles.setSaved(artB.id, saved: true);
    await articles.setSaved(artC.id, saved: true);

    final srcA1 = await currentSource(artA.id);
    final srcB = await currentSource(artB.id);
    final srcC = await currentSource(artC.id);
    final secA1 = (await secrets.read(srcA1.credentialRef!))!;

    adapter.onRequest = (_) async =>
        _htmlResponse('<article>Account A1 secret</article>');
    expect((await articles.signedInArticle(srcA1, secA1))?.offline, isFalse);
    await articles.cache.store(srcB, '<p>Account B body</p>');
    await articles.cache.store(srcC, '<p>Public body</p>');

    expect(await articles.cache.read(srcA1), contains('Account A1 secret'));
    expect(await savedCopyCount(), 3);
    expect(htmlFiles(), hasLength(3));

    // Switch Account A1 -> A2: A1's physical file and SQLite copy are removed; B & C stay.
    adapter.onRequest = (_) async => _rssResponse(
      title: 'Private Dispatch',
      articleUrl: 'https://a.test/story',
      guid: 'story-1',
    );
    await feeds.updatePrivateAccess(
      feedA.id,
      'https://a.test/feed',
      bearerToken: 'token-a2',
    );
    final srcA2 = await currentSource(artA.id);
    expect(await articles.cache.read(srcA1), isNull);
    expect(await articles.cache.read(srcA2), isNull);
    expect(await savedCopyCount(), 2);
    expect(htmlFiles(), hasLength(2));
    expect(
      htmlFiles().any((f) => f.readAsStringSync().contains('Account A1')),
      isFalse,
    );

    // Fetch under A2, then hit 403 -> A2's physical file and SQLite copy are removed.
    final secA2 = (await secrets.read(srcA2.credentialRef!))!;
    adapter.onRequest = (_) async =>
        _htmlResponse('<article>Account A2 secret</article>');
    expect((await articles.signedInArticle(srcA2, secA2))?.offline, isFalse);
    expect(await articles.cache.read(srcA2), contains('Account A2 secret'));
    expect(htmlFiles(), hasLength(3));

    adapter.onRequest = (_) async => _htmlResponse('Unavailable', status: 503);
    expect((await articles.signedInArticle(srcA2, secA2))?.offline, isTrue);

    adapter.onRequest = (_) async => _htmlResponse('Forbidden', status: 403);
    expect(await articles.signedInArticle(srcA2, secA2), isNull);
    expect(await articles.cache.read(srcA2), isNull);
    expect(await savedCopyCount(), 2);
    expect(htmlFiles(), hasLength(2));

    adapter.onRequest = (_) async => _htmlResponse('Unavailable', status: 503);
    expect(await articles.signedInArticle(srcA2, secA2), isNull);

    // Cache again under A2, unsave, and deleteFeed -> physical file is removed; B & C remain intact.
    adapter.onRequest = (_) async =>
        _htmlResponse('<article>Account A2 temp</article>');
    await articles.setSaved(artA.id, saved: false);
    expect((await articles.signedInArticle(srcA2, secA2))?.offline, isFalse);
    expect(await articles.cache.read(srcA2), contains('Account A2 temp'));
    expect(htmlFiles(), hasLength(3));

    await feeds.deleteFeed(feedA.id);
    expect(await db.feedById(feedA.id), isNull);
    expect(htmlFiles(), hasLength(2));
    expect(await savedCopyCount(), 2);
    expect(await articles.cache.read(srcB), '<p>Account B body</p>');
    expect(await articles.cache.read(srcC), '<p>Public body</p>');
  });

  test('late article responses are discarded after an access change, denial or deletion', () async {
    final feed = await subscribePrivate('token-a');
    final article = (await db.select(db.articles).get()).single;
    await articles.setSaved(article.id, saved: true);
    final srcA = await currentSource(article.id);
    final secA = (await secrets.read(srcA.credentialRef!))!;

    // Switch accounts before the first response arrives.
    final reqAStarted = Completer<void>();
    final releaseReqA = Completer<ResponseBody>();
    adapter.onRequest = (opts) {
      if (opts.uri.path == '/story' &&
          opts.headers['Authorization'] == 'Bearer token-a') {
        reqAStarted.complete();
        return releaseReqA.future;
      }
      return Future.value(
        _rssResponse(
          title: 'Private Dispatch',
          articleUrl: 'https://publisher.test/story',
          guid: 'story-1',
        ),
      );
    };

    final inflightA = articles.signedInArticle(srcA, secA);
    await reqAStarted.future;

    await feeds.updatePrivateAccess(
      feed.id,
      'https://publisher.test/feed',
      bearerToken: 'token-b',
    );

    releaseReqA.complete(_htmlResponse('<article>Stale A</article>'));
    expect(await inflightA, isNull);
    final srcB = await currentSource(article.id);
    expect(await articles.cache.read(srcB), isNull);
    expect(await savedCopyCount(), 0);
    expect(htmlFiles(), isEmpty);

    // A newer denial also invalidates a request under the same sign-in.
    final secB = (await secrets.read(srcB.credentialRef!))!;
    await articles.cache.store(srcB, '<p>Initial B</p>');
    expect(await savedCopyCount(), 1);
    expect(htmlFiles(), hasLength(1));

    final slowBStarted = Completer<void>();
    final releaseSlowB = Completer<ResponseBody>();
    var calls = 0;
    adapter.onRequest = (_) {
      calls++;
      if (calls == 1) {
        slowBStarted.complete();
        return releaseSlowB.future;
      }
      return Future.value(_htmlResponse('Forbidden', status: 403));
    };

    final slowB = articles.signedInArticle(srcB, secB);
    await slowBStarted.future;
    expect(await articles.signedInArticle(srcB, secB), isNull);
    expect(await savedCopyCount(), 0);
    expect(htmlFiles(), isEmpty);

    releaseSlowB.complete(_htmlResponse('<article>Revoked B</article>'));
    expect(await slowB, isNull);
    expect(await articles.cache.read(srcB), isNull);
    expect(await savedCopyCount(), 0);
    expect(htmlFiles(), isEmpty);

    // Remove the item while loading.
    final delStarted = Completer<void>();
    final releaseDel = Completer<ResponseBody>();
    adapter.onRequest = (_) {
      delStarted.complete();
      return releaseDel.future;
    };
    final inflightDel = articles.signedInArticle(srcB, secB);
    await delStarted.future;
    await articles.setSaved(article.id, saved: false);
    await feeds.deleteFeed(feed.id);

    releaseDel.complete(_htmlResponse('<article>Post delete</article>'));
    expect(await inflightDel, isNull);
    expect(await articles.cache.read(srcB), isNull);
    expect(htmlFiles(), isEmpty);
  });

  test(
    'a denial does not cancel an unrelated saved article in flight',
    () async {
      final a = await subscribePrivate('token-a');
      final b = await subscribePrivate(
        'token-b',
        feedUrl: 'https://b.test/feed',
        articleUrl: 'https://b.test/story',
      );
      final rows = await db.select(db.articles).get();
      final srcA = articleSource(
        rows.firstWhere((row) => row.feedId == a.id),
        a,
      );
      final srcB = articleSource(
        rows.firstWhere((row) => row.feedId == b.id),
        b,
      );
      await articles.setSaved(srcB.id, saved: true);
      final started = Completer<void>();
      final response = Completer<ResponseBody>();
      adapter.onRequest = (_) {
        started.complete();
        return response.future;
      };
      final loading = articles.signedInArticle(
        srcB,
        (await secrets.read(b.credentialRef!))!,
      );
      await started.future;
      await articles.cache.forget(srcA);
      response.complete(
        _htmlResponse('<article>B remains available</article>'),
      );
      expect((await loading)?.html, contains('B remains available'));
      expect(await articles.cache.read(srcB), contains('B remains available'));
    },
  );

  test(
    'returning to an earlier account or URL cannot revive an old copy',
    () async {
      final feed = await subscribePrivate('token-a');
      final article = (await db.select(db.articles).get()).single;
      final srcA1 = await currentSource(article.id);
      await articles.cache.store(srcA1, '<p>Session A1</p>');
      expect(htmlFiles(), hasLength(1));

      adapter.onRequest = (_) async => _rssResponse(
        title: 'Private Dispatch',
        articleUrl: 'https://publisher.test/story',
        guid: 'story-1',
      );
      await feeds.updatePrivateAccess(
        feed.id,
        'https://publisher.test/feed',
        bearerToken: 'token-b',
      );
      final srcB = await currentSource(article.id);
      expect(htmlFiles(), isEmpty);
      await articles.cache.store(srcB, '<p>Session B</p>');
      expect(htmlFiles(), hasLength(1));

      await feeds.updatePrivateAccess(
        feed.id,
        'https://publisher.test/feed',
        bearerToken: 'token-a',
      );
      final srcA2 = await currentSource(article.id);
      expect({
        srcA1.credentialRef,
        srcB.credentialRef,
        srcA2.credentialRef,
      }, hasLength(3));
      expect(await articles.cache.read(srcA2), isNull);
      expect(htmlFiles(), isEmpty);

      // A refresh can change the link without changing the article ID.
      await articles.cache.store(srcA2, '<p>Original URL1 body</p>');
      expect(htmlFiles(), hasLength(1));

      adapter.onRequest = (_) async => _rssResponse(
        title: 'Private Dispatch',
        articleUrl: 'https://publisher.test/story-v2',
        guid: 'story-1',
      );
      await feeds.refreshFeed((await db.feedById(feed.id))!);
      expect(htmlFiles(), isEmpty);

      adapter.onRequest = (_) async => _rssResponse(
        title: 'Private Dispatch',
        articleUrl: 'https://publisher.test/story',
        guid: 'story-1',
      );
      await feeds.refreshFeed((await db.feedById(feed.id))!);
      expect(await articles.cache.read(srcA2), isNull);
    },
  );

  test('identical article URLs and GUIDs across two private accounts stay isolated in SQLite and on disk', () async {
    final feedA = await subscribePrivate(
      'token-alice',
      feedUrl: 'https://shared.test/rss',
      articleUrl: 'https://shared.test/post/42',
      guid: 'guid-42',
    );
    final feedB = await subscribePrivate(
      'token-bob',
      feedUrl: 'https://shared.test/rss',
      articleUrl: 'https://shared.test/post/42',
      guid: 'guid-42',
    );
    final rows = await db.select(db.articles).get();
    final artA = rows.firstWhere((a) => a.feedId == feedA.id);
    final artB = rows.firstWhere((a) => a.feedId == feedB.id);
    await articles.setSaved(artA.id, saved: true);
    await articles.setSaved(artB.id, saved: true);

    final srcA = await currentSource(artA.id);
    final srcB = await currentSource(artB.id);
    await articles.cache.store(srcA, '<p>Alice exclusive</p>');
    await articles.cache.store(srcB, '<p>Bob exclusive</p>');
    expect(htmlFiles(), hasLength(2));

    await articles.cache.forget(srcA);
    expect(await articles.cache.read(srcA), isNull);
    expect(await articles.cache.read(srcB), '<p>Bob exclusive</p>');
    expect(await savedCopyCount(), 1);
    expect(htmlFiles(), hasLength(1));
  });

  test('public-to-offline-private feed rejects store() without inserting dead saved copies or temp files', () async {
    adapter.onRequest = (_) async => _rssResponse(
      title: 'Public Feed',
      articleUrl: 'https://pub.test/story',
      guid: 'pub-1',
    );
    final feed = await feeds.subscribe('https://pub.test/rss');
    final article = (await db.select(db.articles).get()).single;
    await articles.setSaved(article.id, saved: true);
    final publicSource = await currentSource(article.id);

    await (db.update(db.feeds)..where((r) => r.id.equals(feed.id))).write(
      const FeedsCompanion(isPrivate: Value(true), credentialRef: Value(null)),
    );

    await articles.cache.store(publicSource, '<p>Should not persist</p>');
    expect(await savedCopyCount(), 0);
    expect(htmlFiles(), isEmpty);
    expect(await articles.cache.read(publicSource), isNull);
  });

  test('upgrading from v16 keeps saved copies and drops untracked files', () async {
    await subscribePrivate('upgrade');
    final article = (await db.select(db.articles).get()).single;
    final source = await currentSource(article.id);
    await articles.setSaved(source.id, saved: true);
    await articles.cache.store(source, '<p>Saved before upgrade</p>');

    // v16 persisted saved copies but had no record of revoked temporary files.
    await db.customStatement('DROP TRIGGER invalidate_article_file');
    await db.customStatement('DROP TRIGGER invalidate_feed_files');
    await db.customStatement('DROP TABLE article_cache_files');
    await db.customStatement(
      'ALTER TABLE articles DROP COLUMN source_created_at',
    );
    await db.customStatement('PRAGMA user_version = 16');
    await db.close();
    db = AppDatabase.forTesting(NativeDatabase(dbFile));
    articles = ArticleRepository(db, network, secrets, files: files);
    await articles.cache.reconcile();
    expect(htmlFiles(), isEmpty);
    expect(await articles.cache.read(source), '<p>Saved before upgrade</p>');
    await articles.setSaved(source.id, saved: false);
    await articles.cache.store(source, '<p>New temporary copy</p>');
    expect(await articles.cache.read(source), '<p>New temporary copy</p>');
  });

  test('cleanup failure blocks fallback reads immediately and recovers via retry and reconcile', () async {
    await subscribePrivate('token-fail');
    final article = (await db.select(db.articles).get()).single;
    await articles.setSaved(article.id, saved: true);
    final src = await currentSource(article.id);
    await articles.cache.store(src, '<p>Secret body</p>');
    expect(htmlFiles(), hasLength(1));

    // Simulate transient FileSystemException during forget():
    files.failRemove = true;
    await articles.cache.forget(src);
    expect(await savedCopyCount(), 0);
    // Even though file removal failed, read() refuses to serve the revoked file:
    expect(await articles.cache.read(src), isNull);
    expect(htmlFiles(), hasLength(1));

    // A failed unlink must not restore the revoked page on the next launch.
    await db.close();
    db = AppDatabase.forTesting(NativeDatabase(dbFile));
    articles = ArticleRepository(db, network, secrets, files: files);
    expect(await articles.cache.read(src), isNull);
    await articles.setSaved(src.id, saved: true);
    expect(await savedCopyCount(), 0);

    // Simulate an old cache directory and an interrupted write.
    final orphanScope = Directory(
      p.join(cacheRoot.path, 'article_cache', 'dead-scope'),
    )..createSync(recursive: true);
    File(p.join(orphanScope.path, 'orphan.html')).writeAsStringSync('stale');
    final tmpArtifact = File('${htmlFiles().first.path}.tmp')
      ..writeAsStringSync('partial');

    files.failRemove = false;
    await articles.cache.reconcile();
    expect(htmlFiles(), isEmpty);
    expect(orphanScope.existsSync(), isFalse);
    expect(tmpArtifact.existsSync(), isFalse);
  });

  test('startup prunes only unsaved items and removes the feed after the last save is gone', () async {
    final feed = await subscribePrivate('token-restart');
    adapter.onRequest = (_) async => ResponseBody.fromString(
      '''
        <rss version="2.0"><channel><title>Private Dispatch</title>
          <item><guid>saved-1</guid><title>Saved</title><link>https://publisher.test/saved</link></item>
          <item><guid>temp-1</guid><title>Temp</title><link>https://publisher.test/temp</link></item>
        </channel></rss>''',
      200,
      headers: {
        Headers.contentTypeHeader: ['application/rss+xml'],
      },
    );
    await feeds.refreshFeed(feed);

    final rows = await db.select(db.articles).get();
    final other = rows.firstWhere((a) => a.guid == 'story-1');
    final savedArt = rows.firstWhere((a) => a.guid == 'saved-1');
    final tempArt = rows.firstWhere((a) => a.guid == 'temp-1');
    final savedSrc = await currentSource(savedArt.id);
    final tempSrc = await currentSource(tempArt.id);

    await articles.cache.store(savedSrc, '<p>Durable saved body</p>');
    await articles.cache.store(tempSrc, '<p>Ephemeral body</p>');
    await articles.setSaved(savedArt.id, saved: true);
    await articles.setSaved(other.id, saved: true);
    expect(htmlFiles(), hasLength(2));

    // Unsubscribe keeps saved item & prunes unsaved item's physical temp file immediately:
    await feeds.deleteFeed(feed.id);
    expect((await db.feedById(feed.id))?.subscribed, isFalse);
    expect(await db.articleById(tempArt.id), isNull);
    expect(htmlFiles(), hasLength(1));

    final otherSrc = await currentSource(other.id);
    await articles.cache.store(otherSrc, '<p>Second article</p>');
    await articles.setSaved(other.id, saved: false);
    await feeds.pruneUnsubscribedFeeds();
    expect(await db.articleById(other.id), isNull);
    expect(await secrets.read(savedSrc.credentialRef!), isNotNull);
    expect(await articles.cache.read(savedSrc), '<p>Durable saved body</p>');
    expect(htmlFiles(), hasLength(1));

    // Saved articles survive temporary file eviction and restart.
    for (final file in htmlFiles()) {
      file.deleteSync();
    }
    await db.close();
    db = AppDatabase.forTesting(NativeDatabase(dbFile));
    articles = ArticleRepository(db, network, secrets, files: files);
    feeds = FeedRepository(
      database: db,
      network: network,
      privateFeeds: secrets,
      articleCache: articles.cache,
    );

    expect(await articles.cache.read(savedSrc), '<p>Durable saved body</p>');
    expect(await articles.cache.read(tempSrc), isNull);

    // Re-cache temp file on retained item, then unsave it:
    await articles.cache.store(savedSrc, '<p>Durable saved body</p>');
    expect(htmlFiles(), hasLength(1));
    await articles.setSaved(savedArt.id, saved: false);
    expect(await savedCopyCount(), 0);

    // Removing the last item releases the feed credential and temporary file.
    await (db.update(db.feeds)..where((r) => r.id.equals(feed.id))).write(
      const FeedsCompanion(preferencesUpdatedMs: Value(1000000)),
    );
    await feeds.pruneUnsubscribedFeeds();
    expect(await db.feedById(feed.id), isNull);
    expect(await db.articleById(savedArt.id), isNull);
    expect(await secrets.read(savedSrc.credentialRef!), isNull);
    expect(htmlFiles(), isEmpty);
    final link = await (db.select(
      db.subscriptionLinks,
    )..where((r) => r.sourceKey.equals(feed.subscriptionKey))).getSingle();
    expect(link.removedMs, 1000000);
  });

  test('concurrent deleteFeed runs unconditionally after an in-flight pruneUnsubscribedFeeds', () async {
    final feed = await subscribePrivate('token-race');
    final article = (await db.select(db.articles).get()).single;
    await articles.setSaved(article.id, saved: true);
    await feeds.deleteFeed(feed.id);
    await articles.setSaved(article.id, saved: false);

    dbInterceptor.arm();
    final prune = feeds.pruneUnsubscribedFeeds();
    await dbInterceptor.started.future;

    // User deletes while conditional prune is in flight; prune then sees subscribed=true.
    final userDelete = feeds.deleteFeed(feed.id);
    dbInterceptor.release.complete();

    await Future.wait([prune, userDelete]);
    expect(await db.feedById(feed.id), isNull);
    expect(await secrets.read(feed.credentialRef!), isNull);
  });
}

ResponseBody _htmlResponse(String body, {int status = 200}) =>
    ResponseBody.fromString(
      body,
      status,
      headers: {
        Headers.contentTypeHeader: ['text/html; charset=utf-8'],
      },
    );

ResponseBody _rssResponse({
  required String title,
  required String articleUrl,
  required String guid,
}) => ResponseBody.fromString(
  '''
  <rss version="2.0">
    <channel>
      <title>$title</title>
      <link>https://publisher.test/</link>
      <item>
        <guid>$guid</guid>
        <title>Story</title>
        <link>$articleUrl</link>
        <description>Summary</description>
      </item>
    </channel>
  </rss>
  ''',
  200,
  headers: {
    Headers.contentTypeHeader: ['application/rss+xml'],
  },
);

final class _BarrierAdapter implements HttpClientAdapter {
  Future<ResponseBody> Function(RequestOptions options)? onRequest;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) => onRequest!(options);

  @override
  void close({bool force = false}) {}
}

final class _FailingArticleFiles extends ArticleFiles {
  _FailingArticleFiles(Directory root)
    : super(cacheDirectory: () async => root);

  bool failRemove = false;

  @override
  Future<void> remove(String key) async {
    if (failRemove) throw const FileSystemException('Simulated failure');
    await super.remove(key);
  }
}

final class _PausePruneFeedLookup extends QueryInterceptor {
  bool _armed = false;
  final started = Completer<void>();
  final release = Completer<void>();

  void arm() => _armed = true;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (_armed && statement.contains('FROM "feeds" WHERE "id" = ?')) {
      _armed = false;
      started.complete();
      await release.future;
      await executor.runUpdate(
        'UPDATE "feeds" SET "subscribed" = 1 WHERE "id" = ?',
        args,
      );
    }
    return super.runSelect(executor, statement, args);
  }
}
