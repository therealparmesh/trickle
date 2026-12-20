import 'dart:convert';
import 'dart:io';

import 'package:xml/xml.dart';

import '../../core/constants.dart';
import '../../core/errors.dart';
import '../../core/formatters.dart';
import '../../core/url_identity.dart';
import '../../domain/feed_models.dart';

final class FeedParser {
  const FeedParser();

  ParsedFeed parse(String source, Uri sourceUrl, {FeedKind? kind}) {
    final trimmed = source.trimLeft();
    if (trimmed.startsWith('{')) return _parseJson(trimmed, sourceUrl, kind);
    try {
      final document = XmlDocument.parse(source);
      final root = document.rootElement;
      if (root.name.local.toLowerCase() == 'feed') {
        return _parseAtom(root, sourceUrl, kind);
      }
      return _parseRss(root, sourceUrl, kind);
    } on XmlParserException {
      throw const FeedParseException('This feed contains invalid XML.');
    } on FeedParseException {
      rethrow;
    } on Object {
      throw const FeedParseException(
        'This address did not contain a supported feed.',
      );
    }
  }

  ParsedFeed _parseRss(XmlElement root, Uri sourceUrl, FeedKind? kind) {
    final channel = root.name.local.toLowerCase() == 'channel'
        ? root
        : root.childElements
              .where((e) => e.name.local.toLowerCase() == 'channel')
              .firstOrNull;
    if (channel == null) {
      throw const FeedParseException('The RSS feed has no channel.');
    }
    final title = _childText(channel, 'title') ?? sourceUrl.host;
    final image = _rssImage(channel, sourceUrl);
    final channelItems = channel.childElements.where(_isRssItem);
    final items = identical(root, channel)
        ? channelItems
        : channelItems.followedBy(root.childElements.where(_isRssItem));
    final episodes = <ParsedEpisode>[];
    final articles = <ParsedArticle>[];
    for (final item in items.take(5000)) {
      final enclosure = _audioEnclosure(
        item.childElements.where((element) {
          final name = element.name.local.toLowerCase();
          return name == 'enclosure' || name == 'content';
        }),
        sourceUrl,
      );
      if (enclosure != null) {
        episodes.add(_rssEpisode(item, sourceUrl, image, enclosure));
      }
      articles.add(_rssArticle(item, sourceUrl));
    }
    return _exclusiveFeed(
      kind: kind,
      title: title,
      description: _plainText(_childText(channel, 'description')),
      siteUrl: _childUri(channel, 'link', sourceUrl),
      imageUrl: image,
      author:
          _childText(channel, 'author') ??
          _childText(channel, 'itunes:author') ??
          _childText(channel, 'managingEditor'),
      episodes: episodes,
      articles: articles,
      hasPodcastMetadata: _hasPodcastMetadata(channel),
    );
  }

  Uri? _chapterLink(XmlElement item, Uri sourceUrl) {
    final chapters = _child(item, 'podcast:chapters');
    return _xmlUri(chapters, chapters?.getAttribute('url'), sourceUrl);
  }

  List<ParsedTranscript> _transcripts(XmlElement item, Uri sourceUrl) => [
    for (final element in _children(item, 'podcast:transcript'))
      if (_xmlUri(element, element.getAttribute('url'), sourceUrl)
          case final url?)
        ParsedTranscript(
          url: url,
          mimeType: element.getAttribute('type'),
          language: element.getAttribute('language')?.trim(),
        ),
  ];

  ParsedEpisode _rssEpisode(
    XmlElement item,
    Uri sourceUrl,
    Uri? feedImage,
    _Enclosure enclosure,
  ) {
    return ParsedEpisode(
      guid: _childText(item, 'guid'),
      title:
          _childText(item, 'title') ??
          _childText(item, 'itunes:title') ??
          'Untitled episode',
      description:
          _childText(item, 'content:encoded') ??
          _childText(item, 'description'),
      enclosureUrl: enclosure.url,
      webpageUrl: _childUri(item, 'link', sourceUrl),
      mimeType: enclosure.type,
      imageUrl: _itemImage(item, sourceUrl) ?? feedImage,
      publishedAt: _date(
        _childText(item, 'pubDate') ?? _childText(item, 'published'),
      ),
      duration: _duration(_childText(item, 'itunes:duration')),
      fileSize: enclosure.length,
      explicit: _explicit(_childText(item, 'itunes:explicit')),
      chaptersUrl: _chapterLink(item, sourceUrl),
      transcripts: _transcripts(item, sourceUrl),
    );
  }

