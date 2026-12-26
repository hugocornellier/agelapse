import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/utils/dir_utils.dart';

/// Unit tests for DirUtils.
/// Tests directory naming constants and path logic.
void main() {
  group('DirUtils Constants', () {
    test('photosRawDirname is correct', () {
      expect(DirUtils.photosRawDirname, 'photos_raw');
    });

    test('stabilizedDirname is correct', () {
      expect(DirUtils.stabilizedDirname, 'stabilized');
    });

    test('stabilizedWIPDirname is correct', () {
      expect(DirUtils.stabilizedWIPDirname, 'stabilized_wip');
    });

    test('watermarkDirname is correct', () {
      expect(DirUtils.watermarkDirname, 'watermark');
    });

    test('thumbnailDirname is correct', () {
      expect(DirUtils.thumbnailDirname, 'thumbnails');
    });

    test('failureDirname is correct', () {
      expect(DirUtils.failureDirname, 'failure');
    });

    test('testDirname is correct', () {
      expect(DirUtils.testDirname, 'test');
    });

    test('all directory names are non-empty', () {
      expect(DirUtils.photosRawDirname.isNotEmpty, isTrue);
      expect(DirUtils.stabilizedDirname.isNotEmpty, isTrue);
      expect(DirUtils.stabilizedWIPDirname.isNotEmpty, isTrue);
      expect(DirUtils.watermarkDirname.isNotEmpty, isTrue);
      expect(DirUtils.thumbnailDirname.isNotEmpty, isTrue);
      expect(DirUtils.failureDirname.isNotEmpty, isTrue);
      expect(DirUtils.testDirname.isNotEmpty, isTrue);
    });

    test('directory names do not contain path separators', () {
      expect(DirUtils.photosRawDirname.contains('/'), isFalse);
      expect(DirUtils.stabilizedDirname.contains('/'), isFalse);
      expect(DirUtils.stabilizedWIPDirname.contains('/'), isFalse);
      expect(DirUtils.watermarkDirname.contains('/'), isFalse);
      expect(DirUtils.thumbnailDirname.contains('/'), isFalse);
      expect(DirUtils.failureDirname.contains('/'), isFalse);
      expect(DirUtils.testDirname.contains('/'), isFalse);
    });

    test('directory names are lowercase', () {
      expect(
        DirUtils.photosRawDirname,
        DirUtils.photosRawDirname.toLowerCase(),
      );
      expect(
        DirUtils.stabilizedDirname,
        DirUtils.stabilizedDirname.toLowerCase(),
      );
      expect(
        DirUtils.stabilizedWIPDirname,
        DirUtils.stabilizedWIPDirname.toLowerCase(),
      );
      expect(
        DirUtils.watermarkDirname,
        DirUtils.watermarkDirname.toLowerCase(),
      );
      expect(
        DirUtils.thumbnailDirname,
        DirUtils.thumbnailDirname.toLowerCase(),
      );
      expect(DirUtils.failureDirname, DirUtils.failureDirname.toLowerCase());
      expect(DirUtils.testDirname, DirUtils.testDirname.toLowerCase());
    });
  });

  group('getVideoExtension', () {
    test('returns .mp4 for non-transparent without codec', () {
      expect(DirUtils.getVideoExtension(isTransparent: false), '.mp4');
    });

    test('returns codec container extension when codec is provided', () {
      expect(DirUtils.getVideoExtension(codec: VideoCodec.h264), '.mp4');
      expect(DirUtils.getVideoExtension(codec: VideoCodec.hevc), '.mp4');
      expect(DirUtils.getVideoExtension(codec: VideoCodec.prores422), '.mov');
      expect(DirUtils.getVideoExtension(codec: VideoCodec.prores422hq), '.mov');
      expect(DirUtils.getVideoExtension(codec: VideoCodec.prores4444), '.mov');
      expect(DirUtils.getVideoExtension(codec: VideoCodec.vp9), '.webm');
    });

    test('codec parameter overrides isTransparent flag', () {
      // Even though isTransparent is true, codec takes precedence
      expect(
        DirUtils.getVideoExtension(isTransparent: true, codec: VideoCodec.h264),
        '.mp4',
      );
    });

    test('all extensions start with a dot', () {
      for (final codec in VideoCodec.values) {
        final ext = DirUtils.getVideoExtension(codec: codec);
        expect(ext, startsWith('.'));
      }
    });
  });

  group('deleteDirectoryContents', () {
    late Directory dir;
    File file(String name) => File(p.join(dir.path, name));

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('dir_utils_test');
      for (final name in ['1.png', '2.jpg.17.tmp', 'thumbnails/3.jpg.17.tmp']) {
        await file(name).create(recursive: true);
      }
    });
    tearDown(() => dir.delete(recursive: true));

    test(
      'empties the folder, and is fine with one that is not there',
      () async {
        await DirUtils.deleteDirectoryContents(dir);
        expect(await dir.list().isEmpty, isTrue);
        await DirUtils.deleteDirectoryContents(
          Directory(p.join(dir.path, 'missing')),
        );
      },
    );

    test('goes on when a listed file gets its final name', () async {
      await DirUtils.deleteDirectoryContents(
        _Folder(dir, renamesListedFiles: true),
      );
      expect(await dir.list(recursive: true).map((e) => e.path).toList(), [
        // Renamed after it was listed: whoever calls this has to wait for the
        // writers.
        file('2.jpg').path,
      ]);
    });

    test('goes on when a listed file is gone', () async {
      await DirUtils.deleteDirectoryContents(
        _Folder(dir, deletesListedFiles: true),
      );
      expect(await dir.list().isEmpty, isTrue);
    });

    test('goes on when a listed subfolder is gone', () async {
      await DirUtils.deleteDirectoryContents(
        _Folder(dir, deletesListedFolders: true),
      );
      expect(await dir.list().isEmpty, isTrue);
    });

    for (final error in const [
      PathNotFoundException('', OSError('', 2)),
      FileSystemException('', '', OSError('not empty on Linux', 39)),
      FileSystemException('', '', OSError('not empty on macOS', 66)),
      FileSystemException('', '', OSError('not empty on Windows', 145)),
    ]) {
      test('goes on when a subfolder changes: $error', () async {
        final folder = _Folder(dir, failures: 2, error: error);
        await DirUtils.deleteDirectoryContents(folder);
        expect(await dir.list().isEmpty, isTrue);
        expect(folder.failures, 0);
      });
    }

    test('goes on when the folder vanishes while it is listed', () async {
      await DirUtils.deleteDirectoryContents(
        _Folder(dir, vanishesWhenListed: true),
      );
      expect(await dir.exists(), isFalse);
      await dir.create();
    });

    test('does not go on forever', () async {
      await expectLater(
        DirUtils.deleteDirectoryContents(_Folder(dir, failures: 1 << 30)),
        throwsA(isA<PathNotFoundException>()),
      );
    });

    test('says so when a file cannot be deleted', () async {
      await expectLater(
        DirUtils.deleteDirectoryContents(_Folder(dir, isLocked: true)),
        throwsA(isA<PathAccessException>()),
      );
    });

    test('says so when a subfolder cannot be deleted', () async {
      const error = PathAccessException('', OSError('', 13));
      final folder = _Folder(dir, failures: 2, error: error);
      await expectLater(
        DirUtils.deleteDirectoryContents(folder),
        throwsA(error),
      );
      expect(folder.failures, 1);
    });
  });

  group('DirUtils Method Signatures', () {
    // Note: These methods require Flutter bindings for path_provider
    // They are tested in integration tests instead.
    // Here we only verify the class structure is accessible.

    test('DirUtils class is accessible', () {
      expect(DirUtils, isNotNull);
    });

    test('all directory getters are static methods', () {
      // Verify static method access compiles (these won't be awaited)
      expect(DirUtils.getProjectDirPath, isNotNull);
      expect(DirUtils.getStabilizedDirPath, isNotNull);
      expect(DirUtils.getRawPhotoDirPath, isNotNull);
      expect(DirUtils.getFailureDirPath, isNotNull);
      expect(DirUtils.getWatermarkDirPath, isNotNull);
      expect(DirUtils.getThumbnailDirPath, isNotNull);
      expect(DirUtils.getTestDirPath, isNotNull);
      expect(DirUtils.getExportsDirPath, isNotNull);
    });
  });
}

