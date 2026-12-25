import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/utils/colour_profile.dart';
import 'package:agelapse/utils/frame_encoder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// Frames from before they were marked with their colour space.
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('frame_encoder'));
  tearDown(() => dir.deleteSync(recursive: true));

  final frameSpace = frameColourFor(ColourProfile.displayP3);

  String write(List<int> rgb, {FrameColour? marked, int channels = 3}) {
    final image = img.Image(width: 8, height: 6, numChannels: channels);
    img.fill(image, color: img.ColorRgba8(rgb[0], rgb[1], rgb[2], 255));
    if (channels == 4) image.setPixelRgba(0, 0, 0, 0, 0, 0);
    final png = img.encodePng(image);
    final file = File('${dir.path}/frame.png')
      ..writeAsBytesSync(marked == null ? png : tagFrame(png, marked));
    return file.path;
  }

  List<int> pixel(String path) {
    final p = img.decodePng(File(path).readAsBytesSync())!.getPixel(4, 3);
    return [p.r.toInt(), p.g.toInt(), p.b.toInt()];
  }

  void expectNear(List<int> actual, List<int> expected) {
    for (var i = 0; i < 3; i++) {
      expect(actual[i], closeTo(expected[i], 1), reason: '$actual');
    }
  }

  test('a frame of an sRGB photo is only marked', () async {
    final path = write([200, 150, 120]);
    expect(await repairFrameColour(path, ColourProfile.srgb), FrameColour.srgb);
    expect(await readFileFrameColour(path), FrameColour.srgb);
    expect(pixel(path), [200, 150, 120]);
  });

  test('a frame of a Display P3 photo gets its colours back', () async {
    final path = write([200, 150, 120]);
    expect(await repairFrameColour(path, ColourProfile.displayP3), frameSpace);
    expect(await readFileFrameColour(path), frameSpace);
    expectNear(
      pixel(path),
      frameSpace == FrameColour.displayP3 ? [200, 150, 120] : [209, 147, 115],
    );
  });

  test('a frame of a photo in another space is converted', () async {
    final other = readColourProfile(
      File('assets/test_fixtures/sample_cats/day2.jpg').readAsBytesSync(),
    );
    final path = write([200, 150, 120], channels: 4);
    expect(await repairFrameColour(path, other), frameSpace);
    final bgr = Uint8List.fromList(pixel(path).reversed.toList());
    convertPixels(
      bgr,
      channels: 3,
      is16Bit: false,
      from: ColourProfile.ofFrame(frameSpace),
      to: FrameColour.srgb,
    );
    // By LittleCMS.
    expectNear(bgr.reversed.toList(), [217, 159, 127]);
    final frame = img.decodePng(File(path).readAsBytesSync())!;
    expect(frame.getPixel(0, 0).a, 0);
  });

  test('a frame that is marked right is left alone', () async {
    final path = write([200, 150, 120], marked: FrameColour.srgb);
    final before = File(path).readAsBytesSync();
    expect(
      await repairFrameColour(path, ColourProfile.displayP3),
      FrameColour.srgb,
    );
    expect(File(path).readAsBytesSync(), before);
  });

  test('a broken frame stays as it is, without leftovers', () async {
    final other = readColourProfile(
      File('assets/test_fixtures/sample_cats/day2.jpg').readAsBytesSync(),
    );
    final path = write([200, 150, 120]);
    final broken = File(path).readAsBytesSync().sublist(0, 40);
    File(path).writeAsBytesSync(broken);
    await expectLater(repairFrameColour(path, other), throwsA(anything));
    expect(File(path).readAsBytesSync(), broken);
    expect(dir.listSync(), hasLength(1));
  });
}
