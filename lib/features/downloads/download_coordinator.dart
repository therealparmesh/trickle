import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:background_downloader/background_downloader.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:storage_space/storage_space.dart';
import 'package:uuid/uuid.dart';

import '../../core/audio_file.dart';
import '../../core/constants.dart';
import '../../core/errors.dart';
import '../../data/database/app_database.dart';
import '../../data/repositories/playback_source_resolver.dart';
import '../../data/repositories/settings_repository.dart';

// Match the native downloader's recovery window for undelivered task updates.
const interruptedDownloadRecoveryDelay = Duration(seconds: 5);

// Check both when selecting work and when starting it. A manual transfer
// can take ownership of an episode while a refresh is still running.
bool canAutoDownload(Episode episode, MediaDownload? existing) {
  if (episode.played) return false;
  if (existing == null) return !episode.automationApplied;
  return existing.automatic &&
      (existing.status == DownloadState.failed.index ||
          (!episode.automationApplied &&
              existing.status == DownloadState.canceled.index));
}

DownloadState _downloadState(TaskStatus status) => switch (status) {
  TaskStatus.enqueued => DownloadState.queued,
  TaskStatus.running || TaskStatus.waitingToRetry => DownloadState.running,
  TaskStatus.paused => DownloadState.paused,
  TaskStatus.complete => DownloadState.complete,
  TaskStatus.canceled => DownloadState.canceled,
  TaskStatus.notFound || TaskStatus.failed => DownloadState.failed,
};

final class DownloadCoordinator {
  DownloadCoordinator({
    required AppDatabase database,
    required PlaybackSourceResolver sources,
    required SettingsRepository settings,
    FileDownloader? downloader,
    bool recoverInterruptedDownloads = true,
  }) : _database = database,
       _sources = sources,
       _settings = settings,
       _recoverInterruptedDownloads = recoverInterruptedDownloads,
       _downloader = downloader ?? FileDownloader();

  final AppDatabase _database;
  final PlaybackSourceResolver _sources;
  final SettingsRepository _settings;
  final bool _recoverInterruptedDownloads;
  final FileDownloader _downloader;
  final Uuid _uuid = const Uuid();
  StreamSubscription<void>? _updates;
  StreamSubscription<TaskRecord>? _taskRecords;
  StreamSubscription<List<ConnectivityResult>>? _connectivity;
  StreamSubscription<AutoDeletePolicy>? _autoDeleteSubscription;
  Timer? _cleanupTimer;
  Timer? _recoveryTimer;
  Future<void>? _activeRecovery;
  Future<void>? _activeCleanup;
  bool _cleanupRequested = false;
  final Map<String, DateTime> _lastProgressWrite = {};
  final Set<String> _startingDownloads = {};
  final Set<String> _terminalStateCommitted = {};
  final Set<String> _terminalRecordPersisted = {};
  Future<void>? _initialization;
  bool _initialized = false;

  Future<void> initialize() {
    // Startup maintenance can itself call methods that need the downloader.
    if (_initialized) return Future.value();
    return _initialization ??= _initialize().onError<Object>((
      error,
      stackTrace,
    ) async {
      await _cancelSubscriptions();
      _terminalStateCommitted.clear();
      _terminalRecordPersisted.clear();
      _initialized = false;
      _initialization = null;
      Error.throwWithStackTrace(error, stackTrace);
    });
  }

  Future<void> _cancelSubscriptions() async {
    if (_updates != null) {
      await _updates?.cancel();
      // The downloader is a singleton with a single-subscription stream.
      await _downloader.resetUpdates();
    }
    await _taskRecords?.cancel();
    await _connectivity?.cancel();
    await _autoDeleteSubscription?.cancel();
    _updates = null;
    _taskRecords = null;
    _connectivity = null;
    _autoDeleteSubscription = null;
  }

  Future<void> _deleteTaskRecord(String taskId) async {
    try {
      await _downloader.database.deleteRecordWithId(taskId);
      _terminalStateCommitted.remove(taskId);
      _terminalRecordPersisted.remove(taskId);
    } on Object {
      // A later startup cleanup is the fallback for transient storage errors.
    }
  }

