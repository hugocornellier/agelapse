import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/utils/atomic_file.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../full_disk.dart';

void main() {
  late Directory dir;
  late File file;
  final before = Uint8List.fromList([1, 2, 3, 4]);
  final after = Uint8List.fromList([5, 6, 7, 8, 9, 10]);

  setUp(() {
    dir = Directory.systemTemp.createTempSync('atomic_file');
    file = File(p.join(dir.path, '1700.jpg'))..writeAsBytesSync(before);
  });
  tearDown(() {
    hasWindowsLocks = Platform.isWindows;
    dir.deleteSync(recursive: true);
  });

  Set<String> names() => {
    for (final entry in dir.listSync()) p.basename(entry.path),
  };

  test('replaces a file', () async {
    expect(await replaceFile(file.path, after), isTrue);
    expect(file.readAsBytesSync(), after);
    expect(names(), {'1700.jpg'});
  });

  test('makes a file that is not there', () async {
    file.deleteSync();
    expect(await replaceFile(file.path, after), isTrue);
    expect(file.readAsBytesSync(), after);
  });

  test('changes nothing when that is obsolete by then', () async {
    expect(
      await replaceFile(
        file.path,
        after,
        isObsolete: () async {
          // The slow part is done.
          expect(names(), hasLength(2));
          return true;
        },
      ),
      isFalse,
    );
    expect(file.readAsBytesSync(), before);
    expect(names(), {'1700.jpg'});
  });

  test('a full disk leaves the old file, and nothing else', () async {
    await expectLater(
      withFullDisk(
        (_) => true,
        () => replaceFile(file.path, after),
        errorCode: 28,
      ),
      throwsA(
        isA<FileSystemException>().having(
          (e) => e.osError?.errorCode,
          'errorCode',
          28,
        ),
      ),
    );
    expect(file.readAsBytesSync(), before);
    expect(names(), {'1700.jpg'});
  });

  // Windows has to wait for the reader, the others need not.
  test('replaces a file that is being read', () async {
    final reader = file.openSync();
    final read = Future.delayed(const Duration(milliseconds: 200), () {
      final seen = reader.readSync(9);
      reader.closeSync();
      return seen;
    });
    expect(await replaceFile(file.path, after), isTrue);
    expect(file.readAsBytesSync(), after);
    expect(names(), {'1700.jpg'});
    expect(await read, before);
  });

  test('writes into a file that stays open when it may', () async {
    final reader = file.openSync();
    addTearDown(reader.closeSync);
    expect(await replaceFile(file.path, after, mayOverwrite: true), isTrue);
    expect(file.readAsBytesSync(), after);
    expect(names(), {'1700.jpg'});
  });

  // What Windows does while a file is open.
  for (final error in [5, 32, 33, 1224]) {
    test('waits while the old file is in use ($error)', () async {
      hasWindowsLocks = true;
      await withFilesInUse(
        error,
        times: 3,
        () => replaceFile(file.path, after),
      );
      expect(file.readAsBytesSync(), after);
      expect(names(), {'1700.jpg'});
    });
  }

  test('leaves a file that stays in use', () async {
    hasWindowsLocks = true;
    await expectLater(
      withFilesInUse(32, () => replaceFile(file.path, after)),
      throwsA(isA<FileSystemException>()),
    );
    expect(file.readAsBytesSync(), before);
    expect(names(), {'1700.jpg'});
  });

  test('writes into a file that stays in use when it may', () async {
    hasWindowsLocks = true;
    final done = await withFilesInUse(
      32,
      () => replaceFile(file.path, after, mayOverwrite: true),
    );
    expect(done, isTrue);
    expect(file.readAsBytesSync(), after);
    expect(names(), {'1700.jpg'});
  });

  // 5 is a broken disk elsewhere, 395 is what OneDrive says.
  for (final (windows, error) in [(false, 5), (true, 1), (true, 395)]) {
    test('does not wait for another reason ($windows, $error)', () async {
      hasWindowsLocks = windows;
      var asked = 0;
      Future<bool> replace({required bool mayOverwrite}) => withFilesInUse(
        error,
        () => replaceFile(
          file.path,
          after,
          isObsolete: () async => ++asked == 0,
          mayOverwrite: mayOverwrite,
        ),
      );

      await expectLater(
        replace(mayOverwrite: false),
        throwsA(isA<FileSystemException>()),
      );
      expect(asked, 1);
      expect(file.readAsBytesSync(), before);
      expect(names(), {'1700.jpg'});

      expect(await replace(mayOverwrite: true), isTrue);
      expect(asked, 2);
      expect(file.readAsBytesSync(), after);
      expect(names(), {'1700.jpg'});
    });
  }

  test('asks again whether it is obsolete after waiting', () async {
    hasWindowsLocks = true;
    var asked = 0;
    final done = await withFilesInUse(
      32,
      times: 1,
      () => replaceFile(file.path, after, isObsolete: () async => ++asked == 2),
    );
    expect(done, isFalse);
    expect(file.readAsBytesSync(), before);
    expect(names(), {'1700.jpg'});
  });

  for (final mayOverwrite in [false, true]) {
    test('writes again what was removed because the clock was set '
        '($mayOverwrite)', () async {
      var asked = 0;
      final done = await replaceFile(
        file.path,
        after,
        mayOverwrite: mayOverwrite,
        isObsolete: () async {
          if (asked++ == 0) {
            await deleteUnfinishedFrames(
              dir.path,
              DateTime.now()
                  .add(const Duration(days: 1))
                  .microsecondsSinceEpoch,
            );
            expect(names(), {'1700.jpg'});
          }
          return false;
        },
      );
      expect(done, isTrue);
      expect(asked, 2);
      expect(file.readAsBytesSync(), after);
      expect(names(), {'1700.jpg'});
    });
  }

  test('does not make a folder that is gone', () async {
    await expectLater(
      replaceFile(p.join(dir.path, 'gone', '1700.jpg'), after),
      throwsA(isA<PathNotFoundException>()),
    );
  });

  test('the end of the app leaves the old file, and what is removed', () async {
    await killedWhileWriting(() => replaceFile(file.path, after));
    expect(file.readAsBytesSync(), before);
    final left = names().difference({'1700.jpg'}).single;
    expect(isUnfinishedFrame(left), isTrue);
    await deleteUnfinishedFrames(
      dir.path,
      DateTime.now().microsecondsSinceEpoch + 1,
    );
    expect(names(), {'1700.jpg'});
  });

  test('only old unfinished frames are removed', () async {
    const removed = [
      '1700.png.1000.tmp',
      '-1700.png.1999.tmp',
      '1700.jpg.1000.tmp',
    ];
    const unfinished = [
      '1700.png.2000.tmp',
      '1700.png.99999999999999999999.tmp',
    ];
    const other = [
      '1700.png',
      '1700.jpg',
      '1700.png.tmp',
      '1700.gif.1000.tmp',
      '1700.png.1000.tmp.png',
      'x1700.png.1000.tmp',
      'holiday.png.1000.tmp',
      '1700.png.1000',
    ];
    for (final name in [...removed, ...unfinished, ...other]) {
      File(p.join(dir.path, name)).writeAsBytesSync([1]);
      expect(
        isUnfinishedFrame(p.join(dir.path, name)),
        !other.contains(name),
        reason: name,
      );
    }
    Directory(p.join(dir.path, '1.png.1.tmp')).createSync();
    await deleteUnfinishedFrames(dir.path, 2000);
    expect(names(), {...unfinished, ...other, '1.png.1.tmp'});
    await deleteUnfinishedFrames(p.join(dir.path, 'none'), 2000);
  });
}
