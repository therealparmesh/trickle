import 'dart:async';
import 'dart:collection';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:html/dom.dart';
import 'package:html/parser.dart' as html_parser;

import '../../core/constants.dart';
import '../../core/errors.dart';
import '../../core/url_identity.dart';
import '../database/app_database.dart';
import '../network/safe_network_client.dart';
import '../security/private_feed_store.dart';
import 'article_cache.dart';

typedef ReaderCopy = ({String html, bool offline});

final class ExtractedArticle {
  const ExtractedArticle({required this.html, required this.text});

  final String html;
  final String text;
}

const _htmlAccept = {'Accept': 'text/html, application/xhtml+xml, */*;q=0.1'};

typedef PreviewSource = ({String id, String? url, String? credentialRef});

final class ArticleRepository {
  ArticleRepository(
    this._database,
    this._network,
    this._privateFeeds, {
    ArticleFiles files = const ArticleFiles(),
  }) : cache = ArticleCache(_database, files);

  final ArticleCache cache;

  final AppDatabase _database;
  final SafeNetworkClient _network;
  final PrivateFeedStore _privateFeeds;
  final _signedInLoads = <ArticleSource, Object>{};
  final Set<(String, String?)> _previewMisses = {};
  final Queue<Completer<void>> _previewWaiters = Queue();
  int _activePreviewLoads = 0;

  Future<void> setSaved(String articleId, {required bool saved}) async {
    await (_database.update(_database.articles)
          ..where((row) => row.id.equals(articleId)))
        .write(ArticlesCompanion(starred: Value(saved)));
    if (saved) await cache.retainSaved(articleId);
  }

  /// Riverpod shares requests by source. Recheck access after waiting for a slot.
  Future<String?> previewImage(
    PreviewSource source, {
    required bool Function() canceled,
  }) async {
    await _acquirePreviewSlot();
    try {
      if (canceled()) return null;
      final article = await _database.articleById(source.id);
      if (article == null || article.canonicalUrl != source.url) return null;
      final feed = await _database.feedById(article.feedId);
      if (feed == null ||
          feed.credentialRef != source.credentialRef ||
          (feed.isPrivate && feed.credentialRef == null)) {
        return null;
      }
      if (article.imageUrl?.trim().isNotEmpty == true) {
        return article.imageUrl!.trim();
      }
      final secret = feed.isPrivate
          ? await _privateFeeds.read(feed.credentialRef!)
          : null;
      if (feed.isPrivate && secret == null) return null;
      final baseUrl =
          article.canonicalUrl ??
          secret?.url.toString() ??
          feed.siteUrl ??
          feed.feedUrl;
      final content = article.contentHtml?.trim();
      var image = content == null || content.isEmpty
          ? null
          : await compute(_extractPreviewImage, (
              content,
              baseUrl,
            )).timeout(AppConstants.shortOperationTimeout);
      if (image == null) {
        final pageUrl = article.canonicalUrl;
        if (pageUrl == null) return null;
        final key = (pageUrl, feed.credentialRef);
        if (_previewMisses.contains(key)) return null;
        final uri = Uri.tryParse(pageUrl);
        if (uri == null || articleAccess(uri, secret) != ArticleAccess.web) {
          return null;
        }
        if (canceled()) return null;
        final document = await _network.get(
          uri,
          headers: _htmlAccept,
          maxBytes: AppConstants.discoveryLimitBytes,
          totalTimeout: AppConstants.interactiveRequestTimeout,
          readBody: _isHtmlContentType,
        );
        if (!_isHtmlContentType(document.header('content-type'))) {
          _rememberPreviewMiss(key);
          return null;
        }
        image = await compute(_extractPreviewImage, (
          document.text,
          document.url.toString(),
        )).timeout(AppConstants.shortOperationTimeout);
        if (image == null) {
          _rememberPreviewMiss(key);
          return null;
        }
      }
      if (canceled()) return null;
      // A discovered private image URL can itself grant access. Keep it
      // scoped to the current credential, out of the shared article row.
      if (feed.isPrivate) return image;
      final publicFeed = _database.selectOnly(_database.feeds)
        ..addColumns([_database.feeds.id])
        ..where(_database.feeds.isPrivate.equals(false));
      final updated =
          await (_database.update(_database.articles)..where(
                (row) =>
                    row.id.equals(article.id) &
                    row.feedId.isInQuery(publicFeed) &
                    row.canonicalUrl.equalsNullable(article.canonicalUrl) &
                    row.contentHtml.equalsNullable(article.contentHtml) &
                    row.imageUrl.equalsNullable(article.imageUrl),
              ))
              .write(ArticlesCompanion(imageUrl: Value(image)));
      return updated > 0 ? image : null;
    } on Object {
      // Transient network failures may be retried if this item is shown again.
      return null;
    } finally {
      _releasePreviewSlot();
    }
  }

