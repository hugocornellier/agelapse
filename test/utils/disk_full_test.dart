import 'dart:io';

import 'package:agelapse/services/model_loading/model_service.dart';
import 'package:agelapse/utils/disk_full.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The numbers for a full disk, or for a folder that is not empty, of any
/// system, and two that are close to them.
const _codes = [28, 39, 66, 69, 112, 122, 145, 280, 395];

void main() {
  for (final (system, full) in [
    ('windows', [39, 112]),
    ('macos', [28, 69]),
    ('ios', [28, 69]),
    ('linux', [28, 122]),
    ('android', [28, 122]),
  ]) {
    test('knows a full disk on $system', () {
      expect([
        for (final code in _codes)
          if (isDiskFull(
            FileSystemException('writeFrom failed', 'a', OSError('', code)),
            system: system,
          ))
            code,
      ], full);
    });
  }

  test('uses the numbers of this system, for texts too', () {
    final full = Platform.isWindows
        ? [39, 112]
        : Platform.isMacOS
        ? [28, 69]
        : [28, 122];
    for (final code in _codes) {
      final error = FileSystemException('failed', 'a', OSError('', code));
      final reason = '$error';
      expect(isDiskFull(error), full.contains(code), reason: reason);
      expect(
        ModelService.isDiskFull(reason),
        full.contains(code),
        reason: reason,
      );
    }
  });

  test('knows when the database cannot grow', () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfiNoIsolate.openDatabase(
      inMemoryDatabasePath,
    );
    addTearDown(db.close);
    await db.execute('CREATE TABLE T (a UNIQUE)');
    await db.rawQuery('PRAGMA max_page_count = 1');
    Matcher isError({required bool isFull}) => throwsA(
      isA<DatabaseException>().having(isDiskFull, 'is a full disk', isFull),
    );
    await db.insert('T', {'a': 1});
    await expectLater(db.insert('T', {'a': 1}), isError(isFull: false));
    await expectLater(
      db.rawInsert('INSERT INTO T VALUES (zeroblob(100000))'),
      isError(isFull: true),
    );
  });

  test('other errors are not a full disk', () {
    expect(isDiskFull(const FileSystemException('failed')), isFalse);
    expect(isDiskFull(const SocketException('failed')), isFalse);
    expect(isDiskFull(StateError('errno = 28, errno = 112')), isFalse);
  });

  test('a folder that is not empty is not a full disk', () {
    final dir = Directory.systemTemp.createTempSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/a').createSync();
    expect(
      dir.deleteSync,
      throwsA(
        isA<FileSystemException>()
            .having(isDiskFull, 'is a full disk', isFalse)
            .having((e) => ModelService.isDiskFull('$e'), 'in text', isFalse),
      ),
    );
  });
}
