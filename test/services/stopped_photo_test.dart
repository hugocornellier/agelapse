import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:agelapse/screens/stab_on_diff_face.dart';
import 'package:agelapse/services/cancellation_token.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/face_stabilizer.dart';
import 'package:agelapse/services/isolate_manager.dart';
import 'package:agelapse/services/isolate_pool.dart';
import 'package:agelapse/services/log_service.dart';
import 'package:agelapse/services/stabilization_state.dart';
import 'package:agelapse/services/stabilization_settings.dart';
import 'package:agelapse/services/stabilization_service.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/gallery_photo_operations.dart';
import 'package:agelapse/utils/stabilizer_utils/stabilizer_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:face_detection_tflite/face_detection_tflite_native.dart' as fdl;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:opencv_dart/opencv_dart.dart' as cv;
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../full_disk.dart';

/// A stop kills the isolates that work on the photo in hand. That is not a
/// failure of the photo: it must not be skipped from then on.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const timestamp = '1000';
  final pool = IsolatePool.instance;
  // Large, so that decoding it takes a while.
  late final Uint8List photo;
  late int projectId;
  late String rawPath;
  late _FaceDetector detector;
  late CancellationToken token;
  late StabilizationSettings settings;
  var fullDisks = 0;

  /// What [StabilizationService.cancel] does to the photo in hand.
  void stop([CancellationToken? stopped]) {
    (stopped ?? token).cancel();
    IsolateManager.instance.killAll();
    pool.killAll();
  }

  /// Stops as soon as [isReached].
  Future<void> stopWhen(bool Function() isReached) async {
    await _until(isReached);
    stop();
  }

  /// With more work than it can do before it is stopped, but it does end: a
  /// stopped worker finishes the operation in hand.
  void keepWorkerBusy() {
    final work = pool.execute<List<dynamic>>('cropFaceThumbnails', {
      'bytes': photo,
      'orientation': 'original',
      'boxes': List.filled(200, [0, 0, 1000, 1000]),
    });
    unawaited(work.then<void>((_) {}, onError: (_) {}));
  }

  Future<void> writePhoto(Uint8List bytes) async {
    await File(rawPath).parent.create(recursive: true);
    await File(rawPath).writeAsBytes(bytes);
  }

  Future<Map<String, Object?>> row() async =>
      (await (await DB.instance.database).query(
        'Photos',
        where: 'timestamp = ? AND projectID = ?',
        whereArgs: [timestamp, projectId],
      )).single;

  Future<bool> isWaiting() async =>
      (await StabUtils.getUnstabilizedPhotos(projectId)).isNotEmpty;

  Future<String> framePath() async => p.setExtension(
    await StabUtils.getStabilizedImagePath(rawPath, projectId, 'portrait'),
    '.png',
  );

  /// The photo is as it was before: the next run takes it again.
  Future<void> expectStopped(StabilizationResult result, String type) async {
    final marks = await row();
    expect(marks['stabFailed'], 0, reason: 'marked as failed');
    expect(marks['noFacesFound'], 0, reason: 'marked as without faces');
    expect(marks['stabAttempts'], 0, reason: 'counted as an attempt');
    final cached = await DB.instance.getFaceDetectionCache(
      timestamp,
      projectId,
      StabUtils.detectorModelVersionForProjectType(type),
      'print of $projectId',
    );
    expect(cached?.isNoFaces, isNot(true), reason: 'stored: no faces');
    expect(await isWaiting(), isTrue);
    expect(File(await framePath()).existsSync(), isFalse);
    expect(result.success, isFalse);
    expect(result.cancelled, isTrue);
  }

  _Stabilizer stabilizerFor(String type, [List<List<FaceLike>>? faces]) =>
      _Stabilizer(projectId, type, detector, faces ?? [_faces], () {
        fullDisks++;
        stop();
      }, settings);

  Future<StabilizationResult> stabilize(
    _Stabilizer stabilizer, {
    Future<void>? stopped,
    bool isOwnRun = true,
  }) async {
    final result = stabilizer.stabilize(
      rawPath,
      isOwnRun ? token : null,
      () {},
    );
    await stopped;
    return result;
  }

  setUpAll(() async {
    test_config.isTestMode = true;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final docs = await DirUtils.getAppDocumentsDirPath();
    // Never anywhere near the user's real data.
    expect(p.isWithin(Directory.systemTemp.path, docs), isTrue);
    // Turned photos are kept in the temporary directory.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => docs,
        );
    await DB.instance.createTablesIfNotExist();
    await LogService.instance.initialize();
    photo = _photo(2000, 1500);
  });

  tearDownAll(() async {
    await LogService.instance.dispose();
    await (await DB.instance.database).close();
    final docs = await DirUtils.getAppDocumentsDirPath();
    if (p.isWithin(Directory.systemTemp.path, docs)) {
      await Directory(docs).delete(recursive: true);
    }
  });

  setUp(() async {
    token = CancellationToken();
    fullDisks = 0;
    detector = _FaceDetector();
    await StabUtils.setFaceDetectorFactoryForTesting(() async => detector);
    await pool.initialize();
    projectId = await DB.instance.addProject('P', 'face', 1);
    for (final (title, value) in [
      ('project_orientation', 'portrait'),
      ('auto_compile_video', 'false'),
    ]) {
      await DB.instance.setSettingByTitle(title, value, '$projectId');
    }
    settings = await StabilizationSettings.load(projectId);
    await DB.instance.addPhoto(
      timestamp,
      projectId,
      '.jpg',
      photo.length,
      'x.jpg',
      'landscape',
      fingerprint: 'print of $projectId',
    );
    rawPath = await DirUtils.getRawPhotoPathFromTimestampAndProjectId(
      timestamp,
      projectId,
      fileExtension: '.jpg',
    );
    await writePhoto(photo);
    StabUtils.resetOpCounters();
  });

  tearDown(() async {
    pool.killAll();
    await StabUtils.setFaceDetectorFactoryForTesting(null);
  });

  for (final type in ['face', 'cat', 'dog', 'pregnancy', 'musc']) {
    final hasEyes = !['pregnancy', 'musc'].contains(type);
    // The last time that the photo is looked at before it is given up.
    final last = hasEyes ? 4 : 1;

    test('$type: stopped while the photo is decoded', () async {
      final stabilizer = stabilizerFor(type, [[], [], [], _faces]);
      final result = await stabilize(
        stabilizer,
        stopped: stopWhen(
          () => stabilizer.looks == last - 1 && pool.busyWorkers > 0,
        ),
      );
      await expectStopped(result, type);
    });

    test('$type: stopped while the photo waits for a worker', () async {
      for (var i = 0; i < IsolatePool.workerCount; i++) {
        keepWorkerBusy();
      }
      expect(pool.busyWorkers, IsolatePool.workerCount);
      final result = await stabilize(
        stabilizerFor(type),
        stopped: stopWhen(
          () => pool.queueLength > 0 || StabUtils.opSourceDecodes > 0,
        ),
      );
      await expectStopped(result, type);
    });

    test('$type: a photo that cannot be decoded is given up', () async {
      await writePhoto(Uint8List(1000));
      final result = await stabilize(stabilizerFor(type, [[]]));
      expect(result.cancelled, isFalse);
      expect(result.success, isFalse);
      expect((await row())['stabFailed'], 1);
      expect(await isWaiting(), isFalse);
    });

    if (!hasEyes) continue;

    test('$type: stopped while the photo is warped', () async {
      final stabilizer = stabilizerFor(type, [[], [], [], _faces]);
      final result = await stabilize(
        stabilizer,
        stopped: stopWhen(() => StabUtils.opWarps > 0),
      );
      await expectStopped(result, type);
    });

    test('$type: no faces in any orientation', () async {
      final result = await stabilize(stabilizerFor(type, [[]]));
      expect(result.cancelled, isFalse);
      expect(result.success, isFalse);
      expect((await row())['noFacesFound'], 1);
      expect(await isWaiting(), isFalse);
    });
  }

  // The page for other faces has no token, and a run elsewhere can be stopped.
  for (final isOwnRun in [true, false]) {
    final who = isOwnRun ? 'stopped' : 'stopped by a run elsewhere';

    test('$who: before the warp', () async {
      final stabilizer = stabilizerFor('face', [[], [], [], _faces])
        ..onLook = (look) {
          if (look == 4) stop();
        };
      final result = await stabilize(stabilizer, isOwnRun: isOwnRun);
      await expectStopped(result, 'face');
    });

    test('$who: before the frame is encoded', () async {
      detector.onFrame = stop;
      final result = await stabilize(
        stabilizerFor('face', [[], [], [], _faces]),
        isOwnRun: isOwnRun,
      );
      await expectStopped(result, 'face');
    });
  }

  final fullDiskCodes = Platform.isWindows
      ? [39, 112]
      : Platform.isMacOS
      ? [28, 69]
      : [28, 122];
  // The last is access denied.
  for (final code in [...fullDiskCodes, Platform.isWindows ? 5 : 13]) {
    final isFull = fullDiskCodes.contains(code);

    test('error $code while the frame is saved', () async {
      final frame = await framePath();
      final result = await withFullDisk(
        (path) => path.startsWith(p.withoutExtension(frame)),
        () => stabilize(stabilizerFor('face', [[], [], [], _faces])),
        errorCode: code,
      );
      expect(fullDisks, isFull ? 1 : 0);
      if (isFull) {
        await expectStopped(result, 'face');
      } else {
        expect(result.success, isFalse);
        expect(result.cancelled, isFalse);
      }
    });

    test('error $code while the turned photo is saved', () async {
      final result = await withFullDisk(
        (path) => p.basename(path).startsWith('${timestamp}_'),
        () => stabilize(stabilizerFor('face', [[], [], [], _faces])),
        errorCode: code,
      );
      expect(fullDisks, isFull ? 1 : 0);
      if (isFull) {
        await expectStopped(result, 'face');
      } else {
        expect(result.cancelled, isFalse);
        expect((await row())['stabFailed'], 1);
      }
    });
  }

  for (final isFull in [true, false]) {
    test(
      'no faces in the frame, and the disk is ${isFull ? '' : 'not '}full',
      () async {
        final frame = await framePath();
        detector.hasFaces = false;
        final result = await withFullDisk(
          (path) => isFull && path.startsWith(p.withoutExtension(frame)),
          () => stabilize(stabilizerFor('face')),
        );
        if (isFull) {
          expect(fullDisks, 1);
          await expectStopped(result, 'face');
        } else {
          expect(result.success, isTrue);
          expect((await row())['noFacesFound'], 0);
          expect(File(frame).existsSync(), isTrue);
        }
      },
    );
  }

  test('no faces in the frame, and it cannot be saved', () async {
    detector.hasFaces = false;
    // Known from an earlier run, so that only the frame can get it marked.
    final face = _faces.single;
    await DB.instance.writeFaceDetectionCache(
      timestamp,
      projectId,
      'original',
      [
        {
          'boundingBoxLeft': face.boundingBox.left,
          'boundingBoxTop': face.boundingBox.top,
          'boundingBoxRight': face.boundingBox.right,
          'boundingBoxBottom': face.boundingBox.bottom,
          'leftEyeX': face.leftEye!.x,
          'leftEyeY': face.leftEye!.y,
          'rightEyeX': face.rightEye!.x,
          'rightEyeY': face.rightEye!.y,
        },
      ],
      StabUtils.detectorModelVersionForProjectType('face'),
      'print of $projectId',
      selectedFaceIndex: 0,
    );
    // Nothing can be renamed to a folder.
    await Directory(await framePath()).create(recursive: true);
    final stabilizer = stabilizerFor('face');
    final result = await stabilize(stabilizer);
    expect(stabilizer.looks, 0);
    expect(result.success, isFalse);
    expect(result.cancelled, isFalse);
    expect((await row())['noFacesFound'], 1);
  });

  test('a photo that was stopped and cannot be used is given up', () async {
    final stabilizer = stabilizerFor('face', [[]]);
    await expectStopped(
      await stabilize(
        stabilizer,
        stopped: stopWhen(() => pool.busyWorkers > 0),
      ),
      'face',
    );
    token = CancellationToken();
    await pool.initialize();
    final result = await stabilize(stabilizer);
    expect(result.cancelled, isFalse);
    expect((await row())['noFacesFound'], 1);
    expect(await isWaiting(), isFalse);
  });

  test('a run that is stopped goes on with the photo later', () async {
    final service = StabilizationService.instance;
    detector.inPhoto = [
      [],
      [],
      [],
      [
        _Face(
          const Size(1500, 2000),
          const Point(650, 900),
          const Point(850, 900),
        ),
      ],
    ];
    Future<bool> run() => service.startStabilization(projectId);

    final stopped = run();
    await _until(() => detector.looks == 3 && pool.busyWorkers > 0);
    await service.cancelAndWait();
    expect(await stopped, isFalse);
    var marks = await row();
    expect(marks['noFacesFound'], 0);
    expect(marks['stabAttempts'], 0);
    expect(await isWaiting(), isTrue);

    detector.looks = 0;
    expect(await run(), isTrue);
    marks = await row();
    expect(marks['noFacesFound'], 0);
    expect(File(await framePath()).existsSync(), isTrue);
  });

  for (final (time, write) in [
    ('before the photo', 'INSERT ON Setting'),
    ('after the frame was made', 'UPDATE ON Photos'),
  ]) {
    test('the database cannot grow $time', () async {
      const face = _Face(Size(2000, 1500), Point(900, 700), Point(1100, 700));
      detector.inPhoto = [
        [face],
      ];
      final db = await DB.instance.database;
      Future<void> setMaxPages(int pages) =>
          db.rawQuery('PRAGMA max_page_count = $pages');
      await db.delete(
        'Setting',
        where: "projectID = ? AND title = 'eyeOffsetXPortrait'",
        whereArgs: ['$projectId'],
      );
      await db.execute('CREATE TABLE Ballast (bytes)');
      // The write itself could still fit into a page that is there.
      await db.execute(
        'CREATE TRIGGER Grow BEFORE $write BEGIN '
        'INSERT INTO Ballast VALUES (zeroblob(9000000)); END',
      );
      addTearDown(() async {
        await setMaxPages(1 << 30);
        await db.execute('DROP TRIGGER IF EXISTS Grow');
        await db.execute('DROP TABLE Ballast');
      });
      await db.execute('VACUUM');
      final pages = await db.rawQuery('PRAGMA page_count');
      await setMaxPages(pages.single.values.single! as int);

      final service = StabilizationService.instance;
      final states = <StabilizationState>[];
      final listener = service.progressStream.listen(
        (progress) => states.add(progress.state),
      );
      addTearDown(listener.cancel);
      Future<bool> run() => service.startStabilization(
        projectId,
        onUserRanOutOfSpace: () => fullDisks++,
      );

      expect(await run(), isFalse);
      expect(fullDisks, 1);
      await pumpEventQueue();
      expect(states, contains(StabilizationState.cancelled));
      expect(states, isNot(contains(StabilizationState.error)));
      final marks = await row();
      expect(marks['stabFailed'], 0);
      expect(marks['stabAttempts'], 0);
      expect(marks['noFacesFound'], 0);
      expect(await isWaiting(), isTrue);

      await setMaxPages(1 << 30);
      detector.looks = 0;
      expect(await run(), isTrue);
      expect(fullDisks, 1);
      expect((await row())['noFacesFound'], 0);
      expect(File(await framePath()).existsSync(), isTrue);
    });
  }

  test('another error of the database is not a full disk', () async {
    final db = await DB.instance.database;
    await db.delete(
      'Setting',
      where: "projectID = ? AND title = 'eyeOffsetXPortrait'",
      whereArgs: ['$projectId'],
    );
    await db.execute(
      'CREATE TRIGGER Refuse BEFORE INSERT ON Setting BEGIN '
      "SELECT RAISE(ABORT, 'refused'); END",
    );
    addTearDown(() => db.execute('DROP TRIGGER Refuse'));
    final service = StabilizationService.instance;
    final failed = service.progressStream.firstWhere(
      (progress) => progress.state == StabilizationState.error,
    );
    final isDone = await service.startStabilization(
      projectId,
      onUserRanOutOfSpace: () => fullDisks++,
    );
    expect(isDone, isFalse);
    expect(fullDisks, 0);
    expect((await failed).errorMessage, contains('refused'));
  });

  test('retrying looks for faces again', () async {
    final version = StabUtils.detectorModelVersionForProjectType('face');
    Future<bool?> isNoFaces(
      String timestamp,
      String print, [
      int? project,
    ]) async => (await DB.instance.getFaceDetectionCache(
      timestamp,
      project ?? projectId,
      version,
      print,
    ))?.isNoFaces;
    final print = 'print of $projectId';
    await stabilize(stabilizerFor('face', [[]]));
    expect(await isNoFaces(timestamp, print), isTrue);
    await DB.instance.writeNoFacesSentinel('2000', projectId, version, 'other');
    await DB.instance.writeNoFacesSentinel(timestamp, -1, version, 'other');

    Future<void> retry() => GalleryPhotoOperations.retryStabilization(
      imagePath: rawPath,
      projectId: projectId,
    );
    await retry();
    expect(await isWaiting(), isTrue);
    expect(await isNoFaces(timestamp, print), isNull);
    expect(await isNoFaces('2000', 'other'), isTrue);
    expect(await isNoFaces(timestamp, 'other', -1), isTrue);

    // Faces that were found stay, with the one that was chosen.
    await DB.instance.writeFaceDetectionCache(
      timestamp,
      projectId,
      'original',
      [
        {
          for (final side in ['Left', 'Top', 'Right', 'Bottom'])
            'boundingBox$side': 0.5,
        },
      ],
      version,
      print,
      selectedFaceIndex: 0,
    );
    await retry();
    expect(await isNoFaces(timestamp, print), isFalse);
  });

  test('what a stop wakes up finds the workers gone', () async {
    bool? hasWorkers;
    Future<void> work() async {
      try {
        await pool.execute<Object>('getImageDimensions', {'bytes': photo});
      } on CancelledException {
        hasWorkers = pool.isInitialized;
        // Must not wait for an answer of theirs.
        await pool.clearMatCache();
      }
    }

    final working = work();
    await _until(() => pool.busyWorkers > 0);
    stop();
    await working;
    expect(hasWorkers, isFalse);
  });

  test('a stop while the workers are told to forget the photo', () async {
    final forgotten = pool.clearMatCache();
    stop();
    await forgotten;
  });

  test('a frame that is encoded after a stop says so', () async {
    stop();
    await expectLater(
      StabUtils.encodeRawToPngAsync(
        Uint8List(3),
        1,
        1,
        cv.MatType.CV_8UC3.value,
      ),
      throwsA(isA<CancelledException>()),
    );
  });

  test('a photo that cannot be warped is given up', () async {
    final stabilizer = stabilizerFor('face');
    stabilizer.onLook = (_) async {
      // It is decoded once more then.
      await pool.clearMatCache();
      stabilizer.photo!.fillRange(0, stabilizer.photo!.length, 0);
    };
    final result = await stabilize(stabilizer);
    expect(StabUtils.opWarps, greaterThan(0));
    expect(result.success, isFalse);
    expect(result.cancelled, isFalse);
    expect(await isWaiting(), isFalse);
  });

  for (final isFirst in [true, false]) {
    final since = isFirst ? 'from the start' : 'since the last photo';

    test('without workers $since it is not a stop', () async {
      final stabilizer = stabilizerFor('face');
      if (!isFirst) {
        expect((await stabilize(stabilizer)).success, isTrue);
        await DB.instance.clearTransformCacheForFingerprint(
          projectId,
          'print of $projectId',
          scope: null,
        );
      }
      final warps = StabUtils.opWarps;
      pool.killAll();
      // The frame has to be made once more, which takes the workers.
      stabilizer.onLook = (_) {
        final face = detector.inFrame.single as _Face;
        detector.inFrame = [
          _Face(face.originalSize, face.leftEye + _offGoal, face.rightEye),
        ];
      };
      final result = await stabilize(stabilizer);
      expect(StabUtils.opWarps, greaterThan(warps + 1));
      expect(result.cancelled, isFalse);
      expect(result.success, isTrue);
    });
  }

  test('a stopped thumbnail shows the new frame', () async {
    final stabilizer = stabilizerFor('face');
    final frame = await framePath();
    final thumbnail = File(FaceStabilizer.getStabThumbnailPath(frame));
    await thumbnail.parent.create(recursive: true);
    await thumbnail.writeAsBytes([1]);
    pool.killAll();
    final bytes = _photo(2000, 1500);
    final done = stabilizer.createStabThumbnail(frame, imageBytes: bytes);
    var isDone = false;
    unawaited(done.whenComplete(() => isDone = true));
    while (!isDone) {
      IsolateManager.instance.killAll();
      await Future<void>.delayed(Duration.zero);
    }
    expect(await thumbnail.readAsBytes(), bytes);
  });

  testWidgets('choosing another face says that it was stopped', (tester) async {
    await tester.runAsync(() async {
      for (var i = 0; i < IsolatePool.workerCount; i++) {
        keepWorkerBusy();
      }
      await tester.pumpWidget(
        MaterialApp(
          home: StabDiffFacePage(
            projectId: projectId,
            imageTimestamp: timestamp,
            reloadImagesInGallery: () async {},
            stabCallback: () {},
            userRanOutOfSpaceCallback: () {},
          ),
        ),
      );
      await stopWhen(() => pool.queueLength > 0);
      await pumpEventQueue();
    });
    await tester.pump();
    expect(find.text('Failed to decode image.'), findsOneWidget);
  });

  test('not stopped', () async {
    final result = await stabilize(stabilizerFor('face', [[], [], [], _faces]));
    expect(result.success, isTrue);
    expect(File(await framePath()).existsSync(), isTrue);
    expect(StabUtils.opWarps, 1);
  });

  test('stopped by a run elsewhere: no mirrored frame', () async {
    final result = await stabilize(
      stabilizerFor('face'),
      stopped: stopWhen(() => pool.busyWorkers > 0),
      isOwnRun: false,
    );
    await expectStopped(result, 'face');
  });

  test('a run elsewhere starts and is stopped: no mirrored frame', () async {
    pool.killAll();
    final stabilizer = stabilizerFor('face', [[], _faces]);
    stabilizer.onLook = (look) async {
      if (look == 1) await pool.initialize();
      if (look == 2) stop();
    };
    final result = await stabilize(stabilizer, isOwnRun: false);
    expect(stabilizer.looks, 2, reason: 'turned once more');
    await expectStopped(result, 'face');
  });

  test('the decoded photo is dropped by a run elsewhere', () async {
    final stabilizer = stabilizerFor('face');
    stabilizer.onLook = (look) async {
      if (look == 1) await pool.clearMatCache();
    };
    final result = await stabilize(stabilizer, isOwnRun: false);
    expect(result.success, isTrue);
    expect(stabilizer.looks, 1, reason: 'mirrored');
  });
}

