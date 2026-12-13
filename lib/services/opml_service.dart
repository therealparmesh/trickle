import 'dart:io';
import 'dart:ui' show Rect;

import 'package:drift/drift.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:xml/xml.dart';

import '../core/constants.dart';
import '../core/document_text.dart';
import '../core/errors.dart';
import '../core/feed_category.dart';
import '../core/progress_operation.dart';
import '../core/url_identity.dart';
import '../data/database/app_database.dart';
import '../data/repositories/feed_repository.dart';
import '../data/security/private_feed_store.dart';

final class OpmlImportResult {
  const OpmlImportResult({required this.imported, required this.failed});
  final int imported;
  final int failed;
}

enum OpmlScope { podcasts, reading, allSubscriptions }

const _opmlNamespace = 'https://therealparmesh.github.io/trickle/opml';

final class OpmlExportResult {
  const OpmlExportResult({
    required this.exported,
    required this.skippedHeaderAuth,
    required this.skippedMissingCredentials,
  });

  final int exported;
  final int skippedHeaderAuth;
  final int skippedMissingCredentials;
}

final class OpmlExportDocument {
  const OpmlExportDocument({
    required this.xml,
    required this.exported,
    required this.skippedHeaderAuth,
    required this.skippedMissingCredentials,
  });

  final String xml;
  final int exported;
  final int skippedHeaderAuth;
  final int skippedMissingCredentials;
}

final class OpmlSubscription {
  const OpmlSubscription({
    required this.title,
    required this.feedUrl,
    this.siteUrl,
    this.category,
    this.kind,
    this.isPrivate = false,
  });

  final String title;
  final String feedUrl;
  final String? siteUrl;
  final String? category;
  final FeedKind? kind;
  final bool isPrivate;
}

final class OpmlService {
  OpmlService(
    this._database,
    this._feeds,
    this._privateFeeds, {
    Future<XFile?> Function()? pickFile,
  }) : _pickFile = pickFile ?? _pickOpmlFile;

  final AppDatabase _database;
  final FeedRepository _feeds;
  final PrivateFeedStore _privateFeeds;
  final Future<XFile?> Function() _pickFile;
  ({OpmlScope scope, ProgressOperation<OpmlImportResult?> operation})?
  _activeImport;

  OpmlScope? get activeImportScope => _activeImport?.scope;