  Future<void> _initialize() async {
    _taskRecords = _downloader.database.updates.listen((record) {
      if (record.group == 'media' && record.status.isFinalState) {
        _terminalRecordPersisted.add(record.taskId);
        _runDetached(_deleteCommittedTaskRecord(record.taskId));
      }
    });
    _updates = _downloader.updates
        .asyncMap((update) async {
          try {
            await _handleUpdate(update);
          } on Object {
            // Keep processing later downloader events after a transient I/O error.
          }
        })
        .listen((_) {});
    await _applyConnectivity(await Connectivity().checkConnectivity());
    // Persist terminal task state in the app database before removing the
    // downloader's durable completion record.
    await _downloader.start(
      doRescheduleKilledTasks: false,
      canReschedule: (task) async =>
          task.group != 'media' || await _canReuseRequest(task),
    );
    _downloader.configureNotificationForGroup(
      'media',
      running: const TaskNotification(
        'Downloading',
        '{displayName} · {progress}',
      ),
      complete: const TaskNotification('Downloaded', '{displayName}'),
      error: const TaskNotification('Download failed', '{displayName}'),
      paused: const TaskNotification('Download paused', '{displayName}'),
      progressBar: true,
      groupNotificationId: 'trickle-downloads',
    );
    _connectivity = Connectivity().onConnectivityChanged.listen((results) {
      _runDetached(_applyConnectivity(results));
    });
    var reconciled = false;
    try {
      await _reconcile();
      reconciled = true;
    } on Object {
      // Records remain available for the next startup after a transient error.
    }
    _initialized = true;
    _autoDeleteSubscription = _settings.watchAutoDelete().skip(1).listen((_) {
      _runDetached(cleanupPlayed());
    });
    if (reconciled) {
      try {
        await cleanupPlayed();
      } on Object {
        // Core downloading is initialized even if optional maintenance fails.
      }
    }
    if (_recoverInterruptedDownloads) {
      // Match the downloader's startup delay so delivered native updates
      // have time to reach its tracking database before recovery.
      _recoveryTimer = Timer(interruptedDownloadRecoveryDelay, () {
        final recovery = _recoverInterruptedTasks();
        _activeRecovery = recovery;
        _runDetached(recovery);
      });
    }
  }

  Future<void> _recoverInterruptedTasks() async {
    final (restarted, failed) = await _downloader.rescheduleKilledTasks();
    for (final task in restarted) {
      if (task.group != 'media') continue;
      // A removal can finish before the downloader re-enqueues its snapshot.
      if (await _downloadForTask(task.taskId) == null) {
        await _downloader.cancelTaskWithId(task.taskId);
        await _deleteTaskRecord(task.taskId);
      }
    }
    for (final task in failed) {
      if (task.group != 'media') continue;
      await _setState(
        task.taskId,
        DownloadState.failed,
        whileTransferring: true,
      );
    }
  }

  Future<void> startDownload(
    String episodeId, {
    bool automatic = false,
    Duration Function()? remainingNetworkTime,
  }) => _requestDownload(
    episodeId,
    automatic: automatic,
    remainingNetworkTime: remainingNetworkTime,
  );

  Future<void> _requestDownload(
    String episodeId, {
    bool automatic = false,
    Duration Function()? remainingNetworkTime,
    MediaDownload? replacing,
  }) async {
    await initialize();
    if (!_startingDownloads.add(episodeId)) return;
    try {
      await _startDownload(
        episodeId,
        automatic: automatic,
        remainingNetworkTime: remainingNetworkTime,
        replacing: replacing,
      );
    } finally {
      _startingDownloads.remove(episodeId);
    }
  }

