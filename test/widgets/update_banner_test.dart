import 'dart:async';
import 'dart:io';

import 'package:agelapse/services/updater/install_kind.dart';
import 'package:agelapse/services/updater/update_check.dart';
import 'package:agelapse/services/updater/update_controller.dart';
import 'package:agelapse/services/updater/update_download.dart';
import 'package:agelapse/services/updater/update_version.dart';
import 'package:agelapse/widgets/check_for_updates_setting.dart';
import 'package:agelapse/widgets/update_banner.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoSwitch;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _MemStore implements UpdateSettingsStore {
  final values = <String, String>{};

  @override
  Future<String> read(String key) async => values[key] ?? '';

  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

ReleaseInfo _release(String version) {
  final v = AppVersion.tryParse(version)!;
  return ReleaseInfo(
    version: v,
    pageUrl: kReleasesPageUrl,
    assets: [
      ReleaseAsset(
        name: 'agelapse-windows-$v-x64.exe',
        url:
            'https://github.com/hugocornellier/agelapse/releases/download/x/agelapse-windows-$v-x64.exe',
        size: 100,
        sha256: 'f' * 64,
      ),
    ],
  );
}

class _Fixture {
  _Fixture({this.kind = InstallKind.windowsInstaller});

  final InstallKind kind;
  final store = _MemStore();
  final fetch = Completer<ReleaseInfo?>();
  final opened = <Uri>[];
  Completer<File>? download;
  bool busy = false;
  Object? installError;
  int quits = 0;

  late final UpdateController controller = UpdateController(
    isDesktop: () => true,
    detectKind: () async => kind,
    currentVersion: () async => '2.8.0',
    store: store,
    endpoint: UpdateEndpoint.fromOverride(''),
    fetch: (_) => fetch.future,
    isAppBusy: () => busy,
    otherCopyRunning: () async => false,
    openUrl: (u) async {
      opened.add(u);
      return true;
    },
    download: (asset, dir, onProgress, cancel) {
      download = Completer<File>();
      onProgress(25, 100);
      cancel.onCancel(() {
        if (!download!.isCompleted) {
          download!.completeError(const UpdateCancelled());
        }
      });
      return download!.future;
    },
    install: (kind, file, asset, dir) async {
      if (installError != null) throw installError!;
    },
    quit: () async => quits++,
    freeBytes: (_) async => null,
    workDir: () async => Directory(
      '${Directory.systemTemp.path}/agelapse-banner-test-${identityHashCode(this)}',
    ),
    log: (_) {},
  );
}

Widget _app(UpdateController c, {Widget? body}) => MaterialApp(
  home: Scaffold(
    body: UpdateBannerLayout(
      enabled: true,
      controller: c,
      child: body ?? const Center(child: Text('home')),
    ),
  ),
);

Finder _text(String s) => find.textContaining(s);

/// The update path touches the real file system (its work folder), which
/// only progresses outside the widget test's fake clock. Lets real time pass
/// until [done] holds (or fails after about 20 seconds).
Future<void> _until(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 400 && !done(); i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
  }
  expect(done(), isTrue, reason: 'timed out waiting for the update flow');
  await tester.pump();
}

