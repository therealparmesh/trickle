import 'dart:convert';

import 'package:bip340/bip340.dart' as bip340;
import 'package:crypto/crypto.dart';

import '../../core/constants.dart';

const nostrPostKinds = <int>{1, 20, 21, 22, 1222, 30023, 34235, 34236};
const nostrMaxAcceptedDeletionsPerRelay = 200;
const nostrMaxAcceptedPostsPerRelay = 200;

/// Replies carry a `root` or `reply` marker. Only kind 1 notes still use the
/// deprecated positional form, where any unmarked `e` tag means a reply.
bool isNostrReply(int kind, List<Object?> tags) => tags.any((tag) {
  if (tag is! List || tag.isEmpty || (tag.first != 'e' && tag.first != 'a')) {
    return false;
  }
  final marker = tag.length < 4 ? '' : tag[3];
  return marker == 'root' ||
      marker == 'reply' ||
      (kind == 1 && tag.first == 'e' && marker == '');
});

final class NostrEvent {
  const NostrEvent({
    required this.id,
    required this.publicKey,
    required this.createdAt,
    required this.kind,
    required this.tags,
    required this.content,
  });

  final String id;
  final String publicKey;
  final DateTime createdAt;
  final int kind;
  final List<List<String>> tags;
  final String content;

  String? firstTag(String name) {
    for (final tag in tags) {
      if (tag.length >= 2 && tag.first == name && tag[1].trim().isNotEmpty) {
        return tag[1].trim();
      }
    }
    return null;
  }

  String? get address {
    if (kind < 30000 || kind >= 40000) return null;
    return '$kind:$publicKey:${firstTag('d') ?? ''}';
  }
}

final class NostrAttachmentData {
  const NostrAttachmentData({
    required this.url,
    required this.mimeType,
    required this.previewUrl,
    required this.alt,
    required this.width,
    required this.height,
    required this.durationMs,
    required this.fallbackUrls,
  });

  final String url;
  final String? mimeType;
  final String? previewUrl;
  final String? alt;
  final int? width;
  final int? height;
  final int? durationMs;
  final List<String> fallbackUrls;

  ArticleMediaKind get kind => ArticleMediaKind.attachment(url, mimeType);
}

final class NostrPostData {
  const NostrPostData({
    required this.eventId,
    required this.address,
    required this.title,
    required this.summary,
    required this.content,
    required this.contentFormat,
    required this.contentWarning,
    required this.mediaKind,
    required this.publishedAt,
    required this.createdAt,
    required this.attachments,
  });

  final String eventId;
  final String? address;
  final String title;
  final String? summary;
  final String content;
  final ArticleContentFormat contentFormat;
  final String? contentWarning;
  final ArticleMediaKind mediaKind;

  /// The author's original publication time, which stays fixed across edits.
  final DateTime publishedAt;

  /// The signed time of this version, used to order edits and deletions.
  final DateTime createdAt;
  final List<NostrAttachmentData> attachments;
}

final class NostrProfileData {
  const NostrProfileData({
    required this.name,
    required this.about,
    required this.picture,
  });

  final String? name;
  final String? about;
  final String? picture;
}

final class NostrRefreshData {
  const NostrRefreshData({
    required this.profile,
    required this.posts,
    required this.deletedEvents,
    required this.deletedAddresses,
    required this.advertisedRelays,
  });

  final NostrProfileData? profile;
  final List<NostrPostData> posts;
  final Map<String, DateTime> deletedEvents;
  final Map<String, DateTime> deletedAddresses;
  final List<String> advertisedRelays;
}

