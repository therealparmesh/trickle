import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:trickle/data/database/app_database.dart';

void main() {
  test(
    'foreground streams reread a commit from a background connection',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'trickle-worker-',
      );
      final file = File('${directory.path}/library.sqlite');
      final foreground = AppDatabase.forTesting(NativeDatabase(file));
      final counts = StreamIterator(foreground.watchUnreadArticleCount());
      try {
        expect(await counts.moveNext(), isTrue);
        expect(counts.current, 0);
        await _commitFromWorker(file);
        foreground.notifyExternalChanges();
        expect(await counts.moveNext(), isTrue);
        expect(counts.current, 1);
      } finally {
        await counts.cancel();
        await foreground.close();
        await directory.delete(recursive: true);
      }
    },
  );
}

Future<void> _commitFromWorker(File file) =>
    Isolate.run(() => _insertBackgroundArticle(file));

Future<void> _insertBackgroundArticle(File file) async {
  final worker = AppDatabase.forTesting(NativeDatabase(file));
  try {
    await worker.customStatement(
      "INSERT INTO feeds(id,title,feed_url,created_at,updated_at) VALUES ('feed','Reader','https://example.test',1,1)",
    );
    await worker.customStatement(
      "INSERT INTO articles(id,feed_id,title,discovered_at) VALUES ('article','feed','Background article',1)",
    );
  } finally {
    await worker.close();
  }
}