  Future<void> _startDownload(
    String episodeId, {
    required bool automatic,
    required Duration Function()? remainingNetworkTime,
    required MediaDownload? replacing,
  }) async {
    final episode = await _database.episodeById(episodeId);
    if (episode == null) return;
    final existing = await _download(episodeId);
    if (replacing != null) {
      if (existing?.taskId != replacing.taskId ||
          existing?.status != replacing.status) {
        return;
      }
    } else if (existing != null && _isActiveDownload(existing)) {
      return;
    }
    if (automatic && !canAutoDownload(episode, existing)) return;
    if (await _isUsableCompletedDownload(existing)) return;
    _checkDownloadable(Uri.tryParse(episode.enclosureUrl), episode.mimeType);
    await _ensureStorageReserve(episode.fileSize);
    final remaining =
        remainingNetworkTime?.call() ?? AppConstants.interactiveRequestTimeout;
    if (remaining <= Duration.zero) {
      throw const NetworkException('The request timed out.');
    }
    final (source, credential) = await _sources.resolveRemote(
      episode,
      totalTimeout: remaining,
    );
    _checkDownloadable(source.url, source.contentType);
    final taskId = _uuid.v4();
    final task = DownloadTask(
      taskId: taskId,
      url: source.url.toString(),
      headers: source.headers,
      filename: '$taskId.${_extension(episode.mimeType, source.url)}',
      directory: downloadMediaDirectory,
      baseDirectory: BaseDirectory.applicationSupport,
      group: 'media',
      updates: Updates.statusAndProgress,
      requiresWiFi: automatic,
      retries: 3,
      allowPause: true,
      priority: automatic ? 5 : 0,
      // The native resume data includes the original URL and headers.
      // Keep the opaque sign-in ID so a later resume can check ownership.
      metaData: credential ?? '',
      displayName: episode.title,
    );
    // Foreground and background workers can resolve the same URL at once.
    // Only the worker that claims the unchanged row may enqueue a native task.
    // Keep explicit downloads of finished episodes so their old playback
    // history cannot cause cleanup as soon as the new file finishes.
    final claimed = await _database.customUpdate(
      'INSERT INTO media_downloads (episode_id, task_id, status, updated_at, automatic, keep) '
      'SELECT episodes.id, ?, ?, ?, ?, (? = 0 AND (episodes.played = 1 OR EXISTS '
      '(SELECT 1 FROM playback_progresses WHERE episode_id = episodes.id AND completed = 1))) '
      'FROM episodes JOIN feeds ON feeds.id = episodes.feed_id '
      'WHERE episodes.id = ? AND episodes.enclosure_url = ? AND feeds.credential_ref IS ? '
      'AND (? = 0 OR (feeds.subscribed = 1 AND feeds.auto_download = 1 AND episodes.played = 0)) '
      'AND (SELECT task_id FROM media_downloads WHERE episode_id = episodes.id) IS ? '
      'ON CONFLICT(episode_id) DO UPDATE SET task_id = excluded.task_id, '
      'status = excluded.status, automatic = excluded.automatic, file_path = NULL, bytes_downloaded = 0, '
      'total_bytes = NULL, updated_at = excluded.updated_at, '
      'keep = media_downloads.keep OR excluded.keep WHERE media_downloads.status = ? '
      'AND (excluded.automatic = 0 OR media_downloads.automatic = 1)',
      variables: [
        Variable(taskId),
        Variable(DownloadState.queued.index),
        Variable(DateTime.now().toUtc()),
        Variable(automatic ? 1 : 0),
        Variable(automatic ? 1 : 0),
        Variable(episodeId),
        Variable(episode.enclosureUrl),
        Variable<String>(credential),
        Variable(automatic ? 1 : 0),
        Variable(existing?.taskId),
        Variable(existing?.status),
      ],
      updates: {_database.mediaDownloads},
    );
    if (claimed == 0) return;
    try {
      if (existing != null) {
        _lastProgressWrite.remove(existing.taskId);
        await _downloader.cancelTaskWithId(existing.taskId);
        await _deleteTaskRecord(existing.taskId);
        await _deleteStoredFile(existing.filePath);
        await _sources.verifyCurrent(episode, credential);
      }
      final queued = await _downloader.enqueue(task);
      if (!queued) throw StateError('The download could not be queued.');
      // A removal during enqueue may have canceled before the task existed.
      if ((await _download(episodeId))?.taskId != taskId) {
        await _downloader.cancelTaskWithId(taskId);
        await _deleteTaskRecord(taskId);
      }
    } on Object catch (error, stackTrace) {
      await _setState(taskId, DownloadState.failed);
      await _deleteTaskRecord(taskId);
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  void _checkDownloadable(Uri? url, String? type) {
    if (url?.path.toLowerCase().endsWith('.m3u8') == true ||
        type?.toLowerCase().contains('mpegurl') == true) {
      throw const UnsupportedDownloadException(
        'This streaming episode can be played online but can’t be downloaded.',
      );
    }
  }

  bool _isActiveDownload(MediaDownload download) =>
      _reportsProgress(download.status) ||
      download.status == DownloadState.paused.index;

  Future<void> pause(String episodeId) async {
    await initialize();
    final row = await _download(episodeId);
    if (row == null || row.status != DownloadState.running.index) return;
    final task = await _downloader.taskForId(row.taskId);
    // A successful request does not mean the downloader has saved resume data.
    if (task is DownloadTask && !await _downloader.pause(task)) {
      throw const DownloadException('Couldn’t pause this download.');
    }
  }

  Future<void> resume(String episodeId) async {
    await initialize();
    final row = await _download(episodeId);
    if (row == null) return;
    if (row.status == DownloadState.paused.index) {
      final task = await _downloader.taskForId(row.taskId);
      if (task is DownloadTask &&
          await _canReuseRequest(task, paused: true) &&
          await _downloader.resume(task)) {
        if ((await _download(episodeId))?.taskId != row.taskId) {
          await _downloader.cancelTaskWithId(row.taskId);
          await _deleteTaskRecord(row.taskId);
        }
        return;
      }
    } else if (row.status != DownloadState.failed.index &&
        row.status != DownloadState.canceled.index) {
      return;
    }
    // Keep the old state until the replacement has claimed this exact task.
    // A temporary failure would invite an automatic retry during preflight.
    await _requestDownload(episodeId, replacing: row);
  }

  Future<void> delete(String episodeId) async {
    await initialize();
    final row = await _download(episodeId);
    if (row == null) return;
    await _cancelDownload(row);
  }

  Future<bool> _cancelDownload(MediaDownload row) async {
    await _downloader.cancelTaskWithId(row.taskId);
    final removed = await (_database.delete(
      _database.mediaDownloads,
    )..where((candidate) => candidate.taskId.equals(row.taskId))).goAndReturn();
    await _deleteTaskRecord(row.taskId);
    await _deleteStoredFile(removed.singleOrNull?.filePath ?? row.filePath);
    _lastProgressWrite.remove(row.taskId);
    return removed.isNotEmpty;
  }

  Future<bool> _removePlayedDownload(
    MediaDownload download, {
    ({AutoDeletePolicy policy, DateTime completedBy})? automatic,
  }) async {
    final progress = _database.playbackProgresses;
    final completedAt = coalesce([progress.completedAt, progress.updatedAt]);
    final eligibleProgress =
        progress.completed.equals(true) &
        (automatic == null
            ? const Constant(true)
            : completedAt.isSmallerOrEqualValue(automatic.completedBy));
    final delete = _database.delete(_database.mediaDownloads)
      ..where(
        (row) =>
            row.taskId.equals(download.taskId) &
            row.status.equals(DownloadState.complete.index) &
            row.keep.equals(false) &
            existsQuery(
              _database.selectOnly(progress)
                ..addColumns([progress.episodeId])
                ..where(
                  progress.episodeId.equalsExp(row.episodeId) &
                      eligibleProgress,
                ),
            ),
      );
    final removed = automatic == null
        ? await delete.goAndReturn()
        : await _database.transaction(() async {
            // Recheck before deleting: a user can extend retention while a
            // previous file is being removed, including from another isolate.
            if (await _settings.autoDelete() != automatic.policy) {
              return const <MediaDownload>[];
            }
            return delete.goAndReturn();
          });
    final row = removed.singleOrNull;
    if (row == null) return false;
    _lastProgressWrite.remove(row.taskId);
    await _deleteTaskRecord(row.taskId);
    await _deleteStoredFile(row.filePath);
    return true;
  }

  Future<List<TypedResult>> _playedDownloads() {
    final downloads = _database.mediaDownloads;
    final progress = _database.playbackProgresses;
    return (_database.select(downloads).join([
          innerJoin(
            progress,
            progress.episodeId.equalsExp(downloads.episodeId),
          ),
        ])..where(
          downloads.status.equals(DownloadState.complete.index) &
              downloads.keep.equals(false) &
              progress.completed.equals(true),
        ))
        .get();
  }

  Future<int> removePlayedDownloads() async {
    await initialize();
    final rows = await _playedDownloads();
    var removed = 0;
    for (final row in rows) {
      final download = row.readTable(_database.mediaDownloads);
      if (await _removePlayedDownload(download)) removed++;
    }
    return removed;
  }

  Future<int> removeAllDownloads() async {
    await initialize();
    final downloads = await _database.select(_database.mediaDownloads).get();
    var removed = 0;
    for (final download in downloads) {
      if (await _cancelDownload(download)) removed++;
    }
    return removed;
  }

  Future<void> setKeep(String episodeId, bool keep) async {
    final changed =
        await (_database.update(_database.mediaDownloads)
              ..where((row) => row.episodeId.equals(episodeId)))
            .write(MediaDownloadsCompanion(keep: Value(keep)));
    if (!keep && changed != 0) await cleanupPlayed();
  }

  Future<void> _reconcile() async {
    final records = await _downloader.database.allRecords(group: 'media');
    for (final record in records) {
      if (record.status.isFinalState) {
        _terminalRecordPersisted.add(record.taskId);
      }
      await _handleUpdate(
        TaskStatusUpdate(record.task, record.status, record.exception),
      );
    }
    final trackedIds = {for (final record in records) record.taskId};
    final rows = await _database.select(_database.mediaDownloads).get();
    for (final row in rows) {
      if (row.status == DownloadState.complete.index) {
        if (!await _isUsableCompletedDownload(row)) {
          await _database.markDownloadFileUnavailable(row);
        }
        continue;
      }
      if (trackedIds.contains(row.taskId)) continue;
      final task = await _downloader.taskForId(row.taskId);
      if (task == null &&
          row.status != DownloadState.failed.index &&
          row.status != DownloadState.canceled.index) {
        await _setState(row.taskId, DownloadState.failed);
      }
    }
  }

  Future<void> cleanupPlayed() async {
    await initialize();
    _cleanupRequested = true;
    return _activeCleanup ??= _drainCleanup();
  }

  Future<void> _drainCleanup() async {
    try {
      while (_cleanupRequested) {
        _cleanupRequested = false;
        await _cleanupPlayed();
      }
    } finally {
      _activeCleanup = null;
    }
  }

  Future<void> _cleanupPlayed() async {
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
    final policy = await _settings.autoDelete();
    final now = DateTime.now().toUtc();
    final completed = await _playedDownloads();
    DateTime? nextDue;
    for (final row in completed) {
      final download = row.readTable(_database.mediaDownloads);
      final progress = row.readTable(_database.playbackProgresses);
      final completedAt = progress.completedAt ?? progress.updatedAt;
      final due = switch (policy) {
        AutoDeletePolicy.immediately => completedAt,
        AutoDeletePolicy.after1Day => completedAt.add(
          const Duration(hours: 24),
        ),
        AutoDeletePolicy.after1Week => completedAt.add(const Duration(days: 7)),
      };
      if (!due.isAfter(now)) {
        await _removePlayedDownload(
          download,
          automatic: (policy: policy, completedBy: completedAt),
        );
      } else if (nextDue == null || due.isBefore(nextDue)) {
        nextDue = due;
      }
    }
    if (nextDue != null) {
      final remaining = nextDue.difference(DateTime.now().toUtc());
      _cleanupTimer = Timer(
        remaining.isNegative ? Duration.zero : remaining,
        () {
          _runDetached(cleanupPlayed());
        },
      );
    }
  }

  Future<void> _handleUpdate(TaskUpdate update) async {
    final current = await _downloadForTask(update.task.taskId);
    if (current == null) {
      if (update is TaskStatusUpdate && update.status.isFinalState) {
        if (update.status == TaskStatus.complete) {
          final staleFile = File(await update.task.filePath());
          if (await staleFile.exists()) await staleFile.delete();
        }
        await _markTerminalStateCommitted(update.task.taskId);
      }
      return;
    }
    if (update is TaskStatusUpdate &&
        current.status == DownloadState.complete.index &&
        update.status != TaskStatus.complete &&
        await _isUsableCompletedDownload(current)) {
      if (update.status.isFinalState) {
        await _markTerminalStateCommitted(update.task.taskId);
      }
      return;
    }
    switch (update) {
      case TaskProgressUpdate():
        // Task progress is advisory. A late event must not change paused or
        // terminal rows, even when another isolate wrote the new state.
        if (!_reportsProgress(current.status) || update.progress < 0) return;
        final now = DateTime.now().toUtc();
        final last = _lastProgressWrite[current.taskId];
        if (last != null &&
            now.difference(last) < AppConstants.downloadProgressWriteInterval) {
          return;
        }
        _lastProgressWrite[current.taskId] = now;
        final total = update.hasExpectedFileSize
            ? update.expectedFileSize
            : null;
        if (total != null && total > 0 && current.totalBytes == null) {
          try {
            await _ensureStorageReserve(
              total,
              alreadyDownloaded: current.bytesDownloaded,
            );
          } on DownloadException {
            final changed = await _setState(
              current.taskId,
              DownloadState.failed,
              whileTransferring: true,
            );
            if (changed != 0) {
              await _downloader.cancelTaskWithId(current.taskId);
            }
            _lastProgressWrite.remove(current.taskId);
            return;
          }
        }
        final downloaded = total == null
            ? null
            : (total * update.progress).round();
        await (_database.update(_database.mediaDownloads)..where(
              (row) => row.taskId.equals(current.taskId) & _transferring(row),
            ))
            .write(
              MediaDownloadsCompanion(
                bytesDownloaded: Value.absentIfNull(downloaded),
                totalBytes: Value.absentIfNull(total),
                updatedAt: Value(now),
              ),
            );
      case TaskStatusUpdate():
        final state = _downloadState(update.status);
        if (state == DownloadState.complete) {
          final file = File(await update.task.filePath());
          if (_isClearlyNotAudio(update.responseHeaders) ||
              !await isUsableAudioFile(file)) {
            if (await file.exists()) await file.delete();
            await _setState(
              current.taskId,
              DownloadState.failed,
              clearPath: true,
            );
            await _markTerminalStateCommitted(update.task.taskId);
            return;
          }
          final length = await file.length();
          final updated = await _setState(
            current.taskId,
            state,
            path: p.join(downloadMediaDirectory, update.task.filename),
            downloadedBytes: length,
            totalBytes: length,
          );
          if (updated == 0 && await file.exists()) await file.delete();
          await _markTerminalStateCommitted(update.task.taskId);
          if (_initialized) await cleanupPlayed();
          return;
        }
        // Cancellation acknowledges a reserve failure. It must not replace
        // the retryable failure with a user cancellation.
        if (state == DownloadState.canceled &&
            current.status == DownloadState.failed.index) {
          await _markTerminalStateCommitted(current.taskId);
          return;
        }
        if (update.status.isFinalState) {
          try {
            await _deleteStoredFile(current.filePath);
          } on Object {
            // The database path must not keep advertising an unusable file.
          }
          await _setState(current.taskId, state, clearPath: true);
          await _markTerminalStateCommitted(current.taskId);
        } else {
          await _setState(current.taskId, state);
        }
    }
  }

  Future<MediaDownload?> _download(String episodeId) {
    return (_database.select(
      _database.mediaDownloads,
    )..where((row) => row.episodeId.equals(episodeId))).getSingleOrNull();
  }

  Future<MediaDownload?> _downloadForTask(String taskId) {
    return (_database.select(
      _database.mediaDownloads,
    )..where((row) => row.taskId.equals(taskId))).getSingleOrNull();
  }

  Future<bool> _canReuseRequest(Task task, {bool paused = false}) async {
    final match = await _database
        .customSelect(
          'SELECT d.status FROM media_downloads d JOIN episodes e ON e.id = d.episode_id '
          'JOIN feeds f ON f.id = e.feed_id '
          'WHERE d.task_id = ? AND (NOT f.is_private OR f.credential_ref = ?)',
          variables: [Variable(task.taskId), Variable(task.metaData)],
        )
        .getSingleOrNull();
    final status = match?.read<int>('status');
    return paused
        ? status == DownloadState.paused.index
        : _reportsProgress(status);
  }

  bool _reportsProgress(int? status) =>
      status == DownloadState.queued.index ||
      status == DownloadState.running.index;

  Expression<bool> _transferring(MediaDownloads row) => row.status.isIn([
    DownloadState.queued.index,
    DownloadState.running.index,
  ]);

  Future<bool> _isUsableCompletedDownload(MediaDownload? download) async {
    if (download?.status != DownloadState.complete.index) return false;
    final file = await storedAudioFile(download?.filePath);
    return file != null && await isUsableAudioFile(file);
  }

  Future<void> _deleteStoredFile(String? path) async {
    final file = await storedAudioFile(path);
    if (file != null && await file.exists()) await file.delete();
  }

  Future<void> _markTerminalStateCommitted(String taskId) async {
    _lastProgressWrite.remove(taskId);
    _terminalStateCommitted.add(taskId);
    await _deleteCommittedTaskRecord(taskId);
  }

  Future<void> _deleteCommittedTaskRecord(String taskId) async {
    if (!_terminalStateCommitted.contains(taskId) ||
        !_terminalRecordPersisted.contains(taskId)) {
      return;
    }
    await _deleteTaskRecord(taskId);
  }

  Future<int> _setState(
    String taskId,
    DownloadState state, {
    String? path,
    bool clearPath = false,
    bool whileTransferring = false,
    int? downloadedBytes,
    int? totalBytes,
  }) async {
    final clearProgress =
        state == DownloadState.failed || state == DownloadState.canceled;
    return (_database.update(_database.mediaDownloads)..where(
          (row) =>
              row.taskId.equals(taskId) &
              (whileTransferring ? _transferring(row) : const Constant(true)),
        ))
        .write(
          MediaDownloadsCompanion(
            status: Value(state.index),
            filePath: clearPath ? const Value(null) : Value.absentIfNull(path),
            bytesDownloaded: clearProgress
                ? const Value(0)
                : Value.absentIfNull(downloadedBytes),
            totalBytes: clearProgress
                ? const Value(null)
                : Value.absentIfNull(totalBytes),
            updatedAt: Value(DateTime.now().toUtc()),
          ),
        );
  }

  Future<void> _ensureStorageReserve(
    int? declaredSize, {
    int alreadyDownloaded = 0,
  }) async {
    const minimumReserveBytes = 1024 * 1024 * 1024;
    final StorageSpace capacity;
    try {
      capacity = await getStorageSpace(
        lowOnSpaceThreshold: minimumReserveBytes,
        fractionDigits: 0,
      );
    } on Object {
      throw const DownloadException('Couldn’t check available storage.');
    }
    final reserveBytes = math.max(minimumReserveBytes, capacity.total * 0.05);
    final remainingBytes = math.max(0, (declaredSize ?? 0) - alreadyDownloaded);
    if (capacity.free - remainingBytes < reserveBytes) {
      throw const DownloadException(
        'There isn’t enough free storage to download this episode.',
      );
    }
  }

  String _extension(String? mimeType, Uri url) {
    final byMime = switch (mimeType?.toLowerCase()) {
      'audio/mpeg' => 'mp3',
      'audio/mp4' || 'audio/x-m4a' => 'm4a',
      'audio/aac' => 'aac',
      'audio/ogg' => 'ogg',
      'audio/opus' => 'opus',
      'audio/flac' => 'flac',
      _ => null,
    };
    if (byMime != null) return byMime;
    final extension = p.posix.extension(url.path);
    final raw = extension.isEmpty ? '' : extension.substring(1).toLowerCase();
    if (const {
      'mp3',
      'm4a',
      'aac',
      'ogg',
      'opus',
      'flac',
      'wav',
    }.contains(raw)) {
      return raw;
    }
    return 'audio';
  }

  Future<void> _applyConnectivity(List<ConnectivityResult> results) async {
    final hasUnmeteredLink =
        results.contains(ConnectivityResult.wifi) ||
        results.contains(ConnectivityResult.ethernet);
    final limit =
        !hasUnmeteredLink && results.contains(ConnectivityResult.mobile)
        ? 1
        : 2;
    await _downloader.configure(
      globalConfig: (Config.holdingQueue, (limit, limit, limit)),
    );
  }

  bool _isClearlyNotAudio(Map<String, String>? headers) {
    final type = headers?['content-type']?.toLowerCase() ?? '';
    return type.contains('mpegurl') ||
        type.contains('text/html') ||
        type.contains('application/json') ||
        type.contains('application/xml');
  }

  Future<void> dispose() async {
    final initialization = _initialization;
    if (initialization != null) {
      try {
        await initialization;
      } on Object {
        // Continue releasing resources after a partial initialization.
      }
    }
    _recoveryTimer?.cancel();
    try {
      await _activeRecovery;
    } on Object {
      // Recovery is optional maintenance; disposal must still finish.
    }
    _recoveryTimer = null;
    _activeRecovery = null;
    await _cancelSubscriptions();
    final cleanup = _activeCleanup;
    if (cleanup != null) {
      try {
        await cleanup;
      } on Object {
        // Cleanup failure does not prevent native resources being released.
      }
    }
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
    _terminalStateCommitted.clear();
    _terminalRecordPersisted.clear();
    _lastProgressWrite.clear();
    _activeCleanup = null;
    _initialized = false;
    _initialization = null;
  }

  void _runDetached(Future<void> operation) {
    unawaited(operation.catchError((Object _) {}));
  }
}