NostrRefreshData parseAndVerifyNostrEvents(Map<String, Object?> input) {
  final expectedKey = input['publicKey'] as String;
  final rawEvents = input['events'] as List? ?? const [];
  final verifiedByIndex = List<NostrEvent?>.generate(rawEvents.length, (index) {
    final raw = rawEvents[index];
    if (raw is! Map) return null;
    return _verifiedEvent(raw.cast<String, Object?>(), expectedKey);
  }, growable: false);
  final rawBatches = input['relayEventIndices'] as List?;
  final batches = rawBatches == null
      ? <List<int>>[
          List<int>.generate(verifiedByIndex.length, (index) => index),
        ]
      : <List<int>>[
          for (final batch in rawBatches)
            if (batch is List) batch.whereType<int>().toList(growable: false),
        ];

  final metadata = <String, NostrEvent>{};
  final deletedEvents = <String, DateTime>{};
  final deletedAddresses = <String, DateTime>{};
  final postsByRelay = <List<NostrEvent>>[];
  // A deletion from any relay can change which posts survive on another.
  for (final batch in batches) {
    final batchEvents = <NostrEvent>[];
    final seenIds = <String>{};
    for (final index in batch) {
      if (index < 0 || index >= verifiedByIndex.length) continue;
      final event = verifiedByIndex[index];
      if (event != null && seenIds.add(event.id)) {
        batchEvents.add(event);
      }
    }
    batchEvents.sort(_compareEventsNewestFirst);
    var acceptedDeletions = 0;
    final posts = <NostrEvent>[];
    for (final event in batchEvents) {
      if (event.kind == 5) {
        if (acceptedDeletions >= nostrMaxAcceptedDeletionsPerRelay) continue;
        if (_recordDeletionTargets(event, deletedEvents, deletedAddresses)) {
          acceptedDeletions++;
        }
      } else if (nostrPostKinds.contains(event.kind)) {
        if (!isNostrReply(event.kind, event.tags)) posts.add(event);
      } else {
        metadata[event.id] = event;
      }
    }
    postsByRelay.add(posts);
  }

  final events = metadata.values.toList()..sort(_compareEventsNewestFirst);
  NostrProfileData? profile;
  var advertisedRelays = const <String>[];
  for (final event in events) {
    if (event.kind == 0 && profile == null) {
      profile = _profile(event.content);
    } else if (event.kind == 10002 && advertisedRelays.isEmpty) {
      advertisedRelays = event.tags
          .where(
            (tag) =>
                tag.length >= 2 &&
                tag.first == 'r' &&
                (tag.length < 3 || tag[2].isEmpty || tag[2] == 'write'),
          )
          .map((tag) => tag[1])
          .toList(growable: false);
    }
  }

  final newestByIdentity = <String, NostrEvent>{};
  for (final posts in postsByRelay) {
    final identities = <String>{};
    for (final event in posts) {
      final address = event.address;
      if (deletedEvents.containsKey(event.id) ||
          (address != null &&
              _deletedAtOrAfter(deletedAddresses[address], event.createdAt))) {
        continue;
      }
      final identity = address ?? event.id;
      if (!identities.add(identity)) continue;
      final previous = newestByIdentity[identity];
      if (previous == null || _compareEventsNewestFirst(event, previous) < 0) {
        newestByIdentity[identity] = event;
      }
      if (identities.length == nostrMaxAcceptedPostsPerRelay) break;
    }
  }
  final posts = newestByIdentity.values.toList()
    ..sort(_compareEventsNewestFirst);
  return NostrRefreshData(
    profile: profile,
    posts: posts.map(_post).toList(growable: false),
    deletedEvents: deletedEvents,
    deletedAddresses: deletedAddresses,
    advertisedRelays: advertisedRelays,
  );
}

int _compareEventsNewestFirst(NostrEvent left, NostrEvent right) {
  final date = right.createdAt.compareTo(left.createdAt);
  return date != 0 ? date : left.id.compareTo(right.id);
}

bool _recordDeletionTargets(
  NostrEvent event,
  Map<String, DateTime> deletedEvents,
  Map<String, DateTime> deletedAddresses,
) {
  var hasTarget = false;
  for (final tag in event.tags) {
    if (tag.length < 2) continue;
    final target = tag[1];
    if (tag.first == 'e' && _isHex(target, 64)) {
      _recordLatestDeletion(deletedEvents, target, event.createdAt);
    } else if (tag.first == 'a' && _isAuthorAddress(target, event.publicKey)) {
      _recordLatestDeletion(deletedAddresses, target, event.createdAt);
    } else {
      continue;
    }
    hasTarget = true;
  }
  return hasTarget;
}

bool _isAuthorAddress(String target, String key) {
  final separator = target.indexOf(':');
  if (separator != 5 || !target.startsWith('$key:', separator + 1)) {
    return false;
  }
  final kind = int.tryParse(target.substring(0, separator));
  return kind != null && kind >= 30000 && kind < 40000;
}

void _recordLatestDeletion(
  Map<String, DateTime> deletions,
  String identity,
  DateTime createdAt,
) {
  final stored = deletions[identity];
  if (stored == null || createdAt.isAfter(stored)) {
    deletions[identity] = createdAt;
  }
}

