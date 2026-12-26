import 'dart:io';

import 'package:agelapse/main.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/navigator_key.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Unit tests for main.dart.
/// Tests the AgeLapse widget class.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AgeLapse', () {
    late Database db;

    setUpAll(() async {
      test_config.isTestMode = true;
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfiNoIsolate;
      final docs = await DirUtils.getAppDocumentsDirPath();
      // Never anywhere near the user's real data.
      expect(p.isWithin(Directory.systemTemp.path, docs), isTrue);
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

    test('class can be referenced', () {
      expect(AgeLapse, isNotNull);
    });

    // Without it a refused camera roll permission is never explained.
    testWidgets('dialogs can be shown from anywhere in the app', (
      tester,
    ) async {
      const home = Scaffold(key: Key('home'));
      await tester.pumpWidget(const AgeLapse(homePage: home));
      for (var i = 0; i < 300 && !tester.any(find.byWidget(home)); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(find.byWidget(home), findsOneWidget);
      expect(navigatorKey.currentContext, isNotNull);
    });
  });
}
