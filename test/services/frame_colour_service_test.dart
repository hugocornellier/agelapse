import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/face_stabilizer.dart';
import 'package:agelapse/services/frame_colour_service.dart';
import 'package:agelapse/services/isolate_pool.dart';
import 'package:agelapse/services/log_service.dart';
import 'package:agelapse/services/stabilization_service.dart';
import 'package:agelapse/services/stabilization_state.dart';
import 'package:agelapse/services/thumbnail_service.dart';
import 'package:agelapse/services/video_compile_coordinator.dart';
import 'package:agelapse/utils/colour_profile.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/gallery_photo_operations.dart';
import 'package:agelapse/utils/project_utils.dart';
import 'package:agelapse/utils/stabilizer_utils/stabilizer_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:opencv_dart/opencv_dart.dart' as cv;
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../full_disk.dart';
import '../open_files.dart';

/// The repair of the frames of a project from 2.8.0 or before.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final service = FrameColourService.instance;
  final frameSpace = frameColourFor(ColourProfile.displayP3);
  final photo = File(
    'assets/test_fixtures/sample_cats/day4.jpg',
  ).readAsBytesSync();
  final plainPhoto = File(
    'assets/test_fixtures/sample_cats/day1.jpg',
  ).readAsBytesSync();
  final oldFrame = img.encodePng(img.Image(width: 8, height: 6));
  final oldThumbnail = img.encodeJpg(img.Image(width: 8, height: 6));

  late int projectId;
  late String framesDir;

  File frame(int timestamp) => File(p.join(framesDir, '$timestamp.png'));
  File thumbnail(int timestamp) =>
      File(FaceStabilizer.getStabThumbnailPath(frame(timestamp).path));

  Future<void> addPhotos(int count, {Uint8List? bytes}) async {
    for (var i = 1; i <= count; i++) {
      final timestamp = '${i * 1000}';
      await DB.instance.addPhoto(
        timestamp,
        projectId,
        '.jpg',
        1,
        '$timestamp.jpg',
        'portrait',
      );
      await (await DB.instance.database).update(
        'Photos',
        {'stabilizedPortrait': 1},
        where: 'timestamp = ? AND projectID = ?',
        whereArgs: [timestamp, projectId],
      );
      final raw = File(
        await DirUtils.getRawPhotoPathFromTimestampAndProjectId(
          timestamp,
          projectId,
          fileExtension: '.jpg',
        ),
      );
      await raw.parent.create(recursive: true);
      await raw.writeAsBytes(bytes ?? photo);
      await frame(i * 1000).parent.create(recursive: true);
      await frame(i * 1000).writeAsBytes(oldFrame);
      await thumbnail(i * 1000).parent.create(recursive: true);
      await thumbnail(i * 1000).writeAsBytes(oldThumbnail);
    }
  }

  Future<String> setting() => DB.instance.getSettingValueByTitle(
    FrameColourService.repairedSetting,
    '$projectId',
  );

  Future<bool> isRepaired(int timestamp) async =>
      await readFileFrameColour(frame(timestamp).path) == frameSpace;

  /// What the log says about one compile. FFmpeg does not have to be there:
  /// what it is asked to do is written down before it starts.
  Future<String> compileLog() async {
    final log = LogService.instance;
    await log.flush();
    final before = (await log.getLogContent()).length;
    await VideoCompileCoordinator.instance.compile(projectId, reason: 'test');
    await log.flush();
    return (await log.getLogContent()).substring(before);
  }

  setUpAll(() async {
    test_config.isTestMode = true;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final docs = await DirUtils.getAppDocumentsDirPath();
    // Never anywhere near the user's real data.
    expect(p.isWithin(Directory.systemTemp.path, docs), isTrue);
    await DB.instance.createTablesIfNotExist();
    await LogService.instance.initialize();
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
    projectId = await DB.instance.addProject('P', 'face', 1);
    for (final (title, value) in [
      ('project_orientation', 'portrait'),
      ('auto_compile_video', 'false'),
    ]) {
      await DB.instance.setSettingByTitle(title, value, '$projectId');
    }
    framesDir = p.join(
      await DirUtils.getStabilizedDirPath(projectId),
      'portrait',
    );
  });

  for (final (name, change) in [
    (
      'a new start of the stabilization',
      () =>
          DB.instance.resetStabilizationStatusForProject(projectId, 'portrait'),
    ),
    (
      'the end of a project',
      () async {
        await ProjectUtils.deleteProject(projectId);
        final dir = Directory(await DirUtils.getProjectDirPath(projectId));
        expect(await dir.exists(), isFalse);
      },
    ),
    (
      'the end of a photo',
      () async {
        await DB.instance.softDeletePhoto(1000, projectId);
        await ProjectUtils.permanentlyDeleteImage(File('1000.jpg'), projectId);
      },
    ),
    (
      'a new date',
      () => GalleryPhotoOperations.changePhotoDate(
        oldTimestamp: '1000',
        newTimestamp: '5000',
        projectId: projectId,
      ),
    ),
  ]) {
    test('$name leaves no thumbnail that is still being written', () async {
      await addPhotos(1);
      final isWritten = Completer<void>();
      unawaited(ThumbnailService.instance.track(isWritten.future));
      final changed = change();
      await Future.any([
        changed,
        Future<void>.delayed(const Duration(seconds: 1)),
      ]);
      await thumbnail(1000).create(recursive: true);
      isWritten.complete();
      await changed;
      expect(await frame(1000).exists(), isFalse);
      expect(await thumbnail(1000).exists(), isFalse);
    });
  }

  test('the thumbnail of a frame counts as still being written', () async {
    await addPhotos(1);
    await thumbnail(1000).delete();
    unawaited(
      FaceStabilizer(projectId, () {}).createStabThumbnail(frame(1000).path),
    );
    await ThumbnailService.instance.waitForWrites();
    expect(await thumbnail(1000).exists(), isTrue);
  });

  test('says how many photos are done', () async {
    await addPhotos(6);
    final progress = <(int, int)>[];
    Future<bool> repair() => service.repairProject(
      projectId,
      isCancelled: () => false,
      onProgress: (done, total) => progress.add((done, total)),
    );
    expect(await repair(), isTrue);
    expect(progress.first, (0, 6));
    expect(progress.last, (6, 6));
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i].$1, greaterThanOrEqualTo(progress[i - 1].$1));
    }
    for (var i = 1; i <= 6; i++) {
      expect(await isRepaired(i * 1000), isTrue);
    }
    expect(await setting(), 'true');

    progress.clear();
    expect(await repair(), isTrue);
    expect(progress, isEmpty);
  });

  test(
    'repairs all that belongs to a photo, and asks for a new video',
    () async {
      await addPhotos(2);
      final landscape = File(
        p.join(p.dirname(framesDir), 'landscape', '1000.png'),
      );
      final rawThumbnail = File(
        p.join(await DirUtils.getThumbnailDirPath(projectId), '1000.jpg'),
      );
      for (final (file, bytes) in [
        (landscape, oldFrame),
        (rawThumbnail, oldThumbnail),
      ]) {
        await file.parent.create(recursive: true);
        await file.writeAsBytes(bytes);
      }
      // One in Recently Deleted can come back.
      expect(await DB.instance.softDeletePhoto(2000, projectId), 1);
      await DB.instance.setNewVideoNotNeeded(projectId);

      expect(
        await service.repairProject(projectId, isCancelled: () => false),
        isTrue,
      );
      expect(await isRepaired(1000), isTrue);
      expect(await isRepaired(2000), isTrue);
      expect(await readFileFrameColour(landscape.path), frameSpace);
      for (final file in [rawThumbnail, thumbnail(1000), thumbnail(2000)]) {
        expect((await readFileColourProfile(file.path)).isDisplayP3, isTrue);
      }
      expect(await DB.instance.getNewVideoNeeded(projectId), isNot(0));
    },
  );

  test('one at a time, and the next goes on when one is cancelled', () async {
    await addPhotos(8);
    final callers = <int>{};
    final results = await Future.wait([
      for (var i = 0; i < 4; i++)
        service.repairProject(
          projectId,
          isCancelled: () => i == 0 && callers.isNotEmpty,
          onProgress: (_, _) => callers.add(i),
        ),
    ]);
    expect(results, everyElement(isTrue));
    // The others find that it is done.
    expect(callers, hasLength(2));
    for (var i = 1; i <= 8; i++) {
      expect(await isRepaired(i * 1000), isTrue);
    }
    expect(await setting(), 'true');
  });

  // Their colours were right, but the border of a 16 bit frame was near black.
  test('repairs only the 16 bit frames of sRGB photos', () async {
    await DB.instance.setSettingByTitle(
      'background_color',
      '#1E3A8A',
      '$projectId',
    );
    await addPhotos(2, bytes: plainPhoto);
    const width = 30, height = 20;
    final mat = cv.Mat.zeros(height, width, cv.MatType.CV_16UC3);
    final pixels = Uint16List.sublistView(mat.data);
    for (var i = 0; i < width * height; i++) {
      pixels.setAll(
        i * 3,
        i % width < 10 ? [138, 58, 30] : [30000, 20000, 10000],
      );
    }
    await frame(1000).writeAsBytes(cv.imencode('.png', mat).$2);
    mat.dispose();

    expect(
      await service.repairProject(projectId, isCancelled: () => false),
      isTrue,
    );
    final after = cv.imdecode(
      await frame(1000).readAsBytes(),
      cv.IMREAD_UNCHANGED,
    );
    final colours = Uint16List.sublistView(after.data);
    expect(colours.sublist(0, 3), [138 * 257, 58 * 257, 30 * 257]);
    expect(colours.sublist(20 * 3, 21 * 3), [30000, 20000, 10000]);
    after.dispose();
    expect(await frame(2000).readAsBytes(), oldFrame);
    expect(await thumbnail(2000).readAsBytes(), oldThumbnail);
    expect(await setting(), 'true');
  });

  test('says nothing when no frame needs it', () async {
    await addPhotos(2, bytes: plainPhoto);
    expect(
      await service.repairProject(
        projectId,
        isCancelled: () => false,
        onProgress: (_, _) => fail('There is nothing to do'),
      ),
      isTrue,
    );
    expect(await setting(), 'true');
  });

  test('goes on where it was cancelled', () async {
    await addPhotos(12);
    var isCancelled = false;
    expect(
      await service.repairProject(
        projectId,
        isCancelled: () => isCancelled,
        onProgress: (_, _) => isCancelled = true,
      ),
      isTrue,
    );
    expect(await isRepaired(12000), isFalse);
    expect(await setting(), 'false');

    expect(
      await service.repairProject(projectId, isCancelled: () => false),
      isTrue,
    );
    expect(await isRepaired(12000), isTrue);
    expect(await setting(), 'true');
  });

  test('tries a frame that it could not repair again', () async {
    await addPhotos(3);
    final broken = [1, 2, 3];
    await frame(2000).writeAsBytes(broken);
    Future<bool> repair() =>
        service.repairProject(projectId, isCancelled: () => false);
    expect(await repair(), isTrue);
    expect(await setting(), '2000');
    expect(await frame(2000).readAsBytes(), broken);
    expect(await isRepaired(1000), isTrue);
    expect(await isRepaired(3000), isTrue);

    await frame(2000).writeAsBytes(oldFrame);
    expect(await repair(), isTrue);
    expect(await isRepaired(2000), isTrue);
    expect(await setting(), 'true');
  });

  // Stopping a stabilization kills the workers. One that has a frame open then
  // never closes it, and Windows keeps that frame from being replaced.
  test('has no frame open in a worker that can be killed', () async {
    await addPhotos(8);
    final pool = IsolatePool.instance;
    await pool.initialize();
    final timer = Timer.periodic(Duration.zero, (_) => pool.killAll());
    addTearDown(timer.cancel);
    expect(
      await service.repairProject(projectId, isCancelled: () => false),
      isTrue,
    );
    for (var i = 1; i <= 8; i++) {
      expect(await isRepaired(i * 1000), isTrue);
    }
    expect(await setting(), 'true');
    await deleteWithNoneOpen(Directory(framesDir));
  });

  // A video needs every frame to say what it is, so one is called sRGB then.
  test('repairs a photo whose file comes back after a video', () async {
    await addPhotos(3);
    final raw = File(
      await DirUtils.getRawPhotoPathFromTimestampAndProjectId(
        '2000',
        projectId,
        fileExtension: '.jpg',
      ),
    );
    final bytes = await raw.readAsBytes();
    await raw.delete();
    Future<bool> repair() =>
        service.repairProject(projectId, isCancelled: () => false);
    expect(await repair(), isTrue);
    expect(await isRepaired(1000), isTrue);
    expect(await readFileFrameColour(frame(2000).path), isNull);
    expect(await setting(), '2000');

    final isP3 = frameSpace == FrameColour.displayP3;
    final video = await service.prepareForVideo([
      for (final timestamp in [1000, 2000, 3000]) frame(timestamp).path,
    ], isCancelled: () => false);
    expect(video?.hasDisplayP3, isP3);
    expect(
      await readFileFrameColour(frame(2000).path),
      isP3 ? FrameColour.srgb : isNull,
    );

    await raw.writeAsBytes(bytes);
    expect(await repair(), isTrue);
    expect(await isRepaired(2000), isTrue);
    expect(
      (await readFileColourProfile(thumbnail(2000).path)).isDisplayP3,
      isTrue,
    );
    expect(await setting(), 'true');
  });

  test('finds a photo whose date was changed meanwhile', () async {
    await addPhotos(3);
    final raw = await DirUtils.getRawPhotoPathFromTimestampAndProjectId(
      '2000',
      projectId,
      fileExtension: '.jpg',
    );
    Future<bool> repair() =>
        service.repairProject(projectId, isCancelled: () => false);
    var isChanged = false;
    await IOOverrides.runWithIOOverrides(
      repair,
      _WhenOpened(frame(2000).path, () {
        if (isChanged) return;
        isChanged = true;
        for (final file in [File(raw), frame(2000), thumbnail(2000)]) {
          file.renameSync(
            p.join(file.parent.path, '2500${p.extension(file.path)}'),
          );
        }
      }),
    );
    expect(isChanged, isTrue);
    expect(
      await DB.instance.updatePhotoTimestamp('2000', '2500', projectId),
      isNotNull,
    );
    expect(await isRepaired(2500), isFalse);
    expect(await setting(), '2000');

    expect(await repair(), isTrue);
    expect(await isRepaired(2500), isTrue);
    expect(await setting(), 'true');
  });

  test('removes what a repair that was cut off left', () async {
    await addPhotos(1);
    final rawThumbnail = p.join(
      await DirUtils.getThumbnailDirPath(projectId),
      '1000.jpg',
    );
    await File(rawThumbnail).parent.create(recursive: true);
    // Also when all frames are repaired already.
    await DB.instance.setSettingByTitle(
      FrameColourService.repairedSetting,
      'true',
      projectId.toString(),
    );
    Future<bool> repair() =>
        service.repairProject(projectId, isCancelled: () => false);
    final now = DateTime.now().microsecondsSinceEpoch;
    final paths = [frame(1000).path, thumbnail(1000).path, rawThumbnail];
    for (final path in paths) {
      File('$path.1700000000000000.tmp').writeAsBytesSync([1]);
      // Someone may still be writing this one.
      File('$path.$now.tmp').writeAsBytesSync([1]);
    }
    expect(await repair(), isTrue);
    for (final path in paths) {
      final leftover = File('$path.1700000000000000.tmp');
      expect(leftover.existsSync(), isFalse, reason: path);
      expect(File('$path.$now.tmp').existsSync(), isTrue, reason: path);
      // Once is enough: it lists every file of the project.
      leftover.writeAsBytesSync([1]);
    }
    expect(await repair(), isTrue);
    for (final path in paths) {
      final leftover = File('$path.1700000000000000.tmp');
      expect(leftover.existsSync(), isTrue, reason: path);
    }
  });

  // Who has the old file open still sees all of it: it was not written into.
  test('frames and thumbnails are replaced whole', () async {
    await addPhotos(1);
    final path = frame(1000).path;
    final jpg = p.setExtension(path, '.jpg');
    final jpgWithoutPool = p.join(framesDir, '2000.jpg');
    for (final path in [jpg, jpgWithoutPool]) {
      File(path).writeAsBytesSync(oldThumbnail);
    }
    final bytes = img.encodePng(img.Image(width: 80, height: 60));
    for (final (file, write) in <(String, Future<void> Function())>[
      (path, () => FaceStabilizer.saveBytesToPngFile(bytes, path)),
      (
        thumbnail(1000).path,
        () => FaceStabilizer(
          projectId,
          () {},
        ).createStabThumbnail(path, imageBytes: bytes),
      ),
      (
        jpg,
        () async {
          await IsolatePool.instance.initialize();
          await StabUtils.writeImagesBytesToJpgFile(bytes, jpg);
        },
      ),
      (
        jpgWithoutPool,
        () async {
          IsolatePool.instance.killAll();
          await StabUtils.writeImagesBytesToJpgFile(bytes, jpgWithoutPool);
        },
      ),
    ]) {
      final before = File(file).readAsBytesSync();
      final reader = File(file).openSync();
      await write();
      expect(reader.readSync(1 << 20), before, reason: file);
      reader.closeSync();
      expect(img.decodeImage(File(file).readAsBytesSync())!.width, isNot(8));
    }
    expect(
      Directory(framesDir).listSync().map((e) => p.basename(e.path)),
      unorderedEquals(['1000.png', '1000.jpg', '2000.jpg', 'thumbnails']),
    );
  }, skip: Platform.isWindows ? 'It has to write into an open file' : false);

  group('when the disk is full', () {
    Future<T> withFullThumbnail<T>(Future<T> Function() body) {
      final full = thumbnail(1000).path;
      return withFullDisk((path) => path.startsWith(full), body);
    }

    test('stops, and does it again later', () async {
      await addPhotos(12);
      expect(
        await withFullThumbnail(
          () => service.repairProject(projectId, isCancelled: () => false),
        ),
        isFalse,
      );
      expect(await frame(1000).readAsBytes(), oldFrame);
      expect(await thumbnail(1000).readAsBytes(), oldThumbnail);
      expect(await isRepaired(12000), isFalse);
      expect(await setting(), 'false');

      expect(
        await service.repairProject(projectId, isCancelled: () => false),
        isTrue,
      );
      expect(await isRepaired(1000), isTrue);
      expect(await isRepaired(12000), isTrue);
      expect(
        await readFileColourProfile(thumbnail(1000).path),
        isA<ColourProfile>().having((p) => p.isDisplayP3, 'P3', isTrue),
      );
      expect(await setting(), 'true');
    });

    test('no video is made of frames that could not be marked', () async {
      final dir = await Directory.systemTemp.createTemp('frames');
      addTearDown(() => dir.delete(recursive: true));
      await File(
        p.join(dir.path, '1000.png'),
      ).writeAsBytes(tagFrame(oldFrame, FrameColour.displayP3));
      Future<bool?> prepare() async => (await service.prepareForVideo([
        for (final f in dir.listSync()) f.path,
      ], isCancelled: () => false))?.hasDisplayP3;
      expect(await prepare(), frameSpace == FrameColour.displayP3);

      // The workers have the real disk. This name is too long for a file next
      // to it, and their error has the text of a full disk because of it.
      final name = 'no space left on device'.padRight(245, '-');
      await File(p.join(dir.path, '$name.png')).writeAsBytes(
        frameSpace == FrameColour.displayP3
            ? oldFrame
            : tagFrame(oldFrame, FrameColour.displayP3),
      );
      await File(
        p.join(dir.path, '1000.png'),
      ).writeAsBytes(tagFrame(oldFrame, FrameColour.displayP3));
      expect(await prepare(), isNull);
    });

    test('a stabilization says so and stops', () async {
      await addPhotos(2);
      final stabilization = StabilizationService.instance;
      final states = <StabilizationState>[];
      final listener = stabilization.progressStream.listen(
        (progress) => states.add(progress.state),
      );
      var saidSo = 0;
      final result = await withFullThumbnail(
        () => stabilization.startStabilization(
          projectId,
          onUserRanOutOfSpace: () => saidSo++,
        ),
      );
      await pumpEventQueue();
      await listener.cancel();
      expect(result, isFalse);
      expect(saidSo, 1);
      expect(states, contains(StabilizationState.cancelled));
      expect(states, isNot(contains(StabilizationState.compilingVideo)));
      expect(stabilization.state, StabilizationState.idle);
    });

    test('a compile says so and stops', () async {
      await addPhotos(2);
      expect(
        await withFullThumbnail(
          () => VideoCompileCoordinator.instance.compile(
            projectId,
            reason: 'test',
          ),
        ),
        CompileOutcome.diskFull,
      );
    });

    test('a compile that cannot mark the frames says so too', () async {
      final temp = await Directory.systemTemp.createTemp('frames');
      addTearDown(() => temp.delete(recursive: true));
      // As above: the workers fail because of a name that is too long, and
      // their error has the text of a full disk, here from the folder.
      final docs = Directory(p.join(temp.path, 'no space left on device'));
      await docs.create();
      final outcome = await IOOverrides.runWithIOOverrides(() async {
        framesDir = p.join(
          await DirUtils.getStabilizedDirPath(projectId),
          'portrait',
        );
        expect(p.isWithin(docs.path, framesDir), isTrue);
        await addPhotos(2);
        await DB.instance.setSettingByTitle(
          FrameColourService.repairedSetting,
          'true',
          '$projectId',
        );
        final marked = tagFrame(oldFrame, FrameColour.displayP3);
        await frame(1000).writeAsBytes(marked);
        await frame(2000).delete();
        await File(
          p.join(framesDir, '${'2000'.padLeft(245, '0')}.png'),
        ).writeAsBytes(frameSpace == FrameColour.displayP3 ? oldFrame : marked);
        return VideoCompileCoordinator.instance.compile(
          projectId,
          reason: 'test',
        );
      }, _TempIn(docs));
      expect(outcome, CompileOutcome.diskFull);
    });
  });

  test('a stabilization shows the progress, and ends', () async {
    await addPhotos(4);
    final stabilization = StabilizationService.instance;
    final shown = <String?>[];
    final listener = stabilization.progressStream.listen(
      (progress) => shown.add(progress.colourProgress),
    );
    expect(await stabilization.startStabilization(projectId), isTrue);
    await pumpEventQueue();
    await listener.cancel();
    expect(shown.first, '0 of 4');
    expect(shown, contains('4 of 4'));
    expect(shown.last, isNull);
    expect(stabilization.state, StabilizationState.idle);
    expect(await setting(), 'true');
  });

  test('a stabilization with nothing after the colours ends', () async {
    await addPhotos(1);
    await frame(1000).writeAsBytes([1, 2, 3]);
    await DB.instance.setNewVideoNotNeeded(projectId);
    final stabilization = StabilizationService.instance;
    final states = <StabilizationState>[];
    final listener = stabilization.progressStream.listen(
      (progress) => states.add(progress.state),
    );
    expect(await stabilization.startStabilization(projectId), isTrue);
    await pumpEventQueue();
    await listener.cancel();
    expect(states.toSet().toList(), [
      StabilizationState.preparing,
      StabilizationState.idle,
    ]);
    expect(stabilization.state, StabilizationState.idle);
  });

  test('a compile passes the progress on', () async {
    await addPhotos(3);
    final progress = <(int, int)>[];
    // No video comes out of it: there is no FFmpeg here.
    await VideoCompileCoordinator.instance.compile(
      projectId,
      onColourProgress: (done, total) {
        progress.add((done, total));
        // Before FFmpeg starts.
        if (done == total) {
          VideoCompileCoordinator.instance.cancelAll('test').ignore();
        }
      },
      reason: 'test',
    );
    expect(progress.first, (0, 3));
    expect(progress.last, (3, 3));
  });

  test('a video says that it has the colours of BT.709', () async {
    await addPhotos(1);
    expect(
      await compileLog(),
      contains('-color_primaries bt709 -color_trc bt709 -colorspace bt709'),
    );
  });

  test('a video is made for all its frames, not only the first', () async {
    await addPhotos(3);
    await DB.instance.setSettingByTitle(
      FrameColourService.repairedSetting,
      'true',
      '$projectId',
    );
    await frame(3000).writeAsBytes(
      tagFrame(
        img.encodePng(
          img.Image(
            width: 8,
            height: 6,
            format: img.Format.uint16,
            numChannels: 4,
          ),
        ),
        frameSpace,
      ),
    );
    expect(
      await compileLog(),
      contains(
        'Frames: rgba64, displayP3=${frameSpace == FrameColour.displayP3}',
      ),
    );
  });
}

final class _TempIn extends IOOverrides {
  _TempIn(this.dir);

  final Directory dir;

  @override
  Directory getSystemTempDirectory() => dir;
}

final class _WhenOpened extends IOOverrides {
  _WhenOpened(this.path, this.then);

  final String path;
  final void Function() then;

  @override
  File createFile(String path) {
    if (path == this.path) then();
    return super.createFile(path);
  }
}
