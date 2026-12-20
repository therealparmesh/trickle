import 'package:drift/drift.dart';

import '../../core/audio_file.dart';
import '../../core/constants.dart';
import '../../core/errors.dart';
import '../../core/url_identity.dart';
import '../database/app_database.dart';
import '../network/safe_network_client.dart';
import '../security/private_feed_store.dart';

final class PlaybackSource {
  const PlaybackSource({
    required this.resource,
    required this.headers,
    required this.isLocal,
  });

  final String resource;
  final Map<String, String> headers;
  final bool isLocal;
}

final class PlaybackSourceResolver {
  PlaybackSourceResolver(this._database, this._privateFeeds, this._network);

  final AppDatabase _database;
  final PrivateFeedStore _privateFeeds;
  final SafeNetworkClient _network;

  Future<PlaybackSource> resolve(
    Episode episode, {
    Duration totalTimeout = AppConstants.interactiveRequestTimeout,
  }) async {
    final stopwatch = Stopwatch()..start();
    final download = await (_database.select(
      _database.mediaDownloads,
    )..where((row) => row.episodeId.equals(episode.id))).getSingleOrNull();
    if (download != null && download.status == DownloadState.complete.index) {
      final file = await storedAudioFile(download.filePath);
      if (file != null && await isUsableAudioFile(file)) {
        return PlaybackSource(
          resource: file.path,
          headers: const {},
          isLocal: true,
        );
      }
      try {
        await _database.markDownloadFileUnavailable(download);
      } on Object {
        // A transient library write failure should not prevent streaming.
      }
    }
    final (remote, _) = await resolveRemote(
      episode,
      totalTimeout: totalTimeout - stopwatch.elapsed,
    );
    return PlaybackSource(
      resource: remote.url.toString(),
      headers: remote.headers,
      isLocal: false,
    );
  }

  Future<(NetworkResource, String?)> resolveRemote(
    Episode episode, {
    required Duration totalTimeout,
  }) async {
    final stopwatch = Stopwatch()..start();
    Duration remaining() {
      final value = totalTimeout - stopwatch.elapsed;
      if (value <= Duration.zero) {
        throw const NetworkException('The media request timed out.');
      }
      return value;
    }

    final feed = await _database.feedById(episode.feedId);
    if (feed == null) {
      throw const NetworkException('This episode is no longer available.');
    }
    var url = Uri.parse(episode.enclosureUrl);
    var headers = const <String, String>{};
    if (feed.isPrivate) {
      final mediaUrl = await _privateFeeds
          .readMediaUrl(episode.id)
          .timeout(remaining());
      final credential = feed.credentialRef;
      final secret = credential == null
          ? null
          : await _privateFeeds.read(credential).timeout(remaining());
      if (mediaUrl == null || secret == null) {
        throw const NetworkException(
          'Update private access in podcast settings to reconnect.',
        );
      }
      url = mediaUrl;
      if (sameOrigin(url, secret.url)) headers = secret.headers;
    }
    final source = await _network.resolveResource(
      url,
      headers: headers,
      totalTimeout: remaining(),
    );
    await verifyCurrent(episode, feed.credentialRef);
    return (source, feed.credentialRef);
  }

  // Do not hand a stale URL or sign-in to the player or native scheduler.
  Future<void> verifyCurrent(Episode episode, String? credentialRef) async {
    final current = await _database
        .customSelect(
          'SELECT 1 FROM episodes e JOIN feeds f ON f.id = e.feed_id '
          'WHERE e.id = ? AND e.feed_id = ? AND e.enclosure_url = ? AND f.credential_ref IS ?',
          variables: [
            Variable(episode.id),
            Variable(episode.feedId),
            Variable(episode.enclosureUrl),
            Variable<String>(credentialRef),
          ],
        )
        .getSingleOrNull();
    if (current == null) {
      throw const NetworkException('This episode changed. Try again.');
    }
  }
}
