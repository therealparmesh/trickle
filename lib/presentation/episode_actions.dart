import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/app_providers.dart';
import '../core/constants.dart';
import '../data/database/app_database.dart';
import 'playback_presentation.dart';

enum EpisodeAction {
  playNext,
  addToUpNext,
  download,
  resumeDownload,
  deleteDownload,
  toggleSaved,
  togglePlayed,
}

typedef EpisodeDownloadAction = ({
  EpisodeAction action,
  String label,
  IconData icon,
});

EpisodeDownloadAction episodeDownloadAction(MediaDownload? download) {
  final state = download == null
      ? null
      : DownloadState.values[download.status.clamp(
          0,
          DownloadState.values.length - 1,
        )];
  return switch (state) {
    null => (
      action: EpisodeAction.download,
      label: 'Download',
      icon: Icons.download_rounded,
    ),
    DownloadState.complete => (
      action: EpisodeAction.deleteDownload,
      label: 'Remove download',
      icon: Icons.download_done_rounded,
    ),
    DownloadState.running || DownloadState.queued => (
      action: EpisodeAction.deleteDownload,
      label: 'Cancel download',
      icon: Icons.close_rounded,
    ),
    DownloadState.paused => (
      action: EpisodeAction.resumeDownload,
      label: 'Resume download',
      icon: Icons.download_rounded,
    ),
    DownloadState.failed || DownloadState.canceled => (
      action: EpisodeAction.resumeDownload,
      label: 'Retry download',
      icon: Icons.refresh_rounded,
    ),
  };
}

List<({EpisodeAction action, String label})> episodeMenuActions(
  MediaDownload? download,
) {
  final item = episodeDownloadAction(download);
  return [
    (action: EpisodeAction.playNext, label: 'Play next'),
    (action: EpisodeAction.addToUpNext, label: 'Add to Up next'),
    (action: item.action, label: item.label),
  ];
}

Future<void> performEpisodeAction(
  WidgetRef ref,
  Episode episode,
  EpisodeAction action,
) async {
  switch (action) {
    case EpisodeAction.playNext:
      await ref.read(audioHandlerProvider).playNextEpisode(episode.id);
    case EpisodeAction.addToUpNext:
      await ref.read(audioHandlerProvider).addEpisodeToQueue(episode.id);
    case EpisodeAction.download:
      await ref.read(downloadCoordinatorProvider).startDownload(episode.id);
    case EpisodeAction.resumeDownload:
      await ref.read(downloadCoordinatorProvider).resume(episode.id);
    case EpisodeAction.deleteDownload:
      await ref.read(downloadCoordinatorProvider).delete(episode.id);
    case EpisodeAction.toggleSaved:
      await ref
          .read(feedRepositoryProvider)
          .starEpisode(episode.id, starred: !episode.starred);
    case EpisodeAction.togglePlayed:
      final audio = ref.read(audioHandlerProvider);
      final progress = await ref
          .read(databaseProvider)
          .watchPlaybackProgressForEpisode(episode.id)
          .first;
      await audio.setEpisodePlayed(
        episode.id,
        episodeListeningState(episode, progress) !=
            EpisodeListeningState.played,
      );
  }
}