  Future<OpmlExportResult> exportAndShare({
    OpmlScope scope = OpmlScope.allSubscriptions,
    Rect? sharePositionOrigin,
  }) async {
    final (title, filename) = switch (scope) {
      OpmlScope.podcasts => ('trickle podcasts', 'trickle-podcasts.opml'),
      OpmlScope.reading => ('trickle feeds', 'trickle-feeds.opml'),
      OpmlScope.allSubscriptions => (
        'trickle subscriptions',
        'trickle-subscriptions.opml',
      ),
    };
    final document = await buildOpmlExportDocument(
      _database,
      privateFeeds: _privateFeeds,
      scope: scope,
    );
    final temp = await getTemporaryDirectory();
    final file = File(p.join(temp.path, filename));
    await file.writeAsString(document.xml, flush: true);
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path, mimeType: 'text/x-opml')],
        subject: title,
        sharePositionOrigin: sharePositionOrigin,
      ),
    );
    return OpmlExportResult(
      exported: document.exported,
      skippedHeaderAuth: document.skippedHeaderAuth,
      skippedMissingCredentials: document.skippedMissingCredentials,
    );
  }

  Future<OpmlImportResult?> pickAndImport({
    OpmlScope scope = OpmlScope.allSubscriptions,
    ProgressCallback? onProgress,
  }) {
    final active = _activeImport ??= (
      scope: scope,
      operation: ProgressOperation<OpmlImportResult?>(),
    );
    if (active.scope != scope) {
      return Future.error(
        const FeedParseException(
          'An OPML import is already in progress. Wait for it to finish before starting another.',
        ),
      );
    }
    return active.operation.run(
      (report) => _pickAndImport(scope, report).whenComplete(() {
        _activeImport = null;
      }),
      onProgress: onProgress,
    );
  }

  Future<OpmlImportResult?> _pickAndImport(
    OpmlScope scope,
    ProgressCallback onProgress,
  ) async {
    XFile? file;
    try {
      file = await _pickFile();
    } on Object {
      throw const FeedParseException('Couldn’t open the file picker.');
    }
    if (file == null) return null;
    try {
      if (await file.length() > 10 * 1024 * 1024) {
        throw const FeedParseException(
          'That OPML file exceeds the 10 MiB import limit.',
        );
      }
      final text = decodeOpmlBytes(await file.readAsBytes());
      return await importOpmlSubscriptions(
        text,
        subscribe: (subscription) => _subscribeIfMissing(
          subscription,
          kind: switch (scope) {
            OpmlScope.podcasts => FeedKind.podcast,
            OpmlScope.reading => FeedKind.reader,
            OpmlScope.allSubscriptions => subscription.kind,
          },
        ),
        onProgress: onProgress,
      );
    } on FeedParseException {
      rethrow;
    } on XmlException {
      throw const FeedParseException('That file isn’t valid OPML.');
    } on FormatException catch (error) {
      final message = error.message.toString().trim();
      throw FeedParseException(
        message.isEmpty ? 'That file isn’t valid OPML.' : message,
      );
    } on FileSystemException {
      throw const FeedParseException('Couldn’t read that OPML file.');
    }
  }

  Future<void> _subscribeIfMissing(
    OpmlSubscription subscription, {
    FeedKind? kind,
  }) async {
    final url = subscription.feedUrl;
    final existing = subscription.isPrivate || Uri.parse(url.trim()).hasQuery
        ? null
        : await _database.feedByUrl(feedUrlIdentity(url));
    if (existing != null && kind != null && existing.kind != kind.index) {
      throw const FeedParseException(
        'This address is already added with a different feed type.',
      );
    }
    final feed = switch (existing) {
      null => await _feeds.subscribe(
        url,
        expectedKind: kind,
        forcePrivate: subscription.isPrivate,
      ),
      Feed(subscribed: true) => existing,
      _ => await _feeds.resubscribe(existing),
    };
    final category = normalizeFeedCategory(subscription.category);
    if (category != null && feed.kind == FeedKind.reader.index) {
      await _feeds.updateFeedCategories([feed.id], category);
    }
  }
}

Future<XFile?> _pickOpmlFile() => openFile(
  acceptedTypeGroups: const [
    XTypeGroup(
      label: 'OPML',
      extensions: ['opml', 'xml'],
      mimeTypes: [
        'text/x-opml',
        'application/x-opml+xml',
        'text/xml',
        'application/xml',
        // Android document providers commonly classify .opml as plain text or
        // generic binary data. File contents are validated after selection.
        'text/plain',
        'application/octet-stream',
      ],
      // iOS ignores extensions and requires uniform type identifiers.
      // public.data keeps custom .opml files selectable; contents are still
      // size-limited and validated before import.
      uniformTypeIdentifiers: ['public.xml', 'public.data'],
    ),
  ],
);

String decodeOpmlBytes(List<int> bytes) => decodeDocumentText(bytes);

