import 'dart:async';
import 'dart:io';

import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:audio_service_platform_interface/method_channel_audio_service.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:trickle/data/database/app_database.dart';
import 'package:trickle/data/repositories/image_cache.dart';
import 'package:trickle/data/repositories/settings_repository.dart';

import 'support/playback_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Remote images opt-out blocks native artwork requests and opt-in routes them through SafeImageCache', () async {
    final previousPlatform = AudioServicePlatform.instance;
    AudioServicePlatform.instance = MethodChannelAudioService();
    addTearDown(() => AudioServicePlatform.instance = previousPlatform);
    final directory = await Directory.systemTemp.createTemp('trickle-artwork-');
    addTearDown(() => directory.delete(recursive: true));
    MockNativeAudio(directory.path);
    final platformArtFiles = <String?>[];
    final platformMetadata = <Map>[];
    const handlerChannel = MethodChannel(
      'com.ryanheise.audio_service.handler.methods',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(handlerChannel, (call) async {
          if (call.method == 'setMediaItem') {
            final item = (call.arguments as Map)['mediaItem'] as Map;
            platformMetadata.add(item);
            final extras = item['extras'] as Map?;
            platformArtFiles.add(extras?['artCacheFile'] as String?);
          } else if (call.method == 'setQueue') {
            platformMetadata.addAll(
              ((call.arguments as Map)['queue'] as List).cast<Map>(),
            );
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(handlerChannel, null),
    );
    final requests = <Uri>[];
    var loadedPath = Completer<String?>();
    late final SafeImageCache imageCache;
    final adapter = _ArtworkMediaAdapter();
    final harness = createPlaybackHarness(
      adapter: adapter,
      artworkLoader: (uri, {headers}) async {
        requests.add(uri);
        final path = await imageCache.get(
          uri.toString(),
          headers: headers ?? const {},
        );
        if (!loadedPath.isCompleted) loadedPath.complete(path);
        return path;
      },
    );
    imageCache = SafeImageCache(
      harness.network,
      cacheDirectory: () async => directory,
    );
    addTearDown(() => disposePlaybackHarness(harness));
    final settings = SettingsRepository(harness.database);
    await settings.setRemoteImages(false);
    await seedPlaybackQueue(harness);
    const artworkUrl = 'https://example.test/cover.jpg?token=private';
    await harness.database
        .update(harness.database.episodes)
        .write(
          const EpisodesCompanion(
            description: Value('<img src="$artworkUrl">'),
          ),
        );
    await harness.database
        .update(harness.database.feeds)
        .write(const FeedsCompanion(imageUrl: Value(artworkUrl)));
    await harness.handler.playEpisode('selected');
    expect(harness.handler.mediaItem.value?.id, 'selected');
    expect(harness.handler.mediaItem.value?.artUri, isNull);
    expect(
      harness.handler.queue.value.every((item) => item.artUri == null),
      isTrue,
    );
    expect(requests, isEmpty);

    await settings.setRemoteImages(true);
    final cachedPath = await loadedPath.future.timeout(
      const Duration(seconds: 3),
    );
    expect(requests, [Uri.parse(artworkUrl)]);
    expect(cachedPath, isNotNull);
    expect(await File(cachedPath!).readAsBytes(), _ArtworkMediaAdapter.bytes);
    expect(adapter.artworkRequests, 1);

    // Re-emitting the current media item sends the cached artwork in a single
    // platform update without clearing artwork first or re-invoking the loader.
    await Future<void>.delayed(Duration.zero);
    expect(platformMetadata.toString(), isNot(contains('token=private')));
    expect(
      platformMetadata,
      contains(containsPair('artUri', Uri.file(cachedPath).toString())),
    );
    platformArtFiles.clear();
    final current = harness.handler.mediaItem.value!;
    harness.handler.mediaItem.add(
      current.copyWith(duration: const Duration(minutes: 3)),
    );
    await Future<void>.delayed(Duration.zero);
    expect(platformArtFiles, [cachedPath]);
    expect(requests, hasLength(1));

    // If the cached file is evicted on disk, the next emission reloads it.
    await File(cachedPath).delete();
    platformArtFiles.clear();
    loadedPath = Completer<String?>();
    harness.handler.mediaItem.add(
      current.copyWith(duration: const Duration(minutes: 4)),
    );
    final reloadedPath = await loadedPath.future.timeout(
      const Duration(seconds: 3),
    );
    expect(reloadedPath, cachedPath);
    expect(requests, hasLength(2));
    expect(adapter.artworkRequests, 2);
    expect(File(cachedPath).existsSync(), isTrue);
  });
}

final class _ArtworkMediaAdapter implements HttpClientAdapter {
  static final bytes = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
  final _media = MockMediaAdapter();
  int artworkRequests = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.uri.path == '/cover.jpg') {
      artworkRequests++;
      return ResponseBody.fromBytes(
        bytes,
        HttpStatus.ok,
        headers: {
          Headers.contentTypeHeader: ['image/jpeg'],
        },
      );
    }
    return _media.fetch(options, requestStream, cancelFuture);
  }

  @override
  void close({bool force = false}) => _media.close(force: force);
}
