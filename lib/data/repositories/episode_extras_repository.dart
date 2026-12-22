import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:uuid/uuid.dart';

import '../../core/constants.dart';
import '../../core/errors.dart';
import '../../core/url_identity.dart';
import '../database/app_database.dart';
import '../network/safe_network_client.dart';
import '../parsing/transcript_document.dart';
import '../security/private_feed_store.dart';

export '../parsing/transcript_document.dart'
    show TranscriptDocument, TranscriptSegment;

typedef _Source = ({
  String episodeId,
  String feedId,
  String? chaptersUrl,
  bool isPrivate,
  String? credentialRef,
});

final class EpisodeExtrasRepository {
  EpisodeExtrasRepository(this._database, this._network, this._privateFeeds);

  final AppDatabase _database;
  final SafeNetworkClient _network;
  final PrivateFeedStore _privateFeeds;
  final Uuid _uuid = const Uuid();

  // Watch only the fields that change where a request goes or who may read it.
  Selectable<_Source> _source(String episodeId) {
    final e = _database.episodes;
    final f = _database.feeds;
    return (_database.selectOnly(e)
          ..join([innerJoin(f, f.id.equalsExp(e.feedId), useColumns: false)])
          ..addColumns([e.feedId, e.chaptersUrl, f.isPrivate, f.credentialRef])
          ..where(e.id.equals(episodeId)))
        .map(
          (row) => (
            episodeId: episodeId,
            feedId: row.read(e.feedId)!,
            chaptersUrl: row.read(e.chaptersUrl),
            isPrivate: row.read(f.isPrivate)!,
            credentialRef: row.read(f.credentialRef),
          ),
        );
  }

  Future<bool> _current(_Source source) async =>
      await _source(source.episodeId).getSingleOrNull() == source;

  Stream<List<Chapter>> chapters(String episodeId) =>
      _source(episodeId).watchSingleOrNull().distinct().asyncMap(_chapters);

  Future<List<Chapter>> _chapters(_Source? source) async {
    if (source == null) return const [];
    final episodeId = source.episodeId;
    final cached =
        await (_database.select(_database.chapters)
              ..where((row) => row.episodeId.equals(episodeId))
              ..orderBy([(row) => OrderingTerm.asc(row.startMs)]))
            .get();
    if (source.chaptersUrl == null) return cached;
    final chaptersUri = Uri.parse(source.chaptersUrl!);
    try {
      final document = await _network.get(
        chaptersUri,
        headers: await _headersFor(source, chaptersUri),
        maxBytes: AppConstants.discoveryLimitBytes,
      );
      final decoded = jsonDecode(document.text);
      final list = decoded is Map
          ? decoded['chapters'] as List?
          : decoded as List?;
      if (list == null) return await _current(source) ? cached : const [];
      final chapters = <Chapter>[];
      for (final raw in list.whereType<Map>().take(1000)) {
        final json = raw.cast<String, Object?>();
        final start = _seconds(json['startTime'] ?? json['start_time']);
        if (start == null || !start.isFinite || start < 0 || start > 31536000) {
          continue;
        }
        chapters.add(
          Chapter(
            id: _uuid.v4(),
            episodeId: episodeId,
            startMs: (start * 1000).round(),
            title:
                json['title']?.toString() ?? 'Chapter ${chapters.length + 1}',
          ),
        );
      }
      chapters.sort((a, b) => a.startMs.compareTo(b.startMs));
      return await _database.transaction(() async {
        if (!await _current(source)) return const <Chapter>[];
        await (_database.delete(
          _database.chapters,
        )..where((row) => row.episodeId.equals(episodeId))).go();
        if (chapters.isNotEmpty) {
          await _database.batch(
            (batch) => batch.insertAll(_database.chapters, chapters),
          );
        }
        return chapters;
      });
    } on Object {
      if (!await _current(source)) return const [];
      if (cached.isNotEmpty) return cached;
      rethrow;
    }
  }

  Stream<List<TranscriptOption>> transcriptOptions(String episodeId) {
    final t = _database.transcripts;
    return (_database.selectOnly(t)
          ..addColumns([t.id, t.mimeType, t.language, t.url])
          ..where(t.episodeId.equals(episodeId))
          ..orderBy([
            OrderingTerm.asc(t.language),
            OrderingTerm.asc(t.mimeType),
            OrderingTerm.asc(t.id),
          ]))
        .map((row) {
          final language = row.read(t.language);
          final format = _format(row.read(t.mimeType), row.read(t.url)!);
          return (
            id: row.read(t.id)!,
            label: [
              if (language != null && language.isNotEmpty) language,
              format.name.toUpperCase(),
            ].join(' · '),
          );
        })
        .watch()
        .distinct(listEquals);
  }

