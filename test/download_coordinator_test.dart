import 'dart:async';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:trickle/core/constants.dart';
import 'package:trickle/core/errors.dart';
import 'package:trickle/data/database/app_database.dart';
import 'package:trickle/data/network/safe_network_client.dart';
import 'package:trickle/data/repositories/playback_source_resolver.dart';
import 'package:trickle/data/repositories/settings_repository.dart';
import 'package:trickle/data/security/private_feed_store.dart';
import 'package:trickle/features/downloads/download_coordinator.dart';
import 'package:trickle/services/sync_coordinator.dart';

import 'support/secondary_device_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const connectivity = MethodChannel('dev.fluttercommunity.plus/connectivity');
  const connectivityEvents = MethodChannel(
    'dev.fluttercommunity.plus/connectivity_status',
  );
  const diskSpace = MethodChannel('storage_space');
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  const totalBytes = 100000 * 1024 * 1024;
  late Directory directory;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('trickle-download-');
    messenger.setMockMethodCallHandler(
      pathProvider,
      (_) async => directory.path,
    );
    messenger.setMockMethodCallHandler(connectivity, (_) async => ['wifi']);
    messenger.setMockMethodCallHandler(connectivityEvents, (_) async => null);
    messenger.setMockMethodCallHandler(diskSpace, (_) async => totalBytes);
  });
  tearDown(() async {
    for (final channel in [
      pathProvider,
      connectivity,
      connectivityEvents,
      diskSpace,
    ]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
    await directory.delete(recursive: true);
  });

  Future<MediaDownload> waitForDownload(
    AppDatabase database,
    DownloadState state,
  ) => database
      .select(database.mediaDownloads)
      .watchSingle()
      .firstWhere((row) => row.status == state.index)
      .timeout(const Duration(seconds: 5));

  (AppDatabase, _FakeDownloader, DownloadCoordinator) createDownloads({
    _MediaAdapter? media,
  }) {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final network = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = media ?? _MediaAdapter(),
      addressValidator: (_) async {
        if (media == null) throw StateError('Unexpected media request');
      },
    );
    final downloader = _FakeDownloader();
    final coordinator = DownloadCoordinator(
      database: database,
      sources: PlaybackSourceResolver(database, PrivateFeedStore(), network),
      settings: SettingsRepository(database),
      downloader: downloader,
    );
    addTearDown(() async {
      await coordinator.dispose();
      await downloader.dispose();
      await database.close();
      network.close();
    });
    return (database, downloader, coordinator);
  }

  test(
    'startup can retry and respects failed, finished and removed downloads',
    () async {
      final (database, downloader, coordinator) = createDownloads();
      final now = DateTime.utc(2026, 9, 20);
      await database
          .into(database.feeds)
          .insert(
            FeedsCompanion.insert(
              id: 'feed',
              title: 'Feed',
              feedUrl: 'https://example.test/feed',
              createdAt: now,
              updatedAt: now,
            ),
          );
      final tasks = [
        for (final id in ['refused', 'restarted', 'finished', 'removed'])
          DownloadTask(
            taskId: id,
            url: 'https://example.test/$id.mp3',
            group: 'media',
            metaData: id,
          ),
      ];
      for (final task in tasks) {
        await database
            .into(database.episodes)
            .insert(
              EpisodesCompanion.insert(
                id: task.metaData,
                feedId: 'feed',
                title: task.metaData,
                enclosureUrl: task.url,
                discoveredAt: now,
              ),
            );
        await database
            .into(database.mediaDownloads)
            .insert(
              MediaDownloadsCompanion.insert(
                episodeId: task.metaData,
                taskId: task.taskId,
                status: Value(DownloadState.running.index),
                bytesDownloaded: const Value(512),
                totalBytes: const Value(1024),
                updatedAt: now,
              ),
            );
        downloader.records.saved.add(
          TaskRecord(task, TaskStatus.running, 0.5, 1024),
        );
      }
      final recovering = Completer<void>();
      final finishRecovery = Completer<void>();
      downloader.recover = () async {
        recovering.complete();
        await finishRecovery.future;
        return ([tasks[1], tasks[3]], [tasks[0], tasks[2]]);
      };
      downloader.beforeStart = () async => throw StateError('unavailable');
      await expectLater(coordinator.initialize(), throwsStateError);
      final starting = Completer<void>();
      final finishStartup = Completer<void>();
      downloader.beforeStart = () {
        starting.complete();
        return finishStartup.future;
      };
      final initialize = runZoned(
        coordinator.initialize,
        zoneSpecification: ZoneSpecification(
          createTimer: (_, parent, zone, duration, callback) =>
              parent.createTimer(
                zone,
                duration == interruptedDownloadRecoveryDelay
                    ? Duration.zero
                    : duration,
                callback,
              ),
        ),
      );
      await starting.future;
      final cleanup = coordinator.cleanupPlayed();
      finishStartup.complete();
      await Future.wait([initialize, cleanup])
          .timeout(const Duration(seconds: 5));
      expect(downloader.implicitRecovery, isFalse);
      try {
        await recovering.future.timeout(const Duration(seconds: 3));
        final canReschedule = downloader.canReschedule!;
        expect(await canReschedule(tasks[1]), isTrue);
        // A newer terminal update must win over the failed recovery snapshot.
        await (database.update(
          database.mediaDownloads,
        )..where((row) => row.taskId.equals('finished'))).write(
          MediaDownloadsCompanion(status: Value(DownloadState.complete.index)),
        );
        await coordinator.delete('removed');
        expect(await canReschedule(tasks[2]), isFalse);
        expect(await canReschedule(tasks[3]), isFalse);
      } finally {
        finishRecovery.complete();
      }
      await coordinator.dispose();
      final downloads = {
        for (final row in await database.select(database.mediaDownloads).get())
          row.taskId: row,
      };
      expect(downloads.map((id, row) => MapEntry(id, row.status)), {
        'refused': DownloadState.failed.index,
        'restarted': DownloadState.running.index,
        'finished': DownloadState.complete.index,
      });
      expect(downloads['refused']?.bytesDownloaded, 0);
      expect(downloads['refused']?.totalBytes, isNull);
      expect(downloads['restarted']?.bytesDownloaded, 512);
      expect(downloader.cancellations, ['removed', 'removed']);
    },
  );

  test('download actions follow confirmed task status', () async {
    final (database, downloader, coordinator) = createDownloads();
    await coordinator.initialize();
    final now = DateTime.utc(2026, 9, 20);
    await database
        .into(database.feeds)
        .insert(
          FeedsCompanion.insert(
            id: 'feed',
            title: 'Feed',
            feedUrl: 'https://example.test/feed',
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
            title: 'Episode',
            enclosureUrl: 'https://example.test/audio.mp3',
            discoveredAt: now,
          ),
        );

    // A request still waiting in the native queue has nothing to pause yet.
    await database
        .into(database.mediaDownloads)
        .insert(
          MediaDownloadsCompanion.insert(
            episodeId: 'episode',
            taskId: 'queued',
            status: Value(DownloadState.queued.index),
            updatedAt: now,
          ),
        );
    await coordinator.pause('episode');
    expect(downloader.pauseRequests, isEmpty);

    for (final delete in [false, true]) {
      await database
          .into(database.mediaDownloads)
          .insertOnConflictUpdate(
            MediaDownloadsCompanion.insert(
              episodeId: 'episode',
              taskId: 'old',
              status: Value(DownloadState.running.index),
              updatedAt: now,
            ),
          );
      final started = Completer<void>();
      final resume = Completer<void>();
      downloader.beforeMutation = (_) async {
        started.complete();
        await resume.future;
      };
      final pending = delete
          ? coordinator.delete('episode')
          : coordinator.pause('episode');
      await started.future;
      await database
          .update(database.mediaDownloads)
          .write(const MediaDownloadsCompanion(taskId: Value('new')));
      resume.complete();
      await pending;
      final current = await database
          .select(database.mediaDownloads)
          .getSingle();
      expect(current.taskId, 'new');
      expect(current.status, DownloadState.running.index);

      downloader.beforeMutation = null;
      if (delete) {
        await coordinator.delete('episode');
        expect(await database.select(database.mediaDownloads).get(), isEmpty);
      } else {
        final task = await downloader.taskForId('new') as DownloadTask;
        await coordinator.pause('episode');
        expect(
          (await database.select(database.mediaDownloads).getSingle()).status,
          DownloadState.running.index,
        );
        // Android has accepted the pause request but has not yet saved
        // resume data. A premature Resume must leave the original task alone.
        await coordinator.resume('episode');
        expect(downloader.resumeRequests, isEmpty);
        final paused = waitForDownload(database, DownloadState.paused);
        downloader.events.add(TaskStatusUpdate(task, TaskStatus.paused));
        await paused;

        final resuming = Completer<void>();
        final finishResume = Completer<void>();
        downloader.beforeMutation = (_) async {
          resuming.complete();
          await finishResume.future;
        };
        final resume = coordinator.resume('episode');
        await resuming.future;
        // The task can finish before its native Resume call returns.
        final file = File('${directory.path}/media/finished.mp3');
        await file.parent.create();
        await file.writeAsBytes([0x49, 0x44, 0x33]);
        final completed = waitForDownload(database, DownloadState.complete);
        final finishedTask = DownloadTask(
          taskId: task.taskId,
          url: task.url,
          metaData: task.metaData,
          filename: 'finished.mp3',
          directory: file.parent.path,
          baseDirectory: BaseDirectory.root,
          group: 'media',
        );
        downloader.events.add(
          TaskStatusUpdate(finishedTask, TaskStatus.complete),
        );
        try {
          await completed;
        } finally {
          finishResume.complete();
          await resume;
        }
        downloader.events.add(TaskProgressUpdate(finishedTask, 0.5, 1024));
        final processed = Completer<void>();
        downloader.records.beforeDelete = (id) async {
          if (id == finishedTask.taskId && !processed.isCompleted) {
            processed.complete();
          }
        };
        // Retire the first completion record before using the late failure as
        // a barrier for the progress event in the task-update stream.
        downloader.records.events.add(
          TaskRecord(finishedTask, TaskStatus.complete, 1, 3),
        );
        await processed.future.timeout(const Duration(seconds: 3));
        final lateFailure = Completer<void>();
        downloader.records.beforeDelete = (id) async {
          if (id == finishedTask.taskId && !lateFailure.isCompleted) {
            lateFailure.complete();
          }
        };
        downloader.records.events.add(
          TaskRecord(finishedTask, TaskStatus.failed, 0, -1),
        );
        downloader.events.add(
          TaskStatusUpdate(finishedTask, TaskStatus.failed),
        );
        await lateFailure.future.timeout(const Duration(seconds: 3));
        downloader.records.beforeDelete = null;
        final row = await database.select(database.mediaDownloads).getSingle();
        expect(row.status, DownloadState.complete.index);
        expect(row.bytesDownloaded, 3);
        expect(row.totalBytes, 3);
        expect(await file.exists(), isTrue);
      }
    }

    await database
        .into(database.mediaDownloads)
        .insert(
          MediaDownloadsCompanion.insert(
            episodeId: 'episode',
            taskId: 'old',
            status: Value(DownloadState.running.index),
            updatedAt: now,
          ),
        );
    final checkingDisk = Completer<void>();
    final resumeDiskCheck = Completer<void>();
    messenger.setMockMethodCallHandler(diskSpace, (call) async {
      if (call.method == 'getFreeSpace') {
        checkingDisk.complete();
        await resumeDiskCheck.future;
        return 0;
      }
      return 100000 * 1024 * 1024;
    });
    downloader.events.add(
      TaskProgressUpdate(
        DownloadTask(
          taskId: 'old',
          url: 'https://example.test/audio.mp3',
          metaData: 'episode',
        ),
        0.5,
        1024,
      ),
    );
    await checkingDisk.future;
    downloader.cancellations.clear();
    await database
        .update(database.mediaDownloads)
        .write(const MediaDownloadsCompanion(taskId: Value('new')));
    final settled = database
        .select(database.mediaDownloads)
        .watchSingle()
        .firstWhere(
          (row) =>
              row.taskId == 'new' && row.status == DownloadState.paused.index,
        );
    downloader.events.add(
      TaskStatusUpdate(
        DownloadTask(
          taskId: 'new',
          url: 'https://example.test/audio.mp3',
          metaData: 'episode',
        ),
        TaskStatus.paused,
      ),
    );
    resumeDiskCheck.complete();
    final current = await settled;
    expect(current.bytesDownloaded, 0);
    expect(current.totalBytes, isNull);
    expect(downloader.cancellations, isEmpty);

    final resuming = Completer<void>();
    final finishResume = Completer<void>();
    downloader.cancellations.clear();
    downloader.beforeMutation = (_) async {
      resuming.complete();
      await finishResume.future;
    };
    final resume = coordinator.resume('episode');
    await resuming.future;
    try {
      downloader.beforeMutation = null;
      await coordinator.delete('episode');
    } finally {
      finishResume.complete();
      await resume;
    }
    expect(await database.select(database.mediaDownloads).get(), isEmpty);
    // Delete may cancel before the native Resume has finished enqueueing.
    expect(downloader.cancellations, ['new', 'new']);
  });

  test('automatic downloads retry temporary storage failures', () async {
    int? freeBytes;
    messenger.setMockMethodCallHandler(diskSpace, (call) async {
      if (call.method == 'getTotalSpace') return totalBytes;
      return freeBytes ?? (throw PlatformException(code: 'NO_SPACE_INFO'));
    });
    final (database, downloader, coordinator) = createDownloads(
      media: _MediaAdapter(),
    );
    final now = DateTime.utc(2026, 9, 20);
    await database
        .into(database.feeds)
        .insert(
          FeedsCompanion.insert(
            id: 'feed',
            title: 'Feed',
            feedUrl: 'https://example.test/feed',
            autoDownload: const Value(true),
            createdAt: now,
            updatedAt: now,
          ),
        );
    for (final (id, extension) in [('audio', 'mp3'), ('stream', 'm3u8')]) {
      await database
          .into(database.episodes)
          .insert(
            EpisodesCompanion.insert(
              id: id,
              feedId: 'feed',
              title: id,
              enclosureUrl: 'https://example.test/$id.$extension',
              discoveredAt: now,
            ),
          );
    }
    Future<void> refresh() => applyPodcastAutomation(
      database: database,
      downloadEpisode: (id) => coordinator.startDownload(id, automatic: true),
    );

    await expectLater(
      coordinator.startDownload('audio'),
      throwsA(
        isA<DownloadException>().having(
          (error) => error.message,
          'message',
          'Couldn’t check available storage.',
        ),
      ),
    );
    freeBytes = totalBytes ~/ 20 - 1;
    await refresh();
    expect(downloader.enqueued, isEmpty);
    expect((await database.episodeById('audio'))?.automationApplied, isFalse);
    expect((await database.episodeById('stream'))?.automationApplied, isTrue);

    await coordinator.initialize();
    freeBytes = totalBytes ~/ 20;
    await refresh();
    expect(
      (await database.select(database.mediaDownloads).getSingle()).episodeId,
      'audio',
    );
    expect((await database.episodeById('audio'))?.automationApplied, isTrue);

    // The native transfer only discovers the size after enqueue.
    final task = downloader.enqueued.single;
    final failed = waitForDownload(database, DownloadState.failed);
    downloader.events.add(TaskProgressUpdate(task, 0.1, 10000000));
    expect((await failed).automatic, isTrue);
    downloader.events.add(TaskStatusUpdate(task, TaskStatus.canceled));
    freeBytes = totalBytes ~/ 2;
    await refresh();
    expect(downloader.enqueued, hasLength(2));
    expect(downloader.enqueued.last.taskId, isNot(task.taskId));
    await refresh();
    expect(downloader.enqueued, hasLength(2));
    await coordinator.delete('audio');
    await coordinator.startDownload('audio', automatic: true);
    expect(downloader.enqueued, hasLength(2));
    expect(await database.select(database.mediaDownloads).get(), isEmpty);
  });

  test('a pending refresh leaves a new manual transfer alone', () async {
    final (database, downloader, coordinator) = createDownloads(
      media: _MediaAdapter(),
    );
    await database.customStatement(
      "INSERT INTO feeds(id,title,feed_url,auto_download,created_at,updated_at) "
      "VALUES ('feed','Feed','https://example.test/feed',1,1,1)",
    );
    await database.customStatement(
      "INSERT INTO episodes(id,feed_id,title,enclosure_url,discovered_at) "
      "VALUES ('episode','feed','Episode','https://example.test/episode.mp3',1)",
    );
    await applyPodcastAutomation(
      database: database,
      downloadEpisode: (id) async {
        // A manual transfer fails after the refresh chose its candidates.
        await coordinator.startDownload(id);
        final failed = waitForDownload(database, DownloadState.failed);
        downloader.events.add(
          TaskStatusUpdate(downloader.enqueued.single, TaskStatus.failed),
        );
        await failed;
        await coordinator.startDownload(id, automatic: true);
      },
    );
    final row = await database.select(database.mediaDownloads).getSingle();
    expect(row.automatic, isFalse);
    expect(row.status, DownloadState.failed.index);
    expect(row.taskId, downloader.enqueued.single.taskId);
    expect((await database.episodeById('episode'))!.automationApplied, isTrue);
  });

  Future<String> seedPrivateEpisode(AppDatabase database) async {
    FlutterSecureStorage.setMockInitialValues({});
    final store = PrivateFeedStore();
    final credential = await store.save(
      PrivateFeedSecret(
        url: Uri.parse('https://example.test/feed'),
        headers: const {'Authorization': 'Bearer original'},
      ),
    );
    await store.saveMediaUrl(
      'episode',
      Uri.parse('https://example.test/media'),
    );
    await database.customStatement(
      "INSERT INTO feeds(id,title,feed_url,is_private,credential_ref,auto_download,created_at,updated_at) "
      "VALUES ('feed','Feed','private://feed',1,?,1,1,1)",
      [credential],
    );
    await database.customStatement(
      "INSERT INTO episodes(id,feed_id,title,enclosure_url,discovered_at) "
      "VALUES ('episode','feed','Episode','private-media://episode',1)",
    );
    return credential;
  }

  test(
    'downloads check access on start and retry and reject stream playlists',
    () async {
      final media = _MediaAdapter();
      final (database, downloader, coordinator) = createDownloads(media: media);
      final credential = await seedPrivateEpisode(database);
      Future<void> changeSignIn() async {
        await database
            .update(database.feeds)
            .write(const FeedsCompanion(credentialRef: Value('replacement')));
      }

      media.beforeResponse = changeSignIn;
      await expectLater(
        coordinator.startDownload('episode'),
        throwsA(isA<NetworkException>()),
      );
      expect(downloader.enqueued, isEmpty);
      expect(await database.select(database.mediaDownloads).get(), isEmpty);

      await database
          .update(database.feeds)
          .write(FeedsCompanion(credentialRef: Value(credential)));
      media.beforeResponse = null;
      media.contentType = 'application/vnd.apple.mpegurl';
      await expectLater(
        coordinator.startDownload('episode'),
        throwsA(isA<UnsupportedDownloadException>()),
      );
      expect(downloader.enqueued, isEmpty);

      // Retiring the previous native task can also outlast this sign-in.
      media.contentType = 'audio/mpeg';
      await database
          .into(database.mediaDownloads)
          .insert(
            MediaDownloadsCompanion.insert(
              episodeId: 'episode',
              taskId: 'previous',
              status: Value(DownloadState.failed.index),
              updatedAt: DateTime.now().toUtc(),
            ),
          );
      downloader.beforeMutation = (_) => changeSignIn();
      await expectLater(
        coordinator.resume('episode'),
        throwsA(isA<NetworkException>()),
      );
      expect(downloader.cancellations, ['previous']);
      expect(downloader.enqueued, isEmpty);
      expect(
        (await database.select(database.mediaDownloads).getSingle()).status,
        DownloadState.failed.index,
      );
    },
  );

  test('resuming after a sign-in change replaces the request without an automatic retry', () async {
    final media = _MediaAdapter();
    final (database, downloader, coordinator) = createDownloads(media: media);
    await seedPrivateEpisode(database);
    await applyPodcastAutomation(
      database: database,
      downloadEpisode: (id) => coordinator.startDownload(id, automatic: true),
    );
    final original = downloader.enqueued.single;
    expect(original.headers['Authorization'], 'Bearer original');
    Future<void> transition(TaskStatus status, DownloadState expected) async {
      final updated = waitForDownload(database, expected);
      downloader.events.add(TaskStatusUpdate(original, status));
      await updated;
    }

    await transition(TaskStatus.paused, DownloadState.paused);
    await coordinator.resume('episode');
    expect(downloader.resumeRequests, [original.taskId]);
    await transition(TaskStatus.running, DownloadState.running);
    await transition(TaskStatus.paused, DownloadState.paused);

    final replacement = await PrivateFeedStore().save(
      PrivateFeedSecret(
        url: Uri.parse('https://example.test/feed'),
        headers: const {'Authorization': 'Bearer replacement'},
      ),
    );
    await database
        .update(database.feeds)
        .write(FeedsCompanion(credentialRef: Value(replacement)));
    // A refresh must not see a failed transfer and retry it while the
    // replacement request is still being checked.
    final retries = <String>[];
    media.beforeResponse = () => applyPodcastAutomation(
      database: database,
      downloadEpisode: (id) async => retries.add(id),
    );
    await coordinator.resume('episode');
    expect(retries, isEmpty);
    expect(downloader.resumeRequests, [original.taskId]);
    expect(
      downloader.enqueued.last.headers['Authorization'],
      'Bearer replacement',
    );
  });

  test('foreground and background workers only enqueue one download', () async {
    final file = File('${directory.path}/library.sqlite');
    final database = AppDatabase.forTesting(NativeDatabase(file));
    final backgroundDatabase = SecondaryDeviceDatabase.worker(file);
    final bothResolving = Completer<void>();
    final finishResolving = Completer<void>();
    var requests = 0;
    final network = SafeNetworkClient.forTesting(
      Dio()..httpClientAdapter = _MediaAdapter(),
      addressValidator: (_) async {
        if (++requests == 2) bothResolving.complete();
        await finishResolving.future;
      },
    );
    final foreground = _FakeDownloader();
    final background = _FakeDownloader();
    DownloadCoordinator coordinatorFor(
      AppDatabase database,
      _FakeDownloader downloader,
    ) => DownloadCoordinator(
      database: database,
      sources: PlaybackSourceResolver(database, PrivateFeedStore(), network),
      settings: SettingsRepository(database),
      downloader: downloader,
    );
    final manual = coordinatorFor(database, foreground);
    final automatic = coordinatorFor(backgroundDatabase, background);
    addTearDown(() async {
      await manual.dispose();
      await automatic.dispose();
      await foreground.dispose();
      await background.dispose();
      network.close();
      await backgroundDatabase.close();
      await database.close();
    });
    final now = DateTime.utc(2026, 9, 20);
    await database
        .into(database.feeds)
        .insert(
          FeedsCompanion.insert(
            id: 'feed',
            title: 'Feed',
            feedUrl: 'https://example.test/feed',
            autoDownload: const Value(true),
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
            title: 'Episode',
            enclosureUrl: 'https://example.test/audio.mp3',
            discoveredAt: now,
          ),
        );
    await Future.wait([manual.initialize(), automatic.initialize()]);
    await expectLater(
      automatic.startDownload(
        'episode',
        automatic: true,
        remainingNetworkTime: () => Duration.zero,
      ),
      throwsA(isA<NetworkException>()),
    );
    expect(requests, 0);
    expect(await database.select(database.mediaDownloads).get(), isEmpty);

    final startManual = manual.startDownload('episode');
    final startAutomatic = automatic.startDownload('episode', automatic: true);
    await bothResolving.future;
    finishResolving.complete();
    await Future.wait([startManual, startAutomatic]);

    final task = [...foreground.enqueued, ...background.enqueued].single;
    expect(
      (await database.select(database.mediaDownloads).getSingle()).taskId,
      task.taskId,
    );
    await manual.startDownload('episode');
    expect(requests, 2);

    // Playback can discover an invalid local file after startup. Retrying
    // must retain the task identity until it claims the replacement.
    final unusable = File('${directory.path}/media/invalid.mp3');
    await unusable.create(recursive: true);
    await database
        .update(database.mediaDownloads)
        .write(
          MediaDownloadsCompanion(
            status: Value(DownloadState.complete.index),
            filePath: const Value('media/invalid.mp3'),
          ),
        );
    final resolver = PlaybackSourceResolver(
      database,
      PrivateFeedStore(),
      network,
    );
    expect(
      (await resolver.resolve((await database.episodeById('episode'))!))
          .isLocal,
      isFalse,
    );
    final settings = SettingsRepository(database);
    await settings.setAutoDelete(AutoDeletePolicy.immediately);
    await database
        .into(database.playbackProgresses)
        .insert(
          PlaybackProgressesCompanion.insert(
            episodeId: 'episode',
            completed: const Value(true),
            completedAt: Value(now),
            updatedAt: now,
          ),
        );
    await manual.resume('episode');
    final retried = await database.select(database.mediaDownloads).getSingle();
    expect(retried.taskId, isNot(task.taskId));
    expect(retried.status, DownloadState.queued.index);
    expect(retried.filePath, isNull);
    expect(await unusable.exists(), isFalse);

    final retryTask = foreground.enqueued.last as DownloadTask;
    final downloaded = File('${directory.path}/media/${retryTask.filename}');
    await downloaded.writeAsBytes([0x49, 0x44, 0x33]);
    final complete = waitForDownload(database, DownloadState.complete);
    foreground.events.add(TaskStatusUpdate(retryTask, TaskStatus.complete));
    expect((await complete).keep, isTrue);
    await manual.cleanupPlayed();
    expect(await downloaded.exists(), isTrue);
    await manual.setKeep('episode', false);
    expect(await database.select(database.mediaDownloads).get(), isEmpty);
    expect(await downloaded.exists(), isFalse);
  });

  test(
    'played-download cleanup rechecks retention and handles late arrivals',
    () async {
      final (database, downloader, coordinator) = createDownloads();
      final settings = SettingsRepository(database);
      await coordinator.initialize();
      final now = DateTime.now().toUtc().subtract(const Duration(days: 2));
      await database
          .into(database.feeds)
          .insert(
            FeedsCompanion.insert(
              id: 'feed',
              title: 'Feed',
              feedUrl: 'https://example.test/feed',
              createdAt: now,
              updatedAt: now,
            ),
          );
      Future<void> addCompletedDownload(String id, DateTime completedAt) async {
        await database
            .into(database.episodes)
            .insert(
              EpisodesCompanion.insert(
                id: id,
                feedId: 'feed',
                title: id,
                enclosureUrl: 'https://example.test/$id.mp3',
                discoveredAt: now,
              ),
            );
        await database
            .into(database.playbackProgresses)
            .insert(
              PlaybackProgressesCompanion.insert(
                episodeId: id,
                completed: const Value(true),
                completedAt: Value(completedAt),
                updatedAt: completedAt,
              ),
            );
        await database
            .into(database.mediaDownloads)
            .insert(
              MediaDownloadsCompanion.insert(
                episodeId: id,
                taskId: id,
                status: Value(DownloadState.complete.index),
                updatedAt: now,
              ),
            );
      }

      const initial = ['first', 'second', 'third'];
      for (final id in initial) {
        await addCompletedDownload(id, now);
      }
      final cleaning = Completer<String>();
      final continueCleanup = Completer<void>();
      Future<void> waitForKeepChange(String taskId) async {
        if (!cleaning.isCompleted) cleaning.complete(taskId);
        await continueCleanup.future;
      }

      downloader.beforeMutation = waitForKeepChange;
      downloader.records.beforeDelete = waitForKeepChange;
      final cleanup = coordinator.cleanupPlayed();
      final first = await cleaning.future;
      final remaining = initial.where((id) => id != first).toList();
      final keep = remaining.first;
      try {
        await coordinator.setKeep(keep, true);
        await settings.setAutoDelete(AutoDeletePolicy.after1Week);
        // This download finishes after the first pass reads its candidates.
        await addCompletedDownload(
          'late',
          now.subtract(const Duration(days: 6)),
        );
      } finally {
        continueCleanup.complete();
      }
      await Future.wait([cleanup, coordinator.cleanupPlayed()]);

      final retained = await database.select(database.mediaDownloads).get();
      expect(
        {for (final row in retained) row.episodeId: row.keep},
        {keep: true, remaining.last: false},
      );
      expect(await coordinator.removePlayedDownloads(), 1);
      await settings.setAutoDelete(AutoDeletePolicy.immediately);
      await coordinator.setKeep(keep, false);
      expect(await database.select(database.mediaDownloads).get(), isEmpty);
    },
  );

  test('recovery clears abandoned files and byte counts but preserves resumable tasks', () async {
    final (db, downloader, coordinator) = createDownloads();
    await db.customStatement(
      "INSERT INTO feeds(id,title,feed_url,created_at,updated_at) VALUES ('feed','Feed','https://example.test',1,1)",
    );
    final states = {
      TaskStatus.canceled: DownloadState.canceled,
      TaskStatus.failed: DownloadState.failed,
      TaskStatus.notFound: DownloadState.failed,
      TaskStatus.waitingToRetry: DownloadState.running,
      TaskStatus.paused: DownloadState.paused,
    };
    for (final status in states.keys) {
      final id = status.name;
      final task = DownloadTask(
        taskId: id,
        metaData: id,
        group: 'media',
        url: 'https://example.test/$id.mp3',
      );
      final path = 'media/$id.mp3';
      final file = File('${directory.path}/$path');
      await file.create(recursive: true);
      await file.writeAsBytes([1, 2, 3]);
      await db.customStatement(
        "INSERT INTO episodes(id,feed_id,title,enclosure_url,discovered_at) VALUES (?,'feed',?,?,1)",
        [id, id, task.url],
      );
      await db.customStatement(
        "INSERT INTO media_downloads(episode_id,task_id,file_path,bytes_downloaded,total_bytes,updated_at) VALUES (?,?,?,3,6,1)",
        [id, id, path],
      );
      downloader.records.saved.add(TaskRecord(task, status, 0.5, 6));
    }
    await coordinator.initialize();
    final rows = await db.select(db.mediaDownloads).get();
    expect(rows, hasLength(states.length));
    for (final row in rows) {
      final status = TaskStatus.values.byName(row.taskId);
      final retained =
          status == TaskStatus.waitingToRetry || status == TaskStatus.paused;
      final path = 'media/${row.taskId}.mp3';
      expect(row.status, states[status]!.index);
      expect(row.filePath, retained ? path : null);
      expect(await File('${directory.path}/$path').exists(), retained);
      expect(row.bytesDownloaded, retained ? 3 : 0);
      expect(row.totalBytes, retained ? 6 : null);
    }
  });

  test('automatic downloads skip played episodes while manual downloads still keep them', () async {
    final media = _MediaAdapter();
    final (database, downloader, coordinator) = createDownloads(media: media);
    await database.customStatement(
      "INSERT INTO feeds(id,title,feed_url,auto_download,created_at,updated_at) "
      "VALUES ('feed','Feed','https://example.test/feed',1,1,1)",
    );
    await database.customStatement(
      "INSERT INTO episodes(id,feed_id,title,enclosure_url,discovered_at,played) "
      "VALUES ('played','feed','Played','https://example.test/played.mp3',1,1)",
    );
    await database.customStatement(
      "INSERT INTO episodes(id,feed_id,title,enclosure_url,discovered_at,played) "
      "VALUES ('midflight','feed','Midflight','https://example.test/midflight.mp3',1,0)",
    );

    await coordinator.startDownload('played', automatic: true);
    expect(downloader.enqueued, isEmpty);

    media.beforeResponse = () async {
      await database.customStatement(
        "UPDATE episodes SET played = 1 WHERE id = 'midflight'",
      );
    };
    await coordinator.startDownload('midflight', automatic: true);
    expect(downloader.enqueued, isEmpty);
    expect(await database.select(database.mediaDownloads).get(), isEmpty);

    media.beforeResponse = null;
    await coordinator.startDownload('played');
    expect(downloader.enqueued, hasLength(1));
    final row = await database.select(database.mediaDownloads).getSingle();
    expect(row.episodeId, 'played');
    expect(row.automatic, isFalse);
    expect(row.keep, isTrue);
  });
}

