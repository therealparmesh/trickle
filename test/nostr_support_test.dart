import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bip340/bip340.dart' as bip340;
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:trickle/core/constants.dart';
import 'package:trickle/core/errors.dart';
import 'package:trickle/core/nostr_identifier.dart';
import 'package:trickle/data/database/app_database.dart';
import 'package:trickle/data/network/safe_network_client.dart';
import 'package:trickle/data/nostr/nostr_event.dart';
import 'package:trickle/data/repositories/article_repository.dart';
import 'package:trickle/data/repositories/feed_repository.dart';
import 'package:trickle/data/repositories/nostr_repository.dart';
import 'package:trickle/data/security/private_feed_store.dart';
import 'package:trickle/services/backup_service.dart';

void main() {
  test(
    'audio attachments use the resolved URL and cannot reopen a removed post',
    () async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final network = SafeNetworkClient.forTesting(
        Dio(),
        addressValidator: (_) async {},
      );
      addTearDown(database.close);
      addTearDown(network.close);
      final repository = NostrRepository(database: database, network: network);
      final now = DateTime.utc(2026, 10, 3);
      await database
          .into(database.feeds)
          .insert(
            FeedsCompanion.insert(
              id: 'profile',
              title: 'Profile',
              feedUrl: 'nostr:profile',
              createdAt: now,
              updatedAt: now,
            ),
          );
      await database
          .into(database.articles)
          .insert(
            ArticlesCompanion.insert(
              id: 'post',
              feedId: 'profile',
              title: 'Audio post',
              discoveredAt: now,
            ),
          );
      final attachment = await database
          .into(database.articleAttachments)
          .insertReturning(
            ArticleAttachmentsCompanion.insert(
              id: 'audio',
              articleId: 'post',
              position: 0,
              url: 'https://primary.example/audio.mp3',
            ),
          );
      final resolved = attachment.copyWith(
        url: 'https://fallback.example/audio.mp3',
      );
      final cached = await repository.cacheAudioAttachment(
        articleId: 'post',
        attachment: resolved,
      );
      expect(cached.enclosureUrl, resolved.url);

      await (database.delete(
        database.articles,
      )..where((row) => row.id.equals('post'))).go();
      await expectLater(
        repository.cacheAudioAttachment(
          articleId: 'post',
          attachment: resolved,
        ),
        throwsA(isA<FeedParseException>()),
      );
    },
  );

  test('NIP-19 profile identifiers match the published interoperability vectors', () {
    const publicKey =
        '3bf0c63fcb93463407af97a5e5ee64fa883d107ef9e558472c4eb9aaaefa459d';
    const npub =
        'npub180cvv07tjdrrgpa0j7j7tmnyl2yr6yr7l8j4s3evf6u64th6gkwsyjh6w6';
    const nprofile =
        'nprofile1qqsrhuxx8l9ex335q7he0f09aej04zpazpl0ne2cgukyawd24mayt8gpp4mhxue69uhhytnc9e3k7mgpz4mhxue69uhkg6nzv9ejuumpv34kytnrdaksjlyr9p';

    expect(parseNostrProfile(npub).publicKey, publicKey);
    expect(encodeNpub(publicKey), npub);
    final profile = parseNostrProfile('nostr:$nprofile');
    expect(profile.publicKey, publicKey);
    expect(profile.relays.map((relay) => relay.toString()), [
      'wss://r.x.com',
      'wss://djbas.sadkb.com',
    ]);
  });

  test('verified profile refresh keeps root media posts and rejects replies and deletions', () {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    final deleted = _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: 100,
      kind: 1,
      tags: const [],
      content: 'Delete me',
    );
    final root = _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: 104,
      kind: 1222,
      tags: const [
        ['content-warning', 'Loud audio'],
        [
          'imeta',
          'url https://cdn.example/audio.opus',
          'm audio/opus',
          'duration 12.5',
          'image https://cdn.example/cover.webp',
        ],
      ],
      content: 'Voice update',
    );
    final reply = _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: 103,
      kind: 1,
      tags: [
        ['e', root['id'] as String, '', 'reply'],
      ],
      content: 'This is a reply',
    );
    final deletion = _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: 105,
      kind: 5,
      tags: [
        ['e', deleted['id'] as String],
      ],
      content: '',
    );
    final metadata = _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: 106,
      kind: 0,
      tags: const [],
      content: jsonEncode({
        'display_name': 'Signal Author',
        'about': 'Verified profile',
        'picture': 'https://cdn.example/avatar.png',
      }),
    );
    final relays = _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: 107,
      kind: 10002,
      tags: const [
        ['r', 'wss://relay.example', 'write'],
        ['r', 'wss://read-only.example', 'read'],
      ],
      content: '',
    );

    final parsed = _parse(publicKey, [
      deleted,
      root,
      reply,
      deletion,
      metadata,
      relays,
    ]);

    expect(parsed.profile?.name, 'Signal Author');
    expect(parsed.posts, hasLength(1));
    expect(parsed.posts.single.title, 'Voice update');
    expect(parsed.posts.single.contentWarning, 'Loud audio');
    expect(parsed.posts.single.mediaKind, ArticleMediaKind.audio);
    expect(parsed.posts.single.attachments.single.durationMs, 12500);
    expect(parsed.deletedEvents.keys, contains(deleted['id']));
    expect(parsed.advertisedRelays, ['wss://relay.example']);
  });

  test('address deletion does not erase a newer replacement', () {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    final address = '30023:$publicKey:daily';
    final oldPost = _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: 100,
      kind: 30023,
      tags: const [
        ['d', 'daily'],
        ['title', 'Old article'],
      ],
      content: 'Old',
    );
    final deletion = _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: 101,
      kind: 5,
      tags: [
        ['a', address],
      ],
      content: '',
    );
    final replacement = _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: 102,
      kind: 30023,
      tags: const [
        ['d', 'daily'],
        ['title', 'New article'],
      ],
      content: 'New',
    );

    final parsed = _parse(publicKey, [oldPost, deletion, replacement]);

    expect(parsed.posts.single.title, 'New article');
    expect(
      parsed.deletedAddresses[address],
      DateTime.fromMillisecondsSinceEpoch(101000, isUtc: true),
    );
  });

  test(
    'relay refresh remembers deletions without hiding newer edits',
    () async {
      const privateKey =
          '0000000000000000000000000000000000000000000000000000000000000003';
      final publicKey = bip340.getPublicKey(privateKey);
      Map<String, Object?> signed(
        int date,
        int kind,
        List<List<String>> tags,
        String body,
      ) => _signedEvent(
        privateKey: privateKey,
        publicKey: publicKey,
        createdAt: date,
        kind: kind,
        tags: tags,
        content: body,
      );
      final note = signed(100, 1, [], 'Deleted note');
      final article = signed(100, 30023, [
        ['d', 'daily'],
        ['title', 'Old edit'],
      ], 'Old body');
      final deletion = signed(101, 5, [
        ['e', note['id'] as String],
        ['a', '30023:$publicKey:daily'],
      ], '');
      final newEdit = signed(102, 30023, [
        ['d', 'daily'],
        ['title', 'New edit'],
      ], 'New body');
      var events = [note, article];
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final network = _testNetwork(() => _ScriptedRelaySocket(events: events));
      addTearDown(database.close);
      addTearDown(network.close);
      final repository = NostrRepository(database: database, network: network);
      final feed = await repository.subscribe(encodeNpub(publicKey));
      expect(await database.select(database.articles).get(), hasLength(2));

      events = [deletion];
      expect(await repository.refresh(feed), isTrue);
      expect(await database.select(database.articles).get(), isEmpty);

      // A different repository and a relay that does not return the deletion.
      final next = NostrRepository(database: database, network: network);
      events = [note, article];
      expect(await next.refresh(feed), isTrue);
      expect(await database.select(database.articles).get(), isEmpty);

      events = [newEdit];
      await database.customStatement('UPDATE feeds SET notifications = 1');
      final refresh = FeedRepository(
        database: database,
        network: network,
        privateFeeds: PrivateFeedStore(),
        nostr: next,
      );
      final result = await refresh.refreshAll();
      expect(result.failedFeeds, 0);
      expect(result.newArticles, 1);
      expect(result.newEpisodes, 0);
      expect((await refresh.refreshAll()).newArticles, 0);
      expect(
        (await database.select(database.articles).getSingle()).title,
        'New edit',
      );
    },
  );

  test('post attachment parsing is bounded for hostile relay data', () {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    final event = _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: 108,
      kind: 20,
      tags: [
        ['title', '${'a' * 118}🎵 daily mix'],
        for (var index = 0; index < 25; index++)
          [
            'imeta',
            'url https://cdn.example/image-$index.jpg',
            index == 0 ? 'm audio/opus' : 'm image/jpeg',
            'duration 1e308',
            for (var fallback = 0; fallback < 12; fallback++)
              'fallback https://fallback.example/$index-$fallback.jpg',
          ],
      ],
      content: 'Gallery',
    );

    final post = _parse(publicKey, [event]).posts.single;

    expect(post.attachments, hasLength(20));
    expect(post.attachments.first.durationMs, isNull);
    expect(post.mediaKind, ArticleMediaKind.mixed);
    expect(post.title, endsWith('🎵…'));
    expect(
      post.attachments
          .singleWhere((item) => item.url.endsWith('-0.jpg'))
          .fallbackUrls,
      hasLength(10),
    );
  });

  test(
    'relay events are verified before matching IDs are deduplicated',
    () async {
      const privateKey =
          '0000000000000000000000000000000000000000000000000000000000000003';
      final publicKey = bip340.getPublicKey(privateKey);
      final valid = _signedEvent(
        privateKey: privateKey,
        publicKey: publicKey,
        createdAt: 109,
        kind: 1,
        tags: const [],
        content: 'Verified post',
      );
      final poisoned = {...valid, 'content': 'Tampered post'};
      var connectionIndex = 0;
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final network = SafeNetworkClient.forTesting(
        Dio(),
        addressValidator: (_) async {},
        webSocketConnector: (_, _) async {
          final events = switch (connectionIndex++) {
            0 => [poisoned],
            1 => [valid],
            _ => const <Map<String, Object?>>[],
          };
          return _ScriptedRelaySocket(events: events);
        },
      );
      final repository = NostrRepository(database: database, network: network);

      try {
        final feed = await repository.subscribe(encodeNpub(publicKey));
        final articles = await database.select(database.articles).get();

        expect(connectionIndex, 3);
        expect(feed.refreshError, isNull);
        expect(articles, hasLength(1));
        expect(articles.single.title, 'Verified post');
      } finally {
        network.close();
        await database.close();
      }
    },
  );

  test(
    'valid relay events survive a failed close message and a stalled handshake',
    () async {
      const privateKey =
          '0000000000000000000000000000000000000000000000000000000000000003';
      final publicKey = bip340.getPublicKey(privateKey);
      final event = _signedEvent(
        privateKey: privateKey,
        publicKey: publicKey,
        createdAt: 110,
        kind: 1,
        tags: const [],
        content: 'Keep this post',
      );
      final sockets = <_ScriptedRelaySocket>[];
      final closeGate = Completer<void>();
      addTearDown(closeGate.complete);
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final network = SafeNetworkClient.forTesting(
        Dio(),
        addressValidator: (_) async {},
        webSocketConnector: (_, _) async {
          final socket = _ScriptedRelaySocket(
            events: [event],
            failCloseMessage: true,
            closeGate: closeGate.future,
          );
          sockets.add(socket);
          return socket;
        },
      );
      final repository = NostrRepository(database: database, network: network);

      try {
        final feed = await repository
            .subscribe(encodeNpub(publicKey))
            .timeout(const Duration(seconds: 3));
        final articles = await database.select(database.articles).get();

        expect(feed.refreshError, isNull);
        expect(articles.single.title, 'Keep this post');
        expect(sockets, hasLength(3));
        expect(sockets.every((socket) => socket.closed), isTrue);
      } finally {
        network.close();
        await database.close();
      }
    },
  );

  test(
    'a relay that closes without data is not reported as refreshed',
    () async {
      const privateKey =
          '0000000000000000000000000000000000000000000000000000000000000003';
      final publicKey = bip340.getPublicKey(privateKey);
      var connections = 0;
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final network = SafeNetworkClient.forTesting(
        Dio(),
        addressValidator: (_) async {},
        webSocketConnector: (_, _) async {
          connections++;
          return _ScriptedRelaySocket(closeBeforeData: true);
        },
      );
      final repository = NostrRepository(database: database, network: network);

      try {
        final feed = await repository.subscribe(encodeNpub(publicKey));

        expect(connections, 3);
        expect(feed.lastRefresh, isNotNull);
        expect(feed.refreshError, 'Couldn’t reach this profile’s relays.');
        expect(await database.select(database.articles).get(), isEmpty);
      } finally {
        network.close();
        await database.close();
      }
    },
  );

  test('older relay posts cannot replace a stored edit', () async {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    final olderEvent = _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: 111,
      kind: 30023,
      tags: const [
        ['d', 'daily'],
        ['title', 'Older article'],
      ],
      content: 'Older body',
    );
    final newerEvent = _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: 112,
      kind: 30023,
      tags: const [
        ['d', 'daily'],
        ['title', 'Newer article'],
      ],
      content: 'Newer body',
    );
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final initialNetwork = _testNetwork(() => _ScriptedRelaySocket());
    final feed = await NostrRepository(
      database: database,
      network: initialNetwork,
    ).subscribe(encodeNpub(publicKey));
    final releaseOlder = Completer<void>();
    final olderStarted = Completer<void>();
    var olderRequests = 0;
    final olderNetwork = _testNetwork(
      () => _ScriptedRelaySocket(
        events: [olderEvent],
        release: releaseOlder.future,
        onRequest: () {
          olderRequests++;
          if (olderRequests == 3) olderStarted.complete();
        },
      ),
    );
    var currentEvents = [newerEvent];
    final newerNetwork = _testNetwork(
      () => _ScriptedRelaySocket(events: currentEvents),
    );
    final olderRepository = NostrRepository(
      database: database,
      network: olderNetwork,
    );
    final newerRepository = NostrRepository(
      database: database,
      network: newerNetwork,
    );

    try {
      final olderRefresh = olderRepository.refresh(feed);
      await olderStarted.future.timeout(const Duration(seconds: 1));
      expect(await newerRepository.refresh(feed), isTrue);
      releaseOlder.complete();
      expect(await olderRefresh, isTrue);

      final articles = await database.select(database.articles).get();
      expect(articles, hasLength(1));
      expect(articles.single.title, 'Newer article');
      expect(articles.single.summary, isNull);

      // The next request is current, but a lagging relay still sends the old
      // signed version of the same article.
      expect(await olderRepository.refresh(feed), isTrue);
      expect(
        (await database.select(database.articles).getSingle()).sourceEventId,
        newerEvent['id'],
      );

      final sameSecond = _signedEvent(
        privateKey: privateKey,
        publicKey: publicKey,
        createdAt: 112,
        kind: 30023,
        tags: const [
          ['d', 'daily'],
          ['title', 'Same-second edit'],
        ],
        content: 'Other body',
      );
      final ordered = [newerEvent, sameSecond]
        ..sort(
          (left, right) =>
              (left['id'] as String).compareTo(right['id'] as String),
        );
      currentEvents = ordered.reversed.toList();
      expect(await newerRepository.refresh(feed), isTrue);
      currentEvents = [ordered.last];
      expect(await newerRepository.refresh(feed), isTrue);
      expect(
        (await database.select(database.articles).getSingle()).sourceEventId,
        ordered.first['id'],
      );
    } finally {
      if (!releaseOlder.isCompleted) releaseOlder.complete();
      initialNetwork.close();
      olderNetwork.close();
      newerNetwork.close();
      await database.close();
    }
  });

  for (final keepSaved in [false, true]) {
    test(
      'resubscribing bypasses an old refresh with ${keepSaved ? 'retained' : 'deleted'} posts',
      () async {
        const privateKey =
            '0000000000000000000000000000000000000000000000000000000000000003';
        final publicKey = bip340.getPublicKey(privateKey);
        Map<String, Object?> post(int date, String body) => _signedEvent(
          privateKey: privateKey,
          publicKey: publicKey,
          createdAt: date,
          kind: 1,
          tags: const [],
          content: body,
        );
        final database = AppDatabase.forTesting(NativeDatabase.memory());
        final releaseOld = Completer<void>();
        final oldStarted = Completer<void>();
        var requests = 0;
        var refreshingOld = false;
        var initial = true;
        final savedPost = post(100, 'Saved post');
        final oldPost = post(101, 'Obsolete response');
        final newPost = post(102, 'New subscription');
        final network = _testNetwork(
          () => _ScriptedRelaySocket(
            events: [
              if (initial)
                savedPost
              else if (refreshingOld)
                oldPost
              else
                newPost,
            ],
            release: refreshingOld ? releaseOld.future : null,
            onRequest: refreshingOld
                ? () {
                    if (++requests == 3) oldStarted.complete();
                  }
                : null,
          ),
        );
        final nostr = NostrRepository(database: database, network: network);
        final privateFeeds = PrivateFeedStore();
        final repository = FeedRepository(
          database: database,
          network: network,
          privateFeeds: privateFeeds,
          nostr: nostr,
        );
        final feed = await nostr.subscribe(encodeNpub(publicKey));
        final saved = (await database.select(database.articles).get()).single;
        if (keepSaved) {
          await ArticleRepository(
            database,
            network,
            privateFeeds,
          ).setSaved(saved.id, saved: true);
        }
        initial = false;
        refreshingOld = true;
        final oldRefresh = repository.refreshFeed(feed);
        Future<Feed>? resubscribe;
        try {
          await oldStarted.future.timeout(const Duration(seconds: 3));
          await repository.deleteFeed(feed.id);
          final removed = await database.feedById(feed.id);
          expect(removed?.subscribed, keepSaved ? isFalse : isNull);
          refreshingOld = false;
          resubscribe = removed == null
              ? nostr.subscribe(encodeNpub(publicKey))
              : repository.resubscribe(removed);
          final renewed = await resubscribe.timeout(const Duration(seconds: 3));
          expect(renewed.subscribed, isTrue);
          expect(renewed.id, keepSaved ? feed.id : isNot(feed.id));
          releaseOld.complete();
          await oldRefresh;
          final articles = await database.select(database.articles).get();
          expect(
            articles.map((a) => a.title),
            unorderedEquals([if (keepSaved) 'Saved post', 'New subscription']),
          );
          if (keepSaved) {
            expect(
              articles.singleWhere((a) => a.id == saved.id).starred,
              isTrue,
            );
          }
        } finally {
          if (!releaseOld.isCompleted) releaseOld.complete();
          await oldRefresh;
          await resubscribe;
          network.close();
          await database.close();
        }
      },
    );
  }

  test('citations are not replies and edits keep the original date', () {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    Map<String, Object?> signed(int date, int kind, List<List<String>> tags) =>
        _signedEvent(
          privateKey: privateKey,
          publicKey: publicKey,
          createdAt: date,
          kind: kind,
          tags: tags,
          content: 'Body $date',
        );
    final cited = 'a' * 64;
    final article = signed(120, 30023, [
      ['d', 'essay'],
      ['title', 'Edited essay'],
      ['published_at', '90'],
      ['e', cited, 'wss://relay.example'],
      ['a', '30023:$publicKey:other', 'wss://relay.example'],
    ]);
    final futureDate = signed(130, 30023, [
      ['d', 'future'],
      ['title', 'Future date'],
      ['published_at', '999999999999999999'],
    ]);
    final quote = signed(110, 1, [
      ['a', '30023:$publicKey:essay', 'wss://relay.example'],
    ]);
    final positionalReply = signed(111, 1, [
      ['e', cited, 'wss://relay.example'],
    ]);
    final markedReply = signed(112, 30023, [
      ['d', 'answer'],
      ['e', cited, '', 'reply'],
    ]);

    final parsed = _parse(publicKey, [
      article,
      futureDate,
      quote,
      positionalReply,
      markedReply,
    ]);

    DateTime at(int seconds) =>
        DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
    final posts = {for (final post in parsed.posts) post.eventId: post};
    expect(posts.keys, {article['id'], futureDate['id'], quote['id']});
    expect(posts[article['id']]!.publishedAt, at(90));
    expect(posts[article['id']]!.createdAt, at(120));
    expect(posts[futureDate['id']]!.publishedAt, at(130));
  });

  test('pages past a relay cap and stops on a repeated boundary', () async {
    final key = '3'.padLeft(64, '0');
    final author = bip340.getPublicKey(key);
    final notes = [
      for (var i = 1; i <= 5; i++)
        _signedEvent(
          privateKey: key,
          publicKey: author,
          createdAt: i,
          kind: 1,
          tags: const [],
          content: 'Note $i',
        ),
    ];
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final sockets = <_ScriptedRelaySocket>[];
    final network = _testNetwork(() {
      final socket = _ScriptedRelaySocket(events: notes, maxLimit: 3);
      sockets.add(socket);
      return socket;
    });
    addTearDown(db.close);
    addTearDown(network.close);
    final repository = NostrRepository(database: db, network: network);
    final feed = await repository.subscribe(encodeNpub(author));
    expect(feed.refreshError, isNull);
    expect(
      (await db.select(db.articles).get()).map((row) => row.sourceEventId),
      unorderedEquals(notes.map((note) => note['id'])),
    );
    // Inclusive until returns [5, 4, 3], [3, 2, 1], then just [1].
    expect(sockets.map((socket) => socket.requests), everyElement(3));
  });

  test(
    'pages past 250 replies and keeps completed pages if a later request fails',
    () async {
      final key = '3'.padLeft(64, '0');
      final author = bip340.getPublicKey(key);
      Map<String, Object?> note(int time, {bool reply = false}) => _signedEvent(
        privateKey: key,
        publicKey: author,
        createdAt: time,
        kind: 1,
        tags: reply
            ? [
                ['e', 'a' * 64, '', 'reply'],
              ]
            : const [],
        content: 'Note $time',
      );
      final replies = [
        for (var i = 0; i < 250; i++) note(400 + i, reply: true),
      ];
      final roots = [for (var i = 0; i < 201; i++) note(100 + i)];
      final newest = note(700);
      // A second relay reports the deletion only on the first refresh.
      final deletion = _signedEvent(
        privateKey: key,
        publicKey: author,
        createdAt: 701,
        kind: 5,
        tags: [
          ['e', roots.last['id'] as String],
        ],
        content: '',
      );
      var failOlder = true;
      var requests = 0;
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final network = SafeNetworkClient.forTesting(
        Dio(),
        addressValidator: (_) async {},
        webSocketConnector: (uri, _) async {
          if (uri.host == 'nos.lol' && failOlder) {
            return _ScriptedRelaySocket(events: [deletion]);
          }
          if (uri.host != 'relay.damus.io') {
            return _ScriptedRelaySocket(closeBeforeData: true);
          }
          return _ScriptedRelaySocket(
            events: [...roots, ...replies, newest],
            closeOnRequest: failOlder ? 3 : null,
            onRequest: () => requests++,
          );
        },
      );
      addTearDown(db.close);
      addTearDown(network.close);
      final repository = NostrRepository(database: db, network: network);
      final feed = await repository.subscribe(encodeNpub(author));
      expect(feed.refreshError, isNull);
      expect(requests, 3);
      expect(
        (await db.select(db.articles).get()).map((row) => row.sourceEventId),
        unorderedEquals([
          newest['id'],
          for (final root in roots.sublist(53, 200)) root['id'],
        ]),
      );

      failOlder = false;
      requests = 0;
      expect(await repository.refresh(feed), isTrue);
      expect(requests, 3);
      expect(
        (await db.select(db.articles).get()).map((row) => row.sourceEventId),
        unorderedEquals([
          newest['id'],
          for (final root in roots.sublist(1, 200)) root['id'],
        ]),
      );
    },
  );

  test('an active author keeps their profile and relay list', () async {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    Map<String, Object?> signed(
      int date,
      int kind,
      List<List<String>> tags,
      String content,
    ) => _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: date,
      kind: kind,
      tags: tags,
      content: content,
    );
    var events = <Map<String, Object?>>[];
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = _testNetwork(() => _ScriptedRelaySocket(events: events));
    addTearDown(database.close);
    addTearDown(network.close);
    final repository = NostrRepository(database: database, network: network);
    final feed = await repository.subscribe(encodeNpub(publicKey));

    events = [
      signed(100, 0, const [], jsonEncode({'name': 'Prolific Author'})),
      signed(101, 10002, const [
        ['r', 'wss://relay.damus.io/'],
        ['r', 'wss://nos.lol/'],
      ], ''),
      // More posts than the post limit, all newer than the profile.
      for (var index = 0; index < 201; index++)
        signed(200 + index, 1, const [], 'Note $index'),
    ];
    expect(await repository.refresh(feed), isTrue);

    expect((await database.feedById(feed.id))?.title, 'Prolific Author');
    final relays = await database.select(database.nostrRelays).get();
    expect(
      relays.map((relay) => relay.url),
      unorderedEquals(const [
        'wss://relay.damus.io',
        'wss://nos.lol',
        'wss://relay.primal.net',
      ]),
    );
    expect(await database.select(database.articles).get(), hasLength(200));
  });

  test('a newer edit replaces the post without changing its date', () async {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    Map<String, Object?> edit(int date, String title) => _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: date,
      kind: 30023,
      tags: [
        ['d', 'essay'],
        ['title', title],
        ['published_at', '90'],
      ],
      content: title,
    );
    final first = edit(100, 'First version');
    final second = edit(110, 'Second version');
    var events = [first];
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = _testNetwork(() => _ScriptedRelaySocket(events: events));
    addTearDown(database.close);
    addTearDown(network.close);
    final repository = NostrRepository(database: database, network: network);
    final feed = await repository.subscribe(encodeNpub(publicKey));

    events = [second];
    expect(await repository.refresh(feed), isTrue);
    events = [first];
    expect(await repository.refresh(feed), isTrue);

    final stored = await database.select(database.articles).getSingle();
    expect(stored.title, 'Second version');
    expect(
      stored.publishedAt?.toUtc(),
      DateTime.fromMillisecondsSinceEpoch(90000, isUtc: true),
    );
    expect(
      stored.sourceCreatedAt?.toUtc(),
      DateTime.fromMillisecondsSinceEpoch(110000, isUtc: true),
    );
  });

  test('same-refresh deletion and replacement starts a fresh post', () async {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    final address = '30023:$publicKey:essay';
    Map<String, Object?> post(int date, String title) => _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: date,
      kind: 30023,
      tags: [
        ['d', 'essay'],
        ['title', title],
      ],
      content: title,
    );
    var events = [post(100, 'Original')];
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = _testNetwork(() => _ScriptedRelaySocket(events: events));
    addTearDown(database.close);
    addTearDown(network.close);
    final repository = NostrRepository(database: database, network: network);
    final feed = await repository.subscribe(encodeNpub(publicKey));
    final oldTime = DateTime.utc(2020, 1, 1);
    await (database.update(database.feeds)
          ..where((row) => row.id.equals(feed.id)))
        .write(const FeedsCompanion(notifications: Value(true)));
    await database
        .update(database.articles)
        .write(
          ArticlesCompanion(
            discoveredAt: Value(oldTime),
            readAt: Value(oldTime),
            starred: const Value(true),
          ),
        );

    events = [
      _signedEvent(
        privateKey: privateKey,
        publicKey: publicKey,
        createdAt: 101,
        kind: 5,
        tags: [
          ['a', address],
        ],
        content: '',
      ),
      post(102, 'Fresh edition'),
    ];
    var added = 0;
    expect(
      await repository.refresh(
        (await database.feedById(feed.id))!,
        onNewItems: (count) => added += count,
      ),
      isTrue,
    );

    final stored = await database.select(database.articles).getSingle();
    expect(added, 1);
    expect(stored.title, 'Fresh edition');
    expect(stored.readAt, isNull);
    expect(stored.starred, isFalse);
    expect(stored.discoveredAt.isAfter(oldTime), isTrue);
  });

  test('missing Nostr profile fails only while subscribed and deletion mid-refresh succeeds', () async {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    var deleteBeforeProfile = false;
    String? targetFeedId;
    final interceptor = _BeforeProfileQueryInterceptor((executor) async {
      if (!deleteBeforeProfile || targetFeedId == null) return;
      deleteBeforeProfile = false;
      await executor.runDelete('DELETE FROM feeds WHERE id = ?', [
        targetFeedId,
      ]);
    });
    final database = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(interceptor),
    );
    final network = _testNetwork(() => _ScriptedRelaySocket());
    addTearDown(database.close);
    addTearDown(network.close);
    final nostr = NostrRepository(database: database, network: network);
    final feeds = FeedRepository(
      database: database,
      network: network,
      privateFeeds: PrivateFeedStore(),
      nostr: nostr,
    );

    final removed = await nostr.subscribe(encodeNpub(publicKey));
    targetFeedId = removed.id;
    deleteBeforeProfile = true;
    final refreshResult = await feeds.refreshAll();
    expect(refreshResult.failedFeeds, 0);
    expect(await database.feedById(removed.id), isNull);

    final broken = await nostr.subscribe(encodeNpub(publicKey));
    await (database.delete(
      database.nostrProfiles,
    )..where((row) => row.feedId.equals(broken.id))).go();
    expect(await nostr.refresh(broken), isFalse);
  });

  test('kind 5 deletions behind more than 200 newer notes and replies purge e and a posts', () async {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    final address = '30023:$publicKey:daily';
    Map<String, Object?> signed(
      int date,
      int kind,
      List<List<String>> tags,
      String content,
    ) => _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: date,
      kind: kind,
      tags: tags,
      content: content,
    );
    final deletedNote = signed(100, 1, const [], 'Vanishing note uniquealpha');
    final deletedArticle = signed(100, 30023, const [
      ['d', 'daily'],
      ['title', 'Vanishing essay uniquebeta'],
    ], 'Deleted article body');
    final deletion = signed(105, 5, [
      ['e', deletedNote['id'] as String],
      ['a', address],
    ], '');
    final parentId = 'b' * 64;
    final newerNotesAndReplies = [
      for (var index = 0; index < 205; index++)
        signed(
          200 + index,
          1,
          index.isEven
              ? [
                  ['e', parentId, '', 'reply'],
                ]
              : const [],
          'Recent item $index',
        ),
    ];

    var events = [deletedNote, deletedArticle];
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = _testNetwork(() => _ScriptedRelaySocket(events: events));
    addTearDown(database.close);
    addTearDown(network.close);
    final repository = NostrRepository(database: database, network: network);
    final feed = await repository.subscribe(encodeNpub(publicKey));

    expect(await database.select(database.articles).get(), hasLength(2));
    expect(await database.search('uniquealpha'), hasLength(1));
    expect(await database.search('uniquebeta'), hasLength(1));

    events = [deletion, ...newerNotesAndReplies];
    expect(await repository.refresh(feed), isTrue);

    final articles = await database.select(database.articles).get();
    expect(
      articles.where((row) => row.sourceEventId == deletedNote['id']),
      isEmpty,
    );
    expect(articles.where((row) => row.sourceAddress == address), isEmpty);
    expect(await database.search('uniquealpha'), isEmpty);
    expect(await database.search('uniquebeta'), isEmpty);

    final deletions = await database.select(database.nostrDeletions).get();
    expect(
      deletions.map((row) => (row.target, row.deletedAt.toUtc())),
      unorderedEquals([
        (
          'e:${deletedNote['id']}',
          DateTime.fromMillisecondsSinceEpoch(105000, isUtc: true),
        ),
        (
          'a:$address',
          DateTime.fromMillisecondsSinceEpoch(105000, isUtc: true),
        ),
      ]),
    );
  });

  test('multi-relay refresh honors kind 5 behind more than 200 newer notes over a lagging relay', () async {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    Map<String, Object?> signed(
      int date,
      int kind,
      List<List<String>> tags,
      String content,
    ) => _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: date,
      kind: kind,
      tags: tags,
      content: content,
    );
    final deletedNote = signed(100, 1, const [], 'Do not resurrect me');
    final deletion = signed(105, 5, [
      ['e', deletedNote['id'] as String],
    ], '');
    final newerNotes = [
      for (var index = 0; index < 205; index++)
        signed(200 + index, 1, const [], 'Newer note $index'),
    ];

    var phase = 0;
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = SafeNetworkClient.forTesting(
      Dio(),
      addressValidator: (_) async {},
      webSocketConnector: (uri, _) async {
        if (phase == 0) {
          return _ScriptedRelaySocket(events: [deletedNote]);
        }
        if (phase == 1) {
          if (uri.host == 'relay.damus.io') {
            return _ScriptedRelaySocket(events: [deletion, ...newerNotes]);
          }
          if (uri.host == 'nos.lol') {
            return _ScriptedRelaySocket(events: [deletedNote]);
          }
          return _ScriptedRelaySocket();
        }
        return _ScriptedRelaySocket(events: [deletedNote]);
      },
    );
    addTearDown(database.close);
    addTearDown(network.close);
    final repository = NostrRepository(database: database, network: network);

    final feed = await repository.subscribe(encodeNpub(publicKey));
    expect(await database.select(database.articles).get(), hasLength(1));

    phase = 1;
    expect(await repository.refresh(feed), isTrue);
    expect(
      (await database.select(database.articles).get()).where(
        (row) => row.sourceEventId == deletedNote['id'],
      ),
      isEmpty,
    );
    final deletions = await database.select(database.nostrDeletions).get();
    expect(deletions.map((row) => row.target), ['e:${deletedNote['id']}']);

    // A later refresh where every relay lags still refuses resurrection.
    phase = 2;
    expect(await repository.refresh(feed), isTrue);
    expect(
      (await database.select(database.articles).get()).where(
        (row) => row.sourceEventId == deletedNote['id'],
      ),
      isEmpty,
    );
  });

  test('refreshing a restored pre-deletion backup against kind 5 behind more than 200 newer notes purges the post and blocks re-import', () async {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    Map<String, Object?> signed(
      int date,
      int kind,
      List<List<String>> tags,
      String content,
    ) => _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: date,
      kind: kind,
      tags: tags,
      content: content,
    );
    final deletedNote = signed(100, 1, const [], 'Backed up note uniquegamma');
    final deletion = signed(105, 5, [
      ['e', deletedNote['id'] as String],
    ], '');
    final newerNotes = [
      for (var index = 0; index < 205; index++)
        signed(200 + index, 1, const [], 'Post-backup note $index'),
    ];

    final sourceDb = AppDatabase.forTesting(NativeDatabase.memory());
    final sourceNetwork = _testNetwork(
      () => _ScriptedRelaySocket(events: [deletedNote]),
    );
    addTearDown(sourceNetwork.close);
    final backupDir = await Directory.systemTemp.createTemp(
      'nostr-deletion-backup-',
    );
    addTearDown(() => backupDir.delete(recursive: true));
    final backupFile = File('${backupDir.path}/library.zip');
    try {
      await NostrRepository(
        database: sourceDb,
        network: sourceNetwork,
      ).subscribe(encodeNpub(publicKey));
      await BackupService(sourceDb).exportToFile(backupFile);
    } finally {
      await sourceDb.close();
    }

    final targetDb = AppDatabase.forTesting(NativeDatabase.memory());
    final targetNetwork = _testNetwork(
      () => _ScriptedRelaySocket(events: [deletion, ...newerNotes]),
    );
    addTearDown(targetDb.close);
    addTearDown(targetNetwork.close);
    final targetBackups = BackupService(targetDb);
    await targetBackups.importFile(backupFile);

    final restoredFeed = (await targetDb.select(targetDb.feeds).get()).single;
    expect(await targetDb.select(targetDb.articles).get(), hasLength(1));

    final targetRepository = NostrRepository(
      database: targetDb,
      network: targetNetwork,
    );
    expect(await targetRepository.refresh(restoredFeed), isTrue);
    expect(
      (await targetDb.select(targetDb.articles).get()).where(
        (row) => row.sourceEventId == deletedNote['id'],
      ),
      isEmpty,
    );
    expect(await targetDb.search('uniquegamma'), isEmpty);
    expect(
      (await targetDb.select(targetDb.nostrDeletions).get()).map(
        (row) => row.target,
      ),
      ['e:${deletedNote['id']}'],
    );

    // Re-importing the same pre-deletion backup must not bring it back.
    await targetBackups.importFile(backupFile);
    expect(
      (await targetDb.select(targetDb.articles).get()).where(
        (row) => row.sourceEventId == deletedNote['id'],
      ),
      isEmpty,
    );
    expect(await targetDb.search('uniquegamma'), isEmpty);
  });

  test('receive caps isolate profile, relay list, and deletion when a relay ignores limits', () async {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    Map<String, Object?> signed(
      int date,
      int kind,
      List<List<String>> tags,
      String content,
    ) => _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: date,
      kind: kind,
      tags: tags,
      content: content,
    );
    final deletedNote = signed(100, 1, const [], 'Purge despite flood');
    final floodPosts = [
      for (var index = 0; index < 260; index++)
        signed(200 + index, 1, const [], 'Flood note $index'),
    ];
    final unknownKind = signed(460, 7, const [], '+');
    final profile = signed(
      101,
      0,
      const [],
      jsonEncode({'display_name': 'Isolated Author'}),
    );
    final relays = signed(102, 10002, const [
      ['r', 'wss://relay.example/'],
    ], '');
    final deletion = signed(103, 5, [
      ['e', deletedNote['id'] as String],
    ], '');

    var events = [deletedNote];
    var ignoreLimits = false;
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = _testNetwork(
      () => _ScriptedRelaySocket(events: events, ignoreLimits: ignoreLimits),
    );
    addTearDown(database.close);
    addTearDown(network.close);
    final repository = NostrRepository(database: database, network: network);
    final feed = await repository.subscribe(encodeNpub(publicKey));
    expect(await database.select(database.articles).get(), hasLength(1));

    // Stream >250 posts and an unknown kind before kind 0, 10002, and 5.
    ignoreLimits = true;
    events = [...floodPosts, unknownKind, profile, relays, deletion];
    expect(await repository.refresh(feed), isTrue);

    expect((await database.feedById(feed.id))?.title, 'Isolated Author');
    expect(
      (await database.select(database.nostrRelays).get()).map((row) => row.url),
      contains('wss://relay.example'),
    );
    final articles = await database.select(database.articles).get();
    expect(articles, hasLength(200));
    expect(
      articles.where((row) => row.sourceEventId == deletedNote['id']),
      isEmpty,
    );
    expect(
      (await database.select(database.nostrDeletions).get()).map(
        (row) => row.target,
      ),
      ['e:${deletedNote['id']}'],
    );
  });

  test(
    'wrong-pubkey and duplicate EVENT frames cannot exhaust relay buckets',
    () async {
      const privateKey =
          '0000000000000000000000000000000000000000000000000000000000000003';
      const otherPrivateKey =
          '0000000000000000000000000000000000000000000000000000000000000004';
      final publicKey = bip340.getPublicKey(privateKey);
      final otherPublicKey = bip340.getPublicKey(otherPrivateKey);
      Map<String, Object?> signed(
        String key,
        String author,
        int date,
        int kind,
        List<List<String>> tags,
        String content,
      ) => _signedEvent(
        privateKey: key,
        publicKey: author,
        createdAt: date,
        kind: kind,
        tags: tags,
        content: content,
      );
      final deletedNote = signed(
        privateKey,
        publicKey,
        100,
        1,
        const [],
        'Remove me',
      );
      final oldProfile = signed(
        privateKey,
        publicKey,
        101,
        0,
        const [],
        jsonEncode({'display_name': 'Old Name'}),
      );
      final newProfile = signed(
        privateKey,
        publicKey,
        102,
        0,
        const [],
        jsonEncode({'display_name': 'Surviving Author'}),
      );
      final oldRelays = signed(privateKey, publicKey, 101, 10002, const [
        ['r', 'wss://old.example/'],
      ], '');
      final newRelays = signed(privateKey, publicKey, 102, 10002, const [
        ['r', 'wss://fresh.example/'],
      ], '');
      final unrelatedDeletion = signed(privateKey, publicKey, 101, 5, [
        ['e', 'c' * 64],
      ], '');
      final realDeletion = signed(privateKey, publicKey, 102, 5, [
        ['e', deletedNote['id'] as String],
      ], '');

      var events = [deletedNote];
      var ignoreLimits = false;
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final network = _testNetwork(
        () => _ScriptedRelaySocket(events: events, ignoreLimits: ignoreLimits),
      );
      addTearDown(database.close);
      addTearDown(network.close);
      final repository = NostrRepository(database: database, network: network);
      final feed = await repository.subscribe(encodeNpub(publicKey));
      expect(await database.select(database.articles).get(), hasLength(1));

      ignoreLimits = true;
      events = [
        for (var i = 0; i < 6; i++)
          signed(
            otherPrivateKey,
            otherPublicKey,
            200 + i,
            0,
            const [],
            jsonEncode({'display_name': 'Impostor $i'}),
          ),
        for (var i = 0; i < 6; i++) oldProfile,
        for (var i = 0; i < 6; i++)
          signed(otherPrivateKey, otherPublicKey, 200 + i, 10002, [
            ['r', 'wss://impostor-$i.example/'],
          ], ''),
        for (var i = 0; i < 6; i++) oldRelays,
        for (var i = 0; i < 205; i++)
          signed(otherPrivateKey, otherPublicKey, 200 + i, 5, [
            ['e', 'd' * 64],
          ], ''),
        for (var i = 0; i < 205; i++) unrelatedDeletion,
        newProfile,
        newRelays,
        realDeletion,
      ];
      expect(await repository.refresh(feed), isTrue);

      expect((await database.feedById(feed.id))?.title, 'Surviving Author');
      expect(
        (await database.select(database.nostrRelays).get()).map(
          (row) => row.url,
        ),
        contains('wss://fresh.example'),
      );
      expect(await database.select(database.articles).get(), isEmpty);
      expect(
        (await database.select(database.nostrDeletions).get()).map(
          (row) => row.target,
        ),
        contains('e:${deletedNote['id']}'),
      );
    },
  );

  test('kind 5 deletions from incomplete relays still block lagging relays while all-incomplete fails', () async {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    Map<String, Object?> signed(
      int date,
      int kind,
      List<List<String>> tags,
      String content,
    ) => _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: date,
      kind: kind,
      tags: tags,
      content: content,
    );
    final noteA = signed(100, 1, const [], 'Deleted via closed relay');
    final noteB = signed(101, 1, const [], 'Deleted via oversized relay');
    final noteC = signed(102, 1, const [], 'Must stay when all incomplete');
    final deletionA = signed(105, 5, [
      ['e', noteA['id'] as String],
    ], '');
    final deletionB = signed(106, 5, [
      ['e', noteB['id'] as String],
    ], '');
    final deletionC = signed(107, 5, [
      ['e', noteC['id'] as String],
    ], '');
    final partialProfile = signed(
      108,
      0,
      const [],
      jsonEncode({'display_name': 'Partial Profile'}),
    );
    final partialPost = signed(109, 1, const [], 'Partial unverified post');
    final oversizedFiller = {
      'id': 'e' * 64,
      'pubkey': publicKey,
      'created_at': 110,
      'kind': 1,
      'tags': const <Object?>[],
      'content': 'x' * (1024 * 1024),
      'sig': 'f' * 128,
    };

    var phase = 0;
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = SafeNetworkClient.forTesting(
      Dio(),
      addressValidator: (_) async {},
      webSocketConnector: (uri, _) async {
        if (phase == 0) {
          return _ScriptedRelaySocket(events: [noteA, noteB, noteC]);
        }
        if (phase == 1) {
          if (uri.host == 'relay.damus.io') {
            return _ScriptedRelaySocket(
              events: [deletionA, partialProfile, partialPost],
              closeAfterEvents: true,
              ignoreLimits: true,
            );
          }
          if (uri.host == 'nos.lol') {
            return _ScriptedRelaySocket(events: [noteA, noteB, noteC]);
          }
          return _ScriptedRelaySocket(closeBeforeData: true);
        }
        if (phase == 2) {
          if (uri.host == 'relay.damus.io') {
            return _ScriptedRelaySocket(
              events: [
                deletionB,
                partialPost,
                for (var i = 0; i < 9; i++) oversizedFiller,
              ],
              ignoreLimits: true,
            );
          }
          if (uri.host == 'nos.lol') {
            return _ScriptedRelaySocket(events: [noteB, noteC]);
          }
          return _ScriptedRelaySocket(closeBeforeData: true);
        }
        return _ScriptedRelaySocket(
          events: [deletionC],
          closeAfterEvents: true,
          ignoreLimits: true,
        );
      },
    );
    addTearDown(database.close);
    addTearDown(network.close);
    final repository = NostrRepository(database: database, network: network);
    final feed = await repository.subscribe(encodeNpub(publicKey));
    expect(await database.select(database.articles).get(), hasLength(3));

    // Phase 1: relay closes before EOSE after sending deletionA + partial data.
    phase = 1;
    expect(await repository.refresh(feed), isTrue);
    var articles = await database.select(database.articles).get();
    expect(
      articles.map((row) => row.sourceEventId),
      unorderedEquals([noteB['id'], noteC['id']]),
    );
    expect((await database.feedById(feed.id))?.title, isNot('Partial Profile'));
    expect(
      (await database.select(database.nostrDeletions).get()).map(
        (row) => row.target,
      ),
      ['e:${noteA['id']}'],
    );

    // Phase 2: relay exceeds 8 MiB limit before EOSE after sending deletionB
    // and partialPost; deletionB is salvaged while partialPost is discarded.
    phase = 2;
    expect(await repository.refresh(feed), isTrue);
    articles = await database.select(database.articles).get();
    expect(articles.map((row) => row.sourceEventId), [noteC['id']]);
    expect(
      (await database.select(database.nostrDeletions).get()).map(
        (row) => row.target,
      ),
      unorderedEquals(['e:${noteA['id']}', 'e:${noteB['id']}']),
    );

    // Phase 3: all relays close before EOSE, so the refresh still fails.
    phase = 3;
    expect(await repository.refresh(feed), isFalse);
    expect(
      (await database.feedById(feed.id))?.refreshError,
      'Couldn’t reach this profile’s relays.',
    );
    articles = await database.select(database.articles).get();
    expect(articles.map((row) => row.sourceEventId), [noteC['id']]);
    expect(
      (await database.select(database.nostrDeletions).get()).map(
        (row) => row.target,
      ),
      isNot(contains('e:${noteC['id']}')),
    );
  });

  test('long-form kind 30023 profile above 2 MiB and within 8 MiB refreshes cleanly', () async {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    final body = '## Section\n\n${'Long-form markdown body. ' * 22000}';
    final articles = [
      for (var i = 0; i < 5; i++)
        _signedEvent(
          privateKey: privateKey,
          publicKey: publicKey,
          createdAt: 200 + i,
          kind: 30023,
          tags: [
            ['d', 'essay-$i'],
            ['title', 'Long Essay $i'],
          ],
          content: body,
        ),
    ];
    final totalBytes = articles.fold<int>(
      0,
      (sum, event) =>
          sum + utf8.encode(jsonEncode(['EVENT', 's', event])).length,
    );
    expect(totalBytes, greaterThan(2 * 1024 * 1024));
    expect(totalBytes, lessThan(8 * 1024 * 1024));

    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = _testNetwork(() => _ScriptedRelaySocket(events: articles));
    addTearDown(database.close);
    addTearDown(network.close);
    final repository = NostrRepository(database: database, network: network);

    final feed = await repository.subscribe(encodeNpub(publicKey));
    expect(feed.refreshError, isNull);
    final stored = await database.select(database.articles).get();
    expect(stored, hasLength(5));
    expect(
      stored.every(
        (row) => row.contentFormat == ArticleContentFormat.markdown.index,
      ),
      isTrue,
    );
  });

  test('invalid candidates ahead of valid profile, relays, 200 deletions, and 200 posts cannot crowd them out', () async {
    const privateKey =
        '0000000000000000000000000000000000000000000000000000000000000003';
    final publicKey = bip340.getPublicKey(privateKey);
    Map<String, Object?> signed(
      int date,
      int kind,
      List<List<String>> tags,
      String content,
    ) => _signedEvent(
      privateKey: privateKey,
      publicKey: publicKey,
      createdAt: date,
      kind: kind,
      tags: tags,
      content: content,
    );
    Map<String, Object?> forged(int date, int kind, String content) => {
      'id': date.toRadixString(16).padLeft(64, '0'),
      'pubkey': publicKey,
      'created_at': date,
      'kind': kind,
      'tags': const <Object?>[],
      'content': content,
      'sig': 'f' * 128,
    };
    final targetArticle = signed(
      100,
      1,
      const [],
      'Corrupted deletion target uniquedelta',
    );
    final validProfile = signed(
      101,
      0,
      const [],
      jsonEncode({'display_name': 'Verified After Noise'}),
    );
    final validRelays = signed(102, 10002, const [
      ['r', 'wss://verified.example/'],
    ], '');
    final validDeletion = signed(105, 5, [
      ['e', targetArticle['id'] as String],
    ], '');
    final corruptedDeletion = {...validDeletion, 'content': 'tampered'};
    final otherDeletions = [
      for (var i = 0; i < 199; i++)
        signed(106 + i, 5, [
          ['e', 'a${(i + 1).toRadixString(16).padLeft(63, '0')}'],
        ], ''),
    ];
    final validPosts = [
      for (var i = 0; i < 200; i++)
        signed(400 + i, 1, const [], 'Legitimate post $i'),
    ];

    var events = [targetArticle];
    var ignoreLimits = false;
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = _testNetwork(
      () => _ScriptedRelaySocket(events: events, ignoreLimits: ignoreLimits),
    );
    addTearDown(database.close);
    addTearDown(network.close);
    final repository = NostrRepository(database: database, network: network);
    final feed = await repository.subscribe(encodeNpub(publicKey));
    expect(await database.select(database.articles).get(), hasLength(1));
    expect(await database.search('uniquedelta'), hasLength(1));

    ignoreLimits = true;
    events = [
      for (var i = 0; i < 10; i++)
        forged(1000 + i, 0, jsonEncode({'display_name': 'Bad Profile $i'})),
      validProfile,
      for (var i = 0; i < 10; i++) forged(2000 + i, 10002, 'bad-relay-$i'),
      validRelays,
      corruptedDeletion,
      ...otherDeletions,
      validDeletion,
      for (var i = 0; i < 10; i++) forged(3000 + i, 1, 'Bad post $i'),
      ...validPosts,
    ];
    expect(await repository.refresh(feed), isTrue);

    expect((await database.feedById(feed.id))?.title, 'Verified After Noise');
    expect(
      (await database.select(database.nostrRelays).get()).map((row) => row.url),
      contains('wss://verified.example'),
    );
    final storedArticles = await database.select(database.articles).get();
    expect(storedArticles, hasLength(200));
    expect(
      storedArticles.where((row) => row.sourceEventId == targetArticle['id']),
      isEmpty,
    );
    expect(await database.search('uniquedelta'), isEmpty);
    final storedDeletions = await database
        .select(database.nostrDeletions)
        .get();
    expect(storedDeletions, hasLength(200));
    expect(
      storedDeletions.map((row) => row.target),
      contains('e:${targetArticle['id']}'),
    );
  });

  test(
    'relay limits count surviving posts and valid deletion targets',
    () async {
      const privateKey =
          '0000000000000000000000000000000000000000000000000000000000000003';
      final publicKey = bip340.getPublicKey(privateKey);
      Map<String, Object?> signed(
        int date,
        int kind,
        List<List<String>> tags,
        String content,
      ) => _signedEvent(
        privateKey: privateKey,
        publicKey: publicKey,
        createdAt: date,
        kind: kind,
        tags: tags,
        content: content,
      );
      final relayOnePosts = [
        for (var i = 0; i < 199; i++)
          signed(300 + i, 1, const [], 'Relay 1 post $i'),
      ];
      final removed = signed(510, 1, const [], 'Removed elsewhere');
      final latest = signed(515, 30023, const [
        ['d', 'news'],
      ], 'Latest');
      final relayTwoOlderPost = signed(150, 1, const [], 'Relay 2 older post');
      final relayOneDeletions = [
        for (var i = 0; i < 200; i++)
          signed(300 + i, 5, [
            ['e', 'b${(i + 1).toRadixString(16).padLeft(63, '0')}'],
          ], ''),
      ];
      final relayTwoOlderDeletion = signed(150, 5, [
        ['e', removed['id'] as String],
      ], '');

      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final network = SafeNetworkClient.forTesting(
        Dio(),
        addressValidator: (_) async {},
        webSocketConnector: (uri, _) async {
          if (uri.host == 'relay.damus.io') {
            return _ScriptedRelaySocket(
              ignoreLimits: true,
              events: [
                ...relayOnePosts,
                ...relayOneDeletions,
                signed(520, 1, [
                  ['e', removed['id'] as String, '', 'reply'],
                ], 'Reply'),
                removed,
                signed(512, 30023, const [
                  ['d', 'news'],
                ], 'Earlier'),
                latest,
                signed(521, 5, [
                  ['a', '30023:${'a' * 64}:other'],
                ], ''),
                signed(110, 1, const [], 'Outside the post limit'),
                signed(110, 5, [
                  ['e', 'd' * 64],
                ], ''),
              ],
            );
          }
          if (uri.host == 'nos.lol') {
            return _ScriptedRelaySocket(
              events: [relayTwoOlderPost, relayTwoOlderDeletion],
            );
          }
          return _ScriptedRelaySocket();
        },
      );
      addTearDown(database.close);
      addTearDown(network.close);
      final repository = NostrRepository(database: database, network: network);

      final feed = await repository.subscribe(encodeNpub(publicKey));
      expect(feed.refreshError, isNull);
      final articles = await database.select(database.articles).get();
      expect(
        articles.map((row) => row.sourceEventId),
        unorderedEquals([
          for (final post in relayOnePosts) post['id'],
          latest['id'],
          relayTwoOlderPost['id'],
        ]),
      );
      expect(
        (await database.select(database.nostrDeletions).get()).map(
          (row) => row.target,
        ),
        unorderedEquals([
          for (var i = 1; i <= 200; i++)
            'e:b${i.toRadixString(16).padLeft(63, '0')}',
          'e:${removed['id']}',
        ]),
      );
    },
  );
}

