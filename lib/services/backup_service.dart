import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Rect;

import 'package:drift/drift.dart';
import 'package:file_selector/file_selector.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../core/constants.dart';
import '../core/errors.dart';
import '../core/feed_category.dart';
import '../core/feed_identity.dart';
import '../core/formatters.dart';
import '../core/nostr_identifier.dart';
import '../core/url_identity.dart';
import '../data/database/app_database.dart';
import '../data/database/stored_item.dart';
import '../data/nostr/nostr_event.dart';
import '../data/security/private_feed_store.dart';
import 'backup_archive.dart';

part 'backup_restore.dart';

final class BackupResult {
  const BackupResult({
    required this.feeds,
    required this.episodes,
    required this.articles,
  });
  final int feeds;
  final int episodes;
  final int articles;
}

final class BackupService {
  BackupService(
    this._database, {
    PrivateFeedStore? privateFeeds,
    Future<XFile?> Function()? pickFile,
    Future<void> Function(Future<void> Function())? applyRestore,
    Future<void> Function()? onImported,
  }) : _privateFeeds = privateFeeds,
       _pickFile = pickFile ?? _pickBackupFile,
       _applyRestore = applyRestore,
       _onImported = onImported;

  final AppDatabase _database;
  final PrivateFeedStore? _privateFeeds;
  final Future<XFile?> Function() _pickFile;
  final Future<void> Function(Future<void> Function())? _applyRestore;
  final Future<void> Function()? _onImported;
  Future<BackupResult?>? _activeImport;

  Future<List<String>> exportToFile(File destination) async {
    final archive = await BackupArchive.create();
    try {
      final needsAccess = await _database.transaction(
        () => _exportRecords(archive),
      );
      await archive.save(destination);
      return needsAccess;
    } finally {
      await archive.dispose();
    }
  }

