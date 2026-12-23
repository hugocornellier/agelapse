import 'package:agelapse/services/model_loading/model_service.dart';
import 'package:agelapse/widgets/model_storage_setting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Service extends ModelService {
  _Service(this.sizes);

  final Map<String, int> sizes;
  final List<String> removed = [];
  bool storageFails = false;
  bool removeFails = false;

  @override
  Future<List<ModelStorageEntry>> storage() async {
    if (storageFails) throw StateError('no folder');
    return [
      for (final e in sizes.entries)
        ModelStorageEntry(package: e.key, bytes: e.value),
    ];
  }

  @override
  Future<void> removePackage(String package) async {
    if (removeFails) throw StateError('locked');
    removed.add(package);
    sizes[package] = 0;
  }
}

void main() {
  late int cancels;

  setUp(() => cancels = 0);

  Future<void> show(
    WidgetTester tester,
    _Service service, {
    String projectType = 'face',
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ModelStorageSetting(
              projectId: 1,
              cancelStabCallback: () async => cancels++,
              service: service,
              projectTypeOf: (_) async => projectType,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder removeButton(String package) =>
      find.byKey(ValueKey('model-storage-remove-$package'));

  String size(WidgetTester tester, String package) => tester
      .widget<Text>(find.byKey(ValueKey('model-storage-size-$package')))
      .data!;

  bool enabled(WidgetTester tester, String package) =>
      tester.widget<TextButton>(removeButton(package)).onPressed != null;

  Future<void> remove(WidgetTester tester, String package) async {
    await tester.tap(removeButton(package));
    await tester.pumpAndSettle();
  }

  // The dialog's own button is the last "Remove" on screen.
  Future<void> confirm(WidgetTester tester) async {
    await tester.tap(find.text('Remove').last);
    await tester.pumpAndSettle();
  }

  testWidgets('shows each size, and Remove only for downloaded models', (
    tester,
  ) async {
    await show(
      tester,
      _Service({'pose_detection': 25500000, 'cat_detection': 0}),
    );
    expect(size(tester, 'pose_detection'), '25.5 MB');
    expect(enabled(tester, 'pose_detection'), isTrue);
    expect(size(tester, 'cat_detection'), 'Not downloaded');
    expect(enabled(tester, 'cat_detection'), isFalse);
  });

  testWidgets('Remove asks first, and Cancel keeps the models', (tester) async {
    final service = _Service({'pose_detection': 25500000});
    await show(tester, service);
    await remove(tester, 'pose_detection');
    expect(find.text('Remove Pose models?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(service.removed, isEmpty);
    expect(size(tester, 'pose_detection'), '25.5 MB');
  });

  testWidgets('removing models another project uses keeps stabilizing', (
    tester,
  ) async {
    final service = _Service({'pose_detection': 25500000});
    await show(tester, service, projectType: 'face');
    await remove(tester, 'pose_detection');
    await confirm(tester);
    expect(service.removed, ['pose_detection']);
    expect(cancels, 0);
    expect(size(tester, 'pose_detection'), 'Not downloaded');
    expect(enabled(tester, 'pose_detection'), isFalse);
  });

  testWidgets('removing models this project uses stops stabilization first', (
    tester,
  ) async {
    final service = _Service({'cat_detection': 9000000});
    await show(tester, service, projectType: 'cat');
    await remove(tester, 'cat_detection');
    expect(find.textContaining('This project uses these models'), findsOne);
    await confirm(tester);
    expect(cancels, 1);
    expect(service.removed, ['cat_detection']);
  });

  testWidgets('a failed removal says so and Remove works again', (
    tester,
  ) async {
    final service = _Service({'dog_detection': 9000000})..removeFails = true;
    await show(tester, service);
    await remove(tester, 'dog_detection');
    await confirm(tester);
    expect(find.text('Could not remove the models.'), findsOneWidget);
    expect(enabled(tester, 'dog_detection'), isTrue);
  });

  testWidgets('storage that cannot be read shows no rows', (tester) async {
    await show(tester, _Service({'dog_detection': 1})..storageFails = true);
    expect(find.byType(TextButton), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
