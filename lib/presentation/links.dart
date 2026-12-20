import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app/app_providers.dart';
import '../core/url_identity.dart';
import '../data/database/app_database.dart';

// Publisher pages can request navigation without a user gesture. Never
// forward arbitrary app schemes or local file paths to the platform.
Future<bool> launchExternalLink(Uri uri) async {
  if (uri.userInfo.isNotEmpty) return false;
  const appSchemes = {'mailto', 'tel', 'sms', 'nostr'};
  final appLink = appSchemes.contains(uri.scheme) && uri.path.isNotEmpty;
  if (!isWebUri(uri) && !appLink) return false;
  try {
    return await launchUrl(uri, mode: LaunchMode.externalApplication);
  } on Object {
    return false;
  }
}

AsyncCallback? episodeShareAction(WidgetRef ref, Episode? episode) {
  if (episode == null) return null;
  final feed = ref.watch(feedProvider(episode.feedId)).value;
  final uri = _webLink(episode.webpageUrl) ?? _webLink(feed?.siteUrl);
  return _shareAction(ref, feed, uri);
}

Uri? _webLink(String? raw) {
  final uri = Uri.tryParse(raw?.trim() ?? '');
  return uri != null && isWebUri(uri) ? uri : null;
}

AsyncCallback? articleShareAction(
  WidgetRef ref,
  Article? article, {
  Uri? currentUri,
}) {
  if (article == null) return null;
  final feed = ref.watch(feedProvider(article.feedId)).value;
  final uri = currentUri ?? Uri.tryParse(article.canonicalUrl?.trim() ?? '');
  if (uri == null || (uri.scheme != 'nostr' && !isWebUri(uri))) return null;
  return _shareAction(ref, feed, uri);
}

AsyncCallback? _shareAction(WidgetRef ref, Feed? feed, Uri? uri) {
  if (feed == null ||
      feed.isPrivate ||
      uri == null ||
      uri.userInfo.isNotEmpty ||
      hasAccessParameters(uri)) {
    return null;
  }
  return () async {
    final context = ref.context;
    // A menu can remain open while the feed becomes private or is removed.
    final current = await ref.read(databaseProvider).feedById(feed.id);
    if (!context.mounted || current == null || current.isPrivate) return;
    await SharePlus.instance.share(
      ShareParams(
        text: uri.toString(),
        sharePositionOrigin: shareOrigin(context),
      ),
    );
  };
}

Rect shareOrigin(BuildContext context) {
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.hasSize || box.size.isEmpty) {
    return const Rect.fromLTWH(0, 0, 1, 1);
  }
  return box.localToGlobal(Offset.zero) & box.size;
}
