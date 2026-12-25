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
  tearDown(() => dir.deleteSync(recursive: true));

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
      withFullDisk((_) => true, () => replaceFile(file.path, after)),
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
