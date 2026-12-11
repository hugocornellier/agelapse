import 'package:agelapse/widgets/shared_photo_dialogs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Opens a page with a button that runs [onTap] with the page's context.
Future<void> _pump(
  WidgetTester tester,
  Future<void> Function(BuildContext) onTap,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => onTap(context),
            child: const Text('go'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('go'));
  await tester.pump();
}

String _status(WidgetTester tester) =>
    tester.widget<Text>(find.byKey(const Key('shared_progress_status'))).data!;

void main() {
  group('runWithProgressDialog', () {
    testWidgets('a short job stays readable, showing Done', (tester) async {
      int? result;
      await _pump(tester, (context) async {
        result = await runWithProgressDialog<int>(
          context,
          title: 'Finishing moving photos',
          job: (onProgress, _) async {
            onProgress(1, 1);
            return 7;
          },
        );
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Finishing moving photos'), findsOneWidget);
      expect(_status(tester), 'Done');
      expect(find.text('Cancel'), findsNothing);
      expect(result, isNull);

      await tester.pump(const Duration(milliseconds: 1500));
      expect(find.text('Finishing moving photos'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(find.text('Finishing moving photos'), findsNothing);
      expect(result, 7);
    });

    testWidgets('a long job closes as soon as it ends', (tester) async {
      var finished = false;
      await _pump(tester, (context) async {
        await runWithProgressDialog<void>(
          context,
          title: 'Moving photos',
          note: 'Custom note',
          job: (onProgress, _) async {
            onProgress(1, 3);
            await Future<void>.delayed(const Duration(seconds: 3));
            onProgress(3, 3);
          },
        );
        finished = true;
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(_status(tester), 'Photo 1 of 3');
      expect(find.text('Custom note'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);

      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text('Moving photos'), findsNothing);
      expect(finished, isTrue);
    });

    testWidgets('cancel shows the cancelling label', (tester) async {
      var sawCancel = false;
      await _pump(tester, (context) async {
        await runWithProgressDialog<void>(
          context,
          title: 'Adding photos',
          cancellingLabel: 'Stopping...',
          job: (onProgress, isCancelled) async {
            onProgress(0, 10);
            while (!isCancelled()) {
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
            sawCancel = true;
            await Future<void>.delayed(const Duration(seconds: 3));
          },
        );
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('Cancel'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Stopping...'), findsOneWidget);
      expect(sawCancel, isTrue);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text('Adding photos'), findsNothing);
    });
  });

  group('showDeleteSharedPhotosDialog', () {
    testWidgets('says the other files in the folder stay', (tester) async {
      bool? delete;
      await _pump(tester, (context) async {
        delete = await showDeleteSharedPhotosDialog(
          context,
          count: 4,
          others: 2,
          folder: 'Mia',
        );
      });
      await tester.pumpAndSettle();
      expect(find.textContaining("this project's 4 photos"), findsOneWidget);
      expect(
        find.textContaining(
          '2 other files in the folder are not part of this project',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Delete photos'));
      await tester.pumpAndSettle();
      expect(delete, isTrue);
    });

    testWidgets('a move that did not finish names both folders', (
      tester,
    ) async {
      await _pump(tester, (context) async {
        await showDeleteSharedPhotosDialog(
          context,
          count: 3,
          folder: 'Mia 2',
          fromFolder: 'Mia',
          appOnly: 2,
        );
      });
      await tester.pumpAndSettle();
      expect(
        find.textContaining(
          'Pictures/AgeLapse/Mia 2 and Pictures/AgeLapse/Mia',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('in two folders'), findsOneWidget);
      expect(find.textContaining('2 of this project'), findsOneWidget);
      await tester.tap(find.text('Keep photos'));
      await tester.pumpAndSettle();
    });

    testWidgets('without other files, nothing about them', (tester) async {
      bool? delete;
      await _pump(tester, (context) async {
        delete = await showDeleteSharedPhotosDialog(
          context,
          count: 1,
          folder: 'Mia',
        );
      });
      await tester.pumpAndSettle();
      expect(find.textContaining("this project's photo "), findsOneWidget);
      expect(find.textContaining('not part of this project'), findsNothing);
      await tester.tap(find.text('Keep photos'));
      await tester.pumpAndSettle();
      expect(delete, isFalse);
    });
  });
}