  Future<List<String>> _exportRecords(BackupArchive archive) async {
    final needsAccess = <String>[];
    final portableFeeds = await _portableFeeds(needsAccess);
    final feedIds = portableFeeds.map((feed) => feed.id).toSet();
    final privateFeedIds = portableFeeds
        .where((feed) => feed.isPrivate)
        .map((feed) => feed.id)
        .toSet();
    final episodeIds = <String>{};
    final articleIds = <String>{};
    Stream<Map<String, Object?>> episodes() async* {
      await for (var episode in _rows(_database, _database.episodes)) {
        if (!feedIds.contains(episode.feedId)) continue;
        if (privateFeedIds.contains(episode.feedId)) {
          String? url;
          try {
            final mediaUrl = await _privateFeeds?.readMediaUrl(episode.id);
            url = _https(mediaUrl?.toString());
          } on Object {
            // The episode and its history are portable even if the key is lost.
          }
          episode = episode.copyWith(
            enclosureUrl: url ?? 'private-media://${episode.id}',
          );
        }
        episodeIds.add(episode.id);
        yield episode.toJson()..remove('refreshId');
      }
    }

    Stream<Map<String, Object?>> articles() async* {
      await for (final article in _rows(_database, _database.articles)) {
        if (!feedIds.contains(article.feedId)) continue;
        articleIds.add(article.id);
        yield article.toJson()..remove('refreshId');
      }
    }

    // Return a public subscription to a library it previously merged with,
    // even if its address changed since then. Removal records stay local.
    final mergedKeys = <String, List<String>>{};
    final links = _database.subscriptionLinks;
    await for (final link in _rows(_database, links)) {
      if (link.feedId case final id? when !privateFeedIds.contains(id)) {
        (mergedKeys[id] ??= []).add(link.sourceKey);
      }
    }
    await archive.write(
      'feeds',
      Stream.fromIterable(
        portableFeeds.map((feed) {
          final json = feed.toJson();
          if (mergedKeys[feed.id] case final keys?) json['mergedKeys'] = keys;
          if (feed.isPrivate && feed.feedUrl == _offlineFeedAddress(feed.id)) {
            json['needsPrivateAccess'] = true;
          } else if (feed.isPrivate) {
            // Older versions can still import the portable URL.
            json['isPrivate'] = false;
            json['portablePrivate'] = true;
          }
          return json;
        }),
      ),
    );
    await archive.write('episodes', episodes());
    await archive.write('articles', articles());
    await archive.write(
      'transcripts',
      _rows(_database, _database.transcripts)
          .where((row) => episodeIds.contains(row.episodeId))
          .map((row) => row.toJson()),
    );
    await archive.write(
      'nostrDeletions',
      _rows(
        _database,
        _database.nostrDeletions,
      ).where((row) => feedIds.contains(row.feedId)).map((row) => row.toJson()),
    );
    await archive.write(
      'progress',
      _rows(_database, _database.playbackProgresses)
          .where((item) => episodeIds.contains(item.episodeId))
          .map((row) => row.toJson()),
    );
    // Preserve the visible order, then append background additions not merged yet.
    final queue = await (_database.select(
      _database.queueEntries,
    )..orderBy([(row) => OrderingTerm.asc(row.sortKey)])).get();
    final queuedIds = queue.map((item) => item.episodeId).toSet();
    final staged = await (_database.select(
      _database.pendingQueueAdds,
    )..orderBy([(row) => OrderingTerm.asc(row.sortKey)])).get();
    await archive.write(
      'queue',
      Stream.fromIterable(<QueueEntry>[
        for (final item in queue)
          if (episodeIds.contains(item.episodeId)) item,
        for (final item in staged)
          if (!queuedIds.contains(item.episodeId) &&
              episodeIds.contains(item.episodeId))
            QueueEntry(
              id: stableContentId('queue', item.episodeId),
              episodeId: item.episodeId,
              sortKey: item.sortKey,
              addedAt: item.addedAt,
            ),
      ]).map((item) => item.toJson()),
    );
    await archive.write(
      'bookmarks',
      _rows(_database, _database.bookmarks)
          .where((item) => episodeIds.contains(item.episodeId))
          .map((row) => row.toJson()),
    );
    await archive.write(
      'articleAttachments',
      _rows(_database, _database.articleAttachments)
          .where((item) => articleIds.contains(item.articleId))
          .map((row) => row.toJson()),
    );
    await archive.write(
      'nostrProfiles',
      _rows(_database, _database.nostrProfiles)
          .where((item) => feedIds.contains(item.feedId))
          .map((row) => row.toJson()),
    );
    await archive.write(
      'nostrRelays',
      _rows(_database, _database.nostrRelays)
          .where((item) => feedIds.contains(item.feedId))
          .map((row) => row.toJson()),
    );
    await archive.write(
      'settings',
      _rows(
        _database,
        _database.appSettings,
      ).where(_validSetting).map((row) => row.toJson()),
    );
    return needsAccess;
  }

  Future<List<String>> exportAndShare({Rect? sharePositionOrigin}) async {
    final temp = await getTemporaryDirectory();
    final date = DateTime.now().toUtc().toIso8601String().split('T').first;
    final file = File(p.join(temp.path, 'trickle-$date.zip'));
    final needsAccess = await exportToFile(file);
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path, mimeType: 'application/zip')],
        subject: 'trickle backup',
        sharePositionOrigin: sharePositionOrigin,
      ),
    );
    return needsAccess;
  }

  Future<BackupResult?> pickAndImport() => _activeImport ??= _pickAndImport()
      .whenComplete(() => _activeImport = null);

  Future<BackupResult?> _pickAndImport() async {
    XFile? picked;
    try {
      picked = await _pickFile();
    } on Object {
      throw const BackupException('Couldn’t open the file picker.');
    }
    if (picked == null) return null;
    final int size;
    try {
      size = await picked.length();
    } on Object {
      throw const BackupException('Couldn’t read that backup file.');
    }
    if (size > BackupArchive.maxFileBytes) {
      throw const BackupException('Backup exceeds the 2 GiB size limit.');
    }
    final temporary = await Directory.systemTemp.createTemp('trickle-import-');
    try {
      final file = File(p.join(temporary.path, 'backup.zip'));
      try {
        await picked.saveTo(file.path);
      } catch (_) {
        throw const BackupException('Couldn’t read that backup file.');
      }
      return await importFile(file);
    } finally {
      await temporary.delete(recursive: true);
    }
  }

  Future<BackupResult> importFile(File file) async {
    final archive = await BackupArchive.open(file);
    try {
      return await _BackupRestore(
        _database,
        _privateFeeds,
        archive,
      ).run(_applyRestore, _onImported);
    } on FormatException {
      throw const BackupException('That file isn’t a valid trickle backup.');
    } on TypeError {
      throw const BackupException('That file isn’t a valid trickle backup.');
    } finally {
      await archive.dispose();
    }
  }

  Future<List<Feed>> _portableFeeds(List<String> needsAccess) async {
    final result = <Feed>[];
    for (final feed in await _database.select(_database.feeds).get()) {
      if (!feed.isPrivate) {
        result.add(feed);
        continue;
      }
      final url = await _portablePrivateFeedUrl(feed, _privateFeeds);
      if (url != null) {
        result.add(
          feed.copyWith(feedUrl: url, credentialRef: const Value(null)),
        );
      } else {
        needsAccess.add(feed.title);
        result.add(
          feed.copyWith(
            feedUrl: _offlineFeedAddress(feed.id),
            credentialRef: const Value(null),
          ),
        );
      }
    }
    return result;
  }
}