Future<OpmlExportDocument> buildOpmlExportDocument(
  AppDatabase database, {
  required PrivateFeedStore privateFeeds,
  required OpmlScope scope,
}) async {
  final query = database.select(database.feeds)
    ..where((row) {
      final selected = switch (scope) {
        OpmlScope.podcasts => row.kind.equals(FeedKind.podcast.index),
        OpmlScope.reading => row.kind.equals(FeedKind.reader.index),
        OpmlScope.allSubscriptions => const Constant(true),
      };
      return row.subscribed.equals(true) &
          row.protocol.equals(FeedProtocol.syndication.index) &
          selected;
    })
    ..orderBy([
      (row) => OrderingTerm.asc(row.category),
      (row) => OrderingTerm.asc(row.title),
    ]);
  final feeds = await query.get();
  final subscriptions = <OpmlSubscription>[];
  var skippedHeaderAuth = 0;
  var skippedMissingCredentials = 0;
  for (final feed in feeds) {
    var feedUrl = feed.feedUrl;
    if (feed.isPrivate) {
      PrivateFeedSecret? secret;
      try {
        secret = await privateFeeds.read(feed.credentialRef ?? '');
      } on Object {
        skippedMissingCredentials++;
        continue;
      }
      if (secret == null) {
        skippedMissingCredentials++;
        continue;
      }
      if (secret.headers.isNotEmpty) {
        skippedHeaderAuth++;
        continue;
      }
      feedUrl = secret.url.toString();
    }
    subscriptions.add(
      OpmlSubscription(
        title: feed.title,
        feedUrl: feedUrl,
        isPrivate: feed.isPrivate,
        siteUrl: feed.siteUrl,
        kind: FeedKind.values[feed.kind],
        category: feed.kind == FeedKind.reader.index
            ? normalizeFeedCategory(feed.category)
            : null,
      ),
    );
  }
  return OpmlExportDocument(
    xml: buildOpmlDocument(
      title: switch (scope) {
        OpmlScope.podcasts => 'trickle podcasts',
        OpmlScope.reading => 'trickle feeds',
        OpmlScope.allSubscriptions => 'trickle subscriptions',
      },
      subscriptions: subscriptions,
    ),
    exported: subscriptions.length,
    skippedHeaderAuth: skippedHeaderAuth,
    skippedMissingCredentials: skippedMissingCredentials,
  );
}

String buildOpmlDocument({
  required String title,
  required Iterable<OpmlSubscription> subscriptions,
}) {
  final uncategorized = <OpmlSubscription>[];
  final categorized =
      <String, ({String label, List<OpmlSubscription> feeds})>{};
  for (final subscription in subscriptions) {
    final category = normalizeFeedCategory(subscription.category);
    final identity = feedCategoryIdentity(category);
    if (category == null || identity == null) {
      uncategorized.add(subscription);
      continue;
    }
    categorized
        .putIfAbsent(identity, () => (label: category, feeds: []))
        .feeds
        .add(subscription);
  }
  int byTitle(OpmlSubscription left, OpmlSubscription right) {
    final folded = left.title.toLowerCase().compareTo(
      right.title.toLowerCase(),
    );
    if (folded != 0) return folded;
    final exact = left.title.compareTo(right.title);
    return exact != 0 ? exact : left.feedUrl.compareTo(right.feedUrl);
  }

  uncategorized.sort(byTitle);
  final categoryGroups = categorized.values.toList(growable: false)
    ..sort((left, right) {
      final folded = left.label.toLowerCase().compareTo(
        right.label.toLowerCase(),
      );
      return folded != 0 ? folded : left.label.compareTo(right.label);
    });
  for (final group in categoryGroups) {
    group.feeds.sort(byTitle);
  }
  final builder = XmlBuilder();
  void addSubscription(OpmlSubscription subscription) {
    builder.element(
      'outline',
      attributes: {
        'text': subscription.title,
        'title': subscription.title,
        'type': 'rss',
        'xmlUrl': subscription.feedUrl,
        if (subscription.isPrivate) 'trickle:private': 'true',
        if (subscription.kind != null) 'trickle:kind': subscription.kind!.name,
        if (subscription.siteUrl != null) 'htmlUrl': subscription.siteUrl!,
      },
    );
  }

  builder.processing('xml', 'version="1.0" encoding="UTF-8"');
  builder.element(
    'opml',
    attributes: {'version': '2.0', 'xmlns:trickle': _opmlNamespace},
    nest: () {
      builder.element(
        'head',
        nest: () => builder.element('title', nest: title),
      );
      builder.element(
        'body',
        nest: () {
          for (final group in categoryGroups) {
            builder.element(
              'outline',
              attributes: {'text': group.label, 'title': group.label},
              nest: () {
                for (final subscription in group.feeds) {
                  addSubscription(subscription);
                }
              },
            );
          }
          for (final subscription in uncategorized) {
            addSubscription(subscription);
          }
        },
      );
    },
  );
  return builder.buildDocument().toXmlString(pretty: true);
}

