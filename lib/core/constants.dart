import 'package:material_ui/material_ui.dart';

abstract final class AppSpacing {
  static const xs = 4.0;
  static const sm = 8.0;
  static const md = 12.0;
  static const lg = 16.0;
  static const xl = 24.0;
  static const xxl = 32.0;
}

abstract final class AppSizes {
  static const smallIcon = 20.0;
  static const icon = 24.0;
  static const progressIndicator = 20.0;
  static const control = 48.0;
  static const field = 56.0;
  static const artwork = 56.0;
  static const feedArtwork = 88.0;
  static const wideFeedArtwork = 120.0;
  static const dialogWidth = 440.0;
  static const loadingHeight = 192.0;
}

abstract final class AppInsets {
  static const page = EdgeInsets.fromLTRB(
    AppSpacing.lg,
    AppSpacing.md,
    AppSpacing.lg,
    AppSpacing.xl,
  );
  static const list = EdgeInsets.only(
    top: AppSpacing.sm,
    bottom: AppSpacing.xl,
  );
  static const row = EdgeInsets.symmetric(
    horizontal: AppSpacing.lg,
    vertical: AppSpacing.md,
  );
  static const framedRow = EdgeInsets.symmetric(
    horizontal: AppSpacing.sm,
    vertical: AppSpacing.xs,
  );
  static const button = EdgeInsets.symmetric(
    horizontal: AppSpacing.lg,
    vertical: AppSpacing.sm,
  );
}

abstract final class AppCuts {
  static const small = 8.0;
  static const medium = 12.0;
  static const large = 16.0;
}

abstract final class AppConstants {
  // Time-bounded work uses one short auxiliary tier plus three network tiers.
  // Callers select the smallest tier that can finish the whole operation,
  // including redirects.
  static const shortOperationTimeout = Duration(seconds: 3);
  static const networkConnectionTimeout = Duration(seconds: 10);
  static const interactiveRequestTimeout = Duration(seconds: 15);
  static const contentRequestTimeout = Duration(seconds: 30);
  static const audioSourceLoadTimeout = contentRequestTimeout;
  static const videoSourceLoadTimeout = networkConnectionTimeout;
  static const backgroundRefreshBudget = interactiveRequestTimeout;
  static const feedRefreshTimeout = contentRequestTimeout;
  static const localSearchDebounce = Duration(milliseconds: 250);
  static const catalogSearchDebounce = Duration(milliseconds: 500);

  static const allowedSpeeds = <int>[100, 125, 150, 175, 200];
  static const defaultSpeed = 100;
  static const rewind = Duration(seconds: 15);
  static const forward = Duration(seconds: 30);
  static const progressCheckpoint = Duration(seconds: 15);
  static const androidInterruptionTimeout = Duration(minutes: 10);
  static const playbackPositionThreshold = Duration(seconds: 10);
  static const playbackCompletionWindow = Duration(minutes: 1);
  static const sleepFadeSteps = 4;
  static const sleepFadeStepInterval = Duration(seconds: 1);
  static const sleepFade = Duration(seconds: sleepFadeSteps);
  static const sleepStatusUpdate = Duration(seconds: 30);
  static const downloadProgressWriteInterval = Duration(seconds: 2);
  static const databaseLockTimeout = Duration(seconds: 5);

  static const feedLimitBytes = 32 * 1024 * 1024;
  static const discoveryLimitBytes = 2 * 1024 * 1024;
  static const imageLimitBytes = 10 * 1024 * 1024;
  static const transcriptLimitBytes = 20 * 1024 * 1024;
  static const cyan = Color(0xFF36E4F1);
  static const magenta = Color(0xFFFF3D9A);
  static const acid = Color(0xFFD2FA72);
  static const background = Color(0xFF05070B);
  static const surface = Color(0xFF0E131A);
  static const elevated = Color(0xFF161D26);
  static const primaryText = Color(0xFFF4F7F9);
  static const secondaryText = Color(0xFFA1A9B5);
  static const danger = Color(0xFFFF6574);
  static const hairline = Color(0xFF27323D);
}

enum FeedKind { podcast, reader }

enum FeedProtocol { syndication, nostr }

enum ArticleContentFormat { html, plainText, markdown }

enum ArticleMediaKind {
  none,
  image,
  audio,
  video,
  mixed;

  static ArticleMediaKind attachment(String url, String? mimeType) {
    final type = mimeType?.trim().toLowerCase() ?? '';
    if (type.startsWith('image/')) return image;
    if (type.startsWith('audio/')) return audio;
    if (type.startsWith('video/')) return video;
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    if (RegExp(r'\.(avif|gif|jpe?g|png|webp)$').hasMatch(path)) return image;
    if (RegExp(r'\.(aac|flac|m4a|mp3|ogg|opus|wav)$').hasMatch(path)) {
      return audio;
    }
    if (RegExp(r'\.(m3u8|m4v|mov|mp4|webm)$').hasMatch(path)) return video;
    return none;
  }
}

enum DownloadState { queued, running, paused, complete, failed, canceled }

enum AutoDeletePolicy { immediately, after1Day, after1Week }

enum RefreshInterval {
  hourly(Duration(hours: 1), '1 hour'),
  every2Hours(Duration(hours: 2), '2 hours'),
  every4Hours(Duration(hours: 4), '4 hours'),
  every8Hours(Duration(hours: 8), '8 hours'),
  every12Hours(Duration(hours: 12), '12 hours'),
  daily(Duration(days: 1), '1 day'),
  weekly(Duration(days: 7), '1 week');

  const RefreshInterval(this.duration, this.label);
  final Duration duration;
  final String label;
}