  void _rememberPreviewMiss((String, String?) key) {
    if (!_previewMisses.add(key)) return;
    if (_previewMisses.length > _maxRememberedPreviewMisses) {
      _previewMisses.remove(_previewMisses.first);
    }
  }

  Future<void> _acquirePreviewSlot() async {
    if (_activePreviewLoads < 2) {
      _activePreviewLoads++;
      return;
    }
    final waiter = Completer<void>();
    _previewWaiters.addLast(waiter);
    await waiter.future;
  }

  void _releasePreviewSlot() {
    if (_previewWaiters.isNotEmpty) {
      _previewWaiters.removeFirst().complete();
    } else {
      _activePreviewLoads--;
    }
  }

  Future<ReaderCopy?> signedInArticle(
    ArticleSource source,
    PrivateFeedSecret secret,
  ) async {
    final link = Uri.parse(source.url);
    if (articleAccess(link, secret) != ArticleAccess.signedIn) return null;
    // A late response must not undo a newer denial for the same article.
    final request = _signedInLoads[source] = Object();
    bool current() => identical(_signedInLoads[source], request);
    try {
      final page = await _network.get(
        link,
        headers: {
          ..._htmlAccept,
          'Authorization': secret.headers['Authorization']!,
        },
        totalTimeout: AppConstants.interactiveRequestTimeout,
        readBody: _isHtmlContentType,
      );
      if (page.bytes.isEmpty || !sameOrigin(page.url, link)) return null;
      final html = await compute(_signedInHtml, page);
      if (html == null || !await cache.isCurrent(source) || !current()) {
        return null;
      }
      unawaited(cache.store(source, html));
      return (html: html, offline: false);
    } on NetworkException catch (error) {
      if (!current()) return null;
      if (error.accessDenied) {
        await cache.forget(source);
        return null;
      }
      final html = await cache.read(source);
      return html == null || !current() ? null : (html: html, offline: true);
    } on Object {
      return null;
    } finally {
      if (current()) _signedInLoads.remove(source);
    }
  }

  Future<ExtractedArticle> sanitizeContent(String source, [String? baseUrl]) {
    return compute(_sanitizeArticleInput, (source, baseUrl));
  }
}

// A private subscription can still link to ordinary public pages. Keep
// signed links and pages on explicitly protected origins out of web loads.
enum ArticleAccess { web, signedIn, external }

ArticleAccess articleAccess(Uri link, PrivateFeedSecret? secret) {
  if (link.userInfo.isNotEmpty || hasAccessParameters(link)) {
    return ArticleAccess.external;
  }
  if (secret == null || !sameOrigin(link, secret.url)) return ArticleAccess.web;
  if (secret.headers.isEmpty) {
    return secret.url.hasQuery ? ArticleAccess.web : ArticleAccess.external;
  }
  if (link.scheme != 'https' ||
      link.path.toLowerCase().endsWith('.pdf') ||
      !secret.headers.containsKey('Authorization')) {
    return ArticleAccess.external;
  }
  return ArticleAccess.signedIn;
}

// Only use article markup supplied by the authenticated server. Never run
// the page's scripts or hand the response to the embedded browser.
String? _signedInHtml(NetworkDocument page) {
  final document = html_parser.parse(page.text);
  final body =
      document.querySelector('[itemprop="articleBody"]') ??
      document.querySelector('article') ??
      document.querySelector('main') ??
      document.body;
  if (body == null || body.querySelector('input[type="password"]') != null) {
    return null;
  }
  final base = _documentBase(document, page.url);
  final result = sanitizeArticleHtml(body.innerHtml, base.toString());
  return result.text.isEmpty ? null : result.html;
}

