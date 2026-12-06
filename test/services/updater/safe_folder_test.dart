import 'dart:io';

import 'package:agelapse/services/updater/safe_folder.dart';
import 'package:agelapse/services/updater/update_download.dart';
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

  group('the private update folder', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('agelapse-safe-test-');
      tmp = Directory(tmp.resolveSymbolicLinksSync());
    });

    tearDown(() async {
      if (tmp.existsSync()) {
        if (posix) await Process.run('chmod', ['-R', 'u+rwx', tmp.path]);
        await tmp.delete(recursive: true);
      }
    });

    Future<String> modeOf(String path) async {
      final info = await readPathInfo(path);
      return (info!.mode & 0x1FF).toRadixString(8);
    }

    final refused = throwsA(
      isA<UpdateFailure>()
          .having((f) => f.offerReleasePage, 'offers the page', isTrue)
          .having((f) => f.message, 'message', contains('private folder')),
    );

    test('a missing folder is created for this user only', () async {
      final dir = await ensurePrivateFolder('${tmp.path}/cache/updater');
      expect(dir.path, '${tmp.path}/cache/updater');
      expect(await modeOf(dir.path), '700');
      expect(await isFolderOwnedByUser(dir.path), isTrue);
      // Again: nothing changes, nothing is refused.
      File('${dir.path}/helper.log').writeAsStringSync('kept');
      await ensurePrivateFolder(dir.path);
      expect(File('${dir.path}/helper.log').readAsStringSync(), 'kept');
    }, skip: posix ? false : 'POSIX only');

    test(
      'an existing folder of ours open to everyone is closed and emptied',
      () async {
        final dir = Directory('${tmp.path}/updater')..createSync();
        await Process.run('chmod', ['777', dir.path]);
        // Planted while it was open: a file, a folder, and a link out.
        File('${dir.path}/work/agelapse.tar.gz').createSync(recursive: true);
        final outside = File('${tmp.path}/outside')..writeAsStringSync('x');
        Link('${dir.path}/helper.log').createSync(outside.path);
        await ensurePrivateFolder(dir.path);
        expect(await modeOf(dir.path), '700');
        expect(dir.listSync(), isEmpty);
        expect(outside.readAsStringSync(), 'x', reason: 'link not followed');
      },
      skip: posix ? false : 'POSIX only',
    );

    test('a link in its place is refused and left alone', () async {
      final elsewhere = Directory('${tmp.path}/elsewhere')..createSync();
      File('${elsewhere.path}/theirs').writeAsStringSync('x');
      final link = Link('${tmp.path}/updater')..createSync(elsewhere.path);
      await expectLater(ensurePrivateFolder(link.path), refused);
      expect(link.targetSync(), elsewhere.path);
      expect(File('${elsewhere.path}/theirs').readAsStringSync(), 'x');
    }, skip: posix ? false : 'POSIX only');

    test('a file in its place is refused', () async {
      File('${tmp.path}/updater').writeAsStringSync('x');
      await expectLater(ensurePrivateFolder('${tmp.path}/updater'), refused);
    }, skip: posix ? false : 'POSIX only');

    test('a folder owned by someone else is refused', () async {
      final dir = Directory('${tmp.path}/updater')..createSync();
      Future<PathInfo?> read(String path) async {
        final real = await readPathInfo(path);
        if (path != dir.path || real == null) return real;
        return PathInfo(uid: real.uid + 1, mode: 0x41c0);
      }

      await expectLater(ensurePrivateFolder(dir.path, read: read), refused);
    }, skip: posix ? false : 'POSIX only');

    test('a folder inside one that others may change is refused', () async {
      final shared = Directory('${tmp.path}/shared')..createSync();
      await Process.run('chmod', ['777', shared.path]);
      await expectLater(ensurePrivateFolder('${shared.path}/updater'), refused);
      // Inside a folder owned by another user (not root).
      final theirs = Directory('${tmp.path}/theirs')..createSync();
      Future<PathInfo?> read(String path) async {
        final real = await readPathInfo(path);
        if (path != theirs.path || real == null) return real;
        return PathInfo(uid: real.uid + 1, mode: 0x41ed);
      }

      await expectLater(
        ensurePrivateFolder('${theirs.path}/updater', read: read),
        refused,
      );
    }, skip: posix ? false : 'POSIX only');

    test('a sticky shared folder like /tmp may hold it', () async {
      final sticky = Directory('${tmp.path}/sticky')..createSync();
      await Process.run('chmod', ['1777', sticky.path]);
      final dir = await ensurePrivateFolder('${sticky.path}/updater');
      expect(await modeOf(dir.path), '700');
    }, skip: posix ? false : 'POSIX only');

    test(
      'each attempt gets an empty work folder; old ones are removed',
      () async {
        final root = '${tmp.path}/updater';
        final first = await prepareWorkFolder(root);
        expect(first.path, '$root/work');
        File('${first.path}/old.part').writeAsStringSync('x');
        final second = await prepareWorkFolder(root);
        expect(second.listSync(), isEmpty);
        expect(await modeOf(second.path), '700');
        // A link left as the work folder is removed, not followed.
        await second.delete();
        final elsewhere = Directory('${tmp.path}/elsewhere')..createSync();
        File('${elsewhere.path}/theirs').writeAsStringSync('x');
        Link('$root/work').createSync(elsewhere.path);
        final third = await prepareWorkFolder(root);
        expect(
          FileSystemEntity.typeSync(third.path, followLinks: false),
          FileSystemEntityType.directory,
        );
        expect(File('${elsewhere.path}/theirs').readAsStringSync(), 'x');
      },
      skip: posix ? false : 'POSIX only',
    );

    test('Windows: a new folder is created, a link is refused', () async {
      final dir = await ensurePrivateFolder(
        '${tmp.path}\\cache\\updater',
        windows: true,
      );
      expect(dir.existsSync(), isTrue);
      final elsewhere = Directory('${tmp.path}\\elsewhere')..createSync();
      File('${elsewhere.path}\\theirs').writeAsStringSync('x');
      final link = Link('${tmp.path}\\cache\\linked')
        ..createSync(elsewhere.path);
      await expectLater(ensurePrivateFolder(link.path, windows: true), refused);
      await expectLater(prepareWorkFolder(link.path, windows: true), refused);
      expect(File('${elsewhere.path}\\theirs').readAsStringSync(), 'x');
    }, skip: Platform.isWindows ? false : 'Windows only');
  });

  group('the downloaded file is checked again before use', () {
    test('a file changed on disk is refused', () async {
      final tmp = await Directory.systemTemp.createTemp('agelapse-sha-test-');
      addTearDown(() => tmp.delete(recursive: true));
      final f = File('${tmp.path}/a')..writeAsStringSync('x');
      const shaOfX =
          '2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881';
      await verifyFileSha256(f, shaOfX);
      await verifyFileSha256(f, shaOfX.toUpperCase());
      f.writeAsStringSync('y');
      await expectLater(
        verifyFileSha256(f, shaOfX),
        throwsA(isA<UpdateFailure>()),
      );
      f.deleteSync();
      await expectLater(
        verifyFileSha256(f, shaOfX),
        throwsA(isA<UpdateFailure>()),
      );
    });
  });
}
