import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/app_providers.dart';
import '../core/constants.dart';
import '../core/youtube_support.dart';
import '../data/database/app_database.dart';
import 'widgets/common.dart';

Future<bool> confirmUnsubscribe(BuildContext context, Feed feed) {
  final kind = FeedKind.values[feed.kind.clamp(0, FeedKind.values.length - 1)];
  final youtubeKind = youtubeFeedKind(Uri.tryParse(feed.feedUrl));
  final noun = feed.protocol == FeedProtocol.nostr.index
      ? 'Nostr profile'
      : switch ((kind, youtubeKind)) {
          (FeedKind.podcast, _) => 'podcast',
          (FeedKind.reader, YouTubeFeedKind.channel) => 'YouTube channel',
          (FeedKind.reader, YouTubeFeedKind.playlist) => 'YouTube playlist',
          (FeedKind.reader, null) => 'feed',
        };
  return confirmAction(
    context,
    title: 'Unsubscribe from this $noun?',
    message: kind == FeedKind.podcast
        ? 'This podcast leaves your library. Saved, downloaded, queued, bookmarked and in-progress episodes stay. Other episodes are removed.'
        : 'This subscription leaves Feeds. Saved feed items stay in your library. Other items are removed.',
    confirmLabel: 'Unsubscribe',
    destructive: true,
  );
}

Future<void> removeSubscription(WidgetRef ref, Feed feed) async {
  final repository = ref.read(feedRepositoryProvider);
  final audioHandler = ref.read(audioHandlerProvider);
  final removedEpisodes = await repository.deleteFeed(feed.id);
  try {
    await audioHandler.removeEpisodesFromLibrary(removedEpisodes);
  } on Object {
    // Unsubscribe already committed; do not report it as failed.
  }
}
