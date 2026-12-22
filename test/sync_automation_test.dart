import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:trickle/core/constants.dart';
import 'package:trickle/data/database/app_database.dart';
import 'package:trickle/services/sync_coordinator.dart';

void main() {
  late AppDatabase database;

  setUp(() {
    database = AppDatabase.forTesting(NativeDatabase.memory());
  });

  tearDown(() => database.close());

  final now = DateTime.utc(2026, 7, 16);
  Future<void> seed(
    int count, {
    int limit = 1,
    bool autoDownload = true,
    bool autoQueue = false,
    bool applied = false,
  }) async {
    await database
        .into(database.feeds)
        .insert(
          FeedsCompanion.insert(
            id: 'feed',
            title: 'Feed',
            feedUrl: 'https://example.com/feed',
            autoDownload: Value(autoDownload),
            autoQueue: Value(autoQueue),
            autoDownloadLimit: Value(limit),
            createdAt: now,
            updatedAt: now,
          ),
        );
    for (var index = 0; index < count; index++) {
      await database
          .into(database.episodes)
          .insert(
            EpisodesCompanion.insert(
              id: 'episode-$index',
              feedId: 'feed',
              title: 'Episode $index',
              enclosureUrl: 'https://example.com/$index.mp3',
              publishedAt: Value(now.add(Duration(hours: index))),
              discoveredAt: now,
              automationApplied: Value(applied),
            ),
          );
    }
  }

  Future<void> addTransfer(
    int index,
    DownloadState status, {
    bool automatic = true,
  }) async {
    await database
        .into(database.mediaDownloads)
        .insert(
          MediaDownloadsCompanion.insert(
            episodeId: 'episode-$index',
            taskId: 'task-$index',
            automatic: Value(automatic),
            status: Value(status.index),
            updatedAt: now,
          ),
        );
  }

  test(
    'download retries respect the limit and do not restore a cleared queue',
    () async {
      await seed(4, limit: 2, autoQueue: true);
      final downloaded = <String>[];
      Future<void> run({required bool canDownload}) => applyPodcastAutomation(
        database: database,
        canStartDownload: () => canDownload,
        downloadEpisode: (id) async => downloaded.add(id),
      );
      await run(canDownload: false);
      final staged = await (database.select(
        database.pendingQueueAdds,
      )..orderBy([(row) => OrderingTerm.asc(row.sortKey)])).get();
      expect(staged.map((row) => row.episodeId), [
        'episode-3',
        'episode-2',
        'episode-1',
        'episode-0',
      ]);
      expect(downloaded, isEmpty);

      // Clear the queue, then try a stale request from another refresh as well
      // as a new refresh that can retry the downloads.
      await database.delete(database.pendingQueueAdds).go();
      await database.stageAutomaticQueueAdditions(['episode-3']);
      await run(canDownload: true);
      expect(await database.select(database.pendingQueueAdds).get(), isEmpty);
      expect(downloaded, ['episode-3', 'episode-2']);
      expect(
        (await database.select(database.episodes).get()).where(
          (row) => !row.automationApplied,
        ),
        isEmpty,
      );
    },
  );

  test('failed queue staging rolls back its batch and can retry', () async {
    await seed(2, autoQueue: true, autoDownload: false);
    await database.customStatement('''
        CREATE TRIGGER reject_queue_stage BEFORE INSERT ON pending_queue_adds
        WHEN NEW.episode_id = 'episode-0'
        BEGIN SELECT RAISE(ABORT, 'queue unavailable'); END
      ''');
    await applyPodcastAutomation(
      database: database,
      downloadEpisode: (_) async {},
    );

    expect(await database.select(database.pendingQueueAdds).get(), isEmpty);
    expect(
      (await database.select(database.episodes).get()).where(
        (row) => row.automationApplied || row.queueAutomationApplied,
      ),
      isEmpty,
    );
    await database.customStatement('DROP TRIGGER reject_queue_stage');
    await applyPodcastAutomation(
      database: database,
      downloadEpisode: (_) async {},
    );
    expect(
      await database.select(database.pendingQueueAdds).get(),
      hasLength(2),
    );
  });

  test('pending automation retries failed and canceled transfers beyond the new item limit', () async {
    await seed(3);
    await addTransfer(0, DownloadState.failed);
    await addTransfer(1, DownloadState.canceled);
    final retried = <String>[];

    await applyPodcastAutomation(
      database: database,
      downloadEpisode: (id) async => retried.add(id),
    );

    expect(retried, ['episode-2', 'episode-1', 'episode-0']);
    expect(
      (await database.select(database.episodes).get()).every(
        (episode) => episode.automationApplied,
      ),
      isTrue,
    );
  });

  test('after automation only failed automatic transfers retry without restaging the queue', () async {
    await seed(3, autoQueue: true, applied: true);
    await addTransfer(0, DownloadState.failed, automatic: false);
    await addTransfer(1, DownloadState.failed);
    await addTransfer(2, DownloadState.canceled);
    final retried = <String>[];
    await applyPodcastAutomation(
      database: database,
      downloadEpisode: (id) async => retried.add(id),
    );
    expect(retried, ['episode-1']);
    expect(await database.select(database.pendingQueueAdds).get(), isEmpty);
  });

  test('retryable automatic download failure stays pending', () async {
    await seed(1);
    await addTransfer(0, DownloadState.failed);
    final attempts = <String>[];
    await applyPodcastAutomation(
      database: database,
      downloadEpisode: (id) async {
        attempts.add(id);
        throw StateError('enqueue failed');
      },
    );
    expect(attempts, ['episode-0']);
    expect(
      (await database.episodeById('episode-0'))!.automationApplied,
      isFalse,
    );
  });

  test('played episodes are skipped by automation and retire failed automatic retries', () async {
    await seed(3, limit: 1, autoQueue: true);
    await (database.update(database.episodes)
          ..where((row) => row.id.equals('episode-2')))
        .write(const EpisodesCompanion(played: Value(true)));
    await (database.update(
      database.episodes,
    )..where((row) => row.id.equals('episode-0'))).write(
      const EpisodesCompanion(
        played: Value(true),
        automationApplied: Value(true),
      ),
    );
    await addTransfer(0, DownloadState.failed);
    final downloaded = <String>[];

    await applyPodcastAutomation(
      database: database,
      downloadEpisode: (id) async => downloaded.add(id),
    );

    expect(downloaded, ['episode-1']);
    expect(
      (await database.select(database.pendingQueueAdds).get()).map(
        (row) => row.episodeId,
      ),
      ['episode-1'],
    );
    expect(
      (await database.episodeById('episode-2'))!.automationApplied,
      isTrue,
    );
    expect(
      (await database.select(database.mediaDownloads).getSingle()).automatic,
      isFalse,
    );

    // Played-only pending work still marks automation applied and retires retries.
    await database
        .into(database.episodes)
        .insert(
          EpisodesCompanion.insert(
            id: 'episode-3',
            feedId: 'feed',
            title: 'Episode 3',
            enclosureUrl: 'https://example.com/3.mp3',
            publishedAt: Value(now.add(const Duration(hours: 3))),
            discoveredAt: now,
            played: const Value(true),
          ),
        );
    await addTransfer(3, DownloadState.failed);
    await applyPodcastAutomation(
      database: database,
      downloadEpisode: (id) async => downloaded.add(id),
    );

    expect(downloaded, ['episode-1']);
    expect(
      (await database.episodeById('episode-3'))!.automationApplied,
      isTrue,
    );
    final retired = await (database.select(
      database.mediaDownloads,
    )..where((row) => row.episodeId.equals('episode-3'))).getSingle();
    expect(retired.automatic, isFalse);
  });
}
