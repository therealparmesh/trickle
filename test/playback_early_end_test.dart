import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show ProcessingState;

import 'support/playback_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'an early or unstarted native end leaves the episode playable',
    () async {
      final directory = await Directory.systemTemp.createTemp('trickle-end-');
      addTearDown(() => directory.delete(recursive: true));
      final native = MockNativeAudio(directory.path);
      final harness = createPlaybackHarness(adapter: MockMediaAdapter());
      addTearDown(() => disposePlaybackHarness(harness));
      final handler = harness.handler;
      final database = harness.database;
      final (current, selected, other) = await seedPlaybackQueue(harness);
      const deadline = Duration(seconds: 3);

      // The stream stops long before the episode's end.
      await handler.play();
      const early = Duration(seconds: 30);
      await native.emit(
        position: early,
        processingState: ProcessingState.completed,
      );
      expect(
        handler.playbackState.value.processingState,
        isNot(AudioProcessingState.completed),
      );
      await handler.recoverPlaybackIfNeeded();
      expect(native.loaded, ['/current.mp3', '/current.mp3']);
      expect(native.seeks.last, early);
      expect(handler.playbackState.value.playing, isTrue);
      expect((await database.episodeById(current.id))!.played, isFalse);

      // Pausing after an early end leaves the player paused, and pressing Play
      // reloads immediately instead of hanging at the completed source.
      const later = Duration(seconds: 45);
      await native.emit(
        position: later,
        processingState: ProcessingState.completed,
      );
      await handler.pause();
      expect(handler.playbackState.value.playing, isFalse);
      await handler.play();
      expect(native.loaded, ['/current.mp3', '/current.mp3', '/current.mp3']);
      expect(native.seeks.last, later);
      expect(handler.playbackState.value.playing, isTrue);

      // A paused episode that never started is dragged to its end, then played.
      await handler.pause();
      await handler.removeQueueItem(current);
      expect(handler.mediaItem.value?.id, selected.id);
      expect(handler.playbackState.value.playing, isFalse);
      await native.emit(
        position: const Duration(minutes: 2),
        processingState: ProcessingState.completed,
      );
      expect((await database.episodeById(selected.id))!.played, isFalse);
      await handler.play();
      await handler.mediaItem
          .firstWhere((item) => item?.id == other.id)
          .timeout(deadline);
      expect((await database.episodeById(selected.id))!.played, isTrue);
      expect(handler.queue.value.map((item) => item.id), [other.id]);

      // Playing an idle source parked at its duration must surface an error
      // (and stay retryable) instead of leaving play intent stuck in buffering.
      await handler.playbackState
          .firstWhere(
            (state) =>
                state.playing &&
                state.processingState == AudioProcessingState.ready,
          )
          .timeout(deadline);
      await handler.pause();
      await native.emit(position: const Duration(minutes: 2));
      await native.emit(
        position: const Duration(minutes: 2),
        processingState: ProcessingState.idle,
      );
      await handler.play();
      expect(
        handler.playbackState.value.processingState,
        AudioProcessingState.error,
      );
      expect(handler.playbackState.value.playing, isFalse);

      await handler.play();
      expect(handler.playbackState.value.playing, isTrue);
      expect(native.loaded.last, '/other.mp3');
    },
  );
}
