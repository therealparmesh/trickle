import 'package:drift/drift.dart';

import '../core/audio_file.dart';
import '../core/constants.dart';
import '../core/feed_identity.dart';
import '../core/formatters.dart';
import '../data/database/app_database.dart';
import '../data/database/stored_item.dart';
import '../data/security/private_feed_store.dart';

/// Older ZIP restores could split a GUID-less item into a whole-second and
/// a millisecond ID. Repair before the player or downloader loads either ID.
Future<void> mergeLegacyDuplicates(
  AppDatabase db,
  PrivateFeedStore store,
) async {
  const marker = 'merged_fractional_dates';
  final obsoleteMedia = <String>[];
  final obsoleteFiles = <String>[];
  await db.transaction(() async {
    if (await (db.select(
          db.appSettings,
        )..where((s) => s.key.equals(marker))).getSingleOrNull() !=
        null) {
      return;
    }
    var retry = false;
    for (final kind in FeedKind.values) {
      final podcast = kind == FeedKind.podcast;
      final groups = <String, List<String>>{};
      final privateIds = <String>{};
      for (final item in await StoredItem.possibleDuplicates(db, kind)) {
        Uri? media;
        if (item.needsMediaUrl) {
          try {
            media = await store.readMediaUrl(item.id);
          } on Object {
            // Retry on the next launch if secure storage is locked.
          }
          if (media == null) {
            retry = true;
            continue;
          }
          privateIds.add(item.id);
        }
        if (podcast && (media ?? item.url)?.host.isNotEmpty != true) continue;
        final key = stableContentId(item.feedId, item.identity(media: media));
        (groups[key] ??= []).add(item.id);
      }
      final duplicates = groups.entries.where((e) => e.value.length > 1);
      if (podcast && duplicates.isNotEmpty) {
        await db.mergePendingQueueAdditions();
      }
      for (final MapEntry(key: key, value: ids) in duplicates) {
        if (ids.remove(key)) ids.insert(0, key);
        if (podcast) {
          final kept = await _mergeEpisodes(db, key, ids, obsoleteFiles);
          obsoleteMedia.addAll(
            ids.where((id) => id != kept && privateIds.contains(id)),
          );
        } else {
          await _mergeArticles(db, key, ids);
        }
      }
    }
    if (!retry) {
      await db
          .into(db.appSettings)
          .insert(
            AppSetting(
              key: marker,
              value: '1',
              updatedAt: DateTime.now().toUtc(),
            ),
          );
    }
  });
  // Never remove a credential or file until its replacement is committed.
  for (final id in obsoleteMedia) {
    try {
      await store.deleteMediaUrl(id);
    } on Object {
      // Secure storage may be locked.
    }
  }
  for (final path in obsoleteFiles) {
    try {
      final file = await storedAudioFile(path);
      if (file != null && await file.exists()) await file.delete();
    } on Object {
      // An unavailable redundant copy must not block startup.
    }
  }
}

Future<void> _mergeArticles(
  AppDatabase db,
  String key,
  List<String> ids,
) async {
  final removed = ids.skip(1).toList();
  final copies =
      await (db.select(db.articles)
            ..where((r) => r.id.isIn(ids))
            ..orderBy([(r) => OrderingTerm.desc(r.readerFetchedAt)]))
          .get();
  final kept = copies.firstWhere((r) => r.id == ids.first);
  final reader = copies
      .where((r) => r.readerHtml != null && r.canonicalUrl == kept.canonicalUrl)
      .firstOrNull;
  final read = copies.map((r) => r.readAt).nonNulls.toList()..sort();
  await db.deleteSearchDocuments('article', removed);
  await (db.delete(db.articles)..where((r) => r.id.isIn(removed))).go();
  await (db.update(db.articles)..where((r) => r.id.equals(kept.id))).write(
    ArticlesCompanion(
      refreshId: Value(kept.id == key ? null : key),
      starred: Value(copies.any((r) => r.starred)),
      readAt: Value(read.lastOrNull),
      readerHtml: Value(reader?.readerHtml),
      readerFetchedAt: Value(reader?.readerFetchedAt),
    ),
  );
  await db.indexSearchItem(
    entityId: kept.id,
    kind: 'article',
    title: kept.title,
    body:
        '${kept.author ?? ''} ${plainText(reader?.readerHtml ?? kept.contentHtml ?? kept.summary)}',
    feedTitle: (await db.feedById(kept.feedId))!.title,
  );
}

