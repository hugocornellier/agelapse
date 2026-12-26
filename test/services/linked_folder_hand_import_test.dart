import 'dart:io';
import 'dart:math';

import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/image_processor.dart';
import 'package:agelapse/services/project_folder_sync_service.dart';
import 'package:agelapse/services/settings_cache.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/linked_source_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Photos the user imported by hand from a subfolder of the linked folder.
/// The folder sync must know them by their relative path. On Windows that path
/// used to be stored with "\", while the sync looks for "/".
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

  /// Writes a photo no other photo looks like.
  Future<File> writePhoto(List<String> parts) async {
    final image = img.Image(width: 120, height: 160);
    for (final pixel in image) {
      pixel.setRgb(
        random.nextInt(256),
        random.nextInt(256),
        random.nextInt(256),
      );
    }
    final file = File(p.joinAll([linked.path, ...parts]));
    await file.parent.create(recursive: true);
    return file.writeAsBytes(img.encodePng(image));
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
}
