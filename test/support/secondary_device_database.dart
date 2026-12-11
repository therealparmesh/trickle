import 'dart:io';

import 'package:drift/native.dart';
import 'package:trickle/data/database/app_database.dart';

/// A second device has its own library. A background worker opens a separate
/// SQLite connection to the foreground device's library.
class SecondaryDeviceDatabase extends AppDatabase {
  SecondaryDeviceDatabase.inMemory()
    : super.forTesting(NativeDatabase.memory());

  SecondaryDeviceDatabase.worker(File file)
    : super.forTesting(NativeDatabase(file));
}