  ParsedArticle _rssArticle(XmlElement item, Uri sourceUrl) {
    final content =
        _childText(item, 'content:encoded') ?? _childText(item, 'description');
    return ParsedArticle(
      guid: _childText(item, 'guid'),
      title:
          _childText(item, 'title') ??
          _childText(item, 'itunes:title') ??
          'Untitled article',
      author:
          _childText(item, 'author') ??
          _childText(item, 'itunes:author') ??
          _childText(item, 'dc:creator'),
      summary: _plainText(_childText(item, 'description')),
      contentHtml: content,
      canonicalUrl: _childUri(item, 'link', sourceUrl),
      imageUrl: _itemImage(item, sourceUrl),
      publishedAt: _date(
        _childText(item, 'pubDate') ?? _childText(item, 'dc:date'),
      ),
    );
  }

  ParsedFeed _parseAtom(XmlElement root, Uri sourceUrl, FeedKind? kind) {
    final episodes = <ParsedEpisode>[];
    final articles = <ParsedArticle>[];
    final feedImage =
        _childUri(root, 'logo', sourceUrl) ??
        _childUri(root, 'icon', sourceUrl);
    for (final entry in _children(root, 'entry').take(5000)) {
      final enclosure = _audioEnclosure(_atomEnclosures(entry), sourceUrl);
      final alternate = _atomAlternate(entry, sourceUrl);
      final id = _childText(entry, 'id');
      final published = _date(
        _childText(entry, 'published') ?? _childText(entry, 'updated'),
      );
      final summary =
          _atomHtml(entry, 'summary') ??
          _escapedText(_qualifiedDescendantText(entry, 'media:description'));
      final content = _atomHtml(entry, 'content') ?? summary;
      final title = _plainText(_atomHtml(entry, 'title'));
      final entryImage = _atomEntryImage(entry, sourceUrl);
      if (enclosure != null) {
        episodes.add(
          ParsedEpisode(
            guid: id,
            title: title ?? 'Untitled episode',
            description: content,
            enclosureUrl: enclosure.url,
            webpageUrl: alternate,
            mimeType: enclosure.type,
            imageUrl: entryImage ?? feedImage,
            publishedAt: published,
            duration: null,
            fileSize: enclosure.length,
            explicit: false,
            chaptersUrl: _chapterLink(entry, sourceUrl),
            transcripts: _transcripts(entry, sourceUrl),
          ),
        );
      }
      articles.add(
        ParsedArticle(
          guid: id,
          title: title ?? 'Untitled article',
          author: _childText(_child(entry, 'author'), 'name'),
          summary: _plainText(summary),
          contentHtml: content,
          canonicalUrl: alternate,
          imageUrl: entryImage,
          publishedAt: published,
        ),
      );
    }
    return _exclusiveFeed(
      kind: kind,
      title: _plainText(_atomHtml(root, 'title')) ?? sourceUrl.host,
      description: _plainText(_atomHtml(root, 'subtitle')),
      siteUrl: _atomAlternate(root, sourceUrl),
      imageUrl: feedImage,
      author: _childText(_child(root, 'author'), 'name'),
      episodes: episodes,
      articles: articles,
      hasPodcastMetadata: _hasPodcastMetadata(root),
    );
  }

