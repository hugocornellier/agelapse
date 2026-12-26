import 'dart:io';
import 'dart:math';

import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/image_processor.dart';
import 'package:agelapse/services/project_folder_sync_service.dart';
import 'package:agelapse/services/settings_cache.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/gallery_utils.dart';
import 'package:agelapse/utils/linked_source_utils.dart';
import 'package:agelapse/utils/project_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Photos the user imported by hand from the linked folder.
///
/// The folder sync must know them by their relative path. On Windows that path
/// used to be stored with "\" for a subfolder, while the sync looks for "/".
/// And on every system the sync used to import them again once they were in
/// Recently Deleted.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final sync = ProjectFolderSyncService.instance;
  final random = Random(7);
  late Directory linked;
  late int projectId;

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
    final docs = await DirUtils.getAppDocumentsDirPath();
    if (p.isWithin(Directory.systemTemp.path, docs)) {
      try {
        await (await DB.instance.database).close();
      } catch (_) {}
      await Directory(docs).delete(recursive: true);
    }
  });

  setUp(() async {
    linked = await Directory.systemTemp.createTemp('linked_subfolder_');
    projectId = await DB.instance.addProject('Linked', 'face', 1700000000000);
    await LinkedSourceUtils.persistDesktopFolderSelection(
      projectId,
      linked.path,
    );
  });

  tearDown(() async {
    await sync.stopWatching();
    await linked.delete(recursive: true);
  });

  /// Writes a photo no other photo looks like. Two ".bmp" photos of one
  /// [width] have the same size in bytes.
  Future<File> writePhoto(List<String> parts, {int width = 120}) async {
    final image = img.Image(width: width, height: 160);
    for (final pixel in image) {
      pixel.setRgb(
        random.nextInt(256),
        random.nextInt(256),
        random.nextInt(256),
      );
    }
    final file = File(p.joinAll([linked.path, ...parts]));
    await file.parent.create(recursive: true);
    return file.writeAsBytes(
      p.extension(file.path) == '.bmp'
          ? img.encodeBmp(image)
          : img.encodePng(image),
    );
  }

  /// Imports [file] the way the import page does.
  Future<void> importByHand(File file) async {
    final ok = await ImageProcessor(
      imagePath: file.path,
      projectId: projectId,
      activeProcessingDateNotifier: ValueNotifier(''),
    ).process();
    expect(ok, isTrue);
  }

  Future<(SyncResult, List<SyncState>)> runSync() async {
    final states = <SyncState>[];
    final sub = sync.stateStream.listen(states.add);
    final watch = Stopwatch()..start();
    final result = await sync.runStartupSync(
      projectId,
      await SettingsCache.initialize(projectId),
    );
    final ms = watch.elapsedMilliseconds;
    await sync.stopWatching();
    await pumpEventQueue();
    await sub.cancel();
    // ignore: avoid_print
    print(
      'SYNC ${Platform.operatingSystem} ${ms}ms scanned=${result.filesScanned} '
      'imported=${result.filesImported} skipped=${result.filesSkipped} '
      'errors=${result.errors} states=${states.map((s) => s.name).toList()}',
    );
    return (result, states);
  }

  Future<List<Map<String, dynamic>>> photos() async {
    final rows = await DB.instance.getPhotosByProjectID(projectId);
    // ignore: avoid_print
    print('ROWS ${rows.map((r) => r['sourceRelativePath']).toList()}');
    return rows;
  }

  test('the sync knows photos imported from a subfolder', () async {
    for (final name in ['a.png', 'b.png', 'c.png']) {
      await importByHand(await writePhoto(['2024', 'May', name]));
    }
    for (var round = 0; round < 2; round++) {
      final (result, states) = await runSync();
      expect(await photos(), hasLength(3));
      expect(result.filesSkipped, 3);
      expect(states, isNot(contains(SyncState.importing)));
    }
  });

  test('a photo edited in its subfolder does not come in twice', () async {
    final file = await writePhoto(['2024', 'a.png']);
    await importByHand(file);
    await writePhoto(['2024', 'a.png']);
    final (result, _) = await runSync();
    expect(result.filesImported, 0);
    expect(await photos(), hasLength(1));
  });

  test('only Windows turns a backslash into a separator', () {
    expect(
      LinkedSourceUtils.relativePathForDatabase(r'2024\May\a.png'),
      Platform.isWindows ? '2024/May/a.png' : r'2024\May\a.png',
    );
    expect(
      LinkedSourceUtils.relativePathForDatabase('2024/May/a.png'),
      '2024/May/a.png',
    );
  });

  Future<void> setSource(String relativePath, String filename) async {
    await (await DB.instance.database).update(
      DB.photoTable,
      {'sourceRelativePath': relativePath, 'sourceFilename': filename},
      where: 'projectID = ?',
      whereArgs: [projectId],
    );
  }

  // On every system: the project may have been moved here from Windows.
  test('photos stored by older Windows versions are known again', () async {
    await importByHand(await writePhoto(['2024', 'May', 'a.png']));
    await setSource(r'2024\May\a.png', 'a.png');
    await DB.instance.createTablesIfNotExist();
    final row = (await photos()).single;
    expect(row['sourceRelativePath'], '2024/May/a.png');

    // Known by its path: edited, it still does not come in twice.
    await writePhoto(['2024', 'May', 'a.png']);
    final (result, states) = await runSync();
    expect(result.filesSkipped, 1);
    expect(states, isNot(contains(SyncState.importing)));
    expect(await photos(), hasLength(1));
  });

  test('a backslash in a name is not taken for a folder', () async {
    await importByHand(await writePhoto(['a.png']));
    for (final (stored, filename) in [
      (r'May\a.png', r'May\a.png'),
      (r'2024/May\a.png', r'May\a.png'),
      (r'20\24/a.png', 'a.png'),
    ]) {
      await setSource(stored, filename);
      await DB.instance.createTablesIfNotExist();
      expect((await photos()).single['sourceRelativePath'], stored);
    }
  });

  group('in Recently Deleted', () {
    Future<File> rawOf(Map<String, dynamic> row) async => File(
      await DirUtils.getRawPhotoPathFromTimestampAndProjectId(
        row['timestamp'] as String,
        projectId,
        fileExtension: row['fileExtension'] as String?,
      ),
    );

    /// Moves the only photo of the project to Recently Deleted.
    Future<File> trash() async {
      final raw = await rawOf((await photos()).single);
      expect(await ProjectUtils.deleteImage(raw, projectId), isTrue);
      return raw;
    }

    Future<void> expectStaysAway() async {
      for (var round = 0; round < 2; round++) {
        final (result, states) = await runSync();
        expect(result.filesImported, 0);
        expect(states, isNot(contains(SyncState.importing)));
        expect(await photos(), isEmpty);
      }
    }

    /// The date a file gets that is written now, clear of the clock's steps.
    Future<void> writtenLater(File file) =>
        file.setLastModified(DateTime.now().add(const Duration(minutes: 1)));

    for (final parts in [
      ['a.png'],
      ['2024', 'May', 'a.png'],
    ]) {
      test('${parts.join('/')} stays away until it is restored', () async {
        final file = await writePhoto(parts);
        await importByHand(file);
        final raw = await trash();
        await expectStaysAway();
        expect(file.existsSync(), isTrue);

        expect(
          await ProjectUtils.restoreImage(
            p.basenameWithoutExtension(raw.path),
            projectId,
          ),
          RestoreOutcome.success,
        );
        await runSync();
        expect(await photos(), hasLength(1));
      });
    }

    test('a photo the import copied into the folder stays away', () async {
      final elsewhere = await Directory.systemTemp.createTemp('elsewhere_');
      addTearDown(() => elsewhere.delete(recursive: true));
      final file = await writePhoto(['b.png']);
      await importByHand(await file.rename(p.join(elsewhere.path, 'b.png')));
      expect(file.existsSync(), isTrue);
      await trash();
      await expectStaysAway();
    });

    test('it can still be imported again by hand', () async {
      final file = await writePhoto(['a.png']);
      await importByHand(file);
      await trash();
      await importByHand(file);
      await runSync();
      expect(await photos(), hasLength(1));
    });

    test('edited before it was deleted, it stays away', () async {
      final file = await writePhoto(['a.png']);
      await importByHand(file);
      await writePhoto(['a.png'], width: 130);
      final raw = await trash();
      await expectStaysAway();

      // Not the file that was imported: kept, and still not imported.
      expect(
        await ProjectUtils.permanentlyDeleteImage(raw, projectId),
        PermDeleteOutcome.filesPartiallyRemain,
      );
      expect(file.existsSync(), isTrue);
      await expectStaysAway();
    });

    test('a new photo saved under its name comes in', () async {
      final file = await writePhoto(['a.png']);
      await importByHand(file);
      await trash();
      await writtenLater(await writePhoto(['a.png'], width: 130));
      final (result, _) = await runSync();
      expect(result.filesImported, 1);
      expect(await photos(), hasLength(1));
    });

    test('a new photo of the same size is not deleted with it', () async {
      final file = await writePhoto(['a.bmp']);
      await importByHand(file);
      final size = file.lengthSync();
      final raw = await trash();
      await writtenLater(await writePhoto(['a.bmp']));
      expect(file.lengthSync(), size);
      expect(
        await ProjectUtils.permanentlyDeleteImage(raw, projectId),
        PermDeleteOutcome.success,
      );
      expect(file.existsSync(), isTrue);
      final (result, _) = await runSync();
      expect(result.filesImported, 1);
    });

    test('deleted for good, its name is free again', () async {
      final file = await writePhoto(['2024', 'a.png']);
      await importByHand(file);
      final raw = await trash();
      expect(
        await ProjectUtils.permanentlyDeleteImage(raw, projectId),
        PermDeleteOutcome.success,
      );
      expect(file.existsSync(), isFalse);
      await expectStaysAway();
      await writePhoto(['2024', 'a.png']);
      final (result, _) = await runSync();
      expect(result.filesImported, 1);
    });

    test('after its 30 days the original is kept and stays away', () async {
      final file = await writePhoto(['2024', 'a.png']);
      await importByHand(file);
      final bytes = file.readAsBytesSync();
      final raw = await trash();
      final db = await DB.instance.database;
      Future<int> rows() async => (await db.query(
        DB.photoTable,
        where: 'projectID = ?',
        whereArgs: [projectId],
      )).length;
      await db.update(
        DB.photoTable,
        {
          'deletedAt': DateTime.now()
              .subtract(const Duration(days: 31))
              .millisecondsSinceEpoch,
        },
        where: 'projectID = ?',
        whereArgs: [projectId],
      );
      expect(await rows(), 1);

      expect(await ProjectUtils.purgeExpiredDeletedImages(), 1);
      expect(await rows(), 0);
      expect(raw.existsSync(), isFalse);
      expect(file.readAsBytesSync(), bytes);
      await expectStaysAway();
      expect(await ProjectUtils.purgeExpiredDeletedImages(), 0);
    });

    test('deleted for good while the folder is away, it stays away', () async {
      await importByHand(await writePhoto(['2024', 'a.png']));
      final raw = await trash();
      final away = await linked.rename('${linked.path}_away');
      await ProjectUtils.permanentlyDeleteImage(raw, projectId);
      await away.rename(linked.path);
      await expectStaysAway();
    });

    test('a camera photo deleted for good stays away', () async {
      final file = await writePhoto(['capture.png']);
      await importByHand(file);
      // As the camera page stores it.
      await (await DB.instance.database).update(
        DB.photoTable,
        {'sourceLocationType': 'camera_capture'},
        where: 'projectID = ?',
        whereArgs: [projectId],
      );
      final raw = await trash();
      await expectStaysAway();
      await ProjectUtils.permanentlyDeleteImage(raw, projectId);
      expect(file.existsSync(), isTrue);
      await expectStaysAway();
    });

    test('one that came back in an older version goes for good', () async {
      final file = await writePhoto(['2024', 'a.png']);
      await importByHand(file);
      final raw = await trash();
      // What the sync of 2.8.0 did.
      expect(
        await GalleryUtils.importXFile(
          XFile(file.path),
          projectId,
          ValueNotifier(''),
          originalFilePath: file.path,
          sourceFilename: 'a.png',
          sourceRelativePath: '2024/a.png',
          sourceLocationType: 'external_linked',
        ),
        isTrue,
      );
      final (result, _) = await runSync();
      expect(result.filesImported, 0);
      expect(await photos(), hasLength(1));

      // The first copy runs out: the second one keeps the original.
      await ProjectUtils.permanentlyDeleteImage(raw, projectId);
      expect(file.existsSync(), isTrue);
      expect(await photos(), hasLength(1));

      await trash();
      await expectStaysAway();
    });
  });
}
