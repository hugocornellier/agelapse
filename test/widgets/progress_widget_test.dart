import 'dart:async';
import 'dart:io';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:agelapse/widgets/progress_widget.dart';

/// Widget tests for ProgressWidget.
void main() {
  group('ProgressWidget Widget', () {
    test('ProgressWidget can be instantiated', () {
      expect(ProgressWidget, isNotNull);
    });

    test('ProgressWidget stores required parameters', () {
      final widget = ProgressWidget(
        stabilizingRunningInMain: true,
        videoCreationActiveInMain: false,
        importRunningInMain: false,
        progressPercent: 50.0,
        goToPage: (index) {},
        userRanOutOfSpace: false,
      );

      expect(widget.stabilizingRunningInMain, isTrue);
      expect(widget.videoCreationActiveInMain, isFalse);
      expect(widget.importRunningInMain, isFalse);
      expect(widget.progressPercent, 50.0);
      expect(widget.userRanOutOfSpace, isFalse);
    });

    test('ProgressWidget accepts optional selectedIndex', () {
      final widget = ProgressWidget(
        stabilizingRunningInMain: false,
        videoCreationActiveInMain: false,
        importRunningInMain: false,
        progressPercent: 0.0,
        goToPage: (index) {},
        selectedIndex: 2,
        userRanOutOfSpace: false,
      );

      expect(widget.selectedIndex, 2);
    });

    test('ProgressWidget accepts optional minutesRemaining', () {
      final widget = ProgressWidget(
        stabilizingRunningInMain: true,
        videoCreationActiveInMain: false,
        importRunningInMain: false,
        progressPercent: 75.0,
        goToPage: (index) {},
        minutesRemaining: '5m 30s',
        userRanOutOfSpace: false,
      );

      expect(widget.minutesRemaining, '5m 30s');
    });

    test('ProgressWidget defaults selectedIndex to -1', () {
      final widget = ProgressWidget(
        stabilizingRunningInMain: false,
        videoCreationActiveInMain: false,
        importRunningInMain: false,
        progressPercent: 0.0,
        goToPage: (index) {},
        userRanOutOfSpace: false,
      );

      expect(widget.selectedIndex, -1);
    });

    test('goToPage callback is stored correctly', () {
      int? receivedIndex;

      final widget = ProgressWidget(
        stabilizingRunningInMain: false,
        videoCreationActiveInMain: false,
        importRunningInMain: false,
        progressPercent: 0.0,
        goToPage: (index) {
          receivedIndex = index;
        },
        userRanOutOfSpace: false,
      );

      widget.goToPage(3);

      expect(receivedIndex, 3);
    });
  });

  group('ProgressWidget State Combinations', () {
    test('handles stabilizing state', () {
      final widget = ProgressWidget(
        stabilizingRunningInMain: true,
        videoCreationActiveInMain: false,
        importRunningInMain: false,
        progressPercent: 30.0,
        goToPage: (index) {},
        userRanOutOfSpace: false,
      );

      expect(widget.stabilizingRunningInMain, isTrue);
    });

    test('handles video creation state', () {
      final widget = ProgressWidget(
        stabilizingRunningInMain: false,
        videoCreationActiveInMain: true,
        importRunningInMain: false,
        progressPercent: 60.0,
        goToPage: (index) {},
        userRanOutOfSpace: false,
      );

      expect(widget.videoCreationActiveInMain, isTrue);
    });

    test('handles import state', () {
      final widget = ProgressWidget(
        stabilizingRunningInMain: false,
        videoCreationActiveInMain: false,
        importRunningInMain: true,
        progressPercent: 90.0,
        goToPage: (index) {},
        userRanOutOfSpace: false,
      );

      expect(widget.importRunningInMain, isTrue);
    });

    test('handles out of space state', () {
      final widget = ProgressWidget(
        stabilizingRunningInMain: false,
        videoCreationActiveInMain: false,
        importRunningInMain: false,
        progressPercent: 0.0,
        goToPage: (index) {},
        userRanOutOfSpace: true,
      );

      expect(widget.userRanOutOfSpace, isTrue);
    });
  });

  group('ProgressWidget Progress Values', () {
    test('handles 0% progress', () {
      final widget = ProgressWidget(
        stabilizingRunningInMain: true,
        videoCreationActiveInMain: false,
        importRunningInMain: false,
        progressPercent: 0.0,
        goToPage: (index) {},
        userRanOutOfSpace: false,
      );

      expect(widget.progressPercent, 0.0);
    });

    test('handles 100% progress', () {
      final widget = ProgressWidget(
        stabilizingRunningInMain: true,
        videoCreationActiveInMain: false,
        importRunningInMain: false,
        progressPercent: 100.0,
        goToPage: (index) {},
        userRanOutOfSpace: false,
      );

      expect(widget.progressPercent, 100.0);
    });

    test('handles progress over 100%', () {
      // Edge case; widget should handle values > 100
      final widget = ProgressWidget(
        stabilizingRunningInMain: true,
        videoCreationActiveInMain: false,
        importRunningInMain: false,
        progressPercent: 150.0,
        goToPage: (index) {},
        userRanOutOfSpace: false,
      );

      expect(widget.progressPercent, 150.0);
    });

    testWidgets('shows the progress of correcting colours', (tester) async {
      Future<void> pump(String? colourProgress) => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ProgressWidget(
              stabilizingRunningInMain: true,
              videoCreationActiveInMain: false,
              importRunningInMain: false,
              progressPercent: 3.5,
              goToPage: (index) {},
              userRanOutOfSpace: false,
              colourProgress: colourProgress,
            ),
          ),
        ),
      );
      await pump('12 of 340');
      expect(find.text('Correcting colors • 12 of 340'), findsOneWidget);
      await pump(null);
      expect(find.textContaining('Correcting'), findsNothing);
      expect(find.textContaining('Stabilizing'), findsOneWidget);
    });

    // It has 32 pixels of height: a second line would be cut off.
    testWidgets('correcting many colours fits on a small phone', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(640, 1136);
      addTearDown(tester.view.reset);
      const fonts = ['Inter', 'Roboto'];
      // The news of a font lays the text out again. When it came after the last
      // frame of the test, the test failed.
      await tester.runAsync(() async {
        for (final font in fonts) {
          final file = File('assets/fonts/$font/$font-Medium.ttf');
          final isKnown = Completer<void>();
          final systemFonts = PaintingBinding.instance.systemFonts;
          systemFonts.addListener(isKnown.complete);
          await (FontLoader(font)..addFont(
                Future.value(file.readAsBytesSync().buffer.asByteData()),
              ))
              .load();
          await isKnown.future;
          systemFonts.removeListener(isKnown.complete);
        }
      });
      for (final font in fonts) {
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(fontFamily: font),
            home: Scaffold(
              body: ProgressWidget(
                stabilizingRunningInMain: true,
                videoCreationActiveInMain: false,
                importRunningInMain: false,
                progressPercent: 100,
                goToPage: (index) {},
                userRanOutOfSpace: false,
                colourProgress: '99999 of 99999',
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull);
        final text = tester.renderObject<RenderParagraph>(
          find.text('Correcting colors • 99999 of 99999'),
        );
        expect(text.getMaxIntrinsicWidth(double.infinity), lessThan(320));
        expect(text.getMaxIntrinsicWidth(double.infinity), greaterThan(150));
        expect(text.size.height, lessThan(20));
      }
    });
  });
}