  ParsedFeed _parseJson(String source, Uri sourceUrl, FeedKind? kind) {
    try {
      final data = (jsonDecode(source) as Map).cast<String, Object?>();
      final items = data['items'];
      if (items is! List ||
          !const {
            'https://jsonfeed.org/version/1',
            'https://jsonfeed.org/version/1.1',
          }.contains(data['version'])) {
        throw const FeedParseException(
          'This address did not contain a JSON Feed.',
        );
      }
      final episodes = <ParsedEpisode>[];
      final articles = <ParsedArticle>[];
      final icon = resolveWebUri(
        data['icon'] as String? ?? data['favicon'] as String?,
        sourceUrl,
      );
      for (final raw in items.take(5000)) {
        try {
          if (raw is! Map) continue;
          final item = raw.cast<String, Object?>();
          final audio = (item['attachments'] as List? ?? const [])
              .whereType<Map>()
              .where(
                (attachment) => _isAudioType(
                  attachment['mime_type'] as String?,
                  attachment['url'] as String?,
                ),
              )
              .firstOrNull;
          final audioUrl = resolveWebUri(audio?['url'] as String?, sourceUrl);
          final id = item['id']?.toString();
          final title = item['title'] as String?;
          final summary = item['summary'] as String?;
          final url = resolveWebUri(
            item['url'] as String? ?? item['external_url'] as String?,
            sourceUrl,
          );
          final image = resolveWebUri(
            item['image'] as String? ?? item['banner_image'] as String?,
            sourceUrl,
          );
          final published = _date(item['date_published'] as String?);
          final html = (item['content_html'] as String?)?.trim();
          final content = html?.isNotEmpty == true
              ? html
              : _escapedText(item['content_text'] as String?);
          if (audio != null && audioUrl != null) {
            episodes.add(
              ParsedEpisode(
                guid: id,
                title: title ?? 'Untitled episode',
                description: content ?? _escapedText(summary),
                enclosureUrl: audioUrl,
                webpageUrl: url,
                mimeType: audio['mime_type'] as String?,
                imageUrl: image ?? icon,
                publishedAt: published,
                duration: _jsonDuration(audio['duration_in_seconds']),
                fileSize: _positiveNumber(audio['size_in_bytes']),
                explicit: false,
                chaptersUrl: null,
                transcripts: const [],
              ),
            );
          }
          articles.add(
            ParsedArticle(
              guid: id,
              title: title ?? 'Untitled article',
              author: _jsonAuthor(item),
              summary: summary,
              contentHtml: content,
              canonicalUrl: url,
              imageUrl: image,
              publishedAt: published,
            ),
          );
        } on Object {
          // One malformed JSON Feed item must not hide every valid item.
        }
      }
      return _exclusiveFeed(
        kind: kind,
        title: data['title'] as String? ?? sourceUrl.host,
        description: _plainText(data['description'] as String?),
        siteUrl: resolveWebUri(data['home_page_url'] as String?, sourceUrl),
        imageUrl: icon,
        author: _jsonAuthor(data),
        episodes: episodes,
        articles: articles,
        hasPodcastMetadata: false,
      );
    } on FeedParseException {
      rethrow;
    } on Object {
      throw const FeedParseException('The JSON Feed is malformed.');
    }
  }

  String? _jsonAuthor(Map<String, Object?> data) {
    final author = data['author'];
    if (author is Map) return author['name']?.toString();
    final authors = data['authors'];
    if (authors is List && authors.isNotEmpty && authors.first is Map) {
      return (authors.first as Map)['name']?.toString();
    }
    return null;
  }

  bool _isRssItem(XmlElement element) =>
      element.name.local.toLowerCase() == 'item';

  Uri? _atomAlternate(XmlElement parent, Uri sourceUrl) {
    for (final link in _children(parent, 'link')) {
      final rel = link.getAttribute('rel')?.trim().toLowerCase();
      if (rel != null && rel != 'alternate') continue;
      final url = _xmlUri(link, link.getAttribute('href'), sourceUrl);
      if (url != null) return url;
    }
    return null;
  }

  Iterable<XmlElement> _atomEnclosures(XmlElement entry) =>
      _children(entry, 'link').where(
        (link) => (link.getAttribute('rel') ?? '')
            .toLowerCase()
            .split(RegExp(r'\s+'))
            .contains('enclosure'),
      );

  String? _atomHtml(XmlElement parent, String localName) {
    final element = _child(parent, localName);
    if (element == null) return null;

    final type = (element.getAttribute('type') ?? 'text').trim().toLowerCase();
    if (type == 'text' || type == 'text/plain') {
      return _escapedText(element.innerText);
    }
    if (type == 'html' || type == 'text/html') {
      final value = element.innerText.trim();
      return value.isEmpty ? null : value;
    }
    if (type == 'xhtml' || type == 'application/xhtml+xml') {
      final wrapper = element.childElements.firstOrNull;
      if (wrapper == null || wrapper.name.local.toLowerCase() != 'div') {
        return null;
      }
      final value = wrapper.children.map((node) => node.toXmlString()).join();
      final trimmed = value.trim();
      return trimmed.isEmpty ? null : trimmed;
    }
    return null;
  }

  String? _escapedText(String? source) {
    if (source == null) return null;
    final value = source.trim();
    if (value.isEmpty) return null;
    return const HtmlEscape(HtmlEscapeMode.element).convert(value);
  }