Future<OpmlImportResult> importOpmlSubscriptions(
  String source, {
  required Future<void> Function(OpmlSubscription subscription) subscribe,
  ProgressCallback? onProgress,
}) async {
  final subscriptions = await compute(extractOpmlSubscriptions, source);
  var imported = 0;
  var failed = 0;
  onProgress?.call(0, subscriptions.length);
  for (var offset = 0; offset < subscriptions.length; offset += 4) {
    final end = (offset + 4).clamp(0, subscriptions.length);
    final outcomes = await Future.wait(
      subscriptions.sublist(offset, end).map((subscription) async {
        try {
          await subscribe(subscription);
          return true;
        } on Object {
          return false;
        }
      }),
    );
    imported += outcomes.where((success) => success).length;
    failed += outcomes.where((success) => !success).length;
    onProgress?.call(end, subscriptions.length);
  }
  return OpmlImportResult(imported: imported, failed: failed);
}

List<OpmlSubscription> extractOpmlSubscriptions(String source) {
  final document = XmlDocument.parse(source);
  final root = document.rootElement;
  final body = root.children
      .whereType<XmlElement>()
      .where((element) => element.name.local.toLowerCase() == 'body')
      .firstOrNull;
  if (root.name.local.toLowerCase() != 'opml' || body == null) {
    throw const FormatException('The selected file is not an OPML document.');
  }

  final subscriptions = <OpmlSubscription>[];
  final identities = <String, int>{};
  for (final element in body.descendants.whereType<XmlElement>()) {
    final value = _attribute(element, 'xmlurl')?.trim();
    if (value == null || value.isEmpty) continue;
    final identity = feedUrlIdentity(value);
    final isPrivate =
        element.getAttribute('private', namespaceUri: _opmlNamespace) == 'true';
    final previous = identities[identity];
    if (previous != null) {
      final item = subscriptions[previous];
      if (isPrivate && !item.isPrivate) {
        subscriptions[previous] = OpmlSubscription(
          title: item.title,
          feedUrl: item.feedUrl,
          siteUrl: item.siteUrl,
          category: item.category,
          kind: item.kind,
          isPrivate: true,
        );
      }
      continue;
    }
    identities[identity] = subscriptions.length;
    final title =
        _attribute(element, 'title')?.trim().nullIfEmpty ??
        _attribute(element, 'text')?.trim().nullIfEmpty ??
        Uri.tryParse(value)?.host.nullIfEmpty ??
        'Untitled feed';
    subscriptions.add(
      OpmlSubscription(
        title: title,
        feedUrl: value,
        isPrivate: isPrivate,
        siteUrl: _attribute(element, 'htmlurl')?.trim().nullIfEmpty,
        category: _opmlCategory(element, body),
        kind: switch (element.getAttribute(
          'kind',
          namespaceUri: _opmlNamespace,
        )) {
          'podcast' => FeedKind.podcast,
          'reader' => FeedKind.reader,
          _ => null,
        },
      ),
    );
  }
  return List.unmodifiable(subscriptions);
}

String? _opmlCategory(XmlElement element, XmlElement body) {
  XmlNode? ancestor = element.parent;
  while (ancestor is XmlElement && !identical(ancestor, body)) {
    final ancestorFeedUrl = _attribute(ancestor, 'xmlurl')?.trim();
    if (ancestorFeedUrl == null || ancestorFeedUrl.isEmpty) {
      final category = normalizeFeedCategory(
        _attribute(ancestor, 'title') ?? _attribute(ancestor, 'text'),
      );
      if (category != null) return category;
    }
    ancestor = ancestor.parent;
  }
  return null;
}

String? _attribute(XmlElement element, String name) => element.attributes
    .where((attribute) => attribute.name.local.toLowerCase() == name)
    .map((attribute) => attribute.value)
    .firstOrNull;

extension on String {
  String? get nullIfEmpty => isEmpty ? null : this;
}
