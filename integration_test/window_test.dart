import 'dart:io';

import 'package:agelapse/constants/window_constants.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/utils/window_utils.dart';
import 'package:agelapse/widgets/desktop_window_controls.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';

/// Checks the app's real desktop window: the launch setup, the resize after
/// onboarding, and our own window buttons.
///
/// Run with: `flutter test integration_test/window_test.dart -d <desktop>`
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  // A bare xvfb screen has no window manager, and it is the window manager
  // that maximizes windows on Linux.
  final canMaximize =
      !Platform.isLinux || Platform.environment['AGELAPSE_TEST_WM'] == '1';

  group('Desktop window', skip: !WindowUtils.isDesktop, () {
    Future<void> until(
      WidgetTester tester,
      bool Function() condition,
      String what,
    ) async {
      for (var i = 0; i < 100 && !condition(); i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(
        condition(),
        isTrue,
        reason: '$what (size now: ${WindowUtils.appWindow?.size.toSize()})',
      );
    }

    // On Linux a resize asked for while another one is still going on is lost.
    Future<void> settle(WidgetTester tester) async {
      final window = WindowUtils.appWindow!;
      var last = window.bounds;
      for (var still = 0, i = 0; still < 10 && i < 100; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        final now = window.bounds;
        still = now == last ? still + 1 : 0;
        last = now;
      }
    }

    testWidgets('launch setup hides the title bar and sets the size', (
      tester,
    ) async {
      await tester.pumpWidget(const SizedBox());
      WindowUtils.setUpWindow(
        size: const Size(840, 600),
        minimumSize: const Size(840, 450),
        title: 'AgeLapse window test',
        show: true,
      );
      final window = WindowUtils.appWindow!;
      await until(tester, () => window.isVisible, 'the window is shown');
      await until(
        tester,
        () => window.size.toSize() == const Size(840, 600),
        'the window is 840x600',
      );
      expect(window.title, 'AgeLapse window test');
      expect(window.titleBarStyle, TitleBarStyle.hidden);
      expect(window.minimumSize.toSize(), const Size(840, 450));
      // The app draws the whole window: no title bar above the content.
      expect(window.contentBounds.y, closeTo(window.bounds.y, 1));
      if (Platform.isMacOS) {
        expect(window.isWindowControlButtonsVisible, isTrue);
      }
    });

    testWidgets('finishing onboarding resizes to the default size', (
      tester,
    ) async {
      await tester.pumpWidget(const SizedBox());
      final window = WindowUtils.appWindow!;
      await WindowUtils.transitionToDefaultWindowState();
      expect(window.minimumSize.toSize(), kWindowMinSizeDefault);
      // Small CI screens may cut the default size down.
      await until(
        tester,
        () => window.size.toSize().width > 840,
        'the window grew from 840',
      );
      await settle(tester);
    });

    testWidgets('the maximize button follows the window', skip: !canMaximize, (
      tester,
    ) async {
      final window = WindowUtils.appWindow!;
      window.setSize(const Size(840, 600).toNative(), false);
      await until(
        tester,
        () => window.size.toSize() == const Size(840, 600),
        'the window is 840x600',
      );
      await settle(tester);
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: DesktopWindowControls())),
      );
      expect(find.byTooltip('Maximize'), findsOneWidget);

      await tester.tap(find.byTooltip('Maximize'));
      await until(tester, () => window.isMaximized, 'the window maximizes');
      await until(
        tester,
        () => find.byTooltip('Restore').evaluate().isNotEmpty,
        'the button turns into Restore',
      );

      await tester.tap(find.byTooltip('Restore'));
      await until(tester, () => !window.isMaximized, 'the window restores');
      await until(
        tester,
        () => find.byTooltip('Maximize').evaluate().isNotEmpty,
        'the button turns back into Maximize',
      );

      // Let the native side finish before the next test uses the window.
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 500));
    });
  });
}