final class _BeforeProfileQueryInterceptor extends QueryInterceptor {
  _BeforeProfileQueryInterceptor(this._onProfileSelect);

  final Future<void> Function(QueryExecutor executor) _onProfileSelect;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.contains('nostr_profiles')) {
      await _onProfileSelect(executor);
    }
    return executor.runSelect(statement, args);
  }
}

NostrRefreshData _parse(String key, List<Map<String, Object?>> events) {
  final verified = verifyNostrEvents((key, events));
  return selectNostrEvents((
    [verified.whereType<NostrEvent>().toList()],
    const <String, DateTime>{},
  ));
}

Map<String, Object?> _signedEvent({
  required String privateKey,
  required String publicKey,
  required int createdAt,
  required int kind,
  required List<List<String>> tags,
  required String content,
}) {
  final serialized = jsonEncode([0, publicKey, createdAt, kind, tags, content]);
  final id = sha256.convert(utf8.encode(serialized)).toString();
  return {
    'id': id,
    'pubkey': publicKey,
    'created_at': createdAt,
    'kind': kind,
    'tags': tags,
    'content': content,
    'sig': bip340.sign(privateKey, id, ''.padLeft(64, '0')),
  };
}

final class _ScriptedRelaySocket implements NetworkWebSocket {
  _ScriptedRelaySocket({
    this.events = const [],
    this.closeBeforeData = false,
    this.closeAfterEvents = false,
    this.failCloseMessage = false,
    this.release,
    this.closeGate,
    this.onRequest,
    this.ignoreLimits = false,
    this.maxLimit,
    this.closeOnRequest,
  });

