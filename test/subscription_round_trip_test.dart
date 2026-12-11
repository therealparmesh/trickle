import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:trickle/core/constants.dart';
import 'package:trickle/core/feed_identity.dart';
import 'package:trickle/data/database/app_database.dart';
import 'package:trickle/data/network/safe_network_client.dart';
import 'package:trickle/data/repositories/feed_repository.dart';
import 'package:trickle/data/security/private_feed_store.dart';
import 'package:trickle/services/backup_service.dart';
import 'package:trickle/services/library_repair.dart';
import 'package:trickle/services/opml_service.dart';

import 'support/secondary_device_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase local, other;
  late SafeNetworkClient network;
  late PrivateFeedStore store;
  late Directory directory;
  FeedRepository feeds(AppDatabase db) =>
      FeedRepository(database: db, network: network, privateFeeds: store);
  BackupService backup(AppDatabase db) =>
      BackupService(db, privateFeeds: store);
  Future<void> transfer(AppDatabase source, AppDatabase target) async {
    final file = File('${directory.path}/copy.zip');
    await backup(source).exportToFile(file);
    await backup(target).importFile(file);
  }

  Future<void> refresh(AppDatabase db) async {
    expect(
      await feeds(db).refreshFeed(await db.select(db.feeds).getSingle()),
      isTrue,
    );
  }

  const podcast = 'https://example.test/feed';
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp('trickle-restore-');
    local = AppDatabase.forTesting(NativeDatabase.memory());
    other = SecondaryDeviceDatabase.inMemory();
    network = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = _Publisher(),
      addressValidator: (_) async {},
    );
    store = PrivateFeedStore(storage: const FlutterSecureStorage());
  });
  tearDown(() async {
    network.close();
    await local.close();
    await other.close();
    await directory.delete(recursive: true);
  });

  Future<void> movePodcast(Feed feed, String address, {AppDatabase? device}) =>
      feeds(device ?? local).updateFeedSettings(
        feed.id,
        addressChange: (from: feed.feedUrl, to: address, forcePrivate: false),
        autoDownload: false,
        autoDownloadLimit: 3,
        notifications: false,
        introSkipMs: 0,
        outroSkipMs: 0,
        autoQueue: false,
        category: null,
      );

  test('independent subscriptions stay merged after an address edit', () async {
    final source = await feeds(local).subscribe(podcast);
    final target = await feeds(other).subscribe(podcast);
    await transfer(local, other);
    final episode = await other.select(other.episodes).getSingle();
    await feeds(other).starEpisode(episode.id, starred: true);
    const moved = 'https://example.test/moved';
    await movePodcast(source, moved);
    await transfer(local, other);
    final show = await other.select(other.feeds).getSingle();
    expect(show.id, target.id);
    expect(show.feedUrl, moved);
    final restored = await other.select(other.episodes).getSingle();
    expect(restored.id, episode.id);
    expect(restored.starred, isTrue);
    await movePodcast(show, podcast, device: other);
    await transfer(other, local);
    final returned = await local.select(local.feeds).getSingle();
    expect(returned.id, source.id);
    expect(returned.feedUrl, podcast);
    expect((await local.select(local.episodes).getSingle()).starred, isTrue);
  });

  test(
    'unsubscribe removes finished episodes and survives older backups',
    () async {
      final feed = await feeds(local).subscribe(podcast);
      final episode = await local.select(local.episodes).getSingle();
      await local
          .update(local.episodes)
          .write(const EpisodesCompanion(played: Value(true)));
      await local
          .into(local.playbackProgresses)
          .insert(
            PlaybackProgressesCompanion.insert(
              episodeId: episode.id,
              positionMs: const Value(120000),
              completed: const Value(true),
              updatedAt: DateTime.now(),
            ),
          );
      await transfer(local, other);
      await feeds(local).deleteFeed(feed.id);
      expect(await local.search('Item'), isEmpty);
      await transfer(other, local);
      expect(await local.select(local.feeds).get(), isEmpty);
      expect(await local.select(local.episodes).get(), isEmpty);

      // An older backup with a saved item can recover it without resubscribing.
      await feeds(other).starEpisode(episode.id, starred: true);
      await transfer(other, local);
      expect((await local.select(local.feeds).getSingle()).subscribed, isFalse);
      expect((await local.select(local.episodes).getSingle()).starred, isTrue);
      expect((await feeds(local).subscribe(podcast)).subscribed, isTrue);
    },
  );

  test(
    'a public to private move survives both directions of a ZIP merge',
    () async {
      final feed = await feeds(local).subscribe(podcast);
      await transfer(local, other);
      await movePodcast(feed, '$podcast?token=personal');
      await transfer(other, local);
      final protected = await local.select(local.feeds).getSingle();
      expect(protected.isPrivate, isTrue);
      await transfer(local, other);
      final restored = await other.select(other.feeds).getSingle();
      expect(restored.id, feed.id);
      expect(restored.isPrivate, isTrue);
      expect(
        (await store.read(restored.credentialRef!))
            ?.url
            .queryParameters['token'],
        'personal',
      );
      final episode = await other.select(other.episodes).getSingle();
      expect(episode.enclosureUrl, 'private-media://${episode.id}');
      expect(episode.webpageUrl, isNull);
    },
  );

  test(
    'a private destination already on the device stays a single account',
    () async {
      final feed = await feeds(local).subscribe(podcast);
      await transfer(local, other);
      const address = '$podcast?token=personal';
      final account = await feeds(other).subscribe(address);
      await movePodcast(feed, address);
      await transfer(local, other);
      await transfer(local, other);
      final rows = await other.select(other.feeds).get();
      expect(rows.where((row) => row.isPrivate).single.id, account.id);
      expect(rows.where((row) => !row.isPrivate).single.feedUrl, podcast);
    },
  );

  test('a later refresh of an old URL cannot undo an address edit', () async {
    final feed = await feeds(local).subscribe(podcast);
    await transfer(local, other);
    const moved = 'https://example.test/moved';
    await movePodcast(feed, moved);
    await refresh(other);
    await refresh(other);
    await transfer(other, local);
    expect((await local.feedById(feed.id))?.feedUrl, moved);
    final publisher = _Publisher();
    final sync = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = publisher,
      addressValidator: (_) async {},
    );
    addTearDown(sync.close);
    final started = Completer<void>();
    final resume = Completer<void>();
    publisher.onRequest = () {
      started.complete();
      return resume.future;
    };
    final stale = FeedRepository(
      database: other,
      network: sync,
      privateFeeds: store,
    ).refreshFeed((await other.feedById(feed.id))!);
    await started.future;
    await transfer(local, other);
    expect((await other.feedById(feed.id))?.feedUrl, moved);
    resume.complete();
    await stale;
    expect((await other.feedById(feed.id))?.feedUrl, moved);
  });

  test('overlapping refreshes announce only committed items from enabled subscriptions', () async {
    final repository = feeds(local);
    final show = await repository.subscribe(podcast);
    final reader = await repository.subscribe('https://example.test/reader');
    await repository.subscribe('https://example.test/muted');
    await (local.update(local.feeds)
          ..where((row) => row.id.isIn([show.id, reader.id])))
        .write(const FeedsCompanion(notifications: Value(true)));
    await local.delete(local.episodes).go();
    await local.delete(local.articles).go();
    final runs = await Future.wait([
      repository.refreshAll(),
      repository.refreshAll(),
    ]);
    expect(runs.fold<int>(0, (count, run) => count + run.newEpisodes), 1);
    expect(runs.fold<int>(0, (count, run) => count + run.newArticles), 1);
    final again = await repository.refreshAll();
    expect(again.newEpisodes, 0);
    expect(again.newArticles, 0);
    expect(await local.select(local.episodes).get(), hasLength(2));
  });

  test('private ZIP upgrades a previously public feed and protects its whole library', () async {
    const link = 'https://example.test/opaque/path/feed';
    await feeds(local).subscribe(link, forcePrivate: true);
    final before = await feeds(other).subscribe(link);
    final old = await other.select(other.episodes).getSingle();
    await other
        .into(other.episodes)
        .insert(
          old.copyWith(
            id: 'archived',
            guid: const Value('earlier'),
            starred: true,
            enclosureUrl: 'https://example.test/old.mp3',
          ),
        );
    await transfer(local, other);
    final restored = await other.select(other.feeds).getSingle();
    expect(restored.id, before.id);
    expect(restored.isPrivate, isTrue);
    expect(restored.feedUrl, startsWith('private://'));
    expect((await store.read(restored.credentialRef!))?.url.toString(), link);
    expect((await store.readMediaUrl('archived'))?.path, '/old.mp3');
    final rows = await other.select(other.episodes).get();
    expect(rows, hasLength(2));
    for (final row in rows) {
      expect(row.webpageUrl, isNull);
      expect(row.enclosureUrl, 'private-media://${row.id}');
    }
    await feeds(other).refreshFeed(before);
    await transfer(local, other);
    expect(
      (await other.select(other.feeds).getSingle()).credentialRef,
      restored.credentialRef,
    );
    expect(
      (await other.select(other.episodes).get())
          .singleWhere((e) => e.id == 'archived')
          .starred,
      isTrue,
    );
  });

  test('a private archive repairs a missing local media URL without recreating a merged item', () async {
    await feeds(local).subscribe('$podcast?token=secret');
    final item = await local.select(local.episodes).getSingle();
    final file = File('${directory.path}/connected.zip');
    await backup(local).exportToFile(file);
    await local
        .update(local.episodes)
        .write(
          EpisodesCompanion(
            id: const Value('retained'),
            refreshId: Value(item.id),
            enclosureUrl: const Value('private-media://retained'),
            starred: const Value(true),
          ),
        );
    await store.deleteMediaUrl(item.id);
    await backup(local).importFile(file);
    final repaired = await local.select(local.episodes).getSingle();
    expect(repaired.id, 'retained');
    expect(repaired.starred, isTrue);
    expect((await store.readMediaUrl('retained'))?.path, '/a.mp3');
  });

  test(
    'legacy items survive a publisher changing timestamp precision',
    () async {
      final podcastFeed = await feeds(local).subscribe(podcast);
      final reader = await feeds(local)
          .subscribe('https://example.test/reader');
      final original = DateTime.utc(
        2026,
        1,
        2,
        3,
        4,
        5,
        777,
      ).millisecondsSinceEpoch;
      final oldEpisode = stableContentId(
        podcastFeed.id,
        'https://example.test/a.mp3|$original',
      );
      final oldArticle = stableContentId(
        reader.id,
        'https://example.test/story|$original',
      );
      await local
          .update(local.episodes)
          .write(
            EpisodesCompanion(
              id: Value(oldEpisode),
              starred: const Value(true),
            ),
          );
      await local
          .update(local.articles)
          .write(
            ArticlesCompanion(
              id: Value(oldArticle),
              starred: const Value(true),
            ),
          );
      await mergeLegacyDuplicates(local, store);
      for (final f in [podcastFeed, reader]) {
        expect(await feeds(local).refreshFeed(f), isTrue);
      }
      expect((await local.select(local.episodes).getSingle()).id, oldEpisode);
      expect((await local.select(local.articles).getSingle()).id, oldArticle);
    },
  );

  test(
    'private OPML path remains secure on a fresh or previously public device',
    () async {
      const link = 'https://example.test/opaque/path/feed';
      await feeds(local).subscribe(link, forcePrivate: true);
      final doc = await buildOpmlExportDocument(
        local,
        privateFeeds: store,
        scope: OpmlScope.allSubscriptions,
      );
      final service = OpmlService(
        other,
        feeds(other),
        store,
        pickFile: () async => XFile.fromData(
          Uint8List.fromList(utf8.encode(doc.xml)),
          name: 'feeds.opml',
        ),
      );
      for (final existing in [false, true]) {
        if (existing) await feeds(other).subscribe(link);
        expect((await service.pickAndImport())?.failed, 0);
        final feed = await other.select(other.feeds).getSingle();
        expect(feed.isPrivate, isTrue);
        expect(feed.feedUrl, startsWith('private://'));
        expect((await store.read(feed.credentialRef!))?.url.toString(), link);
        expect(
          (await other.select(other.episodes).getSingle()).enclosureUrl,
          startsWith('private-media://'),
        );
        await feeds(other).deleteFeed(feed.id);
      }
    },
  );

  test(
    'an older backup after token rotation retains the current private account',
    () async {
      final feed = await feeds(local).subscribe('$podcast?token=old');
      final file = File('${directory.path}/before.zip');
      await backup(local).exportToFile(file);
      await feeds(local).updatePrivateAccess(feed.id, '$podcast?token=new');
      await backup(local).importFile(file);
      final current = await local.select(local.feeds).getSingle();
      expect(
        (await store.read(current.credentialRef!))
            ?.url
            .queryParameters['token'],
        'new',
      );
      expect(await local.select(local.episodes).get(), hasLength(1));
      await feeds(local).subscribe('$podcast?token=other');
      await backup(local).importFile(file);
      expect(await local.select(local.feeds).get(), hasLength(2));
    },
  );

  test(
    'refresh on another device cannot undo settings or a retained unsubscribe',
    () async {
      final feed = await feeds(local).subscribe(podcast);
      await local
          .update(local.episodes)
          .write(const EpisodesCompanion(starred: Value(true)));
      await transfer(local, other);
      await feeds(local).updateFeedSettings(
        feed.id,
        autoDownload: false,
        autoDownloadLimit: 1,
        notifications: true,
        introSkipMs: 10000,
        outroSkipMs: 0,
        autoQueue: true,
        category: null,
      );
      // A revision advances by at least one stored second per refresh.
      await refresh(other);
      await refresh(other);
      await transfer(other, local);
      final changed = await local.select(local.feeds).getSingle();
      expect(changed.introSkipMs, 10000);
      expect(changed.notifications, isTrue);
      expect(changed.autoQueue, isTrue);
      await transfer(local, other);
      expect(
        (await other.select(other.feeds).getSingle()).notifications,
        isTrue,
      );
      await feeds(local).deleteFeed(feed.id);
      await refresh(other);
      await refresh(other);
      await transfer(other, local);
      expect((await local.select(local.feeds).getSingle()).subscribed, isFalse);
      expect((await local.select(local.episodes).getSingle()).starred, isTrue);
    },
  );

  test(
    'fractional dates retain reading and listening state across restore',
    () async {
      await feeds(local).subscribe(podcast);
      await feeds(local).subscribe('https://example.test/reader');
      await local
          .update(local.episodes)
          .write(const EpisodesCompanion(starred: Value(true)));
      await local
          .update(local.articles)
          .write(ArticlesCompanion(readAt: Value(DateTime.now())));
      await transfer(local, other);
      for (final feed in await other.select(other.feeds).get()) {
        expect(await feeds(other).refreshFeed(feed), isTrue);
      }
      expect((await other.select(other.episodes).getSingle()).starred, isTrue);
      expect(
        (await other.select(other.articles).getSingle()).readAt,
        isNotNull,
      );
    },
  );

  test('repairs split episodes once and keeps the downloaded ID through refresh and restore', () async {
    final feed = await feeds(local).subscribe(podcast);
    final current = await local.select(local.episodes).getSingle();
    final stamp = DateTime.utc(2026, 1, 2, 3, 4, 5, 123);
    final old = stableContentId(
      feed.id,
      'https://example.test/a.mp3|${stamp.millisecondsSinceEpoch}',
    );
    await local
        .into(local.episodes)
        .insert(current.copyWith(id: old, played: true));
    await feeds(local).starEpisode(current.id, starred: true);
    await local.indexEpisodeTranscript(old);
    await local
        .into(local.mediaDownloads)
        .insert(
          MediaDownloadsCompanion.insert(
            episodeId: old,
            taskId: 'transfer',
            keep: const Value(true),
            updatedAt: stamp,
          ),
        );
    await local
        .into(local.playbackProgresses)
        .insert(
          PlaybackProgressesCompanion.insert(
            episodeId: old,
            completed: const Value(true),
            updatedAt: stamp,
          ),
        );
    final latest = stamp.add(const Duration(minutes: 5));
    await local
        .into(local.playbackProgresses)
        .insert(
          PlaybackProgressesCompanion.insert(
            episodeId: current.id,
            positionMs: const Value(12000),
            updatedAt: latest,
          ),
        );
    await local.replaceQueue([current.id], clearPending: true);
    await local
        .into(local.pendingQueueAdds)
        .insert(PendingQueueAdd(episodeId: old, sortKey: 100, addedAt: stamp));
    for (final id in [current.id, old]) {
      await local
          .into(local.bookmarks)
          .insert(
            Bookmark(
              id: id,
              episodeId: id,
              positionMs: 11,
              createdAt: stamp,
              note: 'shared',
            ),
          );
    }
    await local
        .into(local.bookmarks)
        .insert(
          Bookmark(
            id: 'note',
            episodeId: current.id,
            positionMs: 11,
            createdAt: stamp,
            note: 'different',
          ),
        );
    await local
        .into(local.chapters)
        .insert(
          Chapter(
            id: 'intro',
            episodeId: current.id,
            startMs: 0,
            title: 'intro',
          ),
        );
    const url = 'https://example.test/track';
    await local
        .into(local.transcripts)
        .insert(
          Transcript(
            id: stableContentId(current.id, url),
            episodeId: current.id,
            url: url,
            content: 'cached',
          ),
        );
    final file = File('${directory.path}/split.zip');
    await backup(local).exportToFile(file);
    await mergeLegacyDuplicates(local, store);
    await mergeLegacyDuplicates(local, store);
    final track = await local.select(local.transcripts).getSingle();
    expect(track.episodeId, old);
    expect(track.content, 'cached');
    expect(track.id, stableContentId(old, url));
    expect((await local.select(local.chapters).getSingle()).episodeId, old);
    expect((await local.search('Item')).map((r) => r.entityId), [old]);
    for (var i = 0; i < 2; i++) {
      final result = await backup(local).importFile(file);
      expect(result.episodes, 1);
      await refresh(local);
      final saved = await local.select(local.episodes).getSingle();
      expect(saved.id, old);
      expect(saved.refreshId, current.id);
      expect(saved.starred, isTrue);
      expect(saved.played, isFalse);
      expect(
        (await local.select(local.queueEntries).getSingle()).episodeId,
        old,
      );
      expect(await local.select(local.pendingQueueAdds).get(), isEmpty);
      expect(
        (await local.select(local.playbackProgresses).getSingle()).positionMs,
        12000,
      );
      expect(
        (await local.select(local.mediaDownloads).getSingle()).taskId,
        'transfer',
      );
      expect(
        (await local.select(local.bookmarks).get()).map((b) => b.note),
        unorderedEquals(['shared', 'different']),
      );
      expect(
        await local.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
    }
  });

  test(
    'keeps one usable offline file and the keep preference across copies',
    () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
      messenger.setMockMethodCallHandler(
        pathProvider,
        (_) async => directory.path,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));
      await feeds(local).subscribe(podcast);
      final current = await local.select(local.episodes).getSingle();
      await Directory('${directory.path}/media').create();
      final ids = [current.id, 'second', 'broken'];
      for (final (i, id) in ids.indexed) {
        if (i > 0) {
          await local.into(local.episodes).insert(current.copyWith(id: id));
        }
        final path = 'media/$id-task$i.mp3';
        await File('${directory.path}/$path')
            .writeAsString(i == 2 ? '<html>error</html>' : 'audio $i');
        await local
            .into(local.mediaDownloads)
            .insert(
              MediaDownloadsCompanion.insert(
                episodeId: id,
                taskId: 'task$i',
                filePath: Value(path),
                keep: Value(i == 0),
                status: Value(DownloadState.complete.index),
                updatedAt: DateTime.utc(2026, 1, i + 1),
              ),
            );
      }
      await mergeLegacyDuplicates(local, store);
      final download = await local.select(local.mediaDownloads).getSingle();
      expect(download.episodeId, 'second');
      expect(download.keep, isTrue);
      expect(
        await File('${directory.path}/${download.filePath}').readAsString(),
        'audio 1',
      );
      expect(await Directory('${directory.path}/media').list().length, 1);
      await refresh(local);
      expect((await local.select(local.episodes).getSingle()).id, 'second');
    },
  );

  test('an archive containing split articles keeps read and saved state on a fresh device', () async {
    await feeds(local).subscribe('https://example.test/reader');
    final item = await local.select(local.articles).getSingle();
    final time = DateTime.utc(2026, 1, 1);
    await local
        .into(local.articles)
        .insert(
          item.copyWith(
            id: 'split',
            starred: true,
            readAt: Value(time),
            readerHtml: const Value('Offline text'),
            readerFetchedAt: Value(time),
          ),
        );
    await transfer(local, other);
    await mergeLegacyDuplicates(local, store);
    for (final db in [local, other]) {
      await refresh(db);
      final merged = await db.select(db.articles).getSingle();
      expect(merged.readAt?.toUtc(), time);
      expect(merged.starred, isTrue);
      expect(merged.readerHtml, 'Offline text');
      expect((await db.search('Offline')).single.entityId, merged.id);
    }
    await feeds(local).markArticleRead(item.id, read: false);
    await transfer(other, local);
    expect((await local.select(local.articles).getSingle()).readAt, isNull);
  });

  test(
    'a private backup without a media URL respects the merged download alias',
    () async {
      await feeds(local).subscribe('$podcast?token=secret');
      final current = await local.select(local.episodes).getSingle();
      await store.deleteMediaUrl(current.id);
      final file = File('${directory.path}/offline.zip');
      await backup(local).exportToFile(file);
      final link = Uri.parse('https://example.test/a.mp3');
      await store.saveMediaUrl(current.id, link);
      await store.saveMediaUrl('old', link);
      await local
          .into(local.episodes)
          .insert(
            current.copyWith(id: 'old', enclosureUrl: 'private-media://old'),
          );
      await local
          .into(local.mediaDownloads)
          .insert(
            MediaDownloadsCompanion.insert(
              episodeId: 'old',
              taskId: 'local',
              updatedAt: DateTime.utc(2026, 1, 2),
            ),
          );
      await mergeLegacyDuplicates(local, store);
      await backup(local).importFile(file);
      await refresh(local);
      expect((await local.select(local.episodes).getSingle()).id, 'old');
      expect(await store.readMediaUrl('old'), link);
    },
  );

  test('matches private media only after secure access and keeps separate items and accounts', () async {
    await feeds(local).subscribe('$podcast?token=first');
    final original = await local.select(local.episodes).getSingle();
    for (final id in ['split', 'distinct', 'guid']) {
      await local
          .into(local.episodes)
          .insert(
            original.copyWith(
              id: id,
              starred: id == 'split',
              enclosureUrl: 'private-media://$id',
              guid: Value(id == 'guid' ? 'unique' : null),
            ),
          );
    }
    await store.saveMediaUrl(
      'distinct',
      Uri.parse('https://example.test/a.mp3?episode=another'),
    );
    await store.saveMediaUrl('guid', Uri.parse('https://example.test/a.mp3'));
    await feeds(local).subscribe('$podcast?token=second');
    await mergeLegacyDuplicates(local, store);
    expect(await local.select(local.episodes).get(), hasLength(5));
    await store.saveMediaUrl(
      'split',
      Uri.parse('https://example.test/a.mp3?token=rotated'),
    );
    await mergeLegacyDuplicates(local, store);
    final rows = await local.select(local.episodes).get();
    expect(rows, hasLength(4));
    expect(rows.singleWhere((r) => r.starred).id, original.id);
    expect(await store.readMediaUrl('split'), isNull);
    expect(await store.readMediaUrl(original.id), isNotNull);
    expect(await store.readMediaUrl('distinct'), isNotNull);
  });

  test(
    'an interrupted repair leaves the original state and can retry',
    () async {
      await feeds(local).subscribe(podcast);
      final episode = await local.select(local.episodes).getSingle();
      await local
          .into(local.episodes)
          .insert(episode.copyWith(id: 'split', starred: true));
      await local.customStatement(
        "CREATE TRIGGER stop_merge BEFORE DELETE ON episodes BEGIN SELECT RAISE(ABORT, 'interrupted'); END",
      );
      await expectLater(mergeLegacyDuplicates(local, store), throwsA(anything));
      expect(await local.select(local.episodes).get(), hasLength(2));
      await local.customStatement('DROP TRIGGER stop_merge');
      await mergeLegacyDuplicates(local, store);
      expect((await local.select(local.episodes).getSingle()).starred, isTrue);
    },
  );

  test('a pre-upgrade millisecond ID stays attached to the original item', () async {
    final feed = await feeds(local).subscribe(podcast);
    final oldId = stableContentId(
      feed.id,
      'https://example.test/a.mp3|${DateTime.utc(2026, 1, 2, 3, 4, 5, 123).millisecondsSinceEpoch}',
    );
    await local
        .update(local.episodes)
        .write(EpisodesCompanion(id: Value(oldId), starred: const Value(true)));
    await refresh(local);
    await refresh(local);
    final saved = await local.select(local.episodes).getSingle();
    expect(saved.id, oldId);
    expect(saved.starred, isTrue);
  });
}

final class _Publisher implements HttpClientAdapter {
  Future<void> Function()? onRequest;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    await onRequest?.call();
    final reader = options.uri.path == '/reader';
    return ResponseBody.fromString('''
      <rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
        <title>Example</title><item><title>Item</title>
        <link>https://example.test/story</link>
        ${reader ? '<dc:date>2026-01-02T03:04:05.123Z</dc:date>' : '<pubDate>2026-01-02T03:04:05.123Z</pubDate><enclosure url="https://example.test/a.mp3" type="audio/mpeg" length="100"/>'}
        </item></channel></rss>
    ''', 200);
  }

  @override
  void close({bool force = false}) {}
}
