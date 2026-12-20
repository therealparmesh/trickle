import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show Uint8List;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:trickle/core/errors.dart';
import 'package:trickle/data/network/safe_network_client.dart';
import 'package:trickle/data/repositories/image_cache.dart';

void main() {
  test('writes atomically with hashed filenames and isolates entries by auth headers', () async {
    final root = await Directory.systemTemp.createTemp('trickle-img-auth-');
    addTearDown(() => root.delete(recursive: true));
    final adapter = _FakeImageAdapter((options) {
      final auth = options.headers['Authorization']?.toString() ?? 'public';
      return ResponseBody.fromBytes(
        Uint8List.fromList('img:$auth'.codeUnits),
        HttpStatus.ok,
        headers: {
          Headers.contentTypeHeader: ['image/png'],
        },
      );
    });
    final network = _testNetwork(adapter);
    addTearDown(network.close);
    final cache = SafeImageCache(network, cacheDirectory: () async => root);

    const url = 'https://private.example/secret-cover.png?token=abc';
    final authedPath = await cache.get(
      url,
      headers: const {'Authorization': 'Bearer top-secret'},
    );
    expect(authedPath, isNotNull);
    final authedFile = File(authedPath!);
    expect(await authedFile.readAsString(), 'img:Bearer top-secret');
    final filename = p.basename(authedPath);
    expect(filename, matches(RegExp(r'^[0-9a-f]{64}\.img$')));

    // Fresh hit serves from disk without hitting the network again.
    final secondHit = await cache.get(
      url,
      headers: const {'authorization': 'Bearer top-secret'},
    );
    expect(secondHit, authedPath);
    expect(adapter.requests, 1);

    // Different credentials map to an isolated file and cannot read the first.
    final otherPath = await cache.get(
      url,
      headers: const {'Authorization': 'Bearer other-account'},
    );
    expect(otherPath, isNotNull);
    expect(otherPath, isNot(authedPath));
    expect(await File(otherPath!).readAsString(), 'img:Bearer other-account');
    expect(adapter.requests, 2);

    // No temporary write files remain in the cache directory.
    final entries = Directory(p.join(root.path, 'image_cache'))
        .listSync()
        .map((entity) => p.basename(entity.path))
        .toList();
    expect(entries, unorderedEquals([filename, p.basename(otherPath)]));
  });

  test('refreshes expired files after 30 days and falls back to stale copies on failure', () async {
    final root = await Directory.systemTemp.createTemp('trickle-img-stale-');
    addTearDown(() => root.delete(recursive: true));
    var clock = DateTime.utc(2026, 1, 1);
    var mode = 'v1';
    final adapter = _FakeImageAdapter((options) {
      return switch (mode) {
        'v1' => ResponseBody.fromBytes(
          Uint8List.fromList('image-v1'.codeUnits),
          HttpStatus.ok,
          headers: {
            Headers.contentTypeHeader: ['image/webp'],
          },
        ),
        'offline' => throw DioException(
          requestOptions: options,
          type: DioExceptionType.connectionError,
        ),
        'denied' => ResponseBody.fromString('Denied', 403),
        'html' => ResponseBody.fromBytes(
          Uint8List.fromList('<html>login</html>'.codeUnits),
          HttpStatus.ok,
          headers: {
            Headers.contentTypeHeader: ['text/html'],
          },
        ),
        _ => ResponseBody.fromBytes(
          Uint8List.fromList('image-v2'.codeUnits),
          HttpStatus.ok,
          headers: {
            Headers.contentTypeHeader: ['image/png'],
          },
        ),
      };
    });
    final network = _testNetwork(adapter);
    addTearDown(network.close);
    final cache = SafeImageCache(
      network,
      cacheDirectory: () async => root,
      now: () => clock,
    );

    const url = 'https://cdn.example/art.webp';
    final initialPath = await cache.get(url);
    expect(await File(initialPath!).readAsString(), 'image-v1');
    expect(adapter.requests, 1);

    // Still fresh at 29 days.
    clock = clock.add(const Duration(days: 29));
    expect(await cache.get(url), initialPath);
    expect(adapter.requests, 1);

    // Expired at 30 days: offline error falls back to stale copy.
    clock = clock.add(const Duration(days: 1));
    mode = 'offline';
    expect(await cache.get(url), initialPath);
    expect(await File(initialPath).readAsString(), 'image-v1');
    expect(adapter.requests, 2);

    // Non-image response also keeps stale copy.
    mode = 'html';
    expect(await cache.get(url), initialPath);
    expect(await File(initialPath).readAsString(), 'image-v1');
    expect(adapter.requests, 3);

    // Successful refresh atomically replaces the same file path.
    mode = 'v2';
    expect(await cache.get(url), initialPath);
    expect(await File(initialPath).readAsString(), 'image-v2');
    expect(adapter.requests, 4);

    // Refreshed entry is fresh again.
    expect(await cache.get(url), initialPath);
    expect(adapter.requests, 4);

    // If a stale file is evicted mid-fetch, non-image/empty fallbacks return
    // null instead of a deleted path.
    clock = clock.add(const Duration(days: 30));
    mode = 'html';
    adapter.onRequest = () {
      if (File(initialPath).existsSync()) File(initialPath).deleteSync();
    };
    expect(await cache.get(url), isNull);
    expect(adapter.requests, 5);

    adapter.onRequest = null;
    mode = 'v2';
    // An explicit denial must not serve the stale image, even after a later outage.
    const privateUrl = 'https://cdn.example/private.webp';
    const headers = {'Authorization': 'Bearer private'};
    final privateFile = await cache.get(privateUrl, headers: headers);
    mode = 'denied';
    clock = clock.add(const Duration(days: 30));
    expect(await cache.get(privateUrl, headers: headers), isNull);
    expect(await File(privateFile!).exists(), isFalse);
    mode = 'offline';
    await expectLater(
      cache.get(privateUrl, headers: headers),
      throwsA(isA<NetworkException>()),
    );
  });

  test('LRU eviction physically deletes least-recently-used, over-budget, expired, and stray files', () async {
    final root = await Directory.systemTemp.createTemp('trickle-img-lru-');
    addTearDown(() => root.delete(recursive: true));
    var clock = DateTime.utc(2026, 2, 1);
    final adapter = _FakeImageAdapter((options) {
      final size = int.parse(options.uri.queryParameters['size'] ?? '10');
      return ResponseBody.fromBytes(
        Uint8List(size),
        HttpStatus.ok,
        headers: {
          Headers.contentTypeHeader: ['image/png'],
        },
      );
    });
    final network = _testNetwork(adapter);
    addTearDown(network.close);
    final cache = SafeImageCache(
      network,
      cacheDirectory: () async => root,
      now: () => clock,
      maxFiles: 2,
      maxBytes: 25,
    );

    final pathA = (await cache.get('https://cdn.example/a?size=10'))!;
    clock = clock.add(const Duration(minutes: 1));
    final pathB = (await cache.get('https://cdn.example/b?size=10'))!;
    clock = clock.add(const Duration(minutes: 1));
    // Touch A so B becomes least recently used.
    expect(await cache.get('https://cdn.example/a?size=10'), pathA);
    clock = clock.add(const Duration(minutes: 1));
    final pathC = (await cache.get('https://cdn.example/c?size=10'))!;

    expect(File(pathB).existsSync(), isFalse);
    expect(File(pathA).existsSync(), isTrue);
    expect(File(pathC).existsSync(), isTrue);

    // Byte cap (25 bytes): adding a 20-byte image evicts both 10-byte files.
    clock = clock.add(const Duration(minutes: 1));
    final pathD = (await cache.get('https://cdn.example/d?size=20'))!;
    expect(File(pathA).existsSync(), isFalse);
    expect(File(pathC).existsSync(), isFalse);
    expect(File(pathD).existsSync(), isTrue);

    // Stray temp files and expired (>30d unused) entries are deleted by evict().
    final stray = File(p.join(root.path, 'image_cache', 'stray.tmp.1'));
    await stray.writeAsString('partial');
    clock = clock.add(const Duration(days: 31));
    await cache.evict();
    expect(stray.existsSync(), isFalse);
    expect(File(pathD).existsSync(), isFalse);
  });
}

SafeNetworkClient _testNetwork(_FakeImageAdapter adapter) {
  final dio = Dio()..httpClientAdapter = adapter;
  return SafeNetworkClient.forTesting(dio, addressValidator: (_) async {});
}

final class _FakeImageAdapter implements HttpClientAdapter {
  _FakeImageAdapter(this._handler);

  final ResponseBody Function(RequestOptions options) _handler;
  void Function()? onRequest;
  int requests = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests++;
    onRequest?.call();
    return _handler(options);
  }

  @override
  void close({bool force = false}) {}
}
