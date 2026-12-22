import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/playback_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('skipping away near the end finishes the episode for Up next', () async {
    final directory = await Directory.systemTemp.createTemp('trickle-skip-');
    addTearDown(() => directory.delete(recursive: true));
    final native = MockNativeAudio(directory.path);
    final harness = createPlaybackHarness(adapter: MockMediaAdapter());
    addTearDown(() => disposePlaybackHarness(harness));
    final handler = harness.handler;
    final (current, selected, other) = await seedPlaybackQueue(harness);
    await handler.play();
    await handler.seek(const Duration(minutes: 1, seconds: 58));

    await handler.skipToNext();

    expect(native.loaded, ['/current.mp3', '/selected.mp3']);
    expect((await harness.database.episodeById(current.id))!.played, isTrue);
    expect(handler.queue.value.map((item) => item.id), [selected.id, other.id]);
  });
}
