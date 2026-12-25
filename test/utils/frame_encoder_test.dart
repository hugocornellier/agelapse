import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/utils/colour_profile.dart';
import 'package:agelapse/utils/frame_encoder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:opencv_dart/opencv_dart.dart' as cv;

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

  group('the border of an old frame', () {
    const background = [138, 58, 30];
    const size = (160, 120);

    cv.Mat turned(cv.Mat photo, cv.Scalar border) {
      final turn = cv.getRotationMatrix2D(cv.Point2f(50, 45), 12, 1);
      turn.set<double>(0, 2, turn.at<double>(0, 2) + 30);
      turn.set<double>(1, 2, turn.at<double>(1, 2) + 15);
      return cv.warpAffine(
        photo,
        turn,
        size,
        flags: cv.INTER_CUBIC,
        borderMode: cv.BORDER_CONSTANT,
        borderValue: border,
      );
    }

    /// A frame as the stabilizer makes them: a photo in [profile], turned and
    /// moved, over [border].
    cv.Mat stabilized(cv.Scalar border) {
      final photo = cv.Mat.create(
        rows: 90,
        cols: 100,
        type: cv.MatType.CV_8UC3,
      );
      final px = photo.data;
      for (var i = 0; i < px.length; i += 3) {
        px.setAll(i, [i ~/ 3 % 100 * 2, 150, 60 + i ~/ 300]);
      }
      // Not a part of the border, although it has the same numbers.
      for (var y = 40; y < 50; y++) {
        for (var x = 45; x < 55; x++) {
          px.setAll((y * 100 + x) * 3, background);
        }
      }
      return turned(photo, border);
    }

    test('becomes what the border of a new frame is', () async {
      final others = readColourProfile(
        File('assets/test_fixtures/sample_cats/day2.jpg').readAsBytesSync(),
      );
      for (final profile in [ColourProfile.displayP3, others]) {
        // Up to 2.8.0 the numbers of the background went in as they are.
        final old = cv.imencode('.png', stabilized(cv.Scalar(138, 58, 30))).$2;
        final path = (File(
          '${dir.path}/frame.png',
        )..writeAsBytesSync(old)).path;
        expect(
          await repairFrameColour(path, profile, backgroundBgr: background),
          frameSpace,
        );
        final source = cv.Mat.zeros(1, 1, cv.MatType.CV_8UC3);
        final fresh = encodeFrame(
          stabilized(frameBorder(source, background, profile)),
          profile,
          compression: 1,
        )!;
        final a = img.decodePng(File(path).readAsBytesSync())!;
        final b = img.decodePng(fresh)!;
        // How much of each pixel is photo. In between, the two are blended.
        final share = turned(
          cv.Mat.ones(90, 100, cv.MatType.CV_32FC1),
          cv.Scalar(0),
        );
        var borders = 0, photos = 0;
        for (final p in a) {
          final q = b.getPixel(p.x, p.y);
          final isSame = [
            p.r - q.r,
            p.g - q.g,
            p.b - q.b,
          ].every((d) => d.abs() <= 1);
          final part = share.at<double>(p.y, p.x);
          final isBorder = part.abs() < 1e-6;
          final isPhoto = (part - 1).abs() < 1e-6;
          if (isBorder) borders++;
          if (isPhoto) photos++;
          if (isBorder || isPhoto) {
            expect(isSame, isTrue, reason: '${p.x}, ${p.y}: $p, $q');
          }
        }
        expect(borders, greaterThan(8000));
        expect(photos, greaterThan(8000));
        expect(a.getPixel(2, 2), b.getPixel(2, 2));
        final inside = a.getPixel(80, 60), border = a.getPixel(2, 2);
        expect((
          inside.r,
          inside.g,
          inside.b,
        ), isNot((border.r, border.g, border.b)));
        final shown = Uint8List.fromList([
          for (final v in [border.b, border.g, border.r]) v.toInt(),
        ]);
        convertPixels(
          shown,
          channels: 3,
          is16Bit: false,
          from: ColourProfile.ofFrame(frameSpace),
          to: FrameColour.srgb,
        );
        expectNear(shown, background);
      }
    });

    test('is left alone when its numbers are right', () {
      for (final grey in [0, 16, 128, 255]) {
        expect(
          repairedBorder([grey, grey, grey], ColourProfile.displayP3),
          isNull,
        );
      }
      expect(repairedBorder(null, ColourProfile.displayP3), isNull);
      expect(repairedBorder(background, ColourProfile.srgb), isNull);
    });

    test('a photo without a border is only marked', () async {
      final path = write([200, 150, 120]);
      await repairFrameColour(
        path,
        ColourProfile.displayP3,
        backgroundBgr: background,
      );
      expectNear(
        pixel(path),
        frameSpace == FrameColour.displayP3 ? [200, 150, 120] : [209, 147, 115],
      );
    });
  });

  test('a mark that was a guess can be put right', () async {
    final path = write([200, 150, 120], marked: FrameColour.srgb);
    expect(
      await repairFrameColour(path, ColourProfile.displayP3, ignoreMark: true),
      frameSpace,
    );
    expect(await readFileFrameColour(path), frameSpace);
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