  final List<Map<String, Object?>> events;
  final bool closeBeforeData;
  final bool closeAfterEvents;
  final bool failCloseMessage;
  final Future<void>? release;
  final Future<void>? closeGate;
  final void Function()? onRequest;
  final bool ignoreLimits;
  final int? maxLimit;
  final int? closeOnRequest;
  int requests = 0;
  final StreamController<Object?> _messages = StreamController<Object?>();
  bool closed = false;

  @override
  Stream<Object?> get messages => _messages.stream;

  @override
  void add(Object? data) {
    final decoded = jsonDecode(data! as String) as List<Object?>;
    if (decoded.first == 'CLOSE') {
      if (failCloseMessage) throw StateError('relay already closed');
      return;
    }
    if (decoded.first != 'REQ') return;
    requests++;
    final subscription = decoded[1];
    final matching = _matching(decoded.skip(2));
    onRequest?.call();
    scheduleMicrotask(() async {
      await release;
      if (closed) return;
      if (closeBeforeData) {
        _messages.add(jsonEncode(['CLOSED', subscription, 'closed']));
        return;
      }
      for (final event in matching) {
        _messages.add(jsonEncode(['EVENT', subscription, event]));
      }
      if (closeAfterEvents || requests == closeOnRequest) {
        _messages.add(jsonEncode(['CLOSED', subscription, 'closed']));
        return;
      }
      _messages.add(jsonEncode(['EOSE', subscription]));
    });
  }