bool _deletedAtOrAfter(DateTime? deletion, DateTime event) =>
    deletion != null && !deletion.isBefore(event);

bool isNostrPostDeleted(
  Map<String, DateTime> deletions, {
  required String? eventId,
  required String? address,
  required DateTime? createdAt,
}) {
  if (eventId != null && deletions.containsKey('e:$eventId')) return true;
  final cutoff = address == null ? null : deletions['a:$address'];
  return cutoff != null && (createdAt == null || !createdAt.isAfter(cutoff));
}

NostrEvent? _verifiedEvent(Map<String, Object?> json, String expectedKey) {
  final id = json['id'];
  final publicKey = json['pubkey'];
  final createdAt = json['created_at'];
  final kind = json['kind'];
  final content = json['content'];
  final signature = json['sig'];
  final rawTags = json['tags'];
  if (id is! String ||
      publicKey is! String ||
      publicKey != expectedKey ||
      createdAt is! int ||
      kind is! int ||
      content is! String ||
      signature is! String ||
      rawTags is! List ||
      createdAt < 0 ||
      createdAt > 253402300799 ||
      !_isHex(id, 64) ||
      !_isHex(publicKey, 64) ||
      !_isHex(signature, 128) ||
      content.length > 1024 * 1024 ||
      rawTags.length > 1000) {
    return null;
  }
  final tags = <List<String>>[];
  for (final rawTag in rawTags) {
    if (rawTag is! List || rawTag.length > 32) return null;
    final tag = rawTag.whereType<String>().toList(growable: false);
    if (tag.length != rawTag.length ||
        tag.any((value) => value.length > 8192)) {
      return null;
    }
    tags.add(tag);
  }
  final serialized = jsonEncode([0, publicKey, createdAt, kind, tags, content]);
  final calculated = sha256.convert(utf8.encode(serialized)).toString();
  if (calculated != id) return null;
  try {
    if (!bip340.verify(publicKey, id, signature)) return null;
  } on Object {
    return null;
  }
  return NostrEvent(
    id: id,
    publicKey: publicKey,
    createdAt: DateTime.fromMillisecondsSinceEpoch(
      createdAt * 1000,
      isUtc: true,
    ),
    kind: kind,
    tags: tags,
    content: content,
  );
}

NostrProfileData? _profile(String content) {
  try {
    final json = jsonDecode(content);
    if (json is! Map) return null;
    return NostrProfileData(
      name:
          _shortText(json['display_name'], 120) ??
          _shortText(json['name'], 120),
      about: _shortText(json['about'], 4000),
      picture: _publicMediaUrl(json['picture']),
    );
  } on Object {
    return null;
  }
}

NostrPostData _post(NostrEvent event) {
  final titleTag = event.firstTag('title');
  final summaryTag = event.firstTag('summary');
  final attachments = _attachments(event);
  final withoutMediaUrls = _withoutAttachmentUrls(
    event.content,
    attachments.map((item) => item.url),
  ).trim();
  final titleSource = titleTag ?? summaryTag ?? withoutMediaUrls;
  final title = _postTitle(titleSource, event.kind);
  final warningTag = event.tags
      .where((tag) => tag.isNotEmpty && tag.first == 'content-warning')
      .firstOrNull;
  final warning = warningTag == null
      ? null
      : warningTag.length > 1 && warningTag[1].trim().isNotEmpty
      ? warningTag[1].trim()
      : 'Sensitive content';
  return NostrPostData(
    eventId: event.id,
    address: event.address,
    title: title,
    summary: summaryTag ?? (event.kind == 30023 ? null : withoutMediaUrls),
    content: withoutMediaUrls,
    contentFormat: event.kind == 30023
        ? ArticleContentFormat.markdown
        : ArticleContentFormat.plainText,
    contentWarning: warning,
    mediaKind: _mediaKind(attachments),
    publishedAt: _originalPublishedAt(event),
    createdAt: event.createdAt,
    attachments: attachments,
  );
}

/// Editable posts keep their first `published_at` time. A later or oversized
/// value cannot move a post ahead of the version that carries it.
DateTime _originalPublishedAt(NostrEvent event) {
  if (event.address == null) return event.createdAt;
  final seconds = int.tryParse(event.firstTag('published_at') ?? '');
  final createdSeconds = event.createdAt.millisecondsSinceEpoch ~/ 1000;
  if (seconds == null || seconds < 0 || seconds >= createdSeconds) {
    return event.createdAt;
  }
  return DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
}

