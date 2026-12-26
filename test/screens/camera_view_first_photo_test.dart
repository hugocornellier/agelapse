import 'dart:async';
import 'dart:io';

import 'package:agelapse/screens/camera_page/camera_view.dart';
import 'package:agelapse/screens/took_first_photo_page.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/utils/camera_roll.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/navigator_key.dart';
import 'package:agelapse/utils/settings_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/widgets/onboarding_action_button.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/fake_phone.dart';

/// Taking a photo with the shutter button when the phone refuses the copy to
/// the camera roll. The first photo of a project opens a page of its own; the
/// dialog about the refusal comes after that page, not on top of it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const thumbnail = MethodChannel('fast_thumbnail');
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  const camera = MethodChannel('plugins.flutter.io/camera');
  const sensors = MethodChannel('dev.fluttercommunity.plus/sensors/method');
  const accelerometer = EventChannel(
    'dev.fluttercommunity.plus/sensors/accelerometer',
  );
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  final dialog = find.textContaining('is now off');
  final firstPhotoPage = find.byType(TookFirstPhotoPage);

  late Database db;
  late Directory shots;
  late String testDocs;
  late FakePhone phone;
  late int projectId;
  var shotCount = 0;

  setUpAll(() async {
    test_config.isTestMode = true;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    final docs = await DirUtils.getAppDocumentsDirPath();
    // Never anywhere near the user's real data.
    expect(p.isWithin(Directory.systemTemp.path, docs), isTrue);
    testDocs = docs;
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
    messenger.setMockMethodCallHandler(paths, (call) async => testDocs);
    // A camera that is ready at once and takes a new picture on each call.
    messenger.setMockMethodCallHandler(camera, (call) async {
      switch (call.method) {
        case 'availableCameras':
          return [
            {'name': 'front', 'lensFacing': 'front', 'sensorOrientation': 0},
          ];
        case 'create':
          return {'cameraId': 1};
        case 'initialize':
          await messenger.handlePlatformMessage(
            'flutter.io/cameraPlugin/camera1',
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('initialized', {
                'previewWidth': 400.0,
                'previewHeight': 300.0,
                'exposureMode': 'auto',
                'exposurePointSupported': false,
                'focusMode': 'auto',
                'focusPointSupported': false,
              }),
            ),
            (_) {},
          );
        case 'getMinZoomLevel' || 'getMaxZoomLevel':
          return 1.0;
        case 'takePicture':
          final shot = File(p.join(shots.path, 'shot_${shotCount++}.jpg'));
          shot.writeAsBytesSync([1, 2, 3, shotCount]);
          return shot.path;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(sensors, (call) async => null);
    messenger.setMockStreamHandler(
      accelerometer,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    messenger.setMockMethodCallHandler(thumbnail, (call) async {
      final out = (call.arguments as Map)['outputPath'] as String;
      await File(out).writeAsBytes([0]);
      return {'originalWidth': 3, 'originalHeight': 4};
    });
    phone = FakePhone()
      ..androidVersion = 28
      ..install();

    await db.delete('Setting');
    projectId = await DB.instance.addProject('Me', 'face', 1);
    await DB.instance.setSettingByTitle(CameraRoll.settingKey, 'true');
    // Mirroring needs OpenCV, which is not what this is about.
    await DB.instance.setSettingByTitle('camera_mirror', 'false', '$projectId');
  });

  tearDown(() {
    phone.remove();
    for (final channel in [paths, camera, sensors, thumbnail]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
    messenger.setMockStreamHandler(accelerometer, null);
  });

  /// Lets real file and database work go on, and draws, until [done].
  Future<void> waitUntil(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue, reason: 'still waiting');
  }

  /// Time for something that must not happen.
  Future<void> settle(WidgetTester tester) async {
    var rounds = 0;
    await waitUntil(tester, () => rounds++ >= 50);
  }

  final shutter = find.byIcon(Icons.circle);

  Future<void> openCamera(WidgetTester tester) async {
    tester.view.physicalSize = const Size(430, 930);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigatorKey,
        home: CameraView(
          projectId: projectId,
          projectName: 'Me',
          openGallery: () {},
          refreshSettings: () async {},
          goToPage: (_) {},
        ),
      ),
    );
    await waitUntil(tester, () => shutter.evaluate().isNotEmpty);
  }

  /// Takes a photo and waits for [result] to be on the screen.
  Future<void> takePhoto(WidgetTester tester, Finder result) async {
    await tester.tap(shutter);
    await waitUntil(tester, () => result.evaluate().isNotEmpty);
    await settle(tester);
  }

  /// The camera has to be let go before the next test opens it.
  Future<void> closeCamera(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  }

  Future<List<Map<String, Object?>>> photos(WidgetTester tester) async =>
      (await tester.runAsync(
        () =>
            db.query('Photos', where: 'projectID = ?', whereArgs: [projectId]),
      ))!;

  Future<bool> isOn(WidgetTester tester) async =>
      (await tester.runAsync(SettingsUtil.loadSaveToCameraRoll))!;

  final android = TargetPlatformVariant.only(TargetPlatform.android);

  testWidgets('first photo, refused: the dialog waits for the page', (
    tester,
  ) async {
    phone
      ..answer = denied
      ..open = Completer();
    await openCamera(tester);
    await takePhoto(tester, firstPhotoPage);

    // The page is there before the user answers.
    expect(await photos(tester), hasLength(1));
    expect(phone.asked, [storage]);
    phone.open!.complete();
    await settle(tester);
    expect(await isOn(tester), isFalse);
    expect(firstPhotoPage, findsOneWidget);
    expect(dialog, findsNothing, reason: 'not on top of the page');

    await tester.tap(find.byType(OnboardingActionButton));
    await settle(tester);
    expect(firstPhotoPage, findsNothing);
    expect(dialog, findsOneWidget);
    await closeCamera(tester);
  }, variant: android);

  testWidgets('later photo, refused: the dialog comes at once', (tester) async {
    await tester.runAsync(() async {
      final id = '$projectId';
      await SettingsUtil.setHasTakenFirstPhotoToTrue(id);
      await SettingsUtil.setHasSeenGuideModeTutToTrue(id);
    });
    phone.answer = denied;
    await openCamera(tester);
    await takePhoto(tester, dialog);

    expect(await photos(tester), hasLength(1));
    expect(await isOn(tester), isFalse);
    expect(firstPhotoPage, findsNothing);
    expect(dialog, findsOneWidget);
    await closeCamera(tester);
  }, variant: android);

  testWidgets('first photo, allowed: copied, no dialog', (tester) async {
    await openCamera(tester);
    await takePhoto(tester, firstPhotoPage);

    expect(phone.copies, hasLength(1));
    expect(firstPhotoPage, findsOneWidget);
    await tester.tap(find.byType(OnboardingActionButton));
    await settle(tester);
    expect(dialog, findsNothing);
    expect(await isOn(tester), isTrue);
    await closeCamera(tester);
  }, variant: android);
}
