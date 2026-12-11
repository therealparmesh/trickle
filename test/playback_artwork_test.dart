import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:trickle/data/database/app_database.dart';
import 'package:trickle/data/repositories/settings_repository.dart';

import 'support/playback_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a saved Remote images opt-out prevents native artwork requests from first playback', () async {
    final directory = await Directory.systemTemp.createTemp('trickle-artwork-');
    addTearDown(() => directory.delete(recursive: true));
    MockNativeAudio(directory.path);
    final cache = _ArtworkCache();
    final harness = createPlaybackHarness(
      adapter: MockMediaAdapter(),
      artworkCache: cache,
    );
    addTearDown(() => disposePlaybackHarness(harness));
    await SettingsRepository(harness.database).setRemoteImages(false);
    await seedPlaybackQueue(harness);
    await harness.database
        .update(harness.database.feeds)
        .write(
          const FeedsCompanion(
            imageUrl: Value('https://example.test/cover.jpg'),
          ),
        );
    await harness.handler.playEpisode('selected');
    expect(harness.handler.mediaItem.value?.id, 'selected');
    expect(harness.handler.mediaItem.value?.artUri, isNull);
    expect(
      harness.handler.queue.value.every((item) => item.artUri == null),
      isTrue,
    );
    expect(cache.requests, isEmpty);
  });
}

class _ArtworkCache extends Fake implements BaseCacheManager {
  final requests = <String>[];

  @override
  Future<FileInfo?> getFileFromMemory(String key) async {
    requests.add(key);
    return null;
  }
}
