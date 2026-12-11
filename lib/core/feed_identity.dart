import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'url_identity.dart';
import 'youtube_support.dart';

bool feedUrlMayContainCredentials(Uri url) =>
    url.hasQuery && !isYouTubeAddress(url);

String stableContentId(String scope, String identity) {
  return sha256.convert(utf8.encode('$scope|$identity')).toString();
}

// Existing private podcasts used a query-free identity. Only use this to
// locate older rows, then verify the media URL before reusing them.
String legacyPrivateEpisodeIdentity({
  required Uri enclosureUrl,
  required DateTime? publishedAt,
  required String title,
}) {
  final published = publishedAt?.toUtc().millisecondsSinceEpoch;
  final url = enclosureUrl.replace(userInfo: '', query: '', fragment: '');
  return '$url|${published ?? title.trim().toLowerCase()}';
}

// Drift stores publication times in whole seconds. Use that same precision
// for fresh and restored items, while still recognizing pre-upgrade IDs.
int? _publicationTime(DateTime? date, bool legacyMilliseconds) {
  if (date == null) return null;
  final ms = date.millisecondsSinceEpoch;
  return legacyMilliseconds ? ms : ms ~/ 1000 * 1000;
}

String episodeIdentity({
  required String? guid,
  bool legacyMilliseconds = false,
  required Uri enclosureUrl,
  required DateTime? publishedAt,
  required String title,
}) {
  final normalizedGuid = guid?.trim();
  if (normalizedGuid?.isNotEmpty == true) return normalizedGuid!;
  final published = _publicationTime(publishedAt, legacyMilliseconds);
  return [
    credentialAgnosticUrl(enclosureUrl),
    published ?? title.trim().toLowerCase(),
  ].join('|');
}

String articleIdentity({
  required String? guid,
  bool legacyMilliseconds = false,
  required Uri? canonicalUrl,
  required DateTime? publishedAt,
  required String title,
}) {
  final normalizedGuid = guid?.trim();
  if (normalizedGuid?.isNotEmpty == true) return normalizedGuid!;
  final published = _publicationTime(publishedAt, legacyMilliseconds);
  final normalizedTitle = title.trim().toLowerCase();
  if (canonicalUrl == null || canonicalUrl.host.isEmpty) {
    return '$normalizedTitle|${published ?? 0}';
  }
  return [
    credentialAgnosticUrl(canonicalUrl),
    published ?? normalizedTitle,
  ].join('|');
}
