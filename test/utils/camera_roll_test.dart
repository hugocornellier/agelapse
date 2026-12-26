import 'dart:async';
import 'dart:io';

import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/utils/camera_roll.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/navigator_key.dart';
import 'package:agelapse/utils/settings_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/fake_phone.dart';

/// Copies to the camera roll need a permission on Android 9 and on iPhones.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final android = TargetPlatformVariant.only(TargetPlatform.android);
  final iPhone = TargetPlatformVariant.only(TargetPlatform.iOS);
  final answerLimit = CameraRoll.answerLimit;

  late Database db;
  late FakePhone phone;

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

  setUp(() async {
    phone = FakePhone()..install();
    await DB.instance.setSettingByTitle(CameraRoll.settingKey, 'true');
  });

  tearDown(() {
    phone.remove();
    CameraRoll.answerLimit = answerLimit;
  });

  /// Lets real database work finish, then draws.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openApp(WidgetTester tester) => tester.pumpWidget(
    MaterialApp(navigatorKey: navigatorKey, home: const Scaffold()),
  );

  Future<bool> isOn(WidgetTester tester) async =>
      (await tester.runAsync(SettingsUtil.loadSaveToCameraRoll))!;

  final dialog = find.textContaining('is now off');

  group('what is asked, and where the photo goes', () {
    Future<CameraRollResult> save(WidgetTester tester) async =>
        (await tester.runAsync(() => CameraRoll.save('/x/1.jpg')))!;

    testWidgets('Android 9 asks for storage', (tester) async {
      phone.androidVersion = 28;
      expect(await save(tester), CameraRollResult.saved);
      expect(phone.asked, [storage]);
      expect(phone.albums, ['AgeLapse Exports']);
      expect(phone.copies.single['fileName'], '1.jpg');
      expect(phone.copies.single['skipIfExists'], isFalse);
    }, variant: android);

    testWidgets('Android 9, refused: nothing is copied', (tester) async {
      phone
        ..androidVersion = 28
        ..answer = denied;
      expect(await save(tester), CameraRollResult.refused);
      expect(phone.copies, isEmpty);
    }, variant: android);

    for (final version in [29, 34]) {
      testWidgets('Android API $version asks nothing', (tester) async {
        phone.androidVersion = version;
        expect(await save(tester), CameraRollResult.saved);
        expect(phone.asked, isEmpty);
        expect(phone.albums, ['AgeLapse Exports']);
      }, variant: android);
    }

    testWidgets('unknown Android version: asks nothing, tries the copy', (
      tester,
    ) async {
      phone.androidVersion = null;
      expect(await save(tester), CameraRollResult.saved);
      expect(phone.asked, isEmpty);
    }, variant: android);

    testWidgets('iPhone asks to add photos only, and uses no album', (
      tester,
    ) async {
      expect(await save(tester), CameraRollResult.saved);
      expect(phone.asked, [photosAddOnly]);
      expect(phone.albums, [null]);
    }, variant: iPhone);

    testWidgets('iPhone with full access: the album, nothing asked', (
      tester,
    ) async {
      phone.status[photos] = granted;
      expect(await save(tester), CameraRollResult.saved);
      expect(phone.asked, isEmpty);
      expect(phone.albums, ['AgeLapse Exports']);
    }, variant: iPhone);

    testWidgets('iPhone answers "limited" to adding: not a refusal', (
      tester,
    ) async {
      phone.answer = limited;
      expect(await save(tester), CameraRollResult.saved);
      expect(phone.asked, [photosAddOnly]);
      expect(phone.albums, [null]);
    }, variant: iPhone);

    testWidgets('iPhone with selected photos only: no album', (tester) async {
      phone.status[photos] = limited;
      expect(await save(tester), CameraRollResult.saved);
      expect(phone.albums, [null]);
    }, variant: iPhone);

    for (final (name, state) in [
      ('refused', never),
      ('not allowed by a parental control', restricted),
    ]) {
      testWidgets('iPhone, $name: nothing is copied', (tester) async {
        phone.answer = state;
        expect(await save(tester), CameraRollResult.refused);
        expect(phone.copies, isEmpty);
      }, variant: iPhone);
    }

    testWidgets('iPhone app without the permission code: tries the copy', (
      tester,
    ) async {
      phone.withoutPhotoCode = true;
      expect(await save(tester), CameraRollResult.saved);
      expect(phone.albums, [null]);
    }, variant: iPhone);

    testWidgets('allowed, but the copy fails: says failed', (tester) async {
      phone.copyWorks = false;
      expect(await save(tester), CameraRollResult.failed);
    }, variant: iPhone);
  });

  for (final (name, variant) in [('Android 9', android), ('iPhone', iPhone)]) {
    group('$name, a new photo', () {
      setUp(() => phone.androidVersion = 28);
      final refusal = name == 'iPhone' ? never : denied;

      testWidgets('allowed: copied, stays on, no dialog', (tester) async {
        await openApp(tester);
        unawaited(CameraRoll.copyNewPhoto('/x/1.jpg'));
        await settle(tester);
        expect(phone.copies, hasLength(1));
        expect(await isOn(tester), isTrue);
        expect(find.byType(Dialog), findsNothing);
      }, variant: variant);

      testWidgets('two at once, allowed: asked one at a time, both copied', (
        tester,
      ) async {
        await openApp(tester);
        phone.open = Completer();
        unawaited(CameraRoll.copyNewPhoto('/x/1.jpg'));
        unawaited(CameraRoll.copyNewPhoto('/x/2.jpg'));
        await settle(tester);
        expect(phone.asked, hasLength(1));
        phone.open!.complete();
        await settle(tester);
        expect(
          [for (final c in phone.copies) c['filePath']],
          ['/x/1.jpg', '/x/2.jpg'],
        );
        expect(await isOn(tester), isTrue);
      }, variant: variant);

      testWidgets('two at once, refused: one question, one dialog, off', (
        tester,
      ) async {
        await openApp(tester);
        phone
          ..open = Completer()
          ..answer = refusal;
        unawaited(CameraRoll.copyNewPhoto('/x/1.jpg'));
        unawaited(CameraRoll.copyNewPhoto('/x/2.jpg'));
        await settle(tester);
        expect(dialog, findsNothing);
        phone.open!.complete();
        await settle(tester);
        expect(phone.asked, hasLength(1));
        expect(phone.copies, isEmpty);
        expect(dialog, findsOneWidget);
        // Already saved while the dialog is still open.
        expect(await isOn(tester), isFalse);

        final what = name == 'iPhone' ? 'photo' : 'storage';
        expect(find.textContaining('allow $what access'), findsOneWidget);
        expect(phone.settingsOpened, 0);
        await tester.tap(find.text('Open settings'));
        await settle(tester);
        expect(phone.settingsOpened, 1);
        expect(find.byType(Dialog), findsNothing);

        // The next photo: no question, no dialog.
        unawaited(CameraRoll.copyNewPhoto('/x/3.jpg'));
        await settle(tester);
        expect(phone.asked, hasLength(1));
        expect(find.byType(Dialog), findsNothing);
      }, variant: variant);

      testWidgets('an error is not a refusal: stays on, no dialog', (
        tester,
      ) async {
        await openApp(tester);
        phone.broken = PlatformException(
          code: 'ERROR_ALREADY_REQUESTING_PERMISSIONS',
        );
        unawaited(CameraRoll.copyNewPhoto('/x/1.jpg'));
        await settle(tester);
        expect(await isOn(tester), isTrue);
        expect(find.byType(Dialog), findsNothing);
        expect(phone.copies, hasLength(1));
      }, variant: variant);

      testWidgets('no answer ever: the next photo asks again', (tester) async {
        await openApp(tester);
        CameraRoll.answerLimit = const Duration(milliseconds: 300);
        // The real plugin forgets the request when the app comes back.
        final first = phone;
        first.open = Completer();
        unawaited(CameraRoll.copyNewPhoto('/x/1.jpg'));
        await settle(tester);
        expect(first.asked, hasLength(1));
        expect(await isOn(tester), isTrue);

        phone = FakePhone()
          ..androidVersion = 28
          ..install();
        unawaited(CameraRoll.copyNewPhoto('/x/2.jpg'));
        await settle(tester);
        expect(phone.asked, hasLength(1));
        expect(phone.copies.single['filePath'], '/x/2.jpg');
      }, variant: variant);

      testWidgets('refused with no screen to say it on: stays on', (
        tester,
      ) async {
        phone.answer = refusal;
        unawaited(CameraRoll.copyNewPhoto('/x/1.jpg'));
        await settle(tester);
        expect(phone.asked, hasLength(1));
        expect(await isOn(tester), isTrue);
      }, variant: variant);

      testWidgets('refused: the dialog waits for the page after the photo', (
        tester,
      ) async {
        await openApp(tester);
        phone.answer = refusal;
        final page = Completer<void>();
        unawaited(
          CameraRoll.copyNewPhoto('/x/1.jpg', dialogAfter: page.future),
        );
        await settle(tester);
        expect(await isOn(tester), isFalse);
        expect(dialog, findsNothing);
        page.complete();
        await settle(tester);
        expect(dialog, findsOneWidget);
      }, variant: variant);
    });
  }

  testWidgets('off: nothing is asked, nothing is copied', (tester) async {
    await openApp(tester);
    phone.androidVersion = 28;
    await tester.runAsync(
      () => DB.instance.setSettingByTitle(CameraRoll.settingKey, 'false'),
    );
    unawaited(CameraRoll.copyNewPhoto('/x/1.jpg'));
    await settle(tester);
    expect(phone.asked, isEmpty);
    expect(phone.copies, isEmpty);
  }, variant: android);

  testWidgets('what the save button says', (tester) async {
    await openApp(tester);
    const texts = {
      CameraRollResult.saved: 'Saved to Photos',
      CameraRollResult.refused:
          'AgeLapse is not allowed to add photos to your camera roll.',
      CameraRollResult.failed: 'Could not save to Photos',
    };
    for (final MapEntry(key: result, value: text) in texts.entries) {
      final context = tester.element(find.byType(Scaffold));
      ScaffoldMessenger.of(context).clearSnackBars();
      CameraRoll.showResult(context, result);
      await tester.pumpAndSettle();
      expect(find.text(text), findsOneWidget);
      expect(
        find.text('Open settings'),
        result == CameraRollResult.refused ? findsOneWidget : findsNothing,
      );
      if (result == CameraRollResult.refused) {
        await tester.tap(find.text('Open settings'));
        await tester.pumpAndSettle();
        expect(phone.settingsOpened, 1);
      }
      ScaffoldMessenger.of(context).clearSnackBars();
      await tester.pumpAndSettle();
    }
  }, variant: iPhone);
}