  _Enclosure? _audioEnclosure(Iterable<XmlElement> elements, Uri sourceUrl) {
    for (final element in elements) {
      final url = element.getAttribute('url') ?? element.getAttribute('href');
      final medium = element.getAttribute('medium')?.trim().toLowerCase();
      if (medium == 'video' || medium == 'image') continue;
      final type = element.getAttribute('type') ?? medium;
      if (!_isAudioType(type, url)) continue;
      final parsed = _xmlUri(element, url, sourceUrl);
      if (parsed != null) {
        return _Enclosure(
          parsed,
          type,
          _positiveInt(
            element.getAttribute('length') ?? element.getAttribute('fileSize'),
          ),
        );
      }
    }
    return null;
  }

  bool _isAudioType(String? type, String? url) {
    final normalized = type?.trim().toLowerCase() ?? '';
    if (normalized.startsWith('audio/') || normalized == 'audio') return true;
    if (normalized.startsWith('video/') ||
        normalized.startsWith('image/') ||
        normalized == 'video' ||
        normalized == 'image') {
      return false;
    }
    final path = Uri.tryParse(url ?? '')?.path.toLowerCase() ?? '';
    return const [
      '.mp3',
      '.m4a',
      '.aac',
      '.ogg',
      '.opus',
      '.flac',
      '.m3u8',
    ].any(path.endsWith);
  }

  Uri? _rssImage(XmlElement channel, Uri sourceUrl) {
    final itunesImage = _child(channel, 'itunes:image');
    return _xmlUri(itunesImage, itunesImage?.getAttribute('href'), sourceUrl) ??
        _childUri(_child(channel, 'image'), 'url', sourceUrl);
  }

  Uri? _itemImage(XmlElement item, Uri sourceUrl) {
    XmlElement? first(String qualifiedName) {
      for (final element in item.descendants.whereType<XmlElement>()) {
        if (_isQualified(element, qualifiedName)) return element;
      }
      return null;
    }

    for (final image in [first('media:thumbnail'), first('itunes:image')]) {
      final url = _xmlUri(
        image,
        image?.getAttribute('url') ?? image?.getAttribute('href'),
        sourceUrl,
      );
      if (url != null) return url;
    }
    for (final content in item.descendants.whereType<XmlElement>()) {
      if (!_isQualified(content, 'media:content')) continue;
      final raw = content.getAttribute('url') ?? content.getAttribute('href');
      final medium = content.getAttribute('medium')?.trim().toLowerCase();
      final type = content.getAttribute('type')?.trim().toLowerCase();
      if (!_isImageType(type: type, medium: medium, url: raw)) continue;
      final url = _xmlUri(content, raw, sourceUrl);
      if (url != null) return url;
    }
    for (final enclosure in item.childElements) {
      if (enclosure.name.local.toLowerCase() != 'enclosure') continue;
      final raw = enclosure.getAttribute('url');
      if (!_isImageType(type: enclosure.getAttribute('type'), url: raw)) {
        continue;
      }
      final url = _xmlUri(enclosure, raw, sourceUrl);
      if (url != null) return url;
    }
    return null;
  }

  Uri? _atomEntryImage(XmlElement entry, Uri sourceUrl) {
    final mediaImage = _itemImage(entry, sourceUrl);
    if (mediaImage != null) return mediaImage;
    for (final link in _atomEnclosures(entry)) {
      final raw = link.getAttribute('href');
      if (!_isImageType(type: link.getAttribute('type'), url: raw)) continue;
      final url = _xmlUri(link, raw, sourceUrl);
      if (url != null) return url;
    }
    return null;
  }

  bool _isImageType({String? type, String? medium, String? url}) {
    if (medium?.trim().toLowerCase() == 'image' ||
        type?.trim().toLowerCase().startsWith('image/') == true) {
      return true;
    }
    final path = Uri.tryParse(url ?? '')?.path.toLowerCase() ?? '';
    return const [
      '.avif',
      '.gif',
      '.jpeg',
      '.jpg',
      '.png',
      '.webp',
    ].any(path.endsWith);
  }