  Stream<TranscriptDocument?> transcript(String episodeId, {String? trackId}) =>
      _source(episodeId).watchSingleOrNull().distinct().asyncMap(
        (source) => source == null ? null : _transcript(source, trackId),
      );

  Future<TranscriptDocument?> _transcript(
    _Source source,
    String? trackId,
  ) async {
    final episodeId = source.episodeId;
    final rows =
        await (_database.select(_database.transcripts)..where(
              (row) =>
                  row.episodeId.equals(episodeId) &
                  (trackId == null
                      ? const Constant(true)
                      : row.id.equals(trackId)),
            ))
            .get();
    if (rows.isEmpty) return null;
    int priority(Transcript row) => row.content?.isNotEmpty == true
        ? -1
        : _format(row.mimeType, row.url).index;
    rows.sort((left, right) {
      final order = priority(left).compareTo(priority(right));
      return order == 0 ? left.url.compareTo(right.url) : order;
    });
    final elapsed = Stopwatch()..start();
    for (final row in rows) {
      final remaining = AppConstants.contentRequestTimeout - elapsed.elapsed;
      try {
        return await _loadTranscript(
          source,
          row,
          rows.length > 1 && remaining > AppConstants.interactiveRequestTimeout
              ? AppConstants.interactiveRequestTimeout
              : remaining,
        );
      } on Object {
        if (row == rows.last ||
            elapsed.elapsed >= AppConstants.contentRequestTimeout) {
          rethrow;
        }
      }
    }
    return null;
  }

  Future<TranscriptDocument?> _loadTranscript(
    _Source source,
    Transcript selected,
    Duration timeout,
  ) async {
    final freshAfter = DateTime.now().toUtc().subtract(const Duration(days: 7));
    final decoded = decodeCachedTranscript(selected.content);
    final cached = decoded != null && decoded.segments.isNotEmpty
        ? decoded
        : null;
    if (cached != null &&
        selected.content?.startsWith(transcriptCachePrefix) == true &&
        selected.fetchedAt?.isAfter(freshAfter) == true) {
      return cached;
    }
    final transcriptUri = Uri.parse(selected.url);
    late final Map<String, Object?> payload;
    late final TranscriptDocument transcript;
    try {
      final document = await _network.get(
        transcriptUri,
        headers: await _headersFor(source, transcriptUri),
        maxBytes: AppConstants.transcriptLimitBytes,
        totalTimeout: timeout,
      );
      payload = await compute(_parseTranscriptPayload, (
        document.text,
        selected.mimeType,
        selected.url,
      ));
      transcript = TranscriptDocument.fromPayload(payload);
      if (transcript.segments.isEmpty) {
        throw const FeedParseException(
          'This transcript contains no readable text.',
        );
      }
    } on Object {
      if (!await _current(source)) return null;
      if (cached != null) return cached;
      rethrow;
    }
    final content = '$transcriptCachePrefix${jsonEncode(payload)}';
    return _database.transaction(() async {
      if (!await _current(source)) return null;
      final updated =
          await (_database.update(_database.transcripts)..where(
                (row) =>
                    row.id.equals(selected.id) & row.url.equals(selected.url),
              ))
              .write(
                TranscriptsCompanion(
                  content: Value(content),
                  fetchedAt: Value(DateTime.now().toUtc()),
                ),
              );
      if (updated == 0) return null;
      await _database.indexEpisodeTranscript(source.episodeId);
      return transcript;
    });
  }

  Future<Map<String, String>> _headersFor(_Source source, Uri uri) async {
    if (!source.isPrivate) return const {};
    final credential = source.credentialRef;
    final secret = credential == null
        ? null
        : await _privateFeeds.read(credential);
    if (secret == null) {
      throw const FeedParseException(
        'Update private access in podcast settings to reconnect.',
      );
    }
    return sameOrigin(uri, secret.url) ? secret.headers : const {};
  }

  double? _seconds(Object? value) {
    if (value is num) return value.toDouble();
    final raw = value?.toString();
    if (raw == null) return null;
    final direct = double.tryParse(raw);
    if (direct != null) return direct;
    final parts = raw.split(':').map(double.tryParse).toList();
    if (parts.any((part) => part == null)) return null;
    if (parts.length == 2 && parts[1]! >= 0 && parts[1]! < 60) {
      return parts[0]! * 60 + parts[1]!;
    }
    if (parts.length == 3 &&
        parts[1]! >= 0 &&
        parts[1]! < 60 &&
        parts[2]! >= 0 &&
        parts[2]! < 60) {
      return parts[0]! * 3600 + parts[1]! * 60 + parts[2]!;
    }
    return null;
  }
}

typedef TranscriptOption = ({String id, String label});

enum _TranscriptFormat { json, vtt, srt, text }

