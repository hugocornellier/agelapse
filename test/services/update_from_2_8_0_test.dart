import 'dart:io';

import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/settings_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/database_2_8_0.dart';

/// 2.5.0 to 2.8.0 saved the settings all projects share but never read them
/// back. What the update makes of each value they can have left behind.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database db;

  setUpAll(() async {
    test_config.isTestMode = true;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    final docs = await DirUtils.getAppDocumentsDirPath();
    // Never anywhere near the user's real data.
    expect(p.isWithin(Directory.systemTemp.path, docs), isTrue);
    await createDatabase2_8_0(p.join(docs, 'Settings_test.db'), {
      'save_to_camera_roll': 'true',
      'enable_notifications': 'false',
      'watermark_opacity': '0.3',
    });
    await DB.instance.createTablesIfNotExist();
    db = await DB.instance.database;
  });

  tearDownAll(() async {
    final docs = await DirUtils.getAppDocumentsDirPath();
    if (p.isWithin(Directory.systemTemp.path, docs)) {
      await db.close();
      await Directory(docs).delete(recursive: true);
    }
  });

  // First: it needs the rows as the update left them.
  test('what was saved in 2.8.0 is back after the update', () async {
    expect(await SettingsUtil.loadSaveToCameraRoll(), isTrue);
    expect(await SettingsUtil.loadNotificationSetting(), isFalse);
    expect(await SettingsUtil.loadWatermarkOpacity(), '0.3');
  });

  final cases = <(String, Future<Object> Function(), Map<String?, Object>)>[
    (
      'save_to_camera_roll',
      SettingsUtil.loadSaveToCameraRoll,
      {null: false, 'true': true, 'false': false},
    ),
    (
      'enable_notifications',
      SettingsUtil.loadNotificationSetting,
      {null: true, 'true': true, 'false': false},
    ),
    (
      'watermark_opacity',
      SettingsUtil.loadWatermarkOpacity,
      {null: '0.7', '0.7': '0.7', '0.3': '0.3'},
    ),
  ];
  for (final (title, load, expected) in cases) {
    for (final MapEntry(key: value, value: result) in expected.entries) {
      test('$title ${value ?? 'never set'} in 2.8.0 gives $result', () async {
        await db.delete('Setting');
        if (value != null) await db.insert('Setting', settingRow(title, value));
        expect(await load(), result);
      });
    }
  }
}