ArticleMediaKind _mediaKind(List<NostrAttachmentData> attachments) {
  final kinds = attachments.map((item) => item.kind).toSet()
    ..remove(ArticleMediaKind.none);
  return kinds.isEmpty
      ? ArticleMediaKind.none
      : kinds.length == 1
      ? kinds.single
      : ArticleMediaKind.mixed;
}

List<NostrAttachmentData> _attachments(NostrEvent event) {
  const maxAttachments = 20;
  final result = <NostrAttachmentData>[];
  final seen = <String>{};
  for (final tag in event.tags) {
    if (result.length == maxAttachments) break;
    if (tag.length < 2 || tag.first != 'imeta') continue;
    final fields = <String, List<String>>{};
    for (final value in tag.skip(1)) {
      final separator = value.indexOf(' ');
      if (separator <= 0) continue;
      final name = value.substring(0, separator);
      final field = value.substring(separator + 1).trim();
      if (field.isNotEmpty) fields.putIfAbsent(name, () => []).add(field);
    }
    final url = _publicMediaUrl(fields['url']?.firstOrNull);
    if (url == null || !seen.add(url)) continue;
    final dimensions = fields['dim']?.firstOrNull?.split('x');
    result.add(
      NostrAttachmentData(
        url: url,
        mimeType: fields['m']?.firstOrNull,
        previewUrl: _publicMediaUrl(
          fields['image']?.firstOrNull ?? fields['thumb']?.firstOrNull,
        ),
        alt: _shortText(fields['alt']?.firstOrNull, 1000),
        width: _positiveInt(dimensions?.firstOrNull),
        height: _positiveInt(dimensions?.elementAtOrNull(1)),
        durationMs: _durationMs(fields['duration']?.firstOrNull),
        fallbackUrls: [
          for (final fallback in fields['fallback'] ?? const <String>[])
            ?_publicMediaUrl(fallback),
        ].take(10).toList(growable: false),
      ),
    );
  }
  if (result.isEmpty) {
    final taggedUrl = _publicMediaUrl(event.firstTag('url'));
    if (taggedUrl != null) {
      result.add(
        NostrAttachmentData(
          url: taggedUrl,
          mimeType: event.firstTag('m'),
          previewUrl: _publicMediaUrl(event.firstTag('image')),
          alt: _shortText(event.firstTag('alt'), 1000),
          width: null,
          height: null,
          durationMs: _durationMs(event.firstTag('duration')),
          fallbackUrls: const [],
        ),
      );
    }
  }
  return result;
}

String _postTitle(String source, int kind) {
  final compact = source.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (compact.isEmpty) {
    return switch (kind) {
      20 => 'Picture',
      21 || 22 || 34235 || 34236 => 'Video',
      1222 => 'Voice note',
      _ => 'Post',
    };
  }
  return compact.runes.length <= 120
      ? compact
      : '${String.fromCharCodes(compact.runes.take(119))}…';
}

String _withoutAttachmentUrls(String content, Iterable<String> urls) {
  var value = content;
  for (final url in urls) {
    value = value.replaceAll(url, '');
  }
  return value;
}

String? _publicMediaUrl(Object? raw) {
  if (raw is! String) return null;
  final uri = Uri.tryParse(raw.trim());
  if (uri == null ||
      uri.scheme.toLowerCase() != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  return uri.toString();
}

String? _shortText(Object? value, int limit) {
  if (value is! String) return null;
  final text = value.trim();
  if (text.isEmpty) return null;
  return text.length <= limit
      ? text
      : String.fromCharCodes(text.runes.take(limit));
}

int? _positiveInt(String? raw) {
  final value = int.tryParse(raw ?? '');
  return value != null && value > 0 ? value : null;
}

int? _durationMs(String? raw) {
  final seconds = double.tryParse(raw ?? '');
  if (seconds == null ||
      !seconds.isFinite ||
      seconds <= 0 ||
      seconds > const Duration(days: 7).inSeconds) {
    return null;
  }
  return (seconds * 1000).round();
}

bool _isHex(String value, int length) =>
    value.length == length && RegExp(r'^[0-9a-f]+$').hasMatch(value);
