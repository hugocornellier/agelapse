import 'dart:io';

import 'package:agelapse/screens/set_eye_position_page.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/model_loading/model_service.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/widgets/custom_dropdown_button.dart';
import 'package:agelapse/widgets/model_download_dialog.dart';
import 'package:agelapse/widgets/settings_sheet.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Service extends ModelService {
  int left = 25000000;

  @override
  Future<int> missingBytes(ModelPack pack) async => left;
}

/// Changes that delete every stabilized photo must not start while the
/// models to make them again are missing.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database db;
  late _Service service;
  late int projectId;
  late List<String> calls;

  setUpAll(() async {
    test_config.isTestMode = true;
    // The window buttons on Linux and Windows ask for this.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('window_manager'),
          (call) async => call.method == 'isMaximized' ? false : null,
        );
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    final docs = await DirUtils.getAppDocumentsDirPath();
    // Never anywhere near the user's real data.
    expect(p.isWithin(Directory.systemTemp.path, docs), isTrue);
    await DB.instance.createTablesIfNotExist();
    db = await DB.instance.database;
  });

  tearDownAll(() async {
    ModelService.debugInstance = null;
    final docs = await DirUtils.getAppDocumentsDirPath();
    if (p.isWithin(Directory.systemTemp.path, docs)) {
      await db.close();
      await Directory(docs).delete(recursive: true);
    }
  });

  setUp(() async {
    calls = [];
    service = _Service();
    ModelService.debugInstance = service;
    projectId = await DB.instance.addProject('Cat', 'cat', 1);
    await DB.instance.addPhoto(
      '1000',
      projectId,
      '.jpg',
      1,
      '1000.jpg',
      'portrait',
    );
    await db.update(
      'Photos',
      {'stabilizedPortrait': 1},
      where: 'projectID = ?',
      whereArgs: [projectId],
    );
  });

  Future<int> stabilized() async =>
      (await db.query(
            'Photos',
            where: 'projectID = ?',
            whereArgs: [projectId],
          )).single['stabilizedPortrait']
          as int;

  /// Lets real file and database work finish, then draws.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> show(WidgetTester tester, Widget child) async {
    tester.view.physicalSize = const Size(1400, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: child)));
    await settle(tester);
  }

  Future<void> cancelDownload(WidgetTester tester) async {
    expect(find.byType(ModelDownloadDialog), findsOneWidget);
    await tester.tap(find.byKey(const Key('model_download_cancel')));
    await settle(tester);
    expect(find.byType(ModelDownloadDialog), findsNothing);
  }

  group('a setting that restarts stabilization', () {
    Future<void> changeAspectRatio(WidgetTester tester) async {
      await show(
        tester,
        SettingsSheet(
          projectId: projectId,
          onlyShowVideoSettings: true,
          stabCallback: () async => calls.add('stab'),
          cancelStabCallback: () async => calls.add('cancel'),
          refreshSettings: () async => calls.add('refresh'),
          clearRawAndStabPhotos: () => calls.add('clear'),
          recompileVideoCallback: () async => calls.add('recompile'),
        ),
      );
      final dropdown = tester
          .widgetList<CustomDropdownButton<String>>(
            find.byType(CustomDropdownButton<String>),
          )
          .singleWhere((d) => d.value == '16:9');
      dropdown.onChanged!('4:3');
      await settle(tester);
      await tester.tap(find.text('Proceed Anyway'));
      await settle(tester);
    }

    Future<String?> saved() async {
      final rows = await db.query(
        'Setting',
        where: 'title = ? AND projectID = ?',
        whereArgs: ['aspect_ratio', '$projectId'],
      );
      return rows.isEmpty ? null : rows.single['value'] as String?;
    }

    testWidgets('changes nothing when the download is declined', (
      tester,
    ) async {
      await changeAspectRatio(tester);
      await cancelDownload(tester);
      expect(calls, isEmpty);
      expect(await tester.runAsync(stabilized), 1);
      expect(await tester.runAsync(saved), isNot('4:3'));
    });

    testWidgets('goes ahead when the models are there', (tester) async {
      service.left = 0;
      await changeAspectRatio(tester);
      expect(find.byType(ModelDownloadDialog), findsNothing);
      expect(calls, ['cancel', 'refresh', 'clear', 'stab']);
      expect(await tester.runAsync(stabilized), 0);
      expect(await tester.runAsync(saved), '4:3');
    });
  });

  testWidgets('eye position: declined, nothing saved and the page stays', (
    tester,
  ) async {
    await show(
      tester,
      SetEyePositionPage(
        projectId: projectId,
        projectName: 'Cat',
        cancelStabCallback: () async => calls.add('cancel'),
        refreshSettings: () => calls.add('refresh'),
        clearRawAndStabPhotos: () => calls.add('clear'),
        stabCallback: () => calls.add('stab'),
      ),
    );
    await tester.enterText(find.byType(TextField).first, '30');
    await settle(tester);
    await tester.tap(find.byIcon(Icons.save_rounded));
    await settle(tester);
    await tester.tap(find.text('Proceed Anyway'));
    await settle(tester);
    await cancelDownload(tester);
    expect(calls, isEmpty);
    expect(await tester.runAsync(stabilized), 1);
    expect(find.byIcon(Icons.save_rounded), findsOneWidget);
  });
}
