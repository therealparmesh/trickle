import 'dart:async';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:trickle/app/app_providers.dart';
import 'package:trickle/core/constants.dart';
import 'package:trickle/core/errors.dart';
import 'package:trickle/data/database/app_database.dart';
import 'package:trickle/data/network/safe_network_client.dart';
import 'package:trickle/data/repositories/episode_extras_repository.dart';
import 'package:trickle/data/security/private_feed_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase database;

  setUp(() async {
    database = AppDatabase.forTesting(NativeDatabase.memory());
    final now = DateTime.utc(2026, 8, 22);
    await database
        .into(database.feeds)
        .insert(
          FeedsCompanion.insert(
            id: 'podcast',
            title: 'Podcast',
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
            feedId: 'podcast',
            title: 'Episode',
            enclosureUrl: 'https://example.test/episode.mp3',
            discoveredAt: now,
          ),
        );
  });

  tearDown(() => database.close());

  EpisodeExtrasRepository repositoryFor(_TranscriptAdapter adapter) {
    final network = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = adapter,
      addressValidator: (_) async {},
    );
    addTearDown(network.close);
    return EpisodeExtrasRepository(database, network, PrivateFeedStore());
  }

  test('a late chapter response cannot replace a new chapter list', () async {
    await database
        .update(database.episodes)
        .write(
          const EpisodesCompanion(
            chaptersUrl: Value('https://example.test/old'),
          ),
        );
    final adapter = _TranscriptAdapter(
      '{"chapters":[{"title":"Obsolete","startTime":0}]}',
    );
    final repo = repositoryFor(adapter);
    adapter.beforeResponse = (_) async {
      await database
          .update(database.episodes)
          .write(
            const EpisodesCompanion(
              chaptersUrl: Value('https://example.test/new'),
            ),
          );
      await database
          .into(database.chapters)
          .insert(
            const Chapter(
              id: 'new',
              episodeId: 'episode',
              title: 'Replacement',
              startMs: 2000,
            ),
          );
    };
    expect(await repo.chapters('episode').first, isEmpty);
    expect(
      (await database.select(database.chapters).getSingle()).title,
      'Replacement',
    );
  });

  test('private extras never fetch without credentials or save results from an old sign-in', () async {
    FlutterSecureStorage.setMockInitialValues({});
    await database
        .update(database.feeds)
        .write(const FeedsCompanion(isPrivate: Value(true)));
    await database
        .update(database.episodes)
        .write(
          const EpisodesCompanion(
            chaptersUrl: Value('https://example.test/chapters.json'),
          ),
        );
    await _seedTranscript(database, mimeType: 'text/plain', suffix: 'txt');
    final adapter = _TranscriptAdapter('Old transcript');
    final repo = repositoryFor(adapter);
    await expectLater(
      repo.transcript('episode').first,
      throwsA(isA<FeedParseException>()),
    );
    await expectLater(
      repo.chapters('episode').first,
      throwsA(isA<FeedParseException>()),
    );
    expect(adapter.requests, 0);

    final ref = await PrivateFeedStore().save(
      PrivateFeedSecret(
        url: Uri.parse('https://example.test/feed'),
        headers: const {'Authorization': 'Bearer first'},
      ),
    );
    await database
        .update(database.feeds)
        .write(FeedsCompanion(credentialRef: Value(ref)));
    adapter.beforeResponse = (request) async {
      expect(request.headers['Authorization'], 'Bearer first');
      await database
          .update(database.feeds)
          .write(const FeedsCompanion(credentialRef: Value('next')));
    };
    expect(await repo.transcript('episode').first, isNull);
    expect(
      (await database.select(database.transcripts).getSingle()).content,
      isNull,
    );
    expect(adapter.requests, 1);
  });

  test('an open automatic transcript follows a replacement track', () async {
    final adapter = _TranscriptAdapter('Previous track');
    await _seedTranscript(database, mimeType: 'text/plain', suffix: 'txt');
    final container = ProviderContainer.test(
      overrides: [
        episodeExtrasProvider.overrideWithValue(repositoryFor(adapter)),
      ],
    );
    final replaced = Completer<void>();
    final provider = transcriptProvider(('episode', null));
    container.listen(provider, (_, next) {
      if (next.value?.plainText == 'Updated track' && !replaced.isCompleted) {
        replaced.complete();
      }
    });
    expect(
      (await container.read(provider.future))?.plainText,
      'Previous track',
    );
    adapter.body = 'Updated track';
    await database
        .update(database.transcripts)
        .write(
          const TranscriptsCompanion(
            id: Value('updated'),
            url: Value('https://example.test/replacement.txt'),
            content: Value(null),
          ),
        );
    await replaced.future.timeout(const Duration(seconds: 5));
    expect(adapter.requests, 2);
  });

  test('VTT transcripts retain seek times and use the local cache', () async {
    const body = '''
WEBVTT

00:00:01.250 --> 00:00:03.000
Opening signal

00:01:02.500 --> 00:01:05.000
Second <b>segment</b> &amp; signal
''';
    final adapter = _TranscriptAdapter(body);
    await _seedTranscript(database, mimeType: 'text/vtt', suffix: 'vtt');
    final repository = repositoryFor(adapter);

    final first = await repository.transcript('episode').first;
    final second = await repository.transcript('episode').first;

    expect(first?.segments.map((segment) => segment.startMs), [1250, 62500]);
    expect(first?.segments.map((segment) => segment.endMs), [3000, 65000]);
    expect(first?.segments.last.text, 'Second segment & signal');
    expect(first?.hasTiming, isTrue);
    expect(second?.plainText, first?.plainText);
    expect(adapter.requests, 1);
  });

  test('JSON transcripts preserve speakers and second-based timing', () async {
    final adapter = _TranscriptAdapter('''
      {"segments":[
        {"startTime":2.5,"endTime":4,"speaker":"Ada","body":"Hello"},
        {"start_time":5,"text":"World"}
      ]}
    ''');
    await _seedTranscript(
      database,
      mimeType: 'application/json',
      suffix: 'json',
    );
    final repository = repositoryFor(adapter);

    final transcript = await repository.transcript('episode').first;

    expect(transcript?.segments.first.startMs, 2500);
    expect(transcript?.segments.first.endMs, 4000);
    expect(transcript?.segments.first.speaker, 'Ada');
    expect(transcript?.plainText, 'Hello\n\nWorld');
  });

  test('JSON transcripts keep seconds units when startMs or endMs keys are present', () async {
    final adapter = _TranscriptAdapter('''
      {"segments":[
        {"startTime":12.5,"endTime":15,"startMs":null,"endMs":null,"body":"Null ms"},
        {"start":2.5,"end":4,"startMs":2500,"endMs":4000,"body":"Both"},
        {"startMs":1500,"endMs":3250,"body":"Ms only"}
      ]}
    ''');
    await _seedTranscript(
      database,
      mimeType: 'application/json',
      suffix: 'json',
    );
    final repository = repositoryFor(adapter);

    final transcript = await repository.transcript('episode').first;

    expect(transcript?.segments.map((segment) => segment.startMs), [
      12500,
      2500,
      1500,
    ]);
    expect(transcript?.segments.map((segment) => segment.endMs), [
      15000,
      4000,
      3250,
    ]);
  });

  test('automatic selection skips a broken JSON source and manual choice stays explicit', () async {
    final adapter = _TranscriptAdapter(
      'WEBVTT\n\n00:00:01.250 --> 00:00:03.000\nHello',
    );
    await _seedTranscript(
      database,
      mimeType: 'application/json',
      suffix: 'json',
    );
    await database
        .into(database.transcripts)
        .insert(
          TranscriptsCompanion.insert(
            id: 'vtt',
            episodeId: 'episode',
            url: 'https://example.test/captions.vtt',
            language: const Value('fr'),
            mimeType: const Value('text/vtt'),
          ),
        );
    final repo = repositoryFor(adapter);
    final options = await repo.transcriptOptions('episode').first;
    expect(options.map((option) => option.label), ['JSON', 'fr · VTT']);
    expect(
      (await repo.transcript('episode').first)?.segments.single.startMs,
      1250,
    );
    expect(adapter.requests, 2);
    expect((await repo.transcript('episode').first)?.plainText, 'Hello');
    expect(adapter.requests, 2);
    await expectLater(
      repo.transcript('episode', trackId: 'transcript').first,
      throwsA(isA<Exception>()),
    );
    expect(
      (await repo.transcript('episode', trackId: 'vtt').first)?.plainText,
      'Hello',
    );
    expect(adapter.requests, 3);
  });

  test('SubRip and signed SRT paths retain seek times', () async {
    final adapter = _TranscriptAdapter(
      '1\r\n00:00:02,250 --> 00:00:03,000\r\nHello',
    );
    final repo = repositoryFor(adapter);
    for (final (type, suffix) in [
      ('application/x-subrip', 'bin'),
      ('text/plain', 'srt?token=one'),
    ]) {
      await database.delete(database.transcripts).go();
      await _seedTranscript(database, mimeType: type, suffix: suffix);
      expect(
        (await repo.transcript('episode').first)?.segments.single.startMs,
        2250,
      );
    }
  });

  test(
    'an empty upstream response does not replace a readable cached transcript',
    () async {
      final adapter = _TranscriptAdapter('{"segments":[]}');
      await _seedTranscript(
        database,
        mimeType: 'application/json',
        suffix: 'json',
      );
      await database
          .update(database.transcripts)
          .write(const TranscriptsCompanion(content: Value('Saved text')));
      final repo = repositoryFor(adapter);
      expect((await repo.transcript('episode').first)?.plainText, 'Saved text');
      expect(
        (await database.select(database.transcripts).getSingle()).content,
        'Saved text',
      );
    },
  );

  test('a corrupt local transcript cache is fetched again', () async {
    final adapter = _TranscriptAdapter('Recovered transcript');
    await _seedTranscript(database, mimeType: 'text/plain', suffix: 'txt');
    await database
        .update(database.transcripts)
        .write(
          TranscriptsCompanion(
            content: const Value('trickle-transcript-v1:{broken'),
            fetchedAt: Value(DateTime.now().toUtc()),
          ),
        );
    final repository = repositoryFor(adapter);

    final transcript = await repository.transcript('episode').first;

    expect(transcript?.plainText, 'Recovered transcript');
    expect(adapter.requests, 1);
  });
}

Future<void> _seedTranscript(
  AppDatabase database, {
  required String mimeType,
  required String suffix,
}) {
  return database
      .into(database.transcripts)
      .insert(
        TranscriptsCompanion.insert(
          id: 'transcript',
          episodeId: 'episode',
          url: 'https://example.test/transcript.$suffix',
          mimeType: Value(mimeType),
        ),
      );
}

final class _TranscriptAdapter implements HttpClientAdapter {
  _TranscriptAdapter(this.body);

  String body;
  int requests = 0;
  Future<void> Function(RequestOptions)? beforeResponse;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests++;
    await beforeResponse?.call(options);
    if (options.uri.path.endsWith('.json') && body.startsWith('WEBVTT')) {
      return ResponseBody.fromString('Missing', 404);
    }
    return ResponseBody.fromString(body, 200);
  }

  @override
  void close({bool force = false}) {}
}
