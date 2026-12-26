import 'dart:io';
import 'dart:math';

import 'package:agelapse/models/import_preview_item.dart';
import 'package:agelapse/utils/gallery_utils.dart';
import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Tests for importing a zip of photos: which entries are taken, and the
/// extraction path on both readers (IsolateZipReader for mobile, the archive
/// decoder for desktop) up to the point where each photo is handed to the
/// regular image import. The image import itself is covered by
/// integration_test/import_test.dart.

/// One photo handed to [GalleryUtils.importZipImage].
class _Imported {
  _Imported(this.sourceFilename, this.tempFilePath, this.bytes);

  final String sourceFilename;
  final String tempFilePath;
  final Uint8List bytes;
}

/// Deterministic bytes, large enough to pass the 10 KB photo threshold.
Uint8List _bytes(int seed, [int length = 12000]) {
  final rng = Random(seed);
  return Uint8List.fromList(List.generate(length, (_) => rng.nextInt(256)));
}

/// Writes a zip at [zipPath] with the given entries (name to content).
/// A null content adds a folder entry.
Future<void> _writeZip(String zipPath, Map<String, Uint8List?> entries) async {
  final archive = Archive();
  for (final MapEntry(key: name, value: content) in entries.entries) {
    if (content == null) {
      archive.add(ArchiveFile.directory(name));
    } else {
      archive.add(ArchiveFile.bytes(name, content));
    }
  }
  final encoded = ZipEncoder().encodeBytes(archive);
  await File(zipPath).writeAsBytes(encoded, flush: true);
}

