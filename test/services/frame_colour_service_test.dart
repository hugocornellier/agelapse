import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/face_stabilizer.dart';
import 'package:agelapse/services/frame_colour_service.dart';
import 'package:agelapse/services/stabilization_service.dart';
import 'package:agelapse/services/stabilization_state.dart';
import 'package:agelapse/services/video_compile_coordinator.dart';
import 'package:agelapse/utils/colour_profile.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/stabilizer_utils/stabilizer_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../full_disk.dart';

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

  setUpAll(() async {
    test_config.isTestMode = true;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final docs = await DirUtils.getAppDocumentsDirPath();
    // Never anywhere near the user's real data.
    expect(p.isWithin(Directory.systemTemp.path, docs), isTrue);
    await DB.instance.createTablesIfNotExist();
  });

  tearDownAll(() async {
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
    File(jpg).writeAsBytesSync(oldThumbnail);
    final bytes = img.encodePng(img.Image(width: 80, height: 60));
    for (final (file, write) in <(String, Future<Object?> Function())>[
      (path, () => FaceStabilizer.saveBytesToPngFileInIsolate(bytes, path)),
      (
        thumbnail(1000).path,
        () => FaceStabilizer(
          projectId,
          () {},
        ).createStabThumbnail(path, imageBytes: bytes),
      ),
      (jpg, () => StabUtils.writeImagesBytesToJpgFile(bytes, jpg)),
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
      unorderedEquals(['1000.png', '1000.jpg', 'thumbnails']),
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
      Future<bool?> prepare() async {
        final paths = [for (final file in dir.listSync()) file.path];
        final frames = await service.prepareForVideo(
          paths,
          isCancelled: () => false,
        );
        return frames?.hasDisplayP3;
      }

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