  ParsedFeed _exclusiveFeed({
    required FeedKind? kind,
    required String title,
    required String? description,
    required Uri? siteUrl,
    required Uri? imageUrl,
    required String? author,
    required List<ParsedEpisode> episodes,
    required List<ParsedArticle> articles,
    required bool hasPodcastMetadata,
  }) {
    final selectedKind =
        kind ??
        (hasPodcastMetadata ||
                (episodes.isNotEmpty && episodes.length == articles.length)
            ? FeedKind.podcast
            : FeedKind.reader);
    final isPodcast = selectedKind == FeedKind.podcast;
    return ParsedFeed(
      title: title,
      description: description,
      siteUrl: siteUrl,
      imageUrl: imageUrl,
      author: author,
      kind: selectedKind,
      hasPodcastMetadata: hasPodcastMetadata,
      episodes: isPodcast ? episodes : const [],
      articles: isPodcast ? const [] : articles,
    );
  }

  bool _hasPodcastMetadata(XmlElement root) {
    return root.descendants.whereType<XmlElement>().any((element) {
      final namespace = element.name.namespaceUri?.toLowerCase();
      return namespace == 'http://www.itunes.com/dtds/podcast-1.0.dtd' ||
          namespace == 'https://www.itunes.com/dtds/podcast-1.0.dtd' ||
          namespace == 'https://podcastindex.org/namespace/1.0';
    });
  }

  // Keep extension fields (e.g. media:content) out of the parent vocabulary.
  Iterable<XmlElement> _children(XmlElement parent, String name) {
    final lower = name.toLowerCase();
    if (lower.contains(':')) {
      return parent.childElements.where((child) => _isQualified(child, lower));
    }
    return parent.childElements.where((child) {
      if (child.name.local.toLowerCase() != lower) return false;
      final namespace = child.name.namespaceUri;
      return namespace == null
          ? child.name.prefix == null
          : namespace == parent.name.namespaceUri;
    });
  }

  XmlElement? _child(XmlElement? parent, String name) =>
      parent == null ? null : _children(parent, name).firstOrNull;

  String? _childText(XmlElement? parent, String name) {
    final value = _child(parent, name)?.innerText.trim();
    return value == null || value.isEmpty ? null : value;
  }

  Uri? _childUri(XmlElement? parent, String name, Uri sourceUrl) {
    final child = _child(parent, name);
    return _xmlUri(child, child?.innerText, sourceUrl);
  }

  String? _qualifiedDescendantText(XmlElement parent, String qualifiedName) {
    for (final child in parent.descendants.whereType<XmlElement>()) {
      if (!_isQualified(child, qualifiedName)) continue;
      final value = child.innerText.trim();
      return value.isEmpty ? null : value;
    }
    return null;
  }

  bool _isQualified(XmlElement element, String qualifiedName) {
    final lower = qualifiedName.toLowerCase();
    if (element.name.qualified.toLowerCase() == lower) return true;
    final parts = lower.split(':');
    if (parts.length != 2 || element.name.local.toLowerCase() != parts[1]) {
      return false;
    }
    final acceptedUris = switch (parts[0]) {
      'itunes' => const {
        'http://www.itunes.com/dtds/podcast-1.0.dtd',
        'https://www.itunes.com/dtds/podcast-1.0.dtd',
      },
      'podcast' => const {'https://podcastindex.org/namespace/1.0'},
      'content' => const {'http://purl.org/rss/1.0/modules/content/'},
      'dc' => const {'http://purl.org/dc/elements/1.1/'},
      'media' => const {'http://search.yahoo.com/mrss/'},
      _ => const <String>{},
    };
    return acceptedUris.contains(element.name.namespaceUri?.toLowerCase());
  }

  int? _positiveInt(String? raw) {
    final value = int.tryParse(raw ?? '');
    return value != null && value > 0 && value <= 0x7FFFFFFFFFFFFFFF
        ? value
        : null;
  }

  int? _positiveNumber(Object? raw) {
    if (raw is! num ||
        !raw.isFinite ||
        raw < 1 ||
        raw > 0x7FFFFFFFFFFFFFFF ||
        raw != raw.truncate()) {
      return null;
    }
    return raw.toInt();
  }

  Duration? _jsonDuration(Object? raw) {
    if (raw is! num || !raw.isFinite || raw < 0 || raw > 31536000) {
      return null;
    }
    return Duration(milliseconds: (raw * 1000).round());
  }

  Uri? _xmlUri(XmlElement? element, String? raw, Uri documentUrl) {
    if (element == null || raw == null) return null;
    var base = documentUrl;
    for (final ancestor in [
      ...element.ancestors.whereType<XmlElement>().toList().reversed,
      element,
    ]) {
      final declared = ancestor.getAttribute('xml:base');
      if (declared == null) continue;
      final relative = Uri.tryParse(declared);
      if (relative == null) return null;
      base = base.resolveUri(relative);
    }
    return resolveWebUri(raw, base);
  }

