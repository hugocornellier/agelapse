import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/services/cancellation_token.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/face_embedding_refresh.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/stabilizer_utils/stabilizer_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The parts of a database AgeLapse 2.8.0 wrote that matter here: its Photos
/// table (created and then extended by its migration), Projects and the view.
const List<String> _schema280 = [
  'CREATE TABLE Photos('
      'id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp TEXT NOT NULL, '
      'projectID INTEGER NOT NULL, fileExtension TEXT NOT NULL, '
      'originalFilename TEXT NOT NULL, imageLength INTEGER NOT NULL, '
      'fingerprint TEXT, originalOrientation TEXT, '
      'stabilizedPortrait INTEGER NOT NULL, '
      'stabilizedPortraitAspectRatio TEXT, '
      'stabilizedPortraitResolution TEXT, stabilizedPortraitOffsetX TEXT, '
      'stabilizedPortraitOffsetY TEXT, '
      'stabilizedLandscape INTEGER NOT NULL, '
      'stabilizedLandscapeAspectRatio TEXT, '
      'stabilizedLandscapeResolution TEXT, stabilizedLandscapeOffsetX TEXT, '
      'stabilizedLandscapeOffsetY TEXT, stabFailed INTEGER NOT NULL, '
      'noFacesFound INTEGER NOT NULL, favorite INTEGER NOT NULL, '
      'captureOffsetMinutes INTEGER, tempPath TEXT, deletedAt INTEGER);',
  'ALTER TABLE Photos ADD COLUMN stabilizedPortraitTranslateX REAL DEFAULT 0;',
  'ALTER TABLE Photos ADD COLUMN stabilizedPortraitTranslateY REAL DEFAULT 0;',
  'ALTER TABLE Photos ADD COLUMN stabilizedPortraitRotationDegrees REAL DEFAULT 0;',
  'ALTER TABLE Photos ADD COLUMN stabilizedPortraitScaleFactor REAL DEFAULT 1;',
  'ALTER TABLE Photos ADD COLUMN stabilizedLandscapeTranslateX REAL DEFAULT 0;',
  'ALTER TABLE Photos ADD COLUMN stabilizedLandscapeTranslateY REAL DEFAULT 0;',
  'ALTER TABLE Photos ADD COLUMN stabilizedLandscapeRotationDegrees REAL DEFAULT 0;',
  'ALTER TABLE Photos ADD COLUMN stabilizedLandscapeScaleFactor REAL DEFAULT 1;',
  'ALTER TABLE Photos ADD COLUMN faceCount INTEGER;',
  'ALTER TABLE Photos ADD COLUMN faceEmbedding BLOB;',
  'ALTER TABLE Photos ADD COLUMN sourceFilename TEXT;',
  'ALTER TABLE Photos ADD COLUMN sourceRelativePath TEXT;',
  'ALTER TABLE Photos ADD COLUMN sourceLocationType TEXT;',
  'ALTER TABLE Photos ADD COLUMN stabAttempts INTEGER NOT NULL DEFAULT 0;',
  'ALTER TABLE Photos ADD COLUMN stabLastError TEXT;',
  'ALTER TABLE Photos ADD COLUMN stabLastAttemptAt INTEGER;',
  'CREATE TABLE Projects('
      'id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, '
      'type TEXT NOT NULL, timestampCreated INTEGER NOT NULL,'
      'newVideoNeeded INTEGER NOT NULL);',
  'CREATE VIEW photos_active AS '
      'SELECT * FROM Photos WHERE deletedAt IS NULL;',
];

const _embeddingColumns = [
  'faceEmbedding',
  'faceEmbeddingModel',
  'faceEmbeddingTries',
];

/// 192 floats, what 2.8.0 stored.
Uint8List oldEmbedding() =>
    StabUtils.embeddingToBytes(Float32List(192)..fillRange(0, 192, 0.5));

Float32List currentEmbedding([double value = 0.0625]) =>
    Float32List(StabUtils.embeddingLength)
      ..fillRange(0, StabUtils.embeddingLength, value);

/// Stands in for the file read, the detector and the clock.
class FakeWork {
  final List<String> embedded = [];
  final List<Duration> pauses = [];
  int releases = 0;

  /// What happens for a photo; the default gives every photo a new vector.
  Future<Float32List?> Function(String timestamp)? onEmbed;
  bool Function() isBusy = () => false;
  FutureOr<void> Function(Duration)? onPause;

