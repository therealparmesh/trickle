import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/app_providers.dart';
import '../../data/database/app_database.dart';
import '../episode_actions.dart';
import '../playback_presentation.dart';
import 'item_actions_menu.dart';

final class EpisodeActionsButton extends ConsumerWidget {
  const EpisodeActionsButton({required this.episode, super.key});

  final Episode episode;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final progress = ref.watch(episodeProgressSnapshotProvider(episode.id));
    final download = episodeDownloadAction(
      ref.watch(downloadForEpisodeProvider(episode.id)),
    );
    final played =
        episodeListeningState(episode, progress) ==
        EpisodeListeningState.played;
    return ItemActionsMenu<EpisodeAction>(
      tooltip: 'Episode actions',
      onSelected: (action) => performEpisodeAction(ref, episode, action),
      itemBuilder: (_) => [
        const PopupMenuItem(
          value: EpisodeAction.playNext,
          child: Text('Play next'),
        ),
        const PopupMenuItem(
          value: EpisodeAction.addToUpNext,
          child: Text('Add to Up next'),
        ),
        PopupMenuItem(value: download.action, child: Text(download.label)),
        PopupMenuItem(
          value: EpisodeAction.toggleSaved,
          child: Text(episode.starred ? 'Remove from Saved' : 'Save'),
        ),
        PopupMenuItem(
          value: EpisodeAction.togglePlayed,
          child: Text(played ? 'Mark unplayed' : 'Mark played'),
        ),
      ],
    );
  }
}