class _FakeDownloader extends Fake implements FileDownloader {
  Future<void> Function()? beforeStart;
  Future<void> Function(String)? beforeMutation;
  Future<(List<Task>, List<Task>)> Function()? recover;
  Future<bool> Function(Task task)? canReschedule;
  bool? implicitRecovery;
  StreamController<TaskUpdate>? _events;
  StreamController<TaskUpdate> get events => _events ??= StreamController();
  final enqueued = <Task>[];
  final pauseRequests = <String>[];
  final resumeRequests = <String>[];
  final cancellations = <String>[];

  Future<void> dispose() async {
    await resetUpdates();
    await records.dispose();
  }

  @override
  Future<void> resetUpdates() async {
    await _events?.close();
    _events = null;
  }

  @override
  Future<bool> enqueue(Task task) async {
    enqueued.add(task);
    return true;
  }

  final records = _FakeDownloadDatabase();

  @override
  Database get database => records;

  @override
  Stream<TaskUpdate> get updates => events.stream;

  @override
  Future<List<(String, String)>> configure({
    dynamic globalConfig,
    dynamic androidConfig,
    dynamic iOSConfig,
    dynamic desktopConfig,
  }) async => [];

  @override
  Future<void> start({
    bool doTrackTasks = true,
    bool markDownloadedComplete = true,
    bool doRescheduleKilledTasks = true,
    bool autoCleanDatabase = false,
    Future<bool> Function(Task task)? canReschedule,
  }) async {
    this.canReschedule = canReschedule;
    implicitRecovery = doRescheduleKilledTasks;
    await beforeStart?.call();
  }

