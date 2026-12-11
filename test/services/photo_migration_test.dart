import 'dart:io';

import 'package:agelapse/services/photo_migration.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Plain-file backend: copies between two folders, like the real one does
/// between app storage and Pictures/AgeLapse.
class FileOps implements MigrationOps {
  final String from;
  final String to;

  /// Timestamps whose copy comes out corrupt (verify fails).
  final Set<String> corrupt = {};

  /// Timestamps whose transfer throws.
  final Set<String> failCopy = {};

  /// Timestamps whose source cannot be removed.
  final Set<String> keepSource = {};

  final List<String> moved = [];
  final Map<String, MoveOrigin> origins = {};

  FileOps(this.from, this.to);

  @override
  String sourcePath(MigrationItem item) => p.join(from, item.fileName);

  @override
  String destPath(MigrationItem item) => p.join(to, item.fileName);

  @override
  Future<bool> exists(String path) => File(path).exists();

  @override
  Future<String> transfer(MigrationItem item, String src) async {
    if (failCopy.contains(item.timestamp)) {
      throw MigrationCopyFailure('io_error');
    }
    final dest = destPath(item);
    await File(src).copy(dest);
    if (corrupt.contains(item.timestamp)) {
      await File(dest).writeAsString('garbage');
    }
    return dest;
  }

  @override
  Future<bool> verify(MigrationItem item, String src, String dest) async {
    final d = File(dest);
    if (!await d.exists()) return false;
    final s = File(src);
    if (!await s.exists()) return true;
    return await s.readAsString() == await d.readAsString();
  }

  @override
  Future<void> discard(String dest) async {
    final f = File(dest);
    if (await f.exists()) await f.delete();
  }

  @override
  Future<bool> removeSource(String src) async {
    if (keepSource.contains(p.basenameWithoutExtension(src))) return false;
    await File(src).delete();
    return true;
  }

  @override
  void onMoved(MigrationItem item, MoveOrigin origin) {
    moved.add(item.timestamp);
    origins[item.timestamp] = origin;
  }
}

