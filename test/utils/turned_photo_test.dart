import 'dart:io';

import 'package:agelapse/services/face_stabilizer.dart';
import 'package:agelapse/services/isolate_pool.dart';
import 'package:agelapse/utils/colour_profile.dart';
import 'package:agelapse/utils/stabilizer_utils/stabilizer_utils.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final pool = IsolatePool.instance;
  late Directory dir;
  String file(String name) => p.join(dir.path, name);

  /// Left half red, right half green, 80 x 60.
  Uint8List photo(ColourProfile profile) {
    final image = img.Image(width: 80, height: 60);
    img.fill(image, color: img.ColorRgb8(20, 200, 20));
    img.fillRect(
      image,
      x1: 0,
      y1: 0,
      x2: 39,
      y2: 59,
      color: img.ColorRgb8(200, 20, 20),
    );
    return embedColourProfile(img.encodeJpg(image, quality: 100), profile);
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('turned_photo_test');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => dir.path,
    );
  });
  tearDown(() async {
    pool.killAll();
    await dir.delete(recursive: true);
  });

  for (final (name, turn, size, redAt) in [
    ('flipped', StabUtils.flipImageHorizontally, (80, 60), (70, 30)),
    ('cw', StabUtils.rotateImageClockwise, (60, 80), (30, 10)),
    ('ccw', StabUtils.rotateImageCounterClockwise, (60, 80), (30, 70)),
  ]) {
    test('a $name photo keeps its colours', () async {
      for (final isP3 in [true, false]) {
        final path = file('$isP3.jpg');
        await File(path).writeAsBytes(
          photo(isP3 ? ColourProfile.displayP3 : ColourProfile.srgb),
        );
        final png = await (await turn(path)).readAsBytes();
        expect(readColourProfile(png).isDisplayP3, isP3);
        expect(readColourProfile(png).isSrgb, !isP3);
        final image = img.decodePng(png)!;
        expect((image.width, image.height), size);
        final red = image.getPixel(redAt.$1, redAt.$2);
        expect(red.r, closeTo(200, 4));
        expect(red.g, closeTo(20, 4));
      }
    });

    test('a $name photo is made of what was decoded', () async {
      final turned = await turn(
        file('missing.heic'),
        preDecodedBytes: photo(ColourProfile.displayP3),
      );
      final png = await turned.readAsBytes();
      expect(readColourProfile(png).isDisplayP3, isTrue);
      expect(img.decodePng(png)!.width, size.$1);
    });
  }

  for (final hasPool in [true, false]) {
    test('a jpg keeps its colours, pool: $hasPool', () async {
      if (hasPool) await pool.initialize();
      await StabUtils.writeImagesBytesToJpgFile(
        photo(ColourProfile.displayP3),
        file('1.jpg'),
      );
      final jpg = await File(file('1.jpg')).readAsBytes();
      expect(readColourProfile(jpg).isDisplayP3, isTrue);
    });
  }

  test('a frame that cannot be saved is no success', () async {
    await Directory(file('1.png/x')).create(recursive: true);
    expect(
      await FaceStabilizer.saveBytesToPngFile(
        photo(ColourProfile.srgb),
        file('1.png'),
      ),
      'Error',
    );
  });
}
