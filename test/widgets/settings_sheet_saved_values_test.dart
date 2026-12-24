import 'dart:async';
import 'dart:io';

import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/theme_provider.dart';
import 'package:agelapse/theme/theme.dart';
import 'package:agelapse/utils/camera_roll.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/navigator_key.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/widgets/custom_app_bar.dart';
import 'package:agelapse/widgets/setting_list_tile.dart';
import 'package:agelapse/widgets/settings_sheet.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoSwitch;
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/fake_phone.dart';

/// The settings sheet has to show what is saved: when it opens, right after a
/// tap, and after the sheet has been rebuilt for any other reason.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // The phone layout asks the system for the app's folders.
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Database db;
  late int projectId;
  late String testDocs;
  late FakePhone fakePhone;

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
  });

  tearDownAll(() async {
    final docs = await DirUtils.getAppDocumentsDirPath();
    if (p.isWithin(Directory.systemTemp.path, docs)) {
      await db.close();
      await Directory(docs).delete(recursive: true);
    }
  });

  setUp(() async {
    fakePhone = FakePhone();
    messenger.setMockMethodCallHandler(paths, (call) async => testDocs);
    await db.delete('Setting');
    projectId = await DB.instance.addProject('Cat', 'cat', 1);
  });

  tearDown(() {
    fakePhone.remove();
    messenger.setMockMethodCallHandler(paths, null);
  });

  /// Lets real file and database work finish, then draws.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> save(WidgetTester tester, String title, String value) =>
      tester.runAsync(() => DB.instance.setSettingByTitle(title, value));

  Future<void> saveForProject(WidgetTester tester, String title, String v) =>
      tester.runAsync(
        () => DB.instance.setSettingByTitle(title, v, '$projectId'),
      );

  /// What is saved now, or null when the setting has no row in that scope.
  Future<String?> saved(WidgetTester tester, String title, String scope) async {
    final rows = await tester.runAsync(
      () => db.query(
        'Setting',
        where: 'title = ? AND projectID = ?',
        whereArgs: [title, scope],
      ),
    );
    return rows!.isEmpty ? null : rows.single['value'] as String?;
  }

  /// Opens the sheet the way the app does, in an app that follows the theme.
  /// [phone] builds the phone layout, where every section is on one page.
  Future<void> openSheet(
    WidgetTester tester, {
    bool phone = false,
    String? section,
  }) async {
    if (phone) fakePhone.install();
    tester.view.physicalSize = const Size(1400, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => ThemeProvider('dark', const MaterialTheme(TextTheme())),
        child: Consumer<ThemeProvider>(
          builder: (context, theme, child) => MaterialApp(
            navigatorKey: navigatorKey,
            theme: theme.lightTheme,
            darkTheme: theme.darkTheme,
            themeMode: theme.flutterThemeMode,
            home: child,
          ),
          child: const Scaffold(),
        ),
      ),
    );
    CustomAppBarState.showSettingsModal(
      tester.element(find.byType(Scaffold)),
      projectId,
      () async {},
      () async {},
      () async {},
      () {},
      () async {},
      null,
    );
    await settle(tester);
    if (section != null) {
      await tester.tap(find.text(section).first);
      await settle(tester);
    }
  }

  Finder rowOf(String title) => find
      .ancestor(of: find.text(title), matching: find.byType(SettingListTile))
      .first;

  Finder switchOf(String title) =>
      find.descendant(of: rowOf(title), matching: find.byType(CupertinoSwitch));

  bool shown(WidgetTester tester, String title) =>
      tester.widget<CupertinoSwitch>(switchOf(title)).value;

  DropdownButton<T> dropdown<T>(WidgetTester tester, String title) =>
      tester.widget<DropdownButton<T>>(
        find.descendant(
          of: rowOf(title),
          matching: find.byType(DropdownButton<T>),
        ),
      );

  Future<void> pick<T>(WidgetTester tester, String title, T value) async {
    dropdown<T>(tester, title).onChanged!(value);
    await settle(tester);
  }

  Future<void> tapSwitch(WidgetTester tester, String title) async {
    await tester.ensureVisible(switchOf(title));
    await tester.tap(switchOf(title));
    await settle(tester);
  }

  void rebuild(WidgetTester tester) =>
      tester.element(find.byType(SettingsSheet)).markNeedsBuild();

  Future<void> closeSheet(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  }

  group('shows what was saved before', () {
    testWidgets('watermark opacity', (tester) async {
      await save(tester, 'watermark_opacity', '0.3');
      await openSheet(tester, section: 'Watermark');
      expect(dropdown<String>(tester, 'Opacity').value, '0.3');
    });

    testWidgets('notifications turned off', (tester) async {
      await save(tester, 'enable_notifications', 'false');
      await openSheet(tester, phone: true);
      expect(shown(tester, 'Daily reminders (all projects)'), isFalse);
    });

    testWidgets('save to camera roll turned on', (tester) async {
      await save(tester, 'save_to_camera_roll', 'true');
      await openSheet(tester, phone: true);
      expect(shown(tester, 'Save to camera roll'), isTrue);
    });

    for (final on in [true, false]) {
      testWidgets('mirror front camera ${on ? 'on' : 'off'}', (tester) async {
        await saveForProject(tester, 'camera_mirror', '$on');
        await openSheet(tester, section: 'Camera');
        expect(shown(tester, 'Mirror front camera'), on);
      });
    }
  });

  /// Title, key, whether one value is shared by all projects, section,
  /// whether it is only there on phones.
  const switches = [
    ('Save to camera roll', 'save_to_camera_roll', true, 'Camera', true),
    ('Mirror front camera', 'camera_mirror', false, 'Camera', false),
    ('Daily reminders (all projects)', 'enable_notifications', true, '', true),
    (
      'Reminder for this project',
      'project_notifications_enabled',
      false,
      '',
      true,
    ),
    (
      'Auto-compile video',
      'auto_compile_video',
      false,
      'Output & Video',
      false,
    ),
    ('Enable watermark', 'enable_watermark', false, 'Watermark', false),
    (
      'Show on stabilized',
      'gallery_date_labels_enabled',
      false,
      'Date Stamp',
      false,
    ),
    (
      'Show on raw',
      'gallery_raw_date_labels_enabled',
      false,
      'Date Stamp',
      false,
    ),
  ];

  for (final (title, key, shared, section, phoneOnly) in switches) {
    testWidgets('$title: a tap stays, on screen and saved', (tester) async {
      final phone = phoneOnly;
      final scope = shared ? DB.globalSettingFlag : '$projectId';
      await openSheet(tester, phone: phone, section: phone ? null : section);
      final before = shown(tester, title);

      // On screen at once, before the save is done.
      await tester.ensureVisible(switchOf(title));
      await tester.tap(switchOf(title));
      await tester.pump();
      expect(shown(tester, title), !before);
      rebuild(tester);
      await tester.pump();
      expect(shown(tester, title), !before, reason: 'while it is saved');

      await settle(tester);
      expect(shown(tester, title), !before);
      expect(await saved(tester, key, scope), '${!before}');

      rebuild(tester);
      await settle(tester);
      expect(shown(tester, title), !before, reason: 'after a rebuild');

      // And it can be taken back without leaving the sheet.
      await tapSwitch(tester, title);
      expect(shown(tester, title), before);
      expect(await saved(tester, key, scope), '$before');

      await tapSwitch(tester, title);
      await closeSheet(tester);
      await openSheet(tester, phone: phone, section: phone ? null : section);
      expect(shown(tester, title), !before, reason: 'after opening it again');
    });
  }

  group('Save to camera roll, Android 9', () {
    const title = 'Save to camera roll', key = 'save_to_camera_roll';
    final notice = find.textContaining('is now off');

    Future<String?> stored(WidgetTester tester) =>
        saved(tester, key, DB.globalSettingFlag);

    /// Opens the sheet and turns the switch on; the question stays open.
    Future<void> turnOn(WidgetTester tester) async {
      fakePhone
        ..androidVersion = 28
        ..open = Completer();
      await openSheet(tester, phone: true);
      await tapSwitch(tester, title);
      expect(fakePhone.asked, [storage]);
      expect(shown(tester, title), isTrue, reason: 'on at once');
      expect(await stored(tester), isNot('true'), reason: 'not answered yet');
    }

    Future<void> answer(WidgetTester tester, int answer) async {
      fakePhone.answer = answer;
      fakePhone.open!.complete();
      await settle(tester);
    }

    testWidgets('allowed: on', (tester) async {
      await turnOn(tester);
      await answer(tester, granted);
      expect(shown(tester, title), isTrue);
      expect(await stored(tester), 'true');
      expect(notice, findsNothing);
    });

    testWidgets('refused: off again, and one dialog', (tester) async {
      await turnOn(tester);
      // As after a tap before the sheet had read a stored "on".
      await tester.runAsync(() => DB.instance.setSettingByTitle(key, 'true'));
      await answer(tester, denied);
      expect(shown(tester, title), isFalse);
      expect(await stored(tester), 'false');
      expect(notice, findsOneWidget);
    });

    testWidgets('a photo is refused while the sheet is open: off', (
      tester,
    ) async {
      fakePhone
        ..androidVersion = 28
        ..answer = denied;
      await save(tester, key, 'true');
      await openSheet(tester, phone: true);
      expect(shown(tester, title), isTrue);
      await tester.runAsync(() async {
        unawaited(CameraRoll.copyNewPhoto('photo.jpg'));
        await pumpEventQueue();
      });
      await settle(tester);
      expect(await stored(tester), 'false');
      expect(notice, findsOneWidget);
      expect(shown(tester, title), isFalse);
    });

    testWidgets('a photo is refused, then a waiting tap is allowed: on', (
      tester,
    ) async {
      final first = Completer<void>(), second = Completer<void>();
      fakePhone
        ..androidVersion = 28
        ..answer = denied
        ..open = first;
      await save(tester, key, 'true');
      await openSheet(tester, phone: true);
      await tester.runAsync(() async {
        unawaited(CameraRoll.copyNewPhoto('photo.jpg'));
        await pumpEventQueue();
      });
      // Off and on again; that tap has to wait for the photo's question.
      await tapSwitch(tester, title);
      await tapSwitch(tester, title);
      expect(fakePhone.asked, [storage]);

      fakePhone.open = second;
      first.complete();
      await settle(tester);
      expect(fakePhone.asked, [storage, storage]);
      fakePhone.answer = granted;
      second.complete();
      await settle(tester);
      expect(await stored(tester), 'true');
      expect(shown(tester, title), isTrue);
    });

    testWidgets('an error: on, the next photo asks again', (tester) async {
      fakePhone
        ..androidVersion = 28
        ..broken = PlatformException(code: 'boom');
      await openSheet(tester, phone: true);
      await tapSwitch(tester, title);
      expect(shown(tester, title), isTrue);
      expect(await stored(tester), 'true');
      expect(notice, findsNothing);
    });

    testWidgets('on, off, on while asked, then refused: off', (tester) async {
      await turnOn(tester);
      await tapSwitch(tester, title);
      await tapSwitch(tester, title);
      expect(shown(tester, title), isTrue);
      expect(await stored(tester), 'false', reason: 'still not answered');
      await answer(tester, denied);
      expect(shown(tester, title), isFalse);
      expect(await stored(tester), 'false');
      expect(notice, findsOneWidget);
    });

    for (final (name, reply) in [('allowed', granted), ('refused', denied)]) {
      testWidgets('turned off while asked, then $name: off, no dialog', (
        tester,
      ) async {
        await turnOn(tester);
        await tapSwitch(tester, title);
        await answer(tester, reply);
        expect(shown(tester, title), isFalse);
        expect(await stored(tester), 'false');
        expect(notice, findsNothing);
      });

      testWidgets('sheet closed while asked, then $name', (tester) async {
        await turnOn(tester);
        navigatorKey.currentState!.pop();
        await settle(tester);
        expect(find.byType(SettingsSheet), findsNothing);
        await answer(tester, reply);
        final allowed = reply == granted;
        expect(await stored(tester), '$allowed');
        expect(notice, allowed ? findsNothing : findsOneWidget);
      });
    }
  });

  testWidgets('Set as default project: a tap stays, on screen and saved', (
    tester,
  ) async {
    await openSheet(tester, section: 'Projects');
    const title = 'Set as default project';
    expect(shown(tester, title), isFalse);

    await tapSwitch(tester, title);
    expect(
      await saved(tester, 'default_project', DB.globalSettingFlag),
      '$projectId',
    );
    rebuild(tester);
    await settle(tester);
    expect(shown(tester, title), isTrue, reason: 'after a rebuild');

    await tapSwitch(tester, title);
    expect(shown(tester, title), isFalse);
    expect(
      await saved(tester, 'default_project', DB.globalSettingFlag),
      'none',
    );
  });

  // These two ask first.
  for (final (title, key, section) in const [
    ('Add date stamp to exports', 'export_date_stamp_enabled', 'Date Stamp'),
    ('RAW photo support', 'lossless_storage', 'Advanced'),
  ]) {
    testWidgets('$title: Cancel puts the switch back, going on keeps it', (
      tester,
    ) async {
      // A cat project would first ask to download the cat models.
      projectId = (await tester.runAsync(
        () => DB.instance.addProject('Me', 'face', 1),
      ))!;
      // RAW support is on by default on computers.
      await saveForProject(tester, key, 'false');
      await openSheet(tester, section: section);
      expect(shown(tester, title), isFalse);

      await tapSwitch(tester, title);
      await tester.tap(find.text('Cancel'));
      await settle(tester);
      expect(shown(tester, title), isFalse);
      expect(await saved(tester, key, '$projectId'), 'false');

      await tapSwitch(tester, title);
      await tester.tap(find.text('Proceed Anyway'));
      await settle(tester);
      expect(shown(tester, title), isTrue);
      expect(await saved(tester, key, '$projectId'), 'true');
      rebuild(tester);
      await settle(tester);
      expect(shown(tester, title), isTrue, reason: 'after a rebuild');
    });
  }

  testWidgets('framerate: still the new one after leaving the section', (
    tester,
  ) async {
    const title = 'Framerate (FPS)';
    // 14, the default, is not in the list: that shows a text field.
    await saveForProject(tester, 'framerate', '24');
    await openSheet(tester, section: 'Output & Video');
    await pick(tester, title, 30);
    expect(dropdown<int>(tester, title).value, 30);
    expect(await saved(tester, 'framerate', '$projectId'), '30');

    await tester.tap(find.text('Projects').first);
    await settle(tester);
    await tester.tap(find.text('Output & Video').first);
    await settle(tester);
    expect(dropdown<int>(tester, title).value, 30);
  });

  testWidgets('theme: the list shows the theme that was picked', (
    tester,
  ) async {
    await openSheet(tester, section: 'Appearance');
    expect(dropdown<String>(tester, 'Theme').value, 'dark');
    await pick(tester, 'Theme', 'light');
    expect(dropdown<String>(tester, 'Theme').value, 'light');
    expect(await saved(tester, 'theme', DB.globalSettingFlag), 'light');
  });
}
