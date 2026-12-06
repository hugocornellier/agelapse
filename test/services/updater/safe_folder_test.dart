import 'dart:io';

import 'package:agelapse/services/updater/safe_folder.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final posix = !Platform.isWindows;

  group('stat output', () {
    test('GNU and BSD forms', () {
      final gnu = parseStatOutput('1000 41ed\n')!;
      expect(gnu.uid, 1000);
      expect(gnu.isDirectory, isTrue);
      expect(gnu.isLink, isFalse);
      expect(gnu.worldWritable, isFalse);
      expect(gnu.groupWritable, isFalse);
      final tmp = parseStatOutput('0 43ff')!;
      expect(tmp.worldWritable, isTrue);
      expect(tmp.sticky, isTrue);
      final link = parseStatOutput('501 a1ff')!;
      expect(link.isLink, isTrue);
      expect(link.isDirectory, isFalse);
      final private = parseStatOutput('501 41c0')!;
      expect(private.openToOthers, isFalse);
      expect(parseStatOutput('501 41fd')!.groupWritable, isTrue);
    });

    test('anything else is unreadable', () {
      for (final bad in ['', 'x y', '1000', '1000 41ed extra', 'stat: no']) {
        expect(parseStatOutput(bad), isNull, reason: bad);
      }
    });
  });

  group('a folder owned by this user', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('agelapse-safe-test-');
    });

    tearDown(() async {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    test('is accepted when it is ours and not open to everyone', () async {
      final dir = Directory('${tmp.path}/apps')..createSync();
      await Process.run('chmod', ['755', dir.path]);
      expect(await isFolderOwnedByUser(dir.path), isTrue);
      await Process.run('chmod', ['775', dir.path]);
      expect(await isFolderOwnedByUser(dir.path), isTrue);
    }, skip: posix ? false : 'POSIX only');

    test('is refused when everyone may write it', () async {
      final dir = Directory('${tmp.path}/apps')..createSync();
      await Process.run('chmod', ['777', dir.path]);
      expect(await isFolderOwnedByUser(dir.path), isFalse);
    }, skip: posix ? false : 'POSIX only');

    test('is refused when it is a link or missing', () async {
      final dir = Directory('${tmp.path}/apps')..createSync();
      final link = Link('${tmp.path}/via-link')..createSync(dir.path);
      expect(await isFolderOwnedByUser(link.path), isFalse);
      expect(await isFolderOwnedByUser('${tmp.path}/missing'), isFalse);
    }, skip: posix ? false : 'POSIX only');

    test('is refused when someone else owns it', () async {
      expect(
        await isFolderOwnedByUser(
          '/x',
          read: (_) async => const PathInfo(uid: 0, mode: 0x41ed),
          uid: () => 1000,
        ),
        isFalse,
      );
      expect(
        await isFolderOwnedByUser(
          '/x',
          read: (_) async => const PathInfo(uid: 1000, mode: 0x41ed),
          uid: () => 1000,
        ),
        isTrue,
      );
    });
  });
}
