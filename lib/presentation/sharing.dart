import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

import '../app/app_providers.dart';
import '../core/url_identity.dart';
import '../data/database/app_database.dart';

AsyncCallback? episodeShareAction(WidgetRef ref, Episode? episode) {
  if (episode == null) return null;
  final feed = ref.watch(feedProvider(episode.feedId)).value;
  final url = _publicWebUrl(episode.webpageUrl) ?? _publicWebUrl(feed?.siteUrl);
  return _shareAction(ref, feed, url);
}

AsyncCallback? articleShareAction(
  WidgetRef ref,
  Article? article, {
  Uri? currentUri,
}) {
  if (article == null) return null;
  final feed = ref.watch(feedProvider(article.feedId)).value;
  final uri = currentUri ?? Uri.tryParse(article.canonicalUrl?.trim() ?? '');
  if (uri != null && hasAccessParameters(uri)) return null;
  final url = uri?.scheme == 'nostr'
      ? uri.toString()
      : _publicWebUrl(uri?.toString());
  return _shareAction(ref, feed, url);
}

AsyncCallback? _shareAction(WidgetRef ref, Feed? feed, String? url) {
  if (feed == null || feed.isPrivate || url == null) return null;
  return () async {
    final context = ref.context;
    // A menu can remain open while the feed becomes private or is removed.
    final current = await ref.read(databaseProvider).feedById(feed.id);
    if (!context.mounted || current == null || current.isPrivate) return;
    final box = context.findRenderObject() as RenderBox?;
    await SharePlus.instance.share(
      ShareParams(
        text: url,
        sharePositionOrigin: box == null || !box.hasSize || box.size.isEmpty
            ? const Rect.fromLTWH(0, 0, 1, 1)
            : box.localToGlobal(Offset.zero) & box.size,
      ),
    );
  };
}

String? _publicWebUrl(String? raw) {
  final trimmed = raw?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      (uri.scheme != 'https' && uri.scheme != 'http') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  return uri.toString();
}