Future<void> _until(bool Function() isReached) async {
  final waited = Stopwatch()..start();
  while (!isReached()) {
    // Must not go on into the next test.
    if (waited.elapsed > const Duration(seconds: 25)) fail('Not reached');
    await Future<void>.delayed(Duration.zero);
  }
}

Uint8List _photo(int width, int height) {
  final mat = cv.Mat.zeros(height, width, cv.MatType.CV_8UC3);
  cv.randu(mat, cv.Scalar.all(0), cv.Scalar.all(255));
  final bytes = cv.imencode('.jpg', mat).$2;
  mat.dispose();
  return bytes;
}

const _offGoal = Point<double>(0, 40);

final _faces = [
  FaceLike(
    boundingBox: const Rect.fromLTRB(750, 500, 1250, 1000),
    leftEye: const Point(900, 700),
    rightEye: const Point(1100, 700),
  ),
];

/// Works on projects of any type without their models: looking at the photo
/// gives [faces], one after the other and then the last again.
class _Stabilizer extends FaceStabilizer {
  _Stabilizer(
    super.projectId,
    this.type,
    this.detector,
    this.faces,
    super.onFullDisk,
    StabilizationSettings settings,
  ) : super(settings: settings);

  final String type;
  final _FaceDetector detector;
  final List<List<FaceLike>> faces;
  FutureOr<void> Function(int look)? onLook;

