import 'dart:io';

import 'package:agelapse/services/cancellation_token.dart';
import 'package:agelapse/services/face_stabilizer.dart';
import 'package:agelapse/services/isolate_manager.dart';
import 'package:agelapse/services/isolate_pool.dart';
import 'package:agelapse/utils/stabilizer_utils/stabilizer_utils.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import '../full_disk.dart';
import '../open_files.dart';

/// Stopping a stabilization kills isolates at any time. A file that one is just
/// opening stays open until the app ends, and Windows does not let an open file
/// be deleted, renamed or replaced. So none of them may touch a file.
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final pool = IsolatePool.instance;
  final png = img.encodePng(img.Image(width: 80, height: 60));
  late Directory dir;
  late String photo;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('cancelled');
    photo = p.join(dir.path, 'photo.png');
    await File(photo).writeAsBytes(png);
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => dir.path,
    );
    await pool.initialize();
  });

  tearDown(() async {
    pool.killAll();
    await deleteWithNoneOpen(dir);
  });

  String file(String name) => p.join(dir.path, name);

  // The full disk is only there for what does not run in an isolate.
  test('files are written outside of the isolates', () async {
    Future<T> whenFull<T>(Future<T> Function() write) =>
        withFullDisk((path) => path != photo, write);

    expect(
      await whenFull(
        () => FaceStabilizer.saveBytesToPngFile(png, file('1.png')),
      ),
      'NoSpaceLeftError',
    );
    await whenFull(() => StabUtils.writeImage(file('2.png'), png));
    await whenFull(
      () => StabUtils.writeImagesBytesToJpgFile(png, file('3.jpg')),
    );
    pool.killAll();
    await whenFull(
      () => StabUtils.writeImagesBytesToJpgFile(png, file('4.jpg')),
    );
    await expectLater(
      whenFull(() => StabUtils.flipImageHorizontally(photo)),
      throwsA(isA<FileSystemException>()),
    );
    for (final name in ['1.png', '2.png', '3.jpg', '4.jpg']) {
      expect(File(file(name)).existsSync(), isFalse, reason: name);
    }
  });

  test('photos are read outside of the isolates', () async {
    final missing = file('missing.png');
    final read = IOOverrides.runWithIOOverrides(
      () => StabUtils.rotateImageClockwise(missing),
      _Instead(missing, photo),
    );
    final turned = img.decodePng(await (await read).readAsBytes())!;
    expect((turned.width, turned.height), (60, 80));
  });

  test('no file stays open when the isolates are killed', () async {
    for (var i = 0; i < 40; i++) {
      await pool.initialize();
      final work = [
        FaceStabilizer.saveBytesToPngFile(png, file('$i.png')),
        _ignoreStop(StabUtils.writeImagesBytesToJpgFile(png, file('$i.jpg'))),
        _ignoreStop(StabUtils.flipImageHorizontally(photo)),
      ];
      await Future<void>.delayed(Duration(microseconds: i * 250));
      IsolateManager.instance.killAll();
      pool.killAll();
      await Future.wait(work);
      // A frame that is being saved is saved.
      expect(await File(file('$i.png')).readAsBytes(), png);
    }
  });

  // Otherwise the stopped stabilization never ends.
  test('who waits for an isolate that is killed gets an answer', () async {
    pool.killAll();
    for (final work in <Future<Object?> Function()>[
      () => FaceStabilizer.saveBytesToPngFile(png, file('1.png')),
      () => StabUtils.writeImagesBytesToJpgFile(png, file('1.jpg')),
      () => StabUtils.compositeBlackPngBytes(png),
      () => StabUtils.thumbnailJpgFromPngBytes(png),
      () => StabUtils.thumbnailPngFromPngBytes(png),
      () => StabUtils.getImageDimensionsFromBytesAsync(png),
      () => StabUtils.generateStabilizedImageBytesCVAsync(
        png,
        0,
        1,
        0,
        0,
        80,
        60,
      ),
      () => StabUtils.flipImageHorizontally(photo),
    ]) {
      var isDone = false;
      final result = _ignoreStop(work()).whenComplete(() => isDone = true);
      while (!isDone) {
        IsolateManager.instance.killAll();
        await Future<void>.delayed(Duration.zero);
      }
      await result;
    }
  }, timeout: const Timeout(Duration(minutes: 1)));
}

Future<void> _ignoreStop(Future<Object?> work) async {
  try {
    await work;
  } on CancelledException {
    // It was killed.
  }
}

/// Has [other] where [path] is.
final class _Instead extends IOOverrides {
  _Instead(this.path, this.other);

  final String path;
  final String other;

  @override
  File createFile(String path) =>
      super.createFile(path == this.path ? other : path);
}
