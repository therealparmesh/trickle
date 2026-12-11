import 'dart:convert';

const _legacyTranscriptPrefix = 'trickle-transcript-v1:';
const transcriptCachePrefix = 'trickle-transcript-v2:';

final class TranscriptSegment {
  const TranscriptSegment({
    required this.text,
    this.startMs,
    this.endMs,
    this.speaker,
  });

  final String text;
  final int? startMs;
  final int? endMs;
  final String? speaker;
}

final class TranscriptDocument {
  const TranscriptDocument(this.segments);

  final List<TranscriptSegment> segments;

  String get plainText => segments.map((segment) => segment.text).join('\n\n');
  bool get hasTiming => segments.any((segment) => segment.startMs != null);

  static TranscriptDocument fromPayload(Map<String, Object?> payload) {
    final rawSegments = payload['segments'];
    if (rawSegments is! List) return const TranscriptDocument([]);
    return TranscriptDocument([
      for (final raw in rawSegments.whereType<Map>())
        if ((raw['text']?.toString().trim() ?? '').isNotEmpty)
          TranscriptSegment(
            text: raw['text']!.toString().trim(),
            startMs: _intOrNull(raw['startMs']),
            endMs: _intOrNull(raw['endMs']),
            speaker: switch (raw['speaker']?.toString().trim()) {
              final value? when value.isNotEmpty => value,
              _ => null,
            },
          ),
    ]);
  }
}

TranscriptDocument? decodeCachedTranscript(String? content) {
  final value = content?.trim();
  if (value == null || value.isEmpty) return null;
  final prefix = value.startsWith(_legacyTranscriptPrefix)
      ? _legacyTranscriptPrefix
      : transcriptCachePrefix;
  if (!value.startsWith(prefix)) {
    return TranscriptDocument([TranscriptSegment(text: value)]);
  }
  try {
    final decoded = jsonDecode(value.substring(prefix.length));
    return decoded is Map
        ? TranscriptDocument.fromPayload(decoded.cast<String, Object?>())
        : null;
  } on Object {
    return null;
  }
}

int? _intOrNull(Object? value) {
  if (value is int) return value;
  return int.tryParse('$value');
}