  DateTime? _date(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final value = raw.trim();
    final direct = DateTime.tryParse(value);
    if (direct != null) return direct.toUtc();
    try {
      return HttpDate.parse(value).toUtc();
    } on Object {
      return _rfc822Date(value);
    }
  }

  DateTime? _rfc822Date(String value) {
    final match = RegExp(
      r'^(?:[A-Za-z]{3},\s*)?(\d{1,2})\s+([A-Za-z]{3})\s+(\d{2}|\d{4})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?\s+([+-]\d{4}|[A-Za-z]{1,5})$',
    ).firstMatch(value);
    if (match == null) return null;
    const months = {
      'jan': 1,
      'feb': 2,
      'mar': 3,
      'apr': 4,
      'may': 5,
      'jun': 6,
      'jul': 7,
      'aug': 8,
      'sep': 9,
      'oct': 10,
      'nov': 11,
      'dec': 12,
    };
    const namedOffsets = {
      'ut': 0,
      'utc': 0,
      'gmt': 0,
      'z': 0,
      'est': -5 * 60,
      'edt': -4 * 60,
      'cst': -6 * 60,
      'cdt': -5 * 60,
      'mst': -7 * 60,
      'mdt': -6 * 60,
      'pst': -8 * 60,
      'pdt': -7 * 60,
    };
    final day = int.tryParse(match[1]!);
    final month = months[match[2]!.toLowerCase()];
    var year = int.tryParse(match[3]!);
    final hour = int.tryParse(match[4]!);
    final minute = int.tryParse(match[5]!);
    final second = int.tryParse(match[6] ?? '0');
    if (day == null ||
        month == null ||
        year == null ||
        hour == null ||
        minute == null ||
        second == null ||
        hour > 23 ||
        minute > 59 ||
        second > 59) {
      return null;
    }
    if (year < 100) year += year < 50 ? 2000 : 1900;
    final zone = match[7]!.toLowerCase();
    int? offsetMinutes = namedOffsets[zone];
    if (offsetMinutes == null &&
        (zone.startsWith('+') || zone.startsWith('-'))) {
      final zoneHour = int.tryParse(zone.substring(1, 3));
      final zoneMinute = int.tryParse(zone.substring(3, 5));
      if (zoneHour == null ||
          zoneMinute == null ||
          zoneHour > 23 ||
          zoneMinute > 59) {
        return null;
      }
      offsetMinutes =
          (zoneHour * 60 + zoneMinute) * (zone.startsWith('-') ? -1 : 1);
    }
    if (offsetMinutes == null) return null;
    final wallClock = DateTime.utc(year, month, day, hour, minute, second);
    if (wallClock.year != year ||
        wallClock.month != month ||
        wallClock.day != day ||
        wallClock.hour != hour ||
        wallClock.minute != minute ||
        wallClock.second != second) {
      return null;
    }
    return wallClock.subtract(Duration(minutes: offsetMinutes));
  }

  Duration? _duration(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final value = raw.trim();
    final seconds = int.tryParse(value);
    if (seconds != null) {
      return seconds >= 0 && seconds <= 31536000
          ? Duration(seconds: seconds)
          : null;
    }
    final parts = value.split(':').map(int.tryParse).toList();
    if (parts.any((part) => part == null) ||
        parts.length < 2 ||
        parts.length > 3) {
      return null;
    }
    if (parts.any((part) => part! < 0) ||
        parts.last! >= 60 ||
        (parts.length == 3 && parts[1]! >= 60)) {
      return null;
    }
    if (parts.length == 2) {
      if (parts[0]! > 525600) return null;
      return Duration(minutes: parts[0]!, seconds: parts[1]!);
    }
    if (parts[0]! > 8760) return null;
    return Duration(hours: parts[0]!, minutes: parts[1]!, seconds: parts[2]!);
  }

  bool _explicit(String? raw) {
    return const {
      'yes',
      'true',
      'explicit',
    }.contains(raw?.trim().toLowerCase());
  }

  String? _plainText(String? source) {
    if (source == null) return null;
    final value = plainText(source);
    return value.isEmpty ? null : value;
  }
}

final class _Enclosure {
  const _Enclosure(this.url, this.type, this.length);
  final Uri url;
  final String? type;
  final int? length;
}