_TranscriptFormat _format(String? mimeType, String url) {
  final type = mimeType?.toLowerCase() ?? '';
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
  if (type.contains('json') || path.endsWith('.json')) {
    return _TranscriptFormat.json;
  }
  if (type.contains('vtt') || path.endsWith('.vtt')) {
    return _TranscriptFormat.vtt;
  }
  if (type.contains('srt') ||
      type.contains('subrip') ||
      path.endsWith('.srt')) {
    return _TranscriptFormat.srt;
  }
  return _TranscriptFormat.text;
}

Map<String, Object?> _parseTranscriptPayload((String, String?, String) input) {
  final (source, mimeType, url) = input;
  final format = _format(mimeType, url);
  if (format == _TranscriptFormat.json) {
    try {
      final decoded = jsonDecode(source);
      final rawSegments = decoded is Map
          ? decoded['segments'] ?? decoded['transcript'] ?? decoded['items']
          : decoded;
      if (rawSegments is List) {
        final segments = rawSegments
            .map(_jsonTranscriptSegment)
            .whereType<Map<String, Object?>>()
            .toList();
        return {'segments': segments};
      }
    } on FormatException {
      // Let automatic selection try the next publisher-supplied source.
    }
    return {'segments': <Object>[]};
  }
  if (format == _TranscriptFormat.vtt || format == _TranscriptFormat.srt) {
    final segments = <Map<String, Object?>>[];
    for (final block
        in source.replaceAll('\r\n', '\n').split(RegExp(r'\n\s*\n'))) {
      final lines = block
          .split('\n')
          .map((line) => line.trim())
          .where((line) => line.isNotEmpty)
          .toList();
      final timingIndex = lines.indexWhere((line) => line.contains('-->'));
      if (timingIndex < 0 || timingIndex + 1 >= lines.length) continue;
      final timing = lines[timingIndex].split('-->');
      if (timing.length != 2) continue;
      final sourceText = lines.skip(timingIndex + 1).join('\n').trim();
      final text =
          html_parser.parseFragment(sourceText).text?.trim() ?? sourceText;
      final startMs = _timestampMs(timing.first);
      if (text.isEmpty || startMs == null) continue;
      final segment = <String, Object?>{'text': text, 'startMs': startMs};
      final endMs = _timestampMs(
        timing.last.trim().split(RegExp(r'\s+')).first,
      );
      if (endMs != null) segment['endMs'] = endMs;
      segments.add(segment);
    }
    return {'segments': segments};
  }
  final text = html_parser.parseFragment(source).text?.trim() ?? source.trim();
  return {
    'segments': [
      if (text.isNotEmpty) {'text': text},
    ],
  };
}

Map<String, Object?>? _jsonTranscriptSegment(Object? raw) {
  if (raw is! Map) {
    final text = raw?.toString().trim();
    return text?.isNotEmpty == true ? {'text': text} : null;
  }
  final text =
      (raw['body'] ?? raw['text'] ?? raw['content'])?.toString().trim() ?? '';
  if (text.isEmpty) return null;
  final startSeconds = raw['startTime'] ?? raw['start_time'] ?? raw['start'];
  final startMs =
      _jsonTimeMs(startSeconds, milliseconds: false) ??
      _jsonTimeMs(raw['startMs'], milliseconds: true);
  final endSeconds = raw['endTime'] ?? raw['end_time'] ?? raw['end'];
  final endMs =
      _jsonTimeMs(endSeconds, milliseconds: false) ??
      _jsonTimeMs(raw['endMs'], milliseconds: true);
  final speaker = (raw['speaker'] ?? raw['voice'])?.toString().trim();
  final segment = <String, Object?>{'text': text};
  if (startMs != null) segment['startMs'] = startMs;
  if (endMs != null) segment['endMs'] = endMs;
  if (speaker?.isNotEmpty == true) segment['speaker'] = speaker;
  return segment;
}

int? _jsonTimeMs(Object? value, {required bool milliseconds}) {
  final number = value is num ? value.toDouble() : double.tryParse('$value');
  if (number == null || !number.isFinite || number < 0) return null;
  return milliseconds ? number.round() : (number * 1000).round();
}

int? _timestampMs(String value) {
  final normalized = value.trim().replaceAll(',', '.');
  final parts = normalized.split(':');
  if (parts.length < 2 || parts.length > 3) return null;
  final seconds = double.tryParse(parts.last);
  final minutes = int.tryParse(parts[parts.length - 2]);
  final hours = parts.length == 3 ? int.tryParse(parts.first) : 0;
  if (seconds == null || minutes == null || hours == null) return null;
  if (hours < 0 ||
      minutes < 0 ||
      minutes >= 60 ||
      !seconds.isFinite ||
      seconds < 0 ||
      seconds >= 60) {
    return null;
  }
  return ((hours * 3600 + minutes * 60 + seconds) * 1000).round();
}
