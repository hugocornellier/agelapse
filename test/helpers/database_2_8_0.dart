import 'dart:io';

import 'package:agelapse/services/database_helper.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A shared setting as every version stores it.
Map<String, Object?> settingRow(String title, String value) => {
  'title': title,
  'value': value,
  'projectID': DB.globalSettingFlag,
};

/// Makes the database file AgeLapse 2.8.0 leaves at [path], with
/// [sharedSettings] saved in it, for tests of the update to this version.
Future<void> createDatabase2_8_0(
  String path,
  Map<String, String> sharedSettings,
) async {
  await Directory(p.dirname(path)).create(recursive: true);
  final schema = await File('test/assets/database_2_8_0.sql').readAsLines();
  final db = await databaseFactory.openDatabase(
    path,
    options: OpenDatabaseOptions(
      version: 1,
      onCreate: (db, _) async {
        for (final statement in schema) {
          if (!statement.startsWith('--')) await db.execute(statement);
        }
        for (final s in sharedSettings.entries) {
          await db.insert('Setting', settingRow(s.key, s.value));
        }
      },
    ),
  );
  await db.close();
}
