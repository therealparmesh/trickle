import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('the downloader rechecks access when the retry timer fires', (
    tester,
  ) async {
    const channel = MethodChannel('com.bbflight.background_downloader');
    final enqueued = <Task>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method.startsWith('pop')) return '{}';
      if (call.method != 'enqueue') throw StateError(call.method);
      final value = (call.arguments as List).first as String;
      enqueued.add(Task.createFromJsonString(value));
      return true;
    });
    final plugin = FileDownloader(persistentStorage: _EmptyStorage());
    addTearDown(plugin.destroy);
    final statuses = <TaskStatus>[];
    final events = plugin.updates.listen((update) {
      if (update is TaskStatusUpdate) statuses.add(update.status);
    });
    addTearDown(events.cancel);
    var authorized = true;
    await plugin.start(
      doTrackTasks: false,
      doRescheduleKilledTasks: false,
      canReschedule: (_) async => authorized,
    );
    final task = DownloadTask(url: 'https://publisher.test/audio', retries: 3);
    void failTransfer() => plugin.downloaderForTesting.processStatusUpdate(
      TaskStatusUpdate(task, TaskStatus.failed),
    );
    failTransfer();
    await tester.pump(const Duration(seconds: 10));
    expect(enqueued.single.taskId, task.taskId);
    failTransfer();
    authorized = false;
    await tester.pump(const Duration(seconds: 10));
    expect(enqueued, hasLength(1));
    expect(statuses.last, TaskStatus.failed);
  });
}

class _EmptyStorage extends Fake implements PersistentStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<ResumeData?> retrieveResumeData(String taskId) async => null;
  @override
  Future<void> removeResumeData(String? id) async {}
  @override
  Future<void> removePausedTask(String? id) async {}
}
