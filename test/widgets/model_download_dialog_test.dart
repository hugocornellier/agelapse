import 'dart:async';

import 'package:agelapse/services/model_loading/model_service.dart';
import 'package:agelapse/widgets/model_download_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// A service whose downloads the test drives by hand.
class _Service extends ModelService {
  _Service({this.left = 25500001});

  int left;
  bool sizeFails = false;
  final List<Completer<void>> downloads = [];
  void Function(ModelPackProgress)? report;

  @override
  Future<int> missingBytes(ModelPack pack) async {
    if (sizeFails) throw StateError('unreadable folder');
    return left;
  }

  @override
  Future<void> download(
    ModelPack pack, {
    void Function(ModelPackProgress progress)? onProgress,
    ModelDownloadCancelToken? cancelToken,
  }) async {
    report = onProgress;
    final done = Completer<void>();
    downloads.add(done);
    final poll = Timer.periodic(const Duration(milliseconds: 10), (t) {
      if (cancelToken!.isCancelled && !done.isCompleted) {
        done.completeError(
          const ModelDownloadFailure(ModelDownloadFailureReason.cancelled),
        );
      }
    });
    try {
      await done.future;
    } finally {
      poll.cancel();
    }
  }

  void fail(ModelDownloadFailureReason reason) =>
      downloads.last.completeError(ModelDownloadFailure(reason));

  void crash() => downloads.last.completeError(StateError('unexpected'));
}

void main() {
  const prompt = Key('model_download_prompt_text');
  const primary = Key('model_download_primary');
  const cancel = Key('model_download_cancel');
  const error = Key('model_download_error_text');

  late bool? result;

  Future<void> open(
    WidgetTester tester,
    _Service service, {
    String type = 'cat',
  }) async {
    result = null;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async => result = await ensureModelsForProjectType(
                context,
                type,
                service: service,
              ),
              child: const Text('go'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
  }

  String text(WidgetTester tester, Key key) =>
      tester.widget<Text>(find.byKey(key)).data!;

  testWidgets('a face project never asks', (tester) async {
    await open(tester, _Service(), type: 'face');
    expect(result, isTrue);
    expect(find.byType(ModelDownloadDialog), findsNothing);
  });

  testWidgets('nothing missing: no prompt', (tester) async {
    await open(tester, _Service(left: 0));
    expect(result, isTrue);
    expect(find.byType(ModelDownloadDialog), findsNothing);
  });

  testWidgets('says the size first and downloads nothing on Cancel', (
    tester,
  ) async {
    final service = _Service();
    await open(tester, service);
    expect(text(tester, prompt), contains('26 MB'));
    expect(text(tester, prompt), contains('works offline'));
    await tester.tap(find.byKey(cancel));
    await tester.pumpAndSettle();
    expect(result, isFalse);
    expect(service.downloads, isEmpty);
  });

  testWidgets('shows progress and closes when the download is done', (
    tester,
  ) async {
    final service = _Service();
    await open(tester, service);
    await tester.tap(find.byKey(primary));
    await tester.pump();
    service.report!(
      const ModelPackProgress(bytes: 5000000, totalBytes: 20000000),
    );
    await tester.pump();
    expect(
      text(tester, const Key('model_download_progress_text')),
      '5.0 of 20.0 MB (25%)',
    );
    expect(
      tester
          .widget<LinearProgressIndicator>(
            find.byKey(const Key('model_download_progress_bar')),
          )
          .value,
      0.25,
    );
    service.downloads.single.complete();
    await tester.pumpAndSettle();
    expect(result, isTrue);
    expect(find.byType(ModelDownloadDialog), findsNothing);
  });

  testWidgets('Cancel during the download stops it', (tester) async {
    final service = _Service();
    await open(tester, service);
    await tester.tap(find.byKey(primary));
    await tester.pump();
    await tester.tap(find.byKey(cancel));
    await tester.pump(const Duration(milliseconds: 20));
    await tester.pumpAndSettle();
    expect(result, isFalse);
    expect(find.byType(ModelDownloadDialog), findsNothing);
  });

  testWidgets('a failure explains itself and Retry can still succeed', (
    tester,
  ) async {
    final service = _Service();
    await open(tester, service);
    await tester.tap(find.byKey(primary));
    await tester.pump();
    service.fail(ModelDownloadFailureReason.offline);
    await tester.pumpAndSettle();
    expect(text(tester, error), contains('offline'));
    expect(find.text('Retry'), findsOneWidget);

    await tester.tap(find.byKey(primary));
    await tester.pump();
    expect(service.downloads, hasLength(2));
    service.downloads.last.complete();
    await tester.pumpAndSettle();
    expect(result, isTrue);
  });

  testWidgets('a full disk names the space that is still needed', (
    tester,
  ) async {
    final service = _Service();
    await open(tester, service);
    await tester.tap(find.byKey(primary));
    await tester.pump();
    service.left = 12000000;
    service.fail(ModelDownloadFailureReason.diskFull);
    await tester.pumpAndSettle();
    expect(text(tester, error), contains('about 12 MB'));
    await tester.tap(find.byKey(cancel));
    await tester.pumpAndSettle();
    expect(result, isFalse);
  });

  testWidgets('an unexpected error ends in Retry too', (tester) async {
    final service = _Service();
    await open(tester, service);
    await tester.tap(find.byKey(primary));
    await tester.pump();
    service.sizeFails = true;
    service.crash();
    await tester.pumpAndSettle();
    expect(text(tester, error), contains('Something went wrong'));
    await tester.tap(find.byKey(cancel));
    await tester.pumpAndSettle();
    expect(result, isFalse);
    expect(find.byType(ModelDownloadDialog), findsNothing);
  });

  for (final finishes in [true, false]) {
    testWidgets('a dialog opened on top stays when the download '
        '${finishes ? 'finishes' : 'is cancelled'}', (tester) async {
      final service = _Service();
      await open(tester, service);
      await tester.tap(find.byKey(primary));
      await tester.pump();
      String? other = 'open';
      unawaited(
        showDialog<String>(
          context: tester.element(find.byType(ModelDownloadDialog)),
          builder: (_) => const AlertDialog(title: Text('other')),
        ).then((v) => other = v),
      );
      await tester.pump(const Duration(seconds: 1));
      if (finishes) {
        service.downloads.single.complete();
      } else {
        service.fail(ModelDownloadFailureReason.cancelled);
      }
      await tester.pumpAndSettle();
      expect(result, finishes);
      expect(find.byType(ModelDownloadDialog), findsNothing);
      expect(find.text('other'), findsOneWidget);
      expect(other, 'open');
    });
  }

  test('every failure reason has its own message', () {
    final texts = {
      for (final r in ModelDownloadFailureReason.values)
        modelDownloadFailureText(r),
    };
    expect(texts, hasLength(ModelDownloadFailureReason.values.length));
  });

  test('only phones get the mobile data note', () {
    String note({required bool mobile}) =>
        modelDownloadPromptText(ModelPack.dog, 1000000, mobile: mobile);
    expect(note(mobile: true), contains('mobile data'));
    expect(note(mobile: false), isNot(contains('mobile data')));
  });

  test('sizes round up to whole megabytes', () {
    expect(formatDownloadSize(0), '0 MB');
    expect(formatDownloadSize(1), '1 MB');
    expect(formatDownloadSize(25000000), '25 MB');
    expect(formatDownloadSize(25000001), '26 MB');
  });
}