void main() {
  group('GalleryUtils.isImportableZipEntry', () {
    const big = 20000;

    test('keeps images at the root and in nested folders', () {
      expect(GalleryUtils.isImportableZipEntry('a.jpg', big, false), isTrue);
      expect(GalleryUtils.isImportableZipEntry('A.JPEG', big, false), isTrue);
      expect(
        GalleryUtils.isImportableZipEntry('trip/day 2/b.heic', big, false),
        isTrue,
      );
      expect(
        GalleryUtils.isImportableZipEntry('Raw/1700000000000.png', big, false),
        isTrue,
      );
    });

    test('accepts backslash separators from Windows tools', () {
      expect(
        GalleryUtils.isImportableZipEntry('trip\\day2\\b.jpg', big, false),
        isTrue,
      );
      expect(
        GalleryUtils.isImportableZipEntry('__MACOSX\\._b.jpg', big, false),
        isFalse,
      );
    });

    test('skips unfinished frames, which 2.8.0 exported', () {
      expect(
        GalleryUtils.isImportableZipEntry(
          'Stabilized/1700.png.1700000000000000.tmp',
          big,
          false,
        ),
        isFalse,
      );
    });

    test('skips folders, junk and hidden entries', () {
      expect(GalleryUtils.isImportableZipEntry('trip/', 0, true), isFalse);
      expect(GalleryUtils.isImportableZipEntry('trip.jpg', big, true), isFalse);
      expect(
        GalleryUtils.isImportableZipEntry('__MACOSX/._a.jpg', big, false),
        isFalse,
      );
      expect(
        GalleryUtils.isImportableZipEntry('__MACOSX/trip/._b.jpg', big, false),
        isFalse,
      );
      expect(
        GalleryUtils.isImportableZipEntry('.DS_Store', big, false),
        isFalse,
      );
      expect(
        GalleryUtils.isImportableZipEntry('trip/.DS_Store', big, false),
        isFalse,
      );
      expect(
        GalleryUtils.isImportableZipEntry('trip/._a.jpg', big, false),
        isFalse,
      );
      expect(
        GalleryUtils.isImportableZipEntry('.thumbs/a.jpg', big, false),
        isFalse,
      );
    });

    test('skips non-images and files under the size threshold', () {
      expect(
        GalleryUtils.isImportableZipEntry('notes.txt', big, false),
        isFalse,
      );
      expect(
        GalleryUtils.isImportableZipEntry('inner.zip', big, false),
        isFalse,
      );
      expect(
        GalleryUtils.isImportableZipEntry('clip.mov', big, false),
        isFalse,
      );
      expect(
        GalleryUtils.isImportableZipEntry(
          'tiny.jpg',
          GalleryUtils.minImageSizeBytes - 1,
          false,
        ),
        isFalse,
      );
      expect(
        GalleryUtils.isImportableZipEntry(
          'edge.jpg',
          GalleryUtils.minImageSizeBytes,
          false,
        ),
        isTrue,
      );
    });

    test('rejects empty names', () {
      expect(GalleryUtils.isImportableZipEntry('', big, false), isFalse);
      expect(GalleryUtils.isImportableZipEntry('/', big, false), isFalse);
    });
  });

  group('zip extraction', () {
    late Directory tmp;
    late Directory tempRoot;
    late List<_Imported> imported;
    late List<int> progress;
    late int photosCounted;
    late Future<void> Function()? importDelay;

    final defaultTempRoot = GalleryUtils.zipTempRoot;
    final defaultImporter = GalleryUtils.importZipImage;

    // Photos the sample zip should yield, by entry name.
    final photos = <String, Uint8List>{
      'a.jpg': _bytes(1),
      'trip/b.png': _bytes(2),
      'trip/day2/c.jpeg': _bytes(3),
      'x/IMG_0001.jpg': _bytes(4),
      'y/IMG_0001.jpg': _bytes(5),
    };

    // Entries that must be skipped.
    final junk = <String, Uint8List?>{
      'trip/': null,
      'trip/day2/': null,
      '__MACOSX/._a.jpg': _bytes(10),
      '__MACOSX/trip/._b.png': _bytes(11),
      '.DS_Store': _bytes(12),
      'trip/.DS_Store': _bytes(13),
      'trip/._b.png': _bytes(14),
      'notes.txt': _bytes(15),
      'tiny.jpg': _bytes(16, 100),
      'inner.zip': _bytes(17),
    };

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('zip_import_test_');
      tempRoot = await Directory(p.join(tmp.path, 'temp')).create();
      imported = [];
      progress = [];
      photosCounted = 0;
      importDelay = null;

      GalleryUtils.zipTempRoot = () async => tempRoot.path;
      GalleryUtils.importZipImage =
          (
            String tempFilePath,
            String sourceFilename,
            int projectId,
            ValueNotifier<String> notifier,
            Function onImagesLoaded,
            void Function() increaseSuccessfulImportCount,
          ) async {
            // Read before yielding, as the real import does.
            final bytes = await File(tempFilePath).readAsBytes();
            await importDelay?.call();
            imported.add(_Imported(sourceFilename, tempFilePath, bytes));
            increaseSuccessfulImportCount();
          };
    });

    tearDown(() async {
      GalleryUtils.zipTempRoot = defaultTempRoot;
      GalleryUtils.importZipImage = defaultImporter;
      await tmp.delete(recursive: true);
    });

    Future<String> sampleZip([String name = 'photos.zip']) async {
      final zipPath = p.join(tmp.path, name);
      await _writeZip(zipPath, {...junk, ...photos});
      return zipPath;
    }

    void expectSamplePhotos() {
      // Entries arrive sorted by name, each with its own content.
      expect(imported.map((i) => i.sourceFilename).toList(), [
        'a.jpg',
        'b.png',
        'c.jpeg',
        'IMG_0001.jpg',
        'IMG_0001.jpg',
      ]);
      final expected = photos.values.toList();
      for (int i = 0; i < imported.length; i++) {
        expect(
          imported[i].bytes,
          expected[i],
          reason: imported[i].tempFilePath,
        );
      }
      expect(photosCounted, photos.length);
    }

    Future<void> expectTempCleanedUp() async {
      for (final item in imported) {
        expect(p.isWithin(tempRoot.path, item.tempFilePath), isTrue);
        expect(File(item.tempFilePath).existsSync(), isFalse);
      }
      expect(tempRoot.listSync(), isEmpty);
    }

    Future<int> runZip(
      Future<void> Function(
        File file,
        int projectId,
        ValueNotifier<String> notifier,
        Function onImagesLoaded,
        Function(int) setProgressInMain,
        void Function() increaseSuccessfulImportCount,
        void Function(int value) increasePhotosImported,
      )
      processor,
      String zipPath,
    ) async {
      final notifier = ValueNotifier<String>('');
      int successes = 0;
      try {
        await processor(
          File(zipPath),
          1,
          notifier,
          () {},
          progress.add,
          () => successes++,
          (v) => photosCounted += v,
        );
      } finally {
        notifier.dispose();
      }
      return successes;
    }

    test('mobile reader (IsolateZipReader) imports only the photos', () async {
      final successes = await runZip(
        GalleryUtils.processPickedZipFile,
        await sampleZip(),
      );
      expectSamplePhotos();
      expect(successes, photos.length);
      await expectTempCleanedUp();
    });

    test('desktop reader (archive decoder) imports only the photos', () async {
      final successes = await runZip(
        GalleryUtils.processPickedZipFileDesktop,
        await sampleZip(),
      );
      expectSamplePhotos();
      expect(successes, photos.length);
      await expectTempCleanedUp();
    });

    test('an entry with an unsupported compression is skipped', () async {
      final zipPath = await sampleZip();
      final zipFile = File(zipPath);
      final bytes = await zipFile.readAsBytes();
      final data = ByteData.sublistView(bytes);
      // Mark trip/b.png as PPMd (method 98) in both of its zip headers.
      const name = 'trip/b.png';
      int marked = 0;
      for (int i = 0; i + 46 < bytes.length; i++) {
        final signature = data.getUint32(i, Endian.little);
        final (int methodAt, int nameAt) = switch (signature) {
          0x04034b50 => (i + 8, i + 30),
          0x02014b50 => (i + 10, i + 46),
          _ => (-1, -1),
        };
        if (methodAt < 0 || nameAt + name.length > bytes.length) continue;
        final entryName = String.fromCharCodes(
          bytes,
          nameAt,
          nameAt + name.length,
        );
        if (entryName != name) continue;
        data.setUint16(methodAt, 98, Endian.little);
        marked++;
      }
      expect(marked, 2);
      await zipFile.writeAsBytes(bytes, flush: true);

      for (final processor in [
        GalleryUtils.processPickedZipFile,
        GalleryUtils.processPickedZipFileDesktop,
      ]) {
        imported.clear();
        final successes = await runZip(processor, zipPath);
        expect(imported.map((i) => i.sourceFilename).toList(), [
          'a.jpg',
          'c.jpeg',
          'IMG_0001.jpg',
          'IMG_0001.jpg',
        ]);
        expect(successes, photos.length - 1);
        await expectTempCleanedUp();
      }
    });

    test('a temp root that does not exist yet is created', () async {
      // macOS hands out a cache folder that nothing has created yet.
      for (final processor in [
        GalleryUtils.processPickedZipFile,
        GalleryUtils.processPickedZipFileDesktop,
      ]) {
        final missingRoot = Directory(
          p.join(tmp.path, 'missing', 'cache${imported.length}'),
        );
        expect(missingRoot.existsSync(), isFalse);
        GalleryUtils.zipTempRoot = () async => missingRoot.path;
        final before = imported.length;

        final successes = await runZip(processor, await sampleZip());

        expect(successes, photos.length);
        expect(imported.length - before, photos.length);
        expect(missingRoot.existsSync(), isTrue);
        expect(missingRoot.listSync(), isEmpty);
      }
    });

    test('a zip with nothing importable imports nothing', () async {
      final zipPath = p.join(tmp.path, 'junk.zip');
      await _writeZip(zipPath, junk);
      for (final processor in [
        GalleryUtils.processPickedZipFile,
        GalleryUtils.processPickedZipFileDesktop,
      ]) {
        await runZip(processor, zipPath);
      }
      expect(imported, isEmpty);
      expect(photosCounted, 0);
      expect(tempRoot.listSync(), isEmpty);
    });

    test('processPickedFile routes a zip and completes the batch', () async {
      final zipPath = await sampleZip();
      final notifier = ValueNotifier<String>('');
      addTearDown(notifier.dispose);

      GalleryUtils.startImportBatch(1);
      await GalleryUtils.processPickedFile(
        File(zipPath),
        1,
        notifier,
        onImagesLoaded: () {},
        setProgressInMain: progress.add,
        increaseSuccessfulImportCount: () {},
        increasePhotosImported: (v) => photosCounted += v,
      );

      expectSamplePhotos();
      expect(progress, isNotEmpty);
      expect(progress.last, 100);
      for (int i = 1; i < progress.length; i++) {
        expect(progress[i], greaterThanOrEqualTo(progress[i - 1]));
      }
      expect(progress.every((v) => v >= 0 && v <= 100), isTrue);
      await expectTempCleanedUp();
    });

    test('a zip inside a batch moves progress only within its share', () async {
      final zipPath = await sampleZip();
      final notifier = ValueNotifier<String>('');
      addTearDown(notifier.dispose);

      // The zip is one of four selected items.
      GalleryUtils.startImportBatch(4);
      await GalleryUtils.processPickedFile(
        File(zipPath),
        1,
        notifier,
        onImagesLoaded: () {},
        setProgressInMain: progress.add,
        increaseSuccessfulImportCount: () {},
        increasePhotosImported: (v) => photosCounted += v,
      );

      expect(progress, isNotEmpty);
      expect(progress.every((v) => v >= 0 && v <= 25), isTrue);
      expect(progress.last, 25);
      GalleryUtils.startImportBatch(0);
    });

    test(
      'a corrupt zip does not throw and still completes the batch',
      () async {
        final goodPath = await sampleZip();
        final goodBytes = await File(goodPath).readAsBytes();
        final badPath = p.join(tmp.path, 'corrupt.zip');
        await File(
          badPath,
        ).writeAsBytes(goodBytes.sublist(0, goodBytes.length ~/ 2));
        final notifier = ValueNotifier<String>('');
        addTearDown(notifier.dispose);

        GalleryUtils.startImportBatch(1);
        await GalleryUtils.processPickedFile(
          File(badPath),
          1,
          notifier,
          onImagesLoaded: () {},
          setProgressInMain: progress.add,
          increaseSuccessfulImportCount: () {},
          increasePhotosImported: (v) => photosCounted += v,
        );

        expect(imported, isEmpty);
        expect(progress.last, 100);
        expect(tempRoot.listSync(), isEmpty);
      },
    );

    test('two zips with the same entry names import in parallel', () async {
      // The import runs several files at once. Two archives that both hold
      // IMG_0001.jpg must not overwrite each other's extracted copy.
      final first = p.join(tmp.path, 'first.zip');
      final second = p.join(tmp.path, 'second.zip');
      final firstPhotos = {
        'IMG_0001.jpg': _bytes(21),
        'IMG_0002.jpg': _bytes(22),
      };
      final secondPhotos = {
        'IMG_0001.jpg': _bytes(31),
        'IMG_0002.jpg': _bytes(32),
      };
      await _writeZip(first, firstPhotos);
      await _writeZip(second, secondPhotos);
      importDelay = () => Future<void>.delayed(const Duration(milliseconds: 5));

      final notifier = ValueNotifier<String>('');
      addTearDown(notifier.dispose);
      Future<void> run(String zipPath) => GalleryUtils.processPickedFile(
        File(zipPath),
        1,
        notifier,
        onImagesLoaded: () {},
        setProgressInMain: progress.add,
        increaseSuccessfulImportCount: () {},
        increasePhotosImported: (v) => photosCounted += v,
      );

      GalleryUtils.startImportBatch(2);
      await Future.wait([run(first), run(second)]);

      expect(imported, hasLength(4));
      final contents = imported.map((i) => i.bytes).toList();
      for (final expected in [...firstPhotos.values, ...secondPhotos.values]) {
        expect(contents.where((c) => listEquals(c, expected)), hasLength(1));
      }
      expect(progress.last, 100);
      expect(tempRoot.listSync(), isEmpty);
    });
  });

  group('GalleryUtils.extractDateForPreview with a zip', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('zip_preview_test_');
    });

    tearDown(() async {
      await tmp.delete(recursive: true);
    });

    test('returns an archive entry without reading the zip', () async {
      // Not a valid archive: the preview must not try to open or decode it.
      final zip = File(p.join(tmp.path, 'Holiday Photos.ZIP'))
        ..writeAsBytesSync(_bytes(40, 64));
      final modified = DateTime(2024, 3, 9, 14, 30);
      zip.setLastModifiedSync(modified);

      final ImportPreviewItem item = await GalleryUtils.extractDateForPreview(
        zip.path,
      );

      expect(item.isArchive, isTrue);
      expect(item.filePath, zip.path);
      expect(item.filename, 'Holiday Photos.ZIP');
      expect(item.sourceLabel, 'ZIP archive');
      expect(item.displayDate.year, 2024);
      expect(item.displayDate.month, 3);
      expect(item.displayDate.day, 9);
    });

    test('a missing zip still yields an archive entry', () async {
      final item = await GalleryUtils.extractDateForPreview(
        p.join(tmp.path, 'gone.zip'),
      );
      expect(item.isArchive, isTrue);
      expect(item.filename, 'gone.zip');
    });

    test('image entries are not marked as archives', () {
      const item = ImportPreviewItem(
        filePath: '/x/a.jpg',
        filename: 'a.jpg',
        timestampMs: 0,
        captureOffsetMinutes: 0,
        sourceTier: DateSourceTier.exif,
      );
      expect(item.isArchive, isFalse);
      expect(item.sourceLabel, 'EXIF');
    });
  });
}