/// A folder in which something else is at work while it is emptied.
class _Folder extends Fake implements Directory {
  _Folder(
    this.dir, {
    this.renamesListedFiles = false,
    this.deletesListedFiles = false,
    this.deletesListedFolders = false,
    this.vanishesWhenListed = false,
    this.isLocked = false,
    this.failures = 0,
    this.error = const PathNotFoundException('', OSError('', 2)),
    this.parentFolder,
  });

  final Directory dir;
  final bool renamesListedFiles, deletesListedFiles, deletesListedFolders;
  final bool vanishesWhenListed, isLocked;
  final _Folder? parentFolder;

  /// How often the deletion of a subfolder ends early, with [error].
  int failures;
  final FileSystemException error;

  @override
  String get path => dir.path;

  @override
  Future<bool> exists() => dir.exists();

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) async* {
    if (vanishesWhenListed) await dir.delete(recursive: true);
    for (final entity in await dir.list().toList()) {
      if (entity is Directory) {
        if (deletesListedFolders) await entity.delete(recursive: true);
        yield _Folder(entity, parentFolder: this);
        continue;
      }
      if (renamesListedFiles && entity.path.endsWith('.tmp')) {
        await entity.rename(entity.path.replaceFirst('.17.tmp', ''));
      }
      if (deletesListedFiles) await entity.delete();
      yield isLocked ? _LockedFile() : entity;
    }
  }

  @override
  Future<Directory> delete({bool recursive = false}) async {
    final parent = parentFolder!;
    if (parent.failures > 0) {
      parent.failures--;
      throw parent.error;
    }
    await dir.delete(recursive: recursive);
    return this;
  }
}

class _LockedFile extends Fake implements File {
  @override
  Future<File> delete({bool recursive = false}) async =>
      throw const PathAccessException('locked', OSError('', 13));
}