Future<String> _mergeEpisodes(
  AppDatabase db,
  String key,
  List<String> ids,
  List<String> obsoleteFiles,
) async {
  final copies = await (db.select(
    db.episodes,
  )..where((r) => r.id.isIn(ids))).get();
  final keep = await _keepDownload(db, ids, obsoleteFiles);
  final removed = ids.where((id) => id != keep).toList();
  final progress =
      await (db.select(db.playbackProgresses)
            ..where((r) => r.episodeId.isIn(ids))
            ..orderBy([
              (r) => OrderingTerm.desc(r.updatedAt),
              (r) => OrderingTerm.desc(r.completed),
              (r) => OrderingTerm.desc(r.positionMs),
            ])
            ..limit(1))
          .getSingleOrNull();
  if (progress != null && progress.episodeId != keep) {
    await db
        .into(db.playbackProgresses)
        .insertOnConflictUpdate(progress.copyWith(episodeId: keep));
  }
  final queued =
      await (db.select(db.queueEntries)
            ..where((r) => r.episodeId.isIn(ids))
            ..orderBy([(r) => OrderingTerm.asc(r.sortKey)])
            ..limit(1))
          .getSingleOrNull();
  if (queued != null && queued.episodeId != keep) {
    await (db.delete(
      db.queueEntries,
    )..where((r) => r.episodeId.isIn(ids))).go();
    await db
        .into(db.queueEntries)
        .insert(
          queued.copyWith(id: stableContentId('queue', keep), episodeId: keep),
        );
  }
  await _mergeExtras(db, keep, ids);
  await db.deleteSearchDocuments('episode', removed);
  await (db.delete(db.episodes)..where((r) => r.id.isIn(removed))).go();
  await (db.update(db.episodes)..where((r) => r.id.equals(keep))).write(
    EpisodesCompanion(
      refreshId: Value(keep == key ? null : key),
      played: Value(progress?.completed ?? copies.any((r) => r.played)),
      starred: Value(copies.any((r) => r.starred)),
      automationApplied: Value(copies.any((r) => r.automationApplied)),
      queueAutomationApplied: Value(
        copies.any((r) => r.queueAutomationApplied),
      ),
    ),
  );
  await db.indexEpisodeTranscript(keep);
  return keep;
}

// Keep the episode ID attached to its native transfer. Re-keying an active
// task would make its next progress or completion event look stale.
Future<String> _keepDownload(
  AppDatabase db,
  List<String> ids,
  List<String> obsoleteFiles,
) async {
  final downloads =
      await (db.select(db.mediaDownloads)
            ..where((r) => r.episodeId.isIn(ids))
            ..orderBy([(r) => OrderingTerm.desc(r.updatedAt)]))
          .get();
  if (downloads.length < 2) {
    return downloads.firstOrNull?.episodeId ?? ids.first;
  }
  // Prefer the newest playable file over transfers, then failed history.
  MediaDownload? playable;
  MediaDownload? active;
  for (final row in downloads) {
    if (row.status == DownloadState.complete.index) {
      final file = await storedAudioFile(row.filePath);
      if (file != null && await isUsableAudioFile(file)) {
        playable = row;
        break;
      }
    } else if (row.status == DownloadState.running.index ||
        row.status == DownloadState.queued.index ||
        row.status == DownloadState.paused.index) {
      active ??= row;
    }
  }
  final keep = (playable ?? active ?? downloads.first).episodeId;
  if (downloads.any((r) => r.keep)) {
    await (db.update(db.mediaDownloads)..where((r) => r.episodeId.equals(keep)))
        .write(const MediaDownloadsCompanion(keep: Value(true)));
  }
  if (playable != null) {
    for (final old in downloads.where((d) => d.episodeId != keep)) {
      final path = old.filePath;
      if (path != null &&
          !playable.filePath!.endsWith(path) &&
          path.startsWith(
            '$downloadMediaDirectory/${old.episodeId}-${old.taskId}.',
          )) {
        obsoleteFiles.add(path);
      }
    }
  }
  return keep;
}

Future<void> _mergeExtras(AppDatabase db, String keep, List<String> ids) async {
  final bookmarks = await (db.select(
    db.bookmarks,
  )..where((r) => r.episodeId.isIn(ids))).get();
  final seen = <(int, DateTime, String?)>{};
  for (final bookmark in bookmarks) {
    if (!seen.add((bookmark.positionMs, bookmark.createdAt, bookmark.note))) {
      await db.delete(db.bookmarks).delete(bookmark);
    } else if (bookmark.episodeId != keep) {
      await db.update(db.bookmarks).replace(bookmark.copyWith(episodeId: keep));
    }
  }
  final tracks =
      await (db.select(db.transcripts)
            ..where((r) => r.episodeId.isIn(ids))
            ..orderBy([
              (r) => OrderingTerm.desc(r.content.isNotNull()),
              (r) => OrderingTerm.desc(r.fetchedAt),
            ]))
          .get();
  if (tracks.isNotEmpty) {
    // Old caches can use IDs that predate the episode-and-URL key.
    await (db.delete(db.transcripts)..where((t) => t.episodeId.isIn(ids))).go();
  }
  final urls = <String>{};
  for (final track in tracks) {
    if (!urls.add(track.url)) continue;
    await db
        .into(db.transcripts)
        .insert(
          track.copyWith(id: stableContentId(keep, track.url), episodeId: keep),
        );
  }
  final chapters = await (db.select(
    db.chapters,
  )..where((r) => r.episodeId.isIn(ids))).get();
  if (chapters.isNotEmpty && !chapters.any((r) => r.episodeId == keep)) {
    await (db.update(db.chapters)
          ..where((r) => r.episodeId.equals(chapters.first.episodeId)))
        .write(ChaptersCompanion(episodeId: Value(keep)));
  }
}
