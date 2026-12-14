import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/app_providers.dart';
import '../../core/errors.dart';
import 'article_content.dart';
import 'common.dart';

final class EpisodeShowNotes extends ConsumerWidget {
  const EpisodeShowNotes({
    required this.episodeId,
    required this.scale,
    super.key,
  });

  final String episodeId;
  final double scale;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final episode = ref.watch(episodeProvider(episodeId)).value;
    final feed = episode == null
        ? null
        : ref.watch(feedProvider(episode.feedId)).value;
    final secret = feed != null && feed.isPrivate
        ? ref.watch(privateFeedSecretProvider(feed.id))
        : null;
    final provider = episodeShowNotesProvider(episodeId);
    return ref
        .watch(provider)
        .when(
          loading: () => const InlineLoadingView(label: 'Loading show notes'),
          error: (error, _) => InlineErrorView(
            friendlyError(error),
            title: 'Couldn’t load show notes',
            onRetry: () {
              if (secret?.hasError == true && feed != null) {
                ref.invalidate(privateFeedSecretProvider(feed.id));
              } else {
                ref.invalidate(provider);
              }
            },
          ),
          data: (notes) {
            if (notes == null || notes.text.isEmpty) {
              return const Text('No show notes available.');
            }
            return ArticleContent(
              html: notes.html,
              scale: scale,
              privateSecret: secret?.value,
              allowRemoteImages:
                  feed != null && (!feed.isPrivate || secret?.value != null),
              leadingTitleToOmit: episode?.title,
            );
          },
        );
  }
}
