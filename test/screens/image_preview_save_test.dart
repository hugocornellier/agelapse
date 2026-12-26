import 'dart:io';

import 'package:agelapse/screens/gallery_page/image_preview_navigator.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/utils/camera_roll.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/fake_phone.dart';

/// The save button of the photo preview says and shows "saved" only when the
/// phone's gallery took the photo.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Database db;
  late String docs;
  late int projectId;
  late String photo;
  late FakePhone phone;

  setUpAll(() async {
    test_config.isTestMode = true;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    docs = await DirUtils.getAppDocumentsDirPath();
    // Never anywhere near the user's real data.
    expect(p.isWithin(Directory.systemTemp.path, docs), isTrue);
    await DB.instance.createTablesIfNotExist();
    db = await DB.instance.database;
    projectId = await DB.instance.addProject('Me', 'face', 1);
    final folder = await DirUtils.getRawPhotoDirPath(projectId);
    photo = p.join(folder, '1700000000000.png');
    await File(photo).create(recursive: true);
    await File(
      photo,
    ).writeAsBytes(img.encodePng(img.Image(width: 3, height: 4)));
  });

  tearDownAll(() async {
    if (p.isWithin(Directory.systemTemp.path, docs)) {
      await db.close();
      await Directory(docs).delete(recursive: true);
    }
  });

  setUp(() async {
    messenger.setMockMethodCallHandler(paths, (call) async => docs);
    phone = FakePhone()..install();
    await DB.instance.setSettingByTitle(CameraRoll.settingKey, 'true');
  });

  tearDown(() {
    phone.remove();
    messenger.setMockMethodCallHandler(paths, null);
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> save(WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ImagePreviewNavigator(
            rawImageFiles: [photo],
            stabilizedImageFiles: const [],
            initialIndex: 0,
            initialIsRaw: true,
            projectId: projectId,
            projectOrientation: 'Portrait',
            stabCallback: () {},
            userRanOutOfSpaceCallback: () {},
            stabilizingRunningInMain: false,
            loadImages: () async {},
            recompileVideoCallback: () async {},
          ),
        ),
      ),
    );
    await settle(tester);
    await tester.tap(find.byIcon(Icons.download));
    await settle(tester);
  }

  /// The tick goes away after two seconds.
  Future<void> end(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  }

  final tick = find.byIcon(Icons.check);
  const saved = 'Saved to Photos';

  testWidgets('saved: says so, with a tick', (tester) async {
    await save(tester);
    expect(phone.copies, hasLength(1));
    expect(phone.asked, isEmpty);
    expect(find.text(saved), findsOneWidget);
    expect(tick, findsOneWidget);
    await end(tester);
  });

  testWidgets('refused: no tick, says why, leaves the setting on', (
    tester,
  ) async {
    phone
      ..androidVersion = 28
      ..answer = denied;
    await save(tester);
    expect(phone.copies, isEmpty);
    expect(phone.settingsOpened, 0);
    expect(find.text(saved), findsNothing);
    expect(tick, findsNothing);
    expect(find.byIcon(Icons.download), findsOneWidget);
    expect(find.textContaining('is not allowed to add photos'), findsOneWidget);
    final setting = await tester.runAsync(
      () => DB.instance.getSettingValueByTitle(CameraRoll.settingKey),
    );
    expect(setting, 'true');
    await end(tester);
  });

  testWidgets('not saved for another reason: no tick, says so', (tester) async {
    phone.copyWorks = false;
    await save(tester);
    expect(find.text(saved), findsNothing);
    expect(tick, findsNothing);
    expect(find.text('Could not save to Photos'), findsOneWidget);
    await end(tester);
  });
}