  /// Applies kinds, inclusive until and limit, keeping send order.
  List<Map<String, Object?>> _matching(Iterable<Object?> filters) {
    if (ignoreLimits) return events;
    final selected = <Map<String, Object?>>{};
    for (final filter in filters.cast<Map<String, Object?>>()) {
      final kinds = (filter['kinds'] as List<Object?>?)?.cast<int>();
      final until = filter['until'] as int?;
      final matches = [
        for (final event in events)
          if ((kinds == null || kinds.contains(event['kind'])) &&
              (until == null || (event['created_at'] as int) <= until))
            event,
      ];
      var limit = filter['limit'] as int?;
      final cap = maxLimit;
      if (cap != null && (limit == null || limit > cap)) limit = cap;
      if (limit != null && matches.length > limit) {
        final newest = [...matches]
          ..sort(
            (left, right) => (right['created_at'] as int).compareTo(
              left['created_at'] as int,
            ),
          );
        final kept = newest.take(limit).toSet();
        matches.retainWhere(kept.contains);
      }
      selected.addAll(matches);
    }
    return [
      for (final event in events)
        if (selected.contains(event)) event,
    ];
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await closeGate;
    await _messages.close();
  }
}

SafeNetworkClient _testNetwork(_ScriptedRelaySocket Function() socket) {
  return SafeNetworkClient.forTesting(
    Dio(),
    addressValidator: (_) async {},
    webSocketConnector: (_, _) async => socket(),
  );
}
