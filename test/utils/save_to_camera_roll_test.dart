import 'dart:async';
import 'dart:io';

import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/shared_photo_storage.dart';
import 'package:agelapse/utils/camera_utils.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/navigator_key.dart';
import 'package:agelapse/utils/platform_utils.dart';
import 'package:agelapse/utils/settings_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:camera/camera.dart' show XFile;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, Scaffold;
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/database_2_8_0.dart';
import '../helpers/fake_phone.dart';

/// A photo taken with the camera is copied to the phone's gallery when, and
/// only when, "Save to camera roll" is on. The database is one AgeLapse 2.8.0
/// made, so this is also what happens on the day of the update.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const thumbnail = MethodChannel('fast_thumbnail');
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Database db;
  late Directory shots;
  late String testDocs;
  late FakePhone phone;

  /// The files the gallery was asked to copy.
  List<String> copied() => [
    for (final copy in phone.copies) copy['filePath'] as String,
  ];

  setUpAll(() async {
    test_config.isTestMode = true;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    final docs = await DirUtils.getAppDocumentsDirPath();
    // Never anywhere near the user's real data.
    expect(p.isWithin(Directory.systemTemp.path, docs), isTrue);
    testDocs = docs;
    await createDatabase2_8_0(p.join(docs, 'Settings_test.db'), {
      'save_to_camera_roll': 'true',
    });
    await DB.instance.createTablesIfNotExist();
    db = await DB.instance.database;
    shots = await Directory.systemTemp.createTemp('agelapse_shots');
  });

  tearDownAll(() async {
    await shots.delete(recursive: true);
    final docs = await DirUtils.getAppDocumentsDirPath();
    if (p.isWithin(Directory.systemTemp.path, docs)) {
      await db.close();
      await Directory(docs).delete(recursive: true);
    }
  });

  setUp(() async {
    // As on a phone, in the same test folder.
    messenger.setMockMethodCallHandler(paths, (call) async => testDocs);
    phone = FakePhone()..install();
    expect(await DirUtils.getAppDocumentsDirPath(), testDocs);
    messenger.setMockMethodCallHandler(thumbnail, (call) async {
      final out = (call.arguments as Map)['outputPath'] as String;
      await File(out).writeAsBytes([0]);
      return {'originalWidth': 3, 'originalHeight': 4};
    });
  });

  tearDown(() {
    phone.remove();
    messenger.setMockMethodCallHandler(paths, null);
    messenger.setMockMethodCallHandler(thumbnail, null);
  });

  Future<int> capture({String? folder, Future<void>? dialogAfter}) async {
    final projectId = await DB.instance.addProject('Me', 'face', 1);
    if (folder != null) {
      final id = projectId.toString();
      await DB.instance.setSettingByTitle('photo_storage_mode', 'shared', id);
      await DB.instance.setSettingByTitle('photo_storage_folder', folder, id);
    }
    final shot = File(p.join(shots.path, 'shot_$projectId.jpg'));
    await shot.writeAsBytes([1, 2, 3, projectId]);
    expect(
      await CameraUtils.savePhoto(
        XFile(shot.path),
        projectId,
        false,
        null,
        cameraRollDialogAfter: dialogAfter,
      ),
      isTrue,
    );
    // The copy is not waited for by savePhoto.
    await pumpEventQueue();
    return projectId;
  }

  Future<void> stored(String? value) async {
    await db.delete('Setting');
    if (value != null) {
      await db.insert('Setting', settingRow('save_to_camera_roll', value));
    }
  }

  // First: it needs the row as the update from 2.8.0 left it.
  test('turned on in 2.8.0: new photos are copied after the update', () async {
    await capture();
    expect(copied(), hasLength(1));
  });

  test('on: the photo is copied to the gallery once', () async {
    await stored('true');
    final projectId = await capture();
    final raw = await DirUtils.getRawPhotoDirPath(projectId);
    expect(copied(), hasLength(1));
    expect(p.dirname(copied().single), raw);
  });

  test('on, Android 9: taking photos does not wait for the answer', () async {
    await stored('true');
    phone
      ..androidVersion = 28
      ..open = Completer();
    // Both return while the question is still open.
    await capture();
    await capture();
    expect(phone.asked, [storage]);
    expect(copied(), isEmpty);

    phone.open!.complete();
    await pumpEventQueue();
    expect(copied(), hasLength(2), reason: 'both photos, also the first');
    expect(phone.asked, [storage, storage]);
  });

  testWidgets('on, Android 9, refused: off, and said after the page', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigatorKey, home: const Scaffold()),
    );
    phone
      ..androidVersion = 28
      ..answer = denied;
    final page = Completer<void>();
    final on = await tester.runAsync(() async {
      await stored('true');
      // The limit: a capture that waits for the page would hang here.
      await capture(
        dialogAfter: page.future,
      ).timeout(const Duration(seconds: 20));
      return SettingsUtil.loadSaveToCameraRoll();
    });
    await tester.pumpAndSettle();
    expect(on, isFalse);
    expect(copied(), isEmpty);
    expect(find.textContaining('is now off'), findsNothing);

    await tester.runAsync(() async {
      page.complete();
      await pumpEventQueue();
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('is now off'), findsOneWidget);
  });

  test('on, on a computer: there is no gallery to copy to', () async {
    debugIsMobileOverride = null;
    await stored('true');
    await capture();
    expect(copied(), isEmpty);
  });

  test('off: nothing is copied', () async {
    await stored('false');
    await capture();
    expect(copied(), isEmpty);
  });

  test('never touched: nothing is copied', () async {
    await stored(null);
    await capture();
    expect(copied(), isEmpty);
  });

  test('on, photos kept in Pictures: no second copy', () async {
    await stored('true');
    const channel = MethodChannel('com.hugocornellier.agelapse/shared_photos');
    final pictures = p.join(shots.path, 'Pictures');
    final storage = SharedPhotoStorage.instance;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = (call.arguments as Map?) ?? const {};
      if (call.method == 'readAccess') return 'full';
      if (call.method == 'listFolder') return <Object?>[];
      if (call.method != 'copyIn') return null;
      final to = p.join(pictures, 'AgeLapse', args['folder'], args['name']);
      await File(to).create(recursive: true);
      await File(args['src'] as String).copy(to);
      return {'path': to};
    });
    storage.debugConfigure(
      sdkInt: 34,
      picturesRoot: pictures,
      installId: 'test',
      stateDir: p.join(shots.path, 'state'),
    );
    addTearDown(() async {
      await storage.debugFlushWrites();
      storage.debugReset();
      storage.debugConfigure(sdkInt: 0, picturesRoot: '', installId: '');
      messenger.setMockMethodCallHandler(channel, null);
    });

    await capture(folder: 'Me');
    expect(Directory(p.join(pictures, 'AgeLapse', 'Me')).listSync(), [
      isA<File>(),
    ]);
    expect(copied(), isEmpty);
  });
}
