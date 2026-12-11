import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../data/database/app_database.dart';

/// SQLite stores discovery times to the second. Remember items already present
/// in the opening second so back-to-back refreshes cannot announce them twice.
final class RefreshNotificationWindow {
  RefreshNotificationWindow._(
    this._database,
    this._since,
    this._alreadyPresent,
  );

  final AppDatabase _database;
  final DateTime _since;
  final Set<(String, String)> _alreadyPresent;

  static Future<RefreshNotificationWindow> open(
    AppDatabase database, {
    DateTime? now,
  }) async {
    final since = now ?? DateTime.now().toUtc();
    final existing = await _items(database, since, enabledOnly: false);
    return RefreshNotificationWindow._(database, since, existing);
  }

  Future<({int episodes, int articles})> counts() async {
    final items = await _items(_database, _since, enabledOnly: true);
    items.removeAll(_alreadyPresent);
    final episodes = items.where((item) => item.$1 == 'episode').length;
    return (episodes: episodes, articles: items.length - episodes);
  }

  static Future<Set<(String, String)>> _items(
    AppDatabase database,
    DateTime since, {
    required bool enabledOnly,
  }) async {
    final eligibleFeed = enabledOnly
        ? 'AND feed_id IN (SELECT id FROM feeds WHERE subscribed = 1 AND notifications = 1)'
        : '';
    final rows = await database
        .customSelect(
          "SELECT 'episode' AS kind, id FROM episodes WHERE discovered_at >= ?1 $eligibleFeed "
          "UNION ALL SELECT 'article', id FROM articles WHERE discovered_at >= ?1 $eligibleFeed",
          variables: [Variable.withDateTime(since)],
        )
        .get();
    return {
      for (final row in rows)
        (row.read<String>('kind'), row.read<String>('id')),
    };
  }
}

final class NotificationService {
  NotificationService() : _plugin = FlutterLocalNotificationsPlugin();

  final FlutterLocalNotificationsPlugin _plugin;
  Future<void>? _initialization;

  Future<void> initialize() async {
    final active = _initialization;
    if (active != null) return active;
    final future = _initialize();
    _initialization = future;
    try {
      await future;
    } on Object {
      _initialization = null;
      rethrow;
    }
  }

  Future<void> _initialize() async {
    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_stat_trickle'),
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
        ),
      ),
    );
  }

  Future<bool> requestPermission() async {
    await initialize();
    if (Platform.isIOS) {
      return await _plugin
              .resolvePlatformSpecificImplementation<
                IOSFlutterLocalNotificationsPlugin
              >()
              ?.requestPermissions(alert: true, badge: true, sound: true) ??
          false;
    }
    if (Platform.isAndroid) {
      return await _plugin
              .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin
              >()
              ?.requestNotificationsPermission() ??
          false;
    }
    return false;
  }

  Future<void> showNewItems({
    required int episodes,
    required int articles,
  }) async {
    if (episodes + articles == 0) return;
    await initialize();
    final parts = <String>[
      if (episodes > 0) '$episodes new episode${episodes == 1 ? '' : 's'}',
      if (articles > 0) '$articles new feed item${articles == 1 ? '' : 's'}',
    ];
    await _plugin.show(
      id: 1001,
      title: 'New in trickle',
      body: parts.join(' · '),
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          'feed_updates',
          'Feed updates',
          channelDescription:
              'New episodes and feed items found during refresh.',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
        ),
        iOS: DarwinNotificationDetails(),
      ),
      payload: 'home',
    );
  }
}
