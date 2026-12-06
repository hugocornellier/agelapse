import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/models/import_preview_item.dart';
import 'package:agelapse/widgets/import_preview_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// Widget tests for the import preview with a zip archive in the selection.
void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('import_preview_test_');
  });

  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  /// Pumps until the dialog has left its processing phase. Date extraction
  /// does real file IO, so time has to pass outside the fake clock.
  Future<void> waitForReview(WidgetTester tester) async {
    for (int i = 0; i < 200; i++) {
      if (find.text('Review Import').evaluate().isNotEmpty) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    fail('Import preview never finished processing');
  }

  testWidgets('shows a zip as one archive entry and returns it on Import', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // Not a real archive: the preview must list it without opening it.
    final zipPath = p.join(tmp.path, 'Holiday Photos.zip');
    await tester.runAsync(
      () => File(zipPath).writeAsBytes(Uint8List.fromList([1, 2, 3])),
    );

    List<ImportPreviewItem>? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await showImportPreviewDialog(context, [zipPath]);
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pump();
    await waitForReview(tester);

    expect(find.text('Holiday Photos.zip'), findsOneWidget);
    expect(find.text('ZIP archive'), findsOneWidget);
    expect(find.text('Dated per photo'), findsOneWidget);
    expect(find.byIcon(Icons.folder_zip_outlined), findsOneWidget);
    expect(find.text('1 files'), findsOneWidget);

    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();

    expect(result, isNotNull);
    expect(result, hasLength(1));
    expect(result!.single.filePath, zipPath);
    expect(result!.single.isArchive, isTrue);
    expect(tester.takeException(), isNull);
  });
}