void main() {
  tearDown(() {
    for (final e in Directory.systemTemp.listSync()) {
      if (e.path.contains('agelapse-banner-test-')) {
        try {
          e.deleteSync(recursive: true);
        } catch (_) {}
      }
    }
  });

  testWidgets('the first frame never waits for the check', (tester) async {
    final f = _Fixture();
    // As main.dart does: started, never awaited. The check never answers.
    final started = f.controller.start();
    var finished = false;
    unawaited(started.then((_) => finished = true));
    await tester.pumpWidget(_app(f.controller));
    expect(find.text('home'), findsOneWidget);
    expect(find.byKey(const ValueKey('update-banner')), findsNothing);
    await tester.pump(const Duration(seconds: 30));
    expect(find.text('home'), findsOneWidget);
    expect(finished, isFalse, reason: 'the check is still pending');
    // The answer arrives later and only then does the banner appear.
    f.fetch.complete(_release('2.9.0'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('update-banner')), findsOneWidget);
    expect(_text('AgeLapse 2.9.0 is available'), findsOneWidget);
  });

  testWidgets('no answer (offline) never shows anything', (tester) async {
    final f = _Fixture();
    unawaited(f.controller.start());
    await tester.pumpWidget(_app(f.controller));
    f.fetch.complete(null);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('update-banner')), findsNothing);
  });

  testWidgets('disabled layout is the child alone', (tester) async {
    final f = _Fixture();
    await tester.pumpWidget(
      MaterialApp(
        home: UpdateBannerLayout(
          enabled: false,
          controller: f.controller,
          child: const Text('home'),
        ),
      ),
    );
    expect(find.byType(UpdateBanner), findsNothing);
  });

  testWidgets('Update and relaunch: progress, cancel, back to the offer', (
    tester,
  ) async {
    final f = _Fixture();
    unawaited(f.controller.start());
    f.fetch.complete(_release('2.9.0'));
    await tester.pumpWidget(_app(f.controller));
    await tester.pumpAndSettle();
    expect(find.text('Update and relaunch'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('update-primary')));
    await _until(tester, () => f.download != null);
    expect(_text('Downloading AgeLapse 2.9.0... 25%'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.byKey(const ValueKey('update-dismiss')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('update-cancel')));
    await _until(tester, () => f.controller.phase == UpdatePhase.idle);
    await tester.pumpAndSettle();
    expect(find.text('Update and relaunch'), findsOneWidget);
  });

  testWidgets('installing shows that the app will reopen', (tester) async {
    final f = _Fixture();
    unawaited(f.controller.start());
    f.fetch.complete(_release('2.9.0'));
    await tester.pumpWidget(_app(f.controller));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('update-primary')));
    await _until(tester, () => f.download != null);
    // A file that is never really used: install is a fake.
    f.download!.complete(File('unused'));
    await _until(tester, () => f.quits == 1);
    expect(f.quits, 1);
    expect(_text('It will reopen by itself'), findsOneWidget);
  });

  testWidgets('busy: a plain refusal that can be closed', (tester) async {
    final f = _Fixture()..busy = true;
    unawaited(f.controller.start());
    f.fetch.complete(_release('2.9.0'));
    await tester.pumpWidget(_app(f.controller));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('update-primary')));
    await tester.pumpAndSettle();
    expect(find.text(kBusyMessage), findsOneWidget);
    expect(find.byKey(const ValueKey('update-open-page')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('update-dismiss')));
    await tester.pumpAndSettle();
    expect(find.text('Update and relaunch'), findsOneWidget);
  });

  testWidgets('a release-page copy offers Download, which opens the page', (
    tester,
  ) async {
    final f = _Fixture(kind: InstallKind.releasePage);
    unawaited(f.controller.start());
    f.fetch.complete(_release('2.9.0'));
    await tester.pumpWidget(_app(f.controller));
    await tester.pumpAndSettle();
    expect(find.text('Download'), findsOneWidget);
    expect(find.text('Update and relaunch'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('update-primary')));
    await tester.pumpAndSettle();
    expect(f.opened.single.toString(), kReleasesPageUrl);
  });

  testWidgets('dismiss hides the banner and remembers the version', (
    tester,
  ) async {
    final f = _Fixture();
    unawaited(f.controller.start());
    f.fetch.complete(_release('2.9.0'));
    await tester.pumpWidget(_app(f.controller));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('update-dismiss')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('update-banner')), findsNothing);
    expect(f.store.values[kUpdateDismissedKey], '2.9.0');
  });

  testWidgets('the banner fits a narrow window', (tester) async {
    tester.view.physicalSize = const Size(420, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final f = _Fixture();
    unawaited(f.controller.start());
    f.fetch.complete(_release('12.34.56'));
    await tester.pumpWidget(_app(f.controller));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Update and relaunch'), findsOneWidget);
  });

  testWidgets('a failure message is shown in full in a narrow window', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(420, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final f = _Fixture();
    f.installError = const UpdateFailure(
      'The AgeLapse folder also holds notes.txt, which is not part of '
      'AgeLapse. To keep it safe, AgeLapse did not update itself. Download '
      'the update from the release page instead.',
    );
    unawaited(f.controller.start());
    f.fetch.complete(_release('2.9.0'));
    await tester.pumpWidget(_app(f.controller));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('update-primary')));
    await _until(tester, () => f.download != null);
    f.download!.complete(File('${Directory.systemTemp.path}/x.exe'));
    await _until(tester, () => f.controller.phase == UpdatePhase.failed);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final text = find.byKey(const ValueKey('update-banner-text'));
    final paragraph = tester.renderObject<RenderParagraph>(text);
    expect(paragraph.didExceedMaxLines, isFalse);
    expect(paragraph.text.toPlainText(), endsWith('release page instead.'));
    // The button sits under the message, inside the window.
    final button = tester.getRect(
      find.byKey(const ValueKey('update-open-page')),
    );
    expect(button.top, greaterThan(tester.getRect(text).bottom - 1));
    expect(button.right, lessThanOrEqualTo(420));
  });

  group('Check for updates setting', () {
    testWidgets('hidden where the app never checks', (tester) async {
      final f = _Fixture(kind: InstallKind.unsupported);
      await f.controller.start();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CheckForUpdatesSetting(controller: f.controller),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('check-for-updates-switch')),
        findsNothing,
      );
    });

    testWidgets('shown on desktop, on by default, and turns checks off', (
      tester,
    ) async {
      final f = _Fixture();
      unawaited(f.controller.start());
      f.fetch.complete(null);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CheckForUpdatesSetting(controller: f.controller),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Check for updates'), findsOneWidget);
      final sw = find.byType(CupertinoSwitch);
      expect(tester.widget<CupertinoSwitch>(sw).value, isTrue);
      await tester.tap(sw);
      await tester.pumpAndSettle();
      expect(f.store.values[kCheckForUpdatesKey], 'false');
      expect(tester.widget<CupertinoSwitch>(sw).value, isFalse);
    });
  });
}