void main() {
  late Directory root;
  late String internal;
  late String shared;
  late String journalPath;

  final items = [for (var i = 1; i <= 5; i++) MigrationItem('100$i', '.jpg')];

  setUp(() async {
    root = await Directory.systemTemp.createTemp('migration_test');
    internal = p.join(root.path, 'internal');
    shared = p.join(root.path, 'shared');
    await Directory(internal).create();
    await Directory(shared).create();
    journalPath = p.join(root.path, 'journal.txt');
    for (final it in items) {
      await File(
        p.join(internal, it.fileName),
      ).writeAsString('photo ${it.timestamp}');
    }
  });

  tearDown(() async {
    await root.delete(recursive: true);
  });

  Future<MigrationJournal> newJournal({bool rollback = false}) =>
      MigrationJournal.create(
        journalPath,
        MigrationHeader(
          direction: rollback
              ? MigrationDirection.toInternal
              : MigrationDirection.toShared,
          folder: 'Leo',
          startedMs: 1,
          rollback: rollback,
        ),
      );

  Future<List<String>> names(String dir) async =>
      (await Directory(dir).list().map((e) => p.basename(e.path)).toList())
        ..sort();

  test('moves every photo and journals done', () async {
    final j = await newJournal();
    final ops = FileOps(internal, shared);
    final r = await PhotoMigrationEngine(j, ops).run(items);
    expect(r.moved, 5);
    expect(r.complete, isTrue);
    expect(await names(internal), isEmpty);
    expect((await names(shared)).length, 5);
    for (final it in items) {
      expect(j.stateOf(it.timestamp), MigrationState.done);
    }
  });

  test('journal survives reload and ignores a torn last line', () async {
    final j = await newJournal();
    await j.record('1001', MigrationState.start);
    await j.record('1001', MigrationState.copied);
    await j.record('1002', MigrationState.failed, 'verify_failed');
    await File(journalPath).writeAsString('don', mode: FileMode.append);
    final back = (await MigrationJournal.load(journalPath))!;
    expect(back.header.direction, MigrationDirection.toShared);
    expect(back.header.folder, 'Leo');
    expect(back.stateOf('1001'), MigrationState.copied);
    expect(back.stateOf('1002'), MigrationState.failed);
    expect(back.reasonOf('1002'), 'verify_failed');
  });

  test('an unreadable header loads as no journal', () async {
    await File(journalPath).writeAsString('not json\n');
    expect(await MigrationJournal.load(journalPath), isNull);
    expect(await MigrationJournal.load('${journalPath}x'), isNull);
  });

  test('resumes after a kill mid-copy without losing a photo', () async {
    // What a kill during the third copy leaves behind: two photos done, the
    // third journaled as started with a partial file at the destination.
    final j = await newJournal();
    await PhotoMigrationEngine(
      j,
      FileOps(internal, shared),
    ).run(items.take(2).toList());
    await j.record('1003', MigrationState.start);
    await File(p.join(shared, '1003.jpg')).writeAsString('partial');

    final again = (await MigrationJournal.load(journalPath))!;
    expect(again.stateOf('1001'), MigrationState.done);
    expect(again.stateOf('1003'), MigrationState.start);
    final ops2 = FileOps(internal, shared);
    final r = await PhotoMigrationEngine(again, ops2).run(items);
    expect(r.complete, isTrue);
    expect(r.alreadyThere, 2);
    expect(r.moved, 3);
    for (final it in items) {
      expect(
        await File(p.join(shared, it.fileName)).readAsString(),
        'photo ${it.timestamp}',
      );
    }
    expect(await names(internal), isEmpty);
  });

  test(
    'resumes a photo recorded as copied whose source was not removed',
    () async {
      final j = await newJournal();
      await File(p.join(internal, '1001.jpg')).copy(p.join(shared, '1001.jpg'));
      await j.record('1001', MigrationState.start);
      await j.record('1001', MigrationState.copied);
      final r = await PhotoMigrationEngine(
        j,
        FileOps(internal, shared),
      ).run(items.take(1).toList());
      expect(r.moved, 1);
      expect(await File(p.join(internal, '1001.jpg')).exists(), isFalse);
      expect(j.stateOf('1001'), MigrationState.done);
    },
  );

  test('a failed verify keeps the source and discards the bad copy', () async {
    final j = await newJournal();
    final ops = FileOps(internal, shared)..corrupt.add('1002');
    final r = await PhotoMigrationEngine(j, ops).run(items);
    expect(r.complete, isFalse);
    expect(r.failed.keys, ['1002']);
    expect(r.failed['1002'], 'verify_failed');
    expect(await File(p.join(internal, '1002.jpg')).exists(), isTrue);
    expect(await File(p.join(shared, '1002.jpg')).exists(), isFalse);
    expect(r.moved, 4);
    expect(ops.moved, isNot(contains('1002')));

    // Skipped on a plain resume, retried on request.
    final again = (await MigrationJournal.load(journalPath))!;
    final r2 = await PhotoMigrationEngine(
      again,
      FileOps(internal, shared),
    ).run(items);
    expect(r2.failed.keys, ['1002']);
    final r3 = await PhotoMigrationEngine(
      again,
      FileOps(internal, shared),
    ).run(items, retryFailed: true);
    expect(r3.complete, isTrue);
    expect(await File(p.join(internal, '1002.jpg')).exists(), isFalse);
  });

  test('a copy error is recorded and the source kept', () async {
    final j = await newJournal();
    final ops = FileOps(internal, shared)..failCopy.add('1001');
    final r = await PhotoMigrationEngine(j, ops).run(items);
    expect(r.failed['1001'], 'io_error');
    expect(await File(p.join(internal, '1001.jpg')).exists(), isTrue);
  });

  test('a source that cannot be removed counts as moved, kept', () async {
    final j = await newJournal();
    final ops = FileOps(internal, shared)..keepSource.add('1001');
    final r = await PhotoMigrationEngine(j, ops).run(items);
    expect(r.complete, isTrue);
    expect(r.sourceKept, 1);
    expect(j.reasonOf('1001'), 'source_kept');
  });

  test('a different file with the same name is never overwritten', () async {
    await File(p.join(shared, '1001.jpg')).writeAsString('someone else');
    final j = await newJournal();
    final r = await PhotoMigrationEngine(
      j,
      FileOps(internal, shared),
    ).run(items);
    expect(r.failed['1001'], 'name_in_use');
    expect(
      await File(p.join(shared, '1001.jpg')).readAsString(),
      'someone else',
    );
    expect(await File(p.join(internal, '1001.jpg')).exists(), isTrue);
  });

  test('an identical file already there is adopted', () async {
    await File(p.join(internal, '1001.jpg')).copy(p.join(shared, '1001.jpg'));
    final j = await newJournal();
    final ops = FileOps(internal, shared);
    final r = await PhotoMigrationEngine(j, ops).run(items);
    expect(r.complete, isTrue);
    expect(r.moved, 5);
    // The backend learns which copy it did not write itself.
    expect(ops.origins['1001'], MoveOrigin.adopted);
    for (final ts in ['1002', '1003', '1004', '1005']) {
      expect(ops.origins[ts], MoveOrigin.transferred);
    }
  });

  test('each way a destination copy is reached tells its origin', () async {
    final j = await newJournal();
    // 1001 done in an earlier run, 1002 copied but its source not removed,
    // 1003 at the destination with its journal line lost.
    await File(p.join(internal, '1001.jpg')).rename(p.join(shared, '1001.jpg'));
    await j.record('1001', MigrationState.done);
    await File(p.join(internal, '1002.jpg')).copy(p.join(shared, '1002.jpg'));
    await j.record('1002', MigrationState.copied);
    await File(p.join(internal, '1003.jpg')).rename(p.join(shared, '1003.jpg'));
    final ops = FileOps(internal, shared);
    final r = await PhotoMigrationEngine(j, ops).run(items);
    expect(r.complete, isTrue);
    expect(ops.origins, {
      '1001': MoveOrigin.resumed,
      '1002': MoveOrigin.resumed,
      '1003': MoveOrigin.adopted,
      '1004': MoveOrigin.transferred,
      '1005': MoveOrigin.transferred,
    });
  });

  test('a photo gone from both places is reported missing', () async {
    await File(p.join(internal, '1004.jpg')).delete();
    final j = await newJournal();
    final r = await PhotoMigrationEngine(
      j,
      FileOps(internal, shared),
    ).run(items);
    expect(r.missing, 1);
    expect(j.stateOf('1004'), MigrationState.missing);
  });

  test('cancel then rollback puts every photo back', () async {
    final j = await newJournal();
    var n = 0;
    final r = await PhotoMigrationEngine(
      j,
      FileOps(internal, shared),
    ).run(items, isCancelled: () => n++ >= 3);
    expect(r.cancelled, isTrue);
    expect(r.moved, 3);
    await j.delete();

    final back = await newJournal(rollback: true);
    final r2 = await PhotoMigrationEngine(
      back,
      FileOps(shared, internal),
    ).run(items);
    expect(r2.complete, isTrue);
    expect(r2.moved, 3);
    expect(r2.alreadyThere, 2);
    expect(await names(shared), isEmpty);
    for (final it in items) {
      expect(
        await File(p.join(internal, it.fileName)).readAsString(),
        'photo ${it.timestamp}',
      );
    }
    expect((await MigrationJournal.load(journalPath))!.header.rollback, isTrue);
  });
  test('the retry flag survives a reload of the journal', () async {
    await MigrationJournal.create(
      journalPath,
      const MigrationHeader(
        direction: MigrationDirection.toShared,
        folder: 'Leo',
        startedMs: 5,
        retry: true,
      ),
    );
    final h = (await MigrationJournal.load(journalPath))!.header;
    expect(h.retry, isTrue);
    expect(h.rollback, isFalse);
    expect(h.toJson().containsKey('retry'), isTrue);
    await File(journalPath).delete();
    await newJournal();
    final plain = (await MigrationJournal.load(journalPath))!.header;
    expect(plain.retry, isFalse);
    expect(plain.toJson().containsKey('retry'), isFalse);
  });

  group('replacing a journal', () {
    const forward = MigrationHeader(
      direction: MigrationDirection.move,
      folder: 'B',
      fromFolder: 'A',
      startedMs: 1,
    );
    const back = MigrationHeader(
      direction: MigrationDirection.move,
      folder: 'A',
      fromFolder: 'B',
      startedMs: 2,
      rollback: true,
    );

    tearDown(() => MigrationJournal.debugBeforeReplace = null);

    test('the path always holds a whole journal', () async {
      final old = await MigrationJournal.create(journalPath, forward);
      await old.record('1001', MigrationState.done);
      final before = File(journalPath).readAsStringSync();
      // A leftover of an earlier kill is not taken for the new journal.
      File(
        '$journalPath${MigrationJournal.replaceSuffix}',
      ).writeAsStringSync('torn');
      MigrationJournal.debugBeforeReplace = () async {
        // A kill here: the old journal is still there, whole.
        expect(File(journalPath).readAsStringSync(), before);
        final next = await MigrationJournal.load(
          '$journalPath${MigrationJournal.replaceSuffix}',
        );
        expect(next!.header.rollback, isTrue);
      };
      final rj = await MigrationJournal.replace(old, back);
      expect(rj.file.path, journalPath);
      expect(
        File('$journalPath${MigrationJournal.replaceSuffix}').existsSync(),
        isFalse,
      );
      final loaded = (await MigrationJournal.load(journalPath))!;
      expect(loaded.header.rollback, isTrue);
      expect(loaded.header.folder, 'A');
      expect(loaded.stateOf('1001'), isNull);
      await rj.record('1001', MigrationState.done);
      expect(
        (await MigrationJournal.load(journalPath))!.stateOf('1001'),
        MigrationState.done,
      );
    });

    test('a kill before the swap leaves the old journal', () async {
      final old = await MigrationJournal.create(journalPath, forward);
      await old.record('1001', MigrationState.done);
      final before = File(journalPath).readAsStringSync();
      MigrationJournal.debugBeforeReplace = () async =>
          throw const FileSystemException('killed');
      await expectLater(
        MigrationJournal.replace(old, back),
        throwsA(isA<FileSystemException>()),
      );
      expect(File(journalPath).readAsStringSync(), before);
      final loaded = (await MigrationJournal.load(journalPath))!;
      expect(loaded.header.rollback, isFalse);
      expect(loaded.stateOf('1001'), MigrationState.done);
      // The next replace starts clean over the leftover.
      MigrationJournal.debugBeforeReplace = null;
      await MigrationJournal.replace(loaded, back);
      expect(
        (await MigrationJournal.load(journalPath))!.header.rollback,
        isTrue,
      );
    });
  });
}
