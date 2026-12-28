import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoSwitch;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/reminder_scheduler.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/widgets/bool_setting_switch.dart';
import 'package:agelapse/widgets/settings_sheet.dart';

/// Keeps the pending reminders like the OS does.
class _Backend implements ReminderBackend {
  final Map<int, tz.TZDateTime> pending = {};
  bool allowed = true;
  int permissionRequests = 0;

  @override
  Future<void> initialize() async {}

  @override
  Future<String?> localZoneId() async => 'America/Halifax';

  @override
  Future<bool> notificationsAllowed() async => allowed;

  @override
  Future<bool> requestNotificationsPermission() async {
    permissionRequests++;
    return allowed;
  }

  @override
  Future<bool> canScheduleExact() async => true;

  @override
  Future<bool> requestExactAlarmsPermission() async => true;

  @override
  Future<void> schedule({
    required int id,
    required String title,
    required String body,
    required String payload,
    required tz.TZDateTime at,
    required bool exact,
    required bool repeatDaily,
  }) async => pending[id] = at;

  @override
  Future<void> cancel(int id) async => pending.remove(id);

  @override
  Future<void> cancelAll() async => pending.clear();

  @override
  Future<List<int>> pendingIds() async => pending.keys.toList();
}

/// Widget tests for SettingsSheet.
/// Tests UI structure and component presence.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SettingsSheet Widget', () {
    test('SettingsSheet has required constructor parameters', () {
      // Verify the constructor signature
      expect(SettingsSheet, isNotNull);
    });

    test('SettingsSheet can be instantiated with parameters', () {
      final widget = SettingsSheet(
        projectId: 1,
        stabCallback: () async {},
        cancelStabCallback: () async {},
        refreshSettings: () async {},
        clearRawAndStabPhotos: () {},
        recompileVideoCallback: () async {},
      );

      expect(widget.projectId, 1);
      expect(widget.onlyShowVideoSettings, isFalse);
      expect(widget.onlyShowNotificationSettings, isFalse);
    });

    test('SettingsSheet accepts onlyShowVideoSettings flag', () {
      final widget = SettingsSheet(
        projectId: 2,
        onlyShowVideoSettings: true,
        stabCallback: () async {},
        cancelStabCallback: () async {},
        refreshSettings: () async {},
        clearRawAndStabPhotos: () {},
        recompileVideoCallback: () async {},
      );

      expect(widget.onlyShowVideoSettings, isTrue);
      expect(widget.onlyShowNotificationSettings, isFalse);
    });

    test('SettingsSheet accepts onlyShowNotificationSettings flag', () {
      final widget = SettingsSheet(
        projectId: 3,
        onlyShowNotificationSettings: true,
        stabCallback: () async {},
        cancelStabCallback: () async {},
        refreshSettings: () async {},
        clearRawAndStabPhotos: () {},
        recompileVideoCallback: () async {},
      );

      expect(widget.onlyShowVideoSettings, isFalse);
      expect(widget.onlyShowNotificationSettings, isTrue);
    });

    test('SettingsSheet callbacks are stored correctly', () {
      bool stabCalled = false;
      bool cancelCalled = false;
      bool refreshCalled = false;
      bool clearCalled = false;
      bool recompileCalled = false;

      final widget = SettingsSheet(
        projectId: 4,
        stabCallback: () async {
          stabCalled = true;
        },
        cancelStabCallback: () async {
          cancelCalled = true;
        },
        refreshSettings: () async {
          refreshCalled = true;
        },
        clearRawAndStabPhotos: () {
          clearCalled = true;
        },
        recompileVideoCallback: () async {
          recompileCalled = true;
        },
      );

      // Verify callbacks are accessible
      widget.stabCallback();
      widget.cancelStabCallback();
      widget.refreshSettings();
      widget.clearRawAndStabPhotos();
      widget.recompileVideoCallback();

      expect(stabCalled, isTrue);
      expect(cancelCalled, isTrue);
      expect(refreshCalled, isTrue);
      expect(clearCalled, isTrue);
      expect(recompileCalled, isTrue);
    });
  });

  group('SettingsSheet State', () {
    test('SettingsSheetState creates state class', () {
      final widget = SettingsSheet(
        projectId: 5,
        stabCallback: () async {},
        cancelStabCallback: () async {},
        refreshSettings: () async {},
        clearRawAndStabPhotos: () {},
        recompileVideoCallback: () async {},
      );

      expect(widget.createState(), isA<SettingsSheetState>());
    });
  });

  group('Reminder switches', () {
    const globalTitle = 'Daily reminders (all projects)';
    const projectTitle = 'Reminder for this project';

    late Database db;
    late _Backend backend;
    late int face;
    late int cat;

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
      final docs = await DirUtils.getAppDocumentsDirPath();
      if (p.isWithin(Directory.systemTemp.path, docs)) {
        await db.close();
        await Directory(docs).delete(recursive: true);
      }
    });

    setUp(() async {
      await db.delete('Projects');
      await db.delete('Photos');
      await db.delete('Setting');
      face = await DB.instance.addProject('Face', 'face', 1);
      cat = await DB.instance.addProject('Cat', 'cat', 2);
      await DB.instance.setSettingByTitle(
        'daily_notification_time',
        '21:15',
        '$face',
      );

      final original = ReminderScheduler.instance;
      addTearDown(() => ReminderScheduler.instance = original);
      backend = _Backend();
      ReminderScheduler.instance = ReminderScheduler.forTesting(
        backend: backend,
        store: databaseReminderStore(),
        active: true,
        // Before every reminder time, so a photo today always skips.
        clock: () {
          final now = DateTime.now();
          return DateTime(now.year, now.month, now.day, 12);
        },
      )..start();
      await ReminderScheduler.instance.reconcile();
      expect(backend.pending.keys, {face, cat});
    });

    /// Lets real database work finish, then draws.
    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> open(WidgetTester tester, int projectId) async {
      tester.view.physicalSize = const Size(1400, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsSheet(
              key: UniqueKey(),
              projectId: projectId,
              onlyShowNotificationSettings: true,
              stabCallback: () async {},
              cancelStabCallback: () async {},
              refreshSettings: () async {},
              clearRawAndStabPhotos: () {},
              recompileVideoCallback: () async {},
            ),
          ),
        ),
      );
      await settle(tester);
    }

    Finder switchOf(String title) => find.descendant(
      of: find.widgetWithText(BoolSettingSwitch, title),
      matching: find.byType(CupertinoSwitch),
    );

    CupertinoSwitch read(WidgetTester tester, String title) =>
        tester.widget<CupertinoSwitch>(switchOf(title));

    Future<void> toggle(WidgetTester tester, String title) async {
      await tester.tap(switchOf(title));
      await settle(tester);
    }

    testWidgets('both start on for a project from before the setting', (
      tester,
    ) async {
      await open(tester, face);

      expect(read(tester, globalTitle).value, isTrue);
      expect(read(tester, projectTitle).value, isTrue);
      expect(find.textContaining('Next reminder:'), findsOneWidget);
    });

    testWidgets('the project switch cancels only its own reminder', (
      tester,
    ) async {
      await open(tester, face);
      await toggle(tester, projectTitle);

      expect(backend.pending.keys, {cat});
      expect(find.text('Daily reminders are off for this project.'), findsOne);
      expect(find.textContaining('Next reminder:'), findsNothing);
      expect(
        await DB.instance.getSettingValueByTitle('enable_notifications'),
        'true',
      );

      // The other project's sheet is untouched.
      await open(tester, cat);
      expect(read(tester, projectTitle).value, isTrue);
      expect(find.textContaining('Next reminder:'), findsOneWidget);
    });

    testWidgets('an off project stays off through everything else', (
      tester,
    ) async {
      await open(tester, face);
      await toggle(tester, projectTitle);

      // Reopening the app and the sheet.
      // Not awaited in runAsync: the scheduler's queue runs in the test zone.
      unawaited(ReminderScheduler.instance.reconcile());
      await settle(tester);
      await open(tester, face);
      expect(read(tester, projectTitle).value, isFalse);
      expect(backend.pending.keys, {cat});

      // Adding and deleting today's photo.
      final timestamp = '${DateTime.now().millisecondsSinceEpoch}';
      unawaited(
        DB.instance.addPhoto(
          timestamp,
          face,
          '.jpg',
          1,
          '$timestamp.jpg',
          'portrait',
        ),
      );
      await settle(tester);
      expect(await db.query('Photos'), hasLength(1));
      expect(backend.pending.keys, {cat});
      unawaited(DB.instance.deletePhoto(int.parse(timestamp), face));
      await settle(tester);
      expect(backend.pending.keys, {cat});

      // Changing the time.
      await tester.tap(find.byIcon(Icons.access_time));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.keyboard_outlined));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '8');
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await settle(tester);
      expect(
        await DB.instance.getSettingValueByTitle(
          'daily_notification_time',
          '$face',
        ),
        '20:15',
      );
      expect(backend.pending.keys, {cat});

      // The global switch, off and on.
      await toggle(tester, globalTitle);
      expect(backend.pending, isEmpty);
      await toggle(tester, globalTitle);
      expect(backend.pending.keys, {cat});
      expect(find.text('Daily reminders are off for this project.'), findsOne);

      // Its own switch brings it back, at the time saved meanwhile.
      await toggle(tester, projectTitle);
      expect(backend.pending.keys, {face, cat});
      expect(backend.pending[face]!.hour, 20);
      expect(backend.pending[face]!.minute, 15);
      expect(find.textContaining('Next reminder:'), findsOneWidget);
    });

    testWidgets('the global switch disables the project one', (tester) async {
      await open(tester, face);
      await toggle(tester, globalTitle);

      expect(backend.pending, isEmpty);
      expect(read(tester, projectTitle).onChanged, isNull);
      expect(find.text('Daily reminders are off for all projects.'), findsOne);

      await toggle(tester, globalTitle);
      expect(read(tester, projectTitle).onChanged, isNotNull);
      expect(backend.pending.keys, {face, cat});
    });

    testWidgets('turning a project on says when the system blocks it', (
      tester,
    ) async {
      await open(tester, face);
      await toggle(tester, projectTitle);
      expect(backend.permissionRequests, 0);

      backend.allowed = false;
      await toggle(tester, projectTitle);
      expect(backend.permissionRequests, 1);
      expect(find.text('Open settings'), findsOneWidget);
      // The status line and the snack bar.
      expect(
        find.textContaining('turned off for AgeLapse in system settings'),
        findsNWidgets(2),
      );
    });
  });
}