Stream<D> _rows<T extends Table, D extends DataClass>(
  AppDatabase db,
  TableInfo<T, D> table,
) async* {
  var rowId = 0;
  while (true) {
    final rows = await db
        .customSelect(
          'SELECT rowid AS backup_rowid, * FROM ${table.actualTableName} '
          'WHERE rowid > ? ORDER BY rowid LIMIT 32',
          variables: [Variable(rowId)],
        )
        .get();
    if (rows.isEmpty) return;
    for (final row in rows) {
      rowId = row.read<int>('backup_rowid');
      yield await table.mapFromRow(row);
    }
  }
}

bool _validSetting(AppSetting setting) => switch (setting.key) {
  'playback_speed' => AppConstants.allowedSpeeds.contains(
    int.tryParse(setting.value),
  ),
  'remote_images' => setting.value == 'true' || setting.value == 'false',
  'reader_text_scale' => switch (int.tryParse(setting.value)) {
    final value? => value >= 80 && value <= 150 && value % 10 == 0,
    null => false,
  },
  'auto_delete' => switch (int.tryParse(setting.value)) {
    final value? => value >= 0 && value < AutoDeletePolicy.values.length,
    null => false,
  },
  'refresh_interval' => RefreshInterval.values.any(
    (interval) => interval.name == setting.value,
  ),
  _ => false,
};

String? _https(String? raw) {
  if (raw == null) return null;
  final uri = Uri.tryParse(raw);
  return uri?.scheme == 'https' && uri!.host.isNotEmpty && uri.userInfo.isEmpty
      ? uri.toString()
      : null;
}

String _offlineFeedAddress(String id) =>
    'private://${stableContentId('backup-private-feed', id)}';

Future<String?> _portablePrivateFeedUrl(
  Feed feed,
  PrivateFeedStore? store,
) async {
  final ref = feed.credentialRef;
  if (!feed.isPrivate || store == null || ref == null) return null;
  try {
    final secret = await store.read(ref);
    if (secret == null || secret.headers.isNotEmpty) return null;
    return _https(secret.url.toString());
  } on Object {
    return null;
  }
}

Future<XFile?> _pickBackupFile() => openFile(
  acceptedTypeGroups: const [
    XTypeGroup(
      label: 'trickle backup',
      extensions: ['zip'],
      mimeTypes: [
        'application/zip',
        // Some Android document providers use a generic binary MIME type.
        // The archive contents are still size-limited and validated.
        'application/octet-stream',
      ],
      uniformTypeIdentifiers: ['public.zip-archive'],
    ),
  ],
);

const _maxMediaDurationMs = 365 * 24 * 60 * 60 * 1000;

(int, int, String?) _bookmarkIdentity(Bookmark bookmark) => (
  bookmark.positionMs,
  bookmark.createdAt.millisecondsSinceEpoch ~/ 1000,
  bookmark.note,
);