  /// The photo that is looked at.
  Uint8List? photo;
  int looks = 0;

  @override
  Future<void> initializeProjectSettings() async {
    await super.initializeProjectSettings();
    projectType = type;
    // Every frame turns out right.
    detector.inFrame = [
      _Face(
        Size(canvasWidth.toDouble(), canvasHeight.toDouble()),
        Point(leftEyeXGoal, bothEyesYGoal),
        Point(rightEyeXGoal, bothEyesYGoal),
      ),
    ];
  }

  @override
  Future<List<dynamic>?> getFacesFromRawPhotoPath(
    String rawPhotoPath,
    int width, {
    bool filterByFaceSize = true,
    Uint8List? cvBytes,
  }) async {
    looks++;
    photo = cvBytes;
    await onLook?.call(looks);
    return faces[min(looks, faces.length) - 1];
  }
}

class _Face implements fdl.Face {
  const _Face(this.originalSize, this.leftEye, this.rightEye);

  @override
  final Size originalSize;
  final Point<double> leftEye;
  final Point<double> rightEye;

  @override
  fdl.BoundingBox get boundingBox => fdl.BoundingBox.ltrb(
    leftEye.x,
    leftEye.y - 50,
    rightEye.x,
    leftEye.y + 50,
  );

  @override
  fdl.FaceLandmarks get landmarks => fdl.FaceLandmarks({
    fdl.FaceLandmarkType.leftEye: fdl.Point(leftEye.x, leftEye.y),
    fdl.FaceLandmarkType.rightEye: fdl.Point(rightEye.x, rightEye.y),
  });

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FaceDetector implements fdl.FaceDetector {
  List<fdl.Face> inFrame = [];
  bool hasFaces = true;
  void Function()? onFrame;

  /// Found in the photo itself, one look after the other.
  List<List<fdl.Face>>? inPhoto;
  int looks = 0;

  List<fdl.Face> _look() {
    onFrame?.call();
    return hasFaces ? inFrame : [];
  }

  @override
  bool get isReady => true;

  @override
  Future<void> dispose() async {}

  @override
  Future<List<fdl.Face>> detectFacesFromMatBytes(
    Uint8List bytes, {
    required int width,
    required int height,
    int matType = 16,
    fdl.FaceDetectionMode mode = fdl.FaceDetectionMode.full,
  }) async {
    return _look();
  }

  @override
  Future<List<fdl.Face>> detectFacesFromBytes(
    Uint8List imageBytes, {
    fdl.FaceDetectionMode mode = fdl.FaceDetectionMode.full,
  }) async {
    final found = inPhoto;
    return found == null || looks >= found.length ? _look() : found[looks++];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