  /// A fresh one is a new app session.
  FaceEmbeddingRefresh session() => FaceEmbeddingRefresh(
    embed: (rawPath, shouldStop) async {
      final timestamp = p.basenameWithoutExtension(rawPath);
      embedded.add(timestamp);
      if (onEmbed != null) return onEmbed!(timestamp);
      return currentEmbedding();
    },
    pause: (duration) async {
      pauses.add(duration);
      await onPause?.call(duration);
    },
    isBusy: () => isBusy(),
    release: () async => releases++,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database db;
  late FakeWork work;

  Future<int> addProject([String type = 'face']) =>
      DB.instance.addProject('P', type, 1);

  Future<void> addPhoto(int projectId, String timestamp) => DB.instance
      .addPhoto(timestamp, projectId, '.jpg', 1, '$timestamp.jpg', 'portrait');

  /// A single-face photo as 2.8.0 left it.
  Future<void> addOldPhoto(int projectId, String timestamp) async {
    await addPhoto(projectId, timestamp);
    await db.update(
      'Photos',
      {'faceCount': 1, 'faceEmbedding': oldEmbedding()},
      where: 'timestamp = ? AND projectID = ?',
      whereArgs: [timestamp, projectId],
    );
  }

  Future<void> addCurrentPhoto(int projectId, String timestamp) async {
    await addPhoto(projectId, timestamp);
    await DB.instance.setPhotoFaceData(
      timestamp,
      projectId,
      1,
      embedding: StabUtils.embeddingToBytes(currentEmbedding()),
    );
  }

  Future<Map<String, Object?>> row(String timestamp) async => (await db.query(
    'Photos',
    where: 'timestamp = ?',
    whereArgs: [timestamp],
  )).single;

  Future<bool> isCurrent(String timestamp) async {
    final photo = await row(timestamp);
    return photo['faceEmbeddingModel'] == StabUtils.embeddingModelId &&
        (photo['faceEmbedding'] as Uint8List).length == 1024;
  }

  setUpAll(() async {
    test_config.isTestMode = true;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final docs = await DirUtils.getAppDocumentsDirPath();
    // Never anywhere near the user's real data.
    expect(p.isWithin(Directory.systemTemp.path, docs), isTrue);

    // Every test runs on a database upgraded from 2.8.0.
    final old = await openDatabase(
      p.join(docs, 'Settings_test.db'),
      version: 1,
      singleInstance: false,
    );
    for (final statement in _schema280) {
      await old.execute(statement);
    }
    await old.insert('Projects', {
      'name': 'From 2.8.0',
      'type': 'face',
      'timestampCreated': 1,
      'newVideoNeeded': 0,
    });
    await old.insert('Photos', {
      'timestamp': '1000',
      'projectID': 1,
      'fileExtension': '.jpg',
      'originalFilename': 'a.jpg',
      'imageLength': 1,
      'stabilizedPortrait': 1,
      'stabilizedPortraitTranslateX': 12.5,
      'stabilizedLandscape': 0,
      'stabFailed': 0,
      'noFacesFound': 0,
      'favorite': 1,
      'faceCount': 1,
      'faceEmbedding': oldEmbedding(),
    });
    await old.close();

    await DB.instance.createTablesIfNotExist();
    db = await DB.instance.database;
  });

  tearDownAll(() async {
    final docs = await DirUtils.getAppDocumentsDirPath();
    if (p.isWithin(Directory.systemTemp.path, docs)) {
      await db.close();
      await Directory(docs).delete(recursive: true);
    }
  });

  setUp(() => work = FakeWork());

  // Runs first: it checks the row the 2.8.0 database came with.
  test('a 2.8.0 database opens, its embeddings count as old', () async {
    final photo = await row('1000');
    expect(photo['faceEmbedding'], oldEmbedding());
    expect(photo['faceEmbeddingModel'], isNull);
    expect(photo['faceEmbeddingTries'], 0);
    expect(photo['stabilizedPortrait'], 1);
    expect(photo['stabilizedPortraitTranslateX'], 12.5);
    expect(await DB.instance.getClosestSingleFacePhoto('1000', 1), isNull);

    // The old view sees the new columns, and a second launch changes nothing.
    await DB.instance.createTablesIfNotExist();
    expect(
      (await DB.instance.getNextOldEmbeddingPhoto())?['timestamp'],
      '1000',
    );

    await work.session().start();
    expect(await isCurrent('1000'), isTrue);
  });

  group('the nearest reference photo', () {
    setUp(() => db.delete('Photos'));

    test('is the nearest current one, not a nearer old one', () async {
      final id = await addProject();
      await addCurrentPhoto(id, '1000');
      await addCurrentPhoto(id, '5000');
      await addOldPhoto(id, '9000');
      final found = await DB.instance.getClosestSingleFacePhoto('9100', id);
      expect(found!['timestamp'], '5000');
      expect((found['faceEmbedding'] as Uint8List).length, 1024);
    });

    test('is none when all embeddings are old', () async {
      final id = await addProject();
      await addOldPhoto(id, '1000');
      expect(await DB.instance.getClosestSingleFacePhoto('1100', id), isNull);
    });

    test('is not one whose vector an older app version replaced', () async {
      final id = await addProject();
      await addCurrentPhoto(id, '1000');
      await db.update('Photos', {'faceEmbedding': oldEmbedding()});
      expect(await DB.instance.getClosestSingleFacePhoto('1100', id), isNull);
      expect(await DB.instance.getNextOldEmbeddingPhoto(), isNotNull);
    });

    test('is not one of another model with the same length', () async {
      final id = await addProject();
      await addCurrentPhoto(id, '1000');
      await db.update('Photos', {'faceEmbeddingModel': 'other'});
      expect(await DB.instance.getClosestSingleFacePhoto('1100', id), isNull);
      expect(await DB.instance.getNextOldEmbeddingPhoto(), isNotNull);
    });
  });

  group('refreshNearest', () {
    setUp(() => db.delete('Photos'));

    test('makes the nearest old photo the reference, also when busy', () async {
      final id = await addProject();
      final other = await addProject();
      await addOldPhoto(id, '1000');
      await addOldPhoto(id, '5000');
      await addOldPhoto(id, '9000');
      await addOldPhoto(other, '5200');
      work.isBusy = () => true;
      expect(await work.session().refreshNearest(id, '5100'), isTrue);
      expect(work.embedded, ['5000']);
      expect(work.pauses, isEmpty);
      final found = await DB.instance.getClosestSingleFacePhoto('5100', id);
      expect(found!['timestamp'], '5000');
    });

    test('goes on to the next photo when one has no single face', () async {
      final id = await addProject();
      await addOldPhoto(id, '1000');
      await addOldPhoto(id, '5000');
      work.onEmbed = (t) async => t == '5000' ? null : currentEmbedding();
      expect(await work.session().refreshNearest(id, '5100'), isTrue);
      expect(work.embedded, ['5000', '1000']);
    });

    test('gives up after a few photos, or when there is none', () async {
      final id = await addProject();
      expect(await work.session().refreshNearest(id, '1'), isFalse);
      for (var i = 0; i < 5; i++) {
        await addOldPhoto(id, '${1000 + i}');
      }
      work.onEmbed = (_) async => null;
      expect(await work.session().refreshNearest(id, '1'), isFalse);
      expect(work.embedded, hasLength(FaceEmbeddingRefresh.maxNearest));
    });
  });

  group('re-embedding', () {
    setUp(() => db.delete('Photos'));

    test('replaces every old embedding once, newest first', () async {
      final id = await addProject();
      await addOldPhoto(id, '1000');
      await addCurrentPhoto(id, '2000');
      await addOldPhoto(id, '3000');

      final refresh = work.session();
      await refresh.start();
      await refresh.start(); // Once per session

      expect(work.embedded, ['3000', '1000']);
      expect(await isCurrent('1000'), isTrue);
      expect(await isCurrent('3000'), isTrue);
      expect((await row('1000'))['faceEmbeddingTries'], 0);
      expect(work.pauses, [
        FaceEmbeddingRefresh.startDelay,
        FaceEmbeddingRefresh.photoPause,
        FaceEmbeddingRefresh.photoPause,
      ]);
      expect(work.releases, 1);
      final found = await DB.instance.getClosestSingleFacePhoto('1100', id);
      expect(found!['timestamp'], '1000');
    });

    test('changes only the embedding columns', () async {
      final id = await addProject();
      await addOldPhoto(id, '1000');
      await db.update('Photos', {
        'stabilizedPortrait': 1,
        'stabilizedPortraitTranslateX': 3.5,
        'stabilizedPortraitRotationDegrees': 1.5,
        'stabAttempts': 1,
      });
      final before = await row('1000');
      final events = <int>[];
      final sub = DB.instance.photosChanged.listen(events.add);

      await work.session().start();
      await pumpEventQueue();
      await sub.cancel();

      final after = await row('1000');
      expect(after.keys, before.keys);
      for (final column in before.keys) {
        if (_embeddingColumns.contains(column)) continue;
        expect(after[column], before[column], reason: column);
      }
      expect(events, isEmpty);
      expect(
        (await db.query(
          'Projects',
          where: 'id = ?',
          whereArgs: [id],
        )).single['newVideoNeeded'],
        0,
      );
    });

    test('leaves other projects and photos alone', () async {
      for (final (i, type) in ['cat', 'dog', 'pregnancy', 'musc'].indexed) {
        await addOldPhoto(await addProject(type), '${1000 + i}');
      }
      final id = await addProject();
      await addPhoto(id, '2000'); // Never stabilized
      await addPhoto(id, '3000');
      await DB.instance.setPhotoFaceData('3000', id, 2);
      await addOldPhoto(id, '4000');
      await DB.instance.softDeletePhoto(4000, id);

      await work.session().start();
      expect(work.embedded, isEmpty);
      expect(work.releases, 0);
    });

    test('carries on after the app was killed', () async {
      final id = await addProject();
      await addOldPhoto(id, '1000');
      await addOldPhoto(id, '2000');
      await addOldPhoto(id, '3000');

      // Killed in the pause after the first photo.
      work.onPause = (d) {
        if (d == FaceEmbeddingRefresh.photoPause) throw StateError('killed');
      };
      await work.session().start();
      expect(work.embedded, ['3000']);

      work = FakeWork();
      await work.session().start();
      expect(work.embedded, ['2000', '1000']);
    });

    test('waits while the app is busy', () async {
      final id = await addProject();
      await addOldPhoto(id, '1000');
      var busyChecks = 3;
      work.isBusy = () => busyChecks > 0;
      work.onPause = (d) {
        if (d != FaceEmbeddingRefresh.busyPause) return;
        expect(work.embedded, isEmpty);
        busyChecks--;
      };
      await work.session().start();
      expect(
        work.pauses.where((d) => d == FaceEmbeddingRefresh.busyPause),
        hasLength(3),
      );
      expect(work.embedded, ['1000']);
    });

    test('yields when stabilization starts, without using up a try', () async {
      final id = await addProject();
      await addOldPhoto(id, '1000');
      var busy = false;
      final triesWhileBusy = <Object?>[];
      work.isBusy = () => busy;
      work.onEmbed = (_) async {
        if (work.embedded.length > 5) return currentEmbedding();
        busy = true;
        throw const CancelledException();
      };
      work.onPause = (d) async {
        if (d != FaceEmbeddingRefresh.busyPause) return;
        triesWhileBusy.add((await row('1000'))['faceEmbeddingTries']);
        busy = false;
      };
      await work.session().start();
      expect(triesWhileBusy, [0, 0, 0, 0, 0]);
      expect(await isCurrent('1000'), isTrue);
    });

    test('a failing photo is tried once per session, three in all', () async {
      final id = await addProject();
      await addOldPhoto(id, '1000');
      await addOldPhoto(id, '2000');
      work.onEmbed = (timestamp) async =>
          timestamp == '2000' ? throw StateError('bad') : currentEmbedding();
      for (var session = 0; session < 6; session++) {
        await work.session().start();
      }
      expect(work.embedded, ['2000', '1000', '2000', '2000']);
      expect(await isCurrent('1000'), isTrue);
      expect((await row('2000'))['faceEmbedding'], oldEmbedding());
    });

    test('a photo without exactly one face is given up at once', () async {
      final id = await addProject();
      await addOldPhoto(id, '1000');
      work.onEmbed = (_) async => null;
      await work.session().start();
      await work.session().start();
      expect(work.embedded, ['1000']);
      expect((await row('1000'))['faceCount'], 1);
    });

    test('a photo that crashes the app is not tried forever', () async {
      final id = await addProject();
      await addOldPhoto(id, '1000');
      for (var session = 0; session < 3; session++) {
        final crashed = Completer<void>();
        work.onEmbed = (_) {
          crashed.complete();
          return Completer<Float32List?>().future; // Never comes back
        };
        unawaited(work.session().start());
        await crashed.future;
      }
      await work.session().start();
      expect(work.embedded, ['1000', '1000', '1000']);
    });

    test('a missing file fails without starting a detector', () async {
      final id = await addProject();
      await addOldPhoto(id, '1000');
      var detectors = 0;
      await StabUtils.setFaceDetectorFactoryForTesting(() async {
        detectors++;
        throw StateError('not expected');
      });
      addTearDown(() => StabUtils.setFaceDetectorFactoryForTesting(null));

      // The real embedding function.
      await FaceEmbeddingRefresh(
        pause: (_) async {},
        isBusy: () => false,
      ).start();
      expect(detectors, 0);
      expect((await row('1000'))['faceEmbeddingTries'], 1);
    });

    test('keeps an embedding stabilization stored meanwhile', () async {
      final id = await addProject();
      await addOldPhoto(id, '1000');
      final fromStabilization = StabUtils.embeddingToBytes(
        currentEmbedding(0.5),
      );
      work.onEmbed = (_) async {
        await DB.instance.setPhotoFaceData(
          '1000',
          id,
          1,
          embedding: fromStabilization,
        );
        return currentEmbedding();
      };
      await work.session().start();
      expect((await row('1000'))['faceEmbedding'], fromStabilization);
    });
  });
}
