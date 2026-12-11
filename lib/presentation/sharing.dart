import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

import '../data/database/app_database.dart';

Future<void> shareEpisode(
  BuildContext context,
  Episode episode,
  Feed? feed,
) async {
  final siteUrl = feed == null || feed.isPrivate
      ? null
      : [episode.webpageUrl, feed.siteUrl].nonNulls
            .map(Uri.tryParse)
            .nonNulls
            .where(
              (uri) =>
                  (uri.scheme == 'https' || uri.scheme == 'http') &&
                  uri.host.isNotEmpty &&
                  uri.userInfo.isEmpty,
            )
            .firstOrNull;
  final lines = <String>[
    episode.title,
    if (feed?.title.isNotEmpty == true) feed!.title,
    if (siteUrl != null) siteUrl.toString(),
  ];
  await _share(context, episode.title, lines);
}

Future<void> shareArticle(
  BuildContext context,
  AppDatabase database,
  Article article,
) async {
  final feed = await database.feedById(article.feedId);
  if (!context.mounted) return;
  await _share(context, article.title, [
    article.title,
    if (feed?.isPrivate == false && article.canonicalUrl != null)
      article.canonicalUrl!,
  ]);
}

Future<void> _share(
  BuildContext context,
  String title,
  List<String> lines,
) async {
  final box = context.findRenderObject() as RenderBox?;
  await SharePlus.instance.share(
    ShareParams(
      text: lines.join('\n'),
      subject: title,
      sharePositionOrigin: box == null || !box.hasSize || box.size.isEmpty
          ? const Rect.fromLTWH(0, 0, 1, 1)
          : box.localToGlobal(Offset.zero) & box.size,
    ),
  );
}