  @override
  Future<(List<Task>, List<Task>)> rescheduleKilledTasks() async {
    return await recover?.call() ?? (<Task>[], <Task>[]);
  }

  @override
  FileDownloader configureNotificationForGroup(
    String group, {
    TaskNotification? running,
    TaskNotification? complete,
    TaskNotification? error,
    TaskNotification? paused,
    TaskNotification? canceled,
    bool progressBar = false,
    bool tapOpensFile = false,
    String groupNotificationId = '',
  }) => this;

  @override
  Future<Task?> taskForId(String taskId) async =>
      enqueued.where((task) => task.taskId == taskId).firstOrNull ??
      DownloadTask(
        taskId: taskId,
        url: 'https://example.test/audio.mp3',
        metaData: 'episode',
      );

  @override
  Future<bool> pause(DownloadTask task) async {
    pauseRequests.add(task.taskId);
    await beforeMutation?.call(task.taskId);
    return true;
  }

  @override
  Future<bool> resume(DownloadTask task) async {
    resumeRequests.add(task.taskId);
    await beforeMutation?.call(task.taskId);
    return true;
  }

  @override
  Future<bool> cancelTaskWithId(String taskId) async {
    cancellations.add(taskId);
    await beforeMutation?.call(taskId);
    return true;
  }
}

class _FakeDownloadDatabase extends Fake implements Database {
  Future<void> Function(String)? beforeDelete;
  final events = StreamController<TaskRecord>.broadcast();
  final saved = <TaskRecord>[];
  Future<void> dispose() => events.close();
  @override
  Stream<TaskRecord> get updates => events.stream;

  @override
  Future<List<TaskRecord>> allRecords({String? group}) async => List.of(saved);

  @override
  Future<void> deleteRecordWithId(String taskId) async =>
      beforeDelete?.call(taskId);
}

class _MediaAdapter implements HttpClientAdapter {
  Future<void> Function()? beforeResponse;
  String contentType = 'audio/mpeg';

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    await beforeResponse?.call();
    return ResponseBody.fromString(
      '',
      206,
      headers: {
        'content-type': [contentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
