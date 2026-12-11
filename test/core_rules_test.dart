import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:trickle/core/formatters.dart';
import 'package:trickle/core/playback_rules.dart';
import 'package:trickle/core/progress_operation.dart';
import 'package:trickle/core/url_identity.dart';

void main() {
  test('a caller joining during progress shares the result and gets the latest update', () async {
    final operation = ProgressOperation<int>();
    final updates = <int>[];
    Future<int>? joined;
    final first = operation.run(
      (report) async {
        report(1, 2);
        report(2, 2);
        return 42;
      },
      onProgress: (_, _) {
        joined ??= operation.run(
          (_) async => fail('started twice'),
          onProgress: (completed, _) => updates.add(completed),
        );
      },
    );
    expect(joined, same(first));
    expect(await first, 42);
    expect(updates, [1, 2]);
    expect(
      await operation.run((report) async {
        report(1, 1);
        return 10;
      }),
      10,
    );
    expect(updates, [1, 2]);
  });

  test(
    'failed progress operations discard previous listeners and progress',
    () async {
      final operation = ProgressOperation<void>();
      final updates = <int>[];
      final failed = operation.run((report) {
        report(1, 2);
        throw StateError('cancelled');
      }, onProgress: (completed, _) => updates.add(completed));
      await expectLater(failed, throwsStateError);
      await operation.run(
        (report) async => report(2, 2),
        onProgress: (completed, _) => updates.add(completed),
      );
      expect(updates, [1, 2]);
    },
  );

  test('item timestamps switch from elapsed time to the date at 24 hours', () {
    Intl.withLocale('en_US', () {
      final now = DateTime(2026, 11, 7, 12);
      final cases = <DateTime?, String>{
        null: '',
        now: 'Just now',
        now.subtract(const Duration(seconds: 59)): 'Just now',
        now.subtract(const Duration(minutes: 1)): '1m ago',
        now.subtract(const Duration(minutes: 59, seconds: 59)): '59m ago',
        now.subtract(const Duration(hours: 1)): '1h ago',
        now.subtract(const Duration(hours: 23, minutes: 59, seconds: 59)):
            '23h ago',
        now.subtract(const Duration(hours: 24)): 'Nov 6',
        now.subtract(const Duration(days: 7)): 'Oct 31',
        DateTime(2025, 11, 7): 'Nov 7, 2025',
        now.add(const Duration(days: 1)): 'Nov 8',
        DateTime(2027, 1, 1): 'Jan 1, 2027',
      };
      for (final entry in cases.entries) {
        expect(itemTimestamp(entry.key, now: now), entry.value);
        expect(
          itemTimestamp(entry.key?.toUtc(), now: now.toUtc()),
          entry.value,
        );
      }
    });
  });

  test('metadata lines omit blank and repeated values', () {
    expect(metadataLine(['Signal', ' signal ', '', null, '2h']), 'Signal · 2h');
  });

  test('played threshold handles short, long, and unknown durations', () {
    const duration = Duration(minutes: 20);
    expect(
      isPlaybackComplete(const Duration(minutes: 18, seconds: 59), duration),
      isFalse,
    );
    expect(isPlaybackComplete(const Duration(minutes: 19), duration), isTrue);
    const longDuration = Duration(hours: 2);
    expect(
      isPlaybackComplete(
        const Duration(hours: 1, minutes: 58, seconds: 59),
        longDuration,
      ),
      isFalse,
    );
    expect(
      isPlaybackComplete(const Duration(hours: 1, minutes: 59), longDuration),
      isTrue,
    );
    expect(
      isPlaybackComplete(const Duration(hours: 4), Duration.zero),
      isFalse,
    );
  });

  test('playback recovery excludes pauses, transitions, and completion', () {
    bool shouldRecover({
      bool requested = true,
      bool playing = false,
      bool loading = false,
      bool completing = false,
      bool terminal = false,
      Duration position = const Duration(minutes: 10),
    }) => shouldRecoverUnexpectedPlaybackStop(
      playRequested: requested,
      playerPlaying: playing,
      loadingMedia: loading,
      handlingCompletion: completing,
      terminalState: terminal,
      position: position,
      duration: const Duration(minutes: 30),
    );

    expect(shouldRecover(), isTrue);
    expect(shouldRecover(requested: false), isFalse);
    expect(shouldRecover(playing: true), isFalse);
    expect(shouldRecover(loading: true), isFalse);
    expect(shouldRecover(completing: true), isFalse);
    expect(shouldRecover(terminal: true), isFalse);
    expect(
      shouldRecover(position: const Duration(minutes: 29, seconds: 30)),
      isTrue,
    );
    expect(shouldRecover(position: const Duration(minutes: 30)), isFalse);
  });

  test('subscription removal invalidates only affected playback', () {
    expect(
      removedEpisodesAffectPlayback(
        removedEpisodeIds: {'other'},
        currentEpisodeId: 'current',
        pendingSelectionEpisodeId: 'pending-selection',
        pendingLoadEpisodeId: 'pending-load',
      ),
      isFalse,
    );
    expect(
      removedEpisodesAffectPlayback(
        removedEpisodeIds: {'current'},
        currentEpisodeId: 'current',
        pendingSelectionEpisodeId: null,
        pendingLoadEpisodeId: null,
      ),
      isTrue,
    );
    expect(
      removedEpisodesAffectPlayback(
        removedEpisodeIds: {'pending-selection'},
        currentEpisodeId: 'current',
        pendingSelectionEpisodeId: 'pending-selection',
        pendingLoadEpisodeId: null,
      ),
      isTrue,
    );
    expect(
      removedEpisodesAffectPlayback(
        removedEpisodeIds: {'pending-load'},
        currentEpisodeId: 'current',
        pendingSelectionEpisodeId: null,
        pendingLoadEpisodeId: 'pending-load',
      ),
      isTrue,
    );
  });

  group('native completion events', () {
    test('requires a completion event from playback that reached the end', () {
      expect(
        shouldHandlePlayerCompletion(
          completed: false,
          playbackStarted: true,
          position: const Duration(minutes: 19),
          duration: const Duration(minutes: 20),
        ),
        isFalse,
      );
      expect(
        shouldHandlePlayerCompletion(
          completed: true,
          playbackStarted: false,
          position: const Duration(minutes: 19),
          duration: const Duration(minutes: 20),
        ),
        isFalse,
      );
      expect(
        shouldHandlePlayerCompletion(
          completed: true,
          playbackStarted: true,
          position: Duration.zero,
          duration: const Duration(minutes: 20),
        ),
        isFalse,
      );
      expect(
        shouldHandlePlayerCompletion(
          completed: true,
          playbackStarted: true,
          position: const Duration(minutes: 3),
          duration: Duration.zero,
        ),
        isTrue,
      );
    });

    test('completion uses feed duration after native duration resets', () {
      final duration = effectivePlaybackDuration(
        nativeDuration: Duration.zero,
        fallbackDuration: const Duration(minutes: 20),
      );

      expect(duration, const Duration(minutes: 20));
      expect(
        shouldHandlePlayerCompletion(
          completed: true,
          playbackStarted: true,
          position: const Duration(minutes: 3),
          duration: duration,
        ),
        isFalse,
      );
      expect(
        shouldHandlePlayerCompletion(
          completed: true,
          playbackStarted: true,
          position: const Duration(minutes: 19),
          duration: duration,
        ),
        isTrue,
      );
    });

    test('preserves final progress when a completed duration is unknown', () {
      expect(
        completedProgressDuration(
          position: const Duration(minutes: 37, seconds: 12),
          knownDuration: Duration.zero,
        ),
        const Duration(minutes: 37, seconds: 12),
      );
      expect(
        completedProgressDuration(
          position: const Duration(minutes: 37, seconds: 12),
          knownDuration: const Duration(minutes: 40),
        ),
        const Duration(minutes: 40),
      );
    });
  });

  test('outro skip runs only for started current media inside the outro', () {
    expect(
      shouldHandleOutroSkip(
        playbackStarted: true,
        position: const Duration(minutes: 19, seconds: 30),
        duration: const Duration(minutes: 20),
        outro: const Duration(seconds: 45),
      ),
      isTrue,
    );
    for (final state in const [
      (started: false, position: Duration(minutes: 20)),
      (started: true, position: Duration(minutes: 19)),
    ]) {
      expect(
        shouldHandleOutroSkip(
          playbackStarted: state.started,
          position: state.position,
          duration: const Duration(minutes: 20),
          outro: const Duration(seconds: 45),
        ),
        isFalse,
      );
    }
  });

  test('compact durations never describe positive audio as zero minutes', () {
    expect(compactDuration(1), '<1m');
    expect(compactDuration(const Duration(seconds: 59).inMilliseconds), '<1m');
    expect(compactDuration(const Duration(minutes: 1).inMilliseconds), '1m');
  });

  group('public URL identity', () {
    test('preserves legitimate author and similarly named query fields', () {
      final identity = credentialAgnosticUrl(
        Uri.parse(
          'https://example.com/item?author=alice&authorship=staff&monkey=capuchin',
        ),
      );

      expect(
        identity,
        'https://example.com/item?author=alice&authorship=staff&monkey=capuchin',
      );
    });

    test('removes actual credential fields while retaining public fields', () {
      final identity = credentialAgnosticUrl(
        Uri.parse(
          'https://example.com/item?author=alice&auth_token=SECRET&basic_auth=SECRET&sig=SECRET',
        ),
      );

      expect(identity, 'https://example.com/item?author=alice');
      expect(
        credentialAgnosticUrl(
          Uri.parse('https://example.com/item?token=SECRET#player'),
        ),
        'https://example.com/item',
      );
    });
  });
}