ExtractedArticle _sanitizeArticleInput((String, String?) input) {
  return sanitizeArticleHtml(input.$1, input.$2);
}

const _maxRememberedPreviewMisses = 512;

ExtractedArticle sanitizeArticleHtml(String source, [String? baseUrl]) {
  final fragment = html_parser.parseFragment(source);
  final base = baseUrl == null ? null : Uri.tryParse(baseUrl);
  for (final element in fragment.querySelectorAll(
    'script, style, noscript, iframe, object, embed, form, input, button, '
    'svg, canvas, template, [hidden], [aria-hidden="true"]',
  )) {
    element.remove();
  }
  for (final image in fragment.querySelectorAll('img')) {
    final resolved = _resolvedImageUri(image, base);
    if (resolved == null) {
      image.attributes.remove('src');
    } else {
      image.attributes['src'] = resolved.toString();
    }
  }
  for (final element in fragment.querySelectorAll('*').toList()) {
    final tag = element.localName?.toLowerCase() ?? '';
    if (!const {
      'article',
      'main',
      'header',
      'footer',
      'aside',
      'span',
      'time',
      'div',
      'section',
      'p',
      'br',
      'h1',
      'h2',
      'h3',
      'h4',
      'h5',
      'h6',
      'strong',
      'b',
      'em',
      'i',
      'blockquote',
      'ul',
      'ol',
      'li',
      'pre',
      'code',
      'a',
      'img',
      'figure',
      'figcaption',
      'table',
      'caption',
      'thead',
      'tbody',
      'tfoot',
      'tr',
      'td',
      'th',
      'dl',
      'dt',
      'dd',
      'hr',
      's',
      'del',
      'ins',
      'u',
      'sub',
      'sup',
      'small',
      'mark',
      'abbr',
      'q',
      'cite',
      'kbd',
      'samp',
      'details',
      'summary',
    }.contains(tag)) {
      _unwrap(element);
      continue;
    }
    final allowed = switch (tag) {
      'a' => {'href'},
      'img' => {'src', 'alt', 'width', 'height'},
      'ol' => {'start', 'type', 'reversed'},
      'li' => {'value'},
      'td' || 'th' => {'colspan', 'rowspan'},
      _ => <String>{},
    };
    final retained = <String, String>{};
    for (final name in {...allowed, 'id', 'dir'}) {
      final value = element.attributes[name];
      if (value != null) retained[name] = value;
    }
    element.attributes.clear();
    element.attributes.addAll(retained);
    if (tag == 'td' || tag == 'th') {
      for (final attribute in const ['colspan', 'rowspan']) {
        final span = int.tryParse(element.attributes[attribute] ?? '');
        // Do not let malformed publisher markup allocate an enormous grid.
        if (span == null || span < 1 || span > 1000) {
          element.attributes.remove(attribute);
        }
      }
    }
    if (tag == 'a') {
      final href = element.attributes['href'];
      if (href != null && !href.startsWith('#')) {
        final resolved = resolveWebUri(href, base);
        if (resolved == null) {
          element.attributes.remove('href');
        } else if (resolved.hasFragment &&
            resolved.removeFragment() == base?.removeFragment()) {
          // The HTML renderer handles local anchors without a web navigation.
          element.attributes['href'] = '#${resolved.fragment}';
        } else {
          element.attributes['href'] = resolved.toString();
        }
      }
    }
    if (tag == 'img') {
      for (final dimension in const ['width', 'height']) {
        final value = double.tryParse(element.attributes[dimension] ?? '');
        if (value == null || !value.isFinite || value <= 0 || value > 8192) {
          element.attributes.remove(dimension);
        }
      }
      final src = element.attributes['src'];
      if (src == null) {
        element.remove();
      }
    }
  }
  final html = fragment.outerHtml.trim();
  final text = (fragment.text ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
  return ExtractedArticle(html: html, text: text);
}

bool _isHtmlContentType(String? header) {
  final contentType = header?.split(';').first.trim().toLowerCase() ?? '';
  return contentType.isEmpty ||
      contentType == 'text/html' ||
      contentType == 'application/xhtml+xml';
}

Uri? _resolvedImageUri(Element image, Uri? base) {
  for (final candidate in _imageCandidates(image)) {
    final resolved = resolveWebUri(candidate, base);
    if (resolved != null) return resolved;
  }
  return null;
}

Iterable<String> _imageCandidates(Element image) sync* {
  for (final name in const ['data-src', 'data-original', 'data-lazy-src']) {
    final candidate = image.attributes[name]?.trim();
    if (candidate != null && candidate.isNotEmpty) yield candidate;
  }
  for (final name in const ['data-srcset', 'srcset']) {
    yield* _srcsetUrls(image.attributes[name]).reversed;
  }
  final parent = image.parent;
  if (parent is Element && parent.localName?.toLowerCase() == 'picture') {
    for (final source in parent.querySelectorAll('source')) {
      // Browsers skip unsupported types; Flutter can't decode AVIF or JPEG XL.
      final type =
          source.attributes['type']?.split(';').first.trim().toLowerCase() ??
          '';
      if (type.isNotEmpty && !_decodableImageTypes.contains(type)) continue;
      for (final name in const ['data-srcset', 'srcset']) {
        yield* _srcsetUrls(source.attributes[name]).reversed;
      }
    }
  }
  final source = image.attributes['src']?.trim();
  if (source != null && source.isNotEmpty) yield source;
}

const _decodableImageTypes = {
  'image/bmp',
  'image/gif',
  'image/jpeg',
  'image/jpg',
  'image/png',
  'image/webp',
};

List<String> _srcsetUrls(String? source) {
  if (source == null) return const [];
  // Commas inside URL tokens belong to the URL, including in data URIs.
  final urls = <String>[];
  final token = RegExp(r'[^,\s]\S*');
  var start = 0;
  while (start < source.length) {
    final match = token.allMatches(source, start).firstOrNull;
    if (match == null) break;
    final url = match[0]!;
    if (url.endsWith(',')) {
      urls.add(url.replaceFirst(RegExp(r',+$'), ''));
      start = match.end;
    } else {
      urls.add(url);
      final separator = source.indexOf(',', match.end);
      if (separator < 0) break;
      start = separator + 1;
    }
  }
  return urls;
}

void _unwrap(Element element) {
  final parent = element.parentNode;
  if (parent == null) return;
  for (final child in element.nodes.toList()) {
    parent.insertBefore(child, element);
  }
  element.remove();
}

Uri _documentBase(Document document, Uri page) {
  final href = document.querySelector('base')?.attributes['href'];
  return href == null ? page : resolveWebUri(href, page) ?? page;
}

String? _extractPreviewImage((String, String) input) {
  final (source, pageUrl) = input;
  final document = html_parser.parse(source);
  final page = Uri.tryParse(pageUrl);
  if (page == null) return null;
  final base = _documentBase(document, page);

  const metadataKeys = {
    'og:image:secure_url',
    'og:image',
    'og:image:url',
    'twitter:image',
    'twitter:image:src',
  };
  for (final meta in document.querySelectorAll('meta')) {
    final key = (meta.attributes['property'] ?? meta.attributes['name'])
        ?.trim()
        .toLowerCase();
    if (!metadataKeys.contains(key)) continue;
    final image = _safePreviewUri(meta.attributes['content'], base);
    if (image != null) return image.toString();
  }
  for (final link in document.querySelectorAll('link')) {
    final relationships = (link.attributes['rel'] ?? '').toLowerCase().split(
      RegExp(r'\s+'),
    );
    if (!relationships.contains('image_src')) continue;
    final image = _safePreviewUri(link.attributes['href'], base);
    if (image != null) return image.toString();
  }
  final candidates = <Element>[
    ...document.querySelectorAll('article img'),
    ...document.querySelectorAll('main img'),
    ...document.querySelectorAll('img'),
  ];
  final seen = <Element>{};
  for (final element in candidates) {
    if (!seen.add(element)) continue;
    final width = int.tryParse(element.attributes['width'] ?? '');
    final height = int.tryParse(element.attributes['height'] ?? '');
    if ((width != null && width < 80) || (height != null && height < 80)) {
      continue;
    }
    for (final candidate in _imageCandidates(element)) {
      final image = _safePreviewUri(candidate, base);
      if (image != null) return image.toString();
    }
  }
  return null;
}

Uri? _safePreviewUri(String? raw, Uri base) {
  final uri = resolveWebUri(raw, base);
  if (uri == null || uri.path.toLowerCase().endsWith('.svg')) return null;
  return uri;
}
