import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/utils/colour_profile.dart';
import 'package:agelapse/utils/frame_encoder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:opencv_dart/opencv_dart.dart' as cv;

import '../full_disk.dart';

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
    cv.Mat stabilized(cv.Scalar border, {required bool is16Bit}) {
      final photo = cv.Mat.create(
        rows: 90,
        cols: 100,
        type: is16Bit ? cv.MatType.CV_16UC3 : cv.MatType.CV_8UC3,
      );
      final List<int> px = is16Bit
          ? Uint16List.sublistView(photo.data)
          : photo.data;
      final unit = is16Bit ? 257 : 1;
      for (var i = 0; i < px.length; i += 3) {
        px.setAll(i, [
          i ~/ 3 % 100 * 2 * unit,
          150 * unit,
          (60 + i ~/ 300) * unit,
        ]);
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
      for (final (profile, is16Bit) in [
        (ColourProfile.displayP3, false),
        (others, false),
        (ColourProfile.srgb, true),
        (ColourProfile.displayP3, true),
        (others, true),
      ]) {
        // Up to 2.8.0 the numbers of the background went in as they are, which
        // is nearly black with 16 bits.
        final old = cv
            .imencode(
              '.png',
              stabilized(cv.Scalar(138, 58, 30), is16Bit: is16Bit),
            )
            .$2;
        final path = (File(
          '${dir.path}/frame.png',
        )..writeAsBytesSync(old)).path;
        expect(await isFrame16Bit(path), is16Bit);
        final space = frameColourFor(profile);
        final thumbnail = File('${dir.path}/thumbnail.jpg')
          ..writeAsBytesSync([1]);
        Uint8List? forThumbnail;
        expect(
          await repairFrameColour(
            path,
            profile,
            backgroundBgr: background,
            thumbnailPath: thumbnail.path,
            makeThumbnail: (frame) {
              forThumbnail = frame;
              return Uint8List.fromList([2]);
            },
          ),
          space,
        );
        final repaired = File(path).readAsBytesSync();
        expect(forThumbnail, repaired);
        expect(thumbnail.readAsBytesSync(), [2]);
        // Again changes nothing.
        await repairFrameColour(path, profile, backgroundBgr: background);
        expect(File(path).readAsBytesSync(), repaired);

        final source = cv.Mat.zeros(
          1,
          1,
          is16Bit ? cv.MatType.CV_16UC3 : cv.MatType.CV_8UC3,
        );
        final fresh = encodeFrame(
          stabilized(
            frameBorder(source, background, profile),
            is16Bit: is16Bit,
          ),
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
        // Blending can go below black. With 16 bits that cuts single pixels of
        // the border off from the edges, so there it counts from one pixel on.
        final near = is16Bit ? 1 : 0;
        bool isOnlyBorder(int x, int y) {
          for (var v = y - near; v <= y + near; v++) {
            for (var u = x - near; u <= x + near; u++) {
              if (u < 0 || v < 0 || u >= share.cols || v >= share.rows) {
                continue;
              }
              if (share.at<double>(v, u).abs() >= 1e-6) return false;
            }
          }
          return true;
        }

        final before = img.decodePng(old)!;
        var borders = 0, photos = 0;
        for (final p in a) {
          final q = b.getPixel(p.x, p.y);
          final isSame = [
            p.r - q.r,
            p.g - q.g,
            p.b - q.b,
          ].every((d) => d.abs() <= (is16Bit ? 8 : 1));
          final isBorder = isOnlyBorder(p.x, p.y);
          final isPhoto = (share.at<double>(p.y, p.x) - 1).abs() < 1e-6;
          if (isBorder) borders++;
          if (isPhoto) photos++;
          if (isBorder || isPhoto) {
            expect(isSame, isTrue, reason: '${p.x}, ${p.y}: $p, $q');
          }
          final o = before.getPixel(p.x, p.y);
          if (profile.isSrgb && (o.r, o.g, o.b) != (30, 58, 138)) {
            // Nothing but the old border is touched, not even next to it.
            expect((p.r, p.g, p.b), (o.r, o.g, o.b), reason: '${p.x}, ${p.y}');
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
          for (final v in [border.b, border.g, border.r])
            is16Bit ? (v / 257).round() : v.toInt(),
        ]);
        convertPixels(
          shown,
          channels: 3,
          is16Bit: false,
          from: ColourProfile.ofFrame(space),
          to: FrameColour.srgb,
        );
        expectNear(shown, background);
      }
    });

    test('does not undo what was saved meanwhile', () async {
      final old = cv
          .imencode('.png', stabilized(cv.Scalar(138, 58, 30), is16Bit: false))
          .$2;
      final path = '${dir.path}/frame.png';
      final thumbnail = File('${dir.path}/thumbnail.jpg');
      // Only the date tells the first from the old frame, only the size the
      // second.
      for (final length in [old.length, old.length + 1]) {
        File(path)
          ..writeAsBytesSync(old)
          ..setLastModifiedSync(DateTime(2020));
        thumbnail.writeAsBytesSync([1]);
        final saved = Uint8List(length);
        expect(
          await repairFrameColour(
            path,
            ColourProfile.displayP3,
            backgroundBgr: background,
            thumbnailPath: thumbnail.path,
            makeThumbnail: (_) {
              File(path).writeAsBytesSync(saved);
              if (length != old.length) {
                File(path).setLastModifiedSync(DateTime(2020));
              }
              return Uint8List.fromList([2]);
            },
          ),
          isNull,
        );
        expect(File(path).readAsBytesSync(), saved);
        expect(thumbnail.readAsBytesSync(), [1]);
        expect(dir.listSync(), hasLength(2));
      }
    });

    test('is repaired again when the thumbnail could not be written', () async {
      final old = cv
          .imencode('.png', stabilized(cv.Scalar(138, 58, 30), is16Bit: false))
          .$2;
      final path = '${dir.path}/frame.png';
      File(path).writeAsBytesSync(old);
      final thumbnail = File('${dir.path}/thumbnail.jpg')
        ..writeAsBytesSync([1]);
      await expectLater(
        repairFrameColour(
          path,
          ColourProfile.displayP3,
          backgroundBgr: background,
          thumbnailPath: thumbnail.path,
          makeThumbnail: (_) {
            // Nothing can be written to a folder.
            thumbnail.deleteSync();
            Directory(thumbnail.path).createSync();
            return Uint8List.fromList([2]);
          },
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(File(path).readAsBytesSync(), old);
      expect(dir.listSync(), hasLength(2));
    });

    test('and its thumbnail stay as they are when the disk is full', () async {
      final old = cv
          .imencode('.png', stabilized(cv.Scalar(138, 58, 30), is16Bit: false))
          .$2;
      final path = '${dir.path}/frame.png';
      File(path).writeAsBytesSync(old);
      final thumbnail = File('${dir.path}/thumbnail.jpg')
        ..writeAsBytesSync([1, 2]);
      Future<void> repair() => repairFrameColour(
        path,
        ColourProfile.displayP3,
        backgroundBgr: background,
        thumbnailPath: thumbnail.path,
        makeThumbnail: (_) => Uint8List.fromList([3, 4]),
      );
      bool isThumbnail(String path) => path.startsWith(thumbnail.path);
      await expectLater(
        withFullDisk(
          (path) => isThumbnail(path) && path != thumbnail.path,
          repair,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(dir.listSync(), hasLength(2));
      expect(thumbnail.readAsBytesSync(), [1, 2]);
      expect(File(path).readAsBytesSync(), old);

      await killedWhileWriting(repair);
      expect(thumbnail.readAsBytesSync(), [1, 2]);
      expect(File(path).readAsBytesSync(), old);
    });

    test('does not undo what was saved while it was written', () async {
      final old = cv
          .imencode('.png', stabilized(cv.Scalar(138, 58, 30), is16Bit: false))
          .$2;
      final path = '${dir.path}/frame.png';
      File(path).writeAsBytesSync(old);
      final thumbnail = File('${dir.path}/thumbnail.jpg')
        ..writeAsBytesSync([1]);
      final saved = Uint8List(9);
      final result = await IOOverrides.runWithIOOverrides(
        () => repairFrameColour(
          path,
          ColourProfile.displayP3,
          backgroundBgr: background,
          thumbnailPath: thumbnail.path,
          makeThumbnail: (_) => Uint8List.fromList([2]),
        ),
        _WhenWritten(path, () => File(path).writeAsBytesSync(saved)),
      );
      expect(thumbnail.readAsBytesSync(), [2]);
      expect(result, isNull);
      expect(File(path).readAsBytesSync(), saved);
      expect(dir.listSync(), hasLength(2));
    });

    test('is scaled to the depth of the frame', () {
      for (final (type, top) in [
        (cv.MatType.CV_8UC3, 255),
        (cv.MatType.CV_16UC3, 65535),
      ]) {
        final border = frameBorder(
          cv.Mat.zeros(1, 1, type),
          background,
          ColourProfile.srgb,
        );
        expect(
          [border.val1, border.val2, border.val3],
          [for (final v in background) closeTo(v / 255 * top, .51)],
        );
      }
    });

    test('is left alone when its numbers are right', () {
      const p3 = ColourProfile.displayP3, srgb = ColourProfile.srgb;
      for (final grey in [0, 16, 128, 255]) {
        expect(repairedBorder([grey, grey, grey], p3, is16Bit: false), isNull);
      }
      expect(repairedBorder(background, srgb, is16Bit: false), isNull);
      for (final profile in [p3, srgb]) {
        for (final is16Bit in [false, true]) {
          expect(repairedBorder(null, profile, is16Bit: is16Bit), isNull);
          expect(repairedBorder([0, 0, 0], profile, is16Bit: is16Bit), isNull);
        }
      }
    });

    test('of 16 bits is not mistaken for a dark photo', () async {
      // From left to right: border, a black photo, then what only looks like
      // the border because it does not reach an edge.
      final frame = cv.Mat.zeros(20, 30, cv.MatType.CV_16UC3);
      final px = Uint16List.sublistView(frame.data);
      for (var y = 0; y < 20; y++) {
        for (var x = 0; x < 30; x++) {
          if (x < 10 || x > 20 && x < 25 && y > 5 && y < 15) {
            px.setAll((y * 30 + x) * 3, background);
          }
        }
      }
      for (final colour in [
        [0, 0, 0],
        background,
      ]) {
        final path = '${dir.path}/dark.png';
        File(path).writeAsBytesSync(cv.imencode('.png', frame).$2);
        await repairFrameColour(
          path,
          ColourProfile.srgb,
          backgroundBgr: colour,
        );
        final after = img.decodePng(File(path).readAsBytesSync())!;
        List<int> at(int x, int y) {
          final p = after.getPixel(x, y);
          return [p.b.toInt(), p.g.toInt(), p.r.toInt()];
        }

        final isBlack = colour != background;
        expect(
          at(5, 10),
          isBlack ? background : [for (final v in background) v * 257],
        );
        for (var x = 10; x <= 20; x++) {
          expect(at(x, 10), [0, 0, 0]);
        }
        expect(at(29, 0), [0, 0, 0]);
        expect(at(22, 10), background);
      }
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

  test('a full disk leaves the frame as it is, without leftovers', () async {
    final path = write([200, 150, 120]);
    final before = File(path).readAsBytesSync();
    await expectLater(
      withFullDisk(
        (path) => path.endsWith('.tmp'),
        () => repairFrameColour(path, ColourProfile.displayP3),
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(File(path).readAsBytesSync(), before);
    expect(dir.listSync(), hasLength(1));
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

/// Calls [then] right after the file at [path] was written.
final class _WhenWritten extends IOOverrides {
  _WhenWritten(this.path, this.then);

  final String path;
  final void Function() then;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.startsWith('${this.path}.') ? _WatchedFile(file, then) : file;
  }
}

class _WatchedFile implements File {
  _WatchedFile(this.file, this.then);

  final File file;
  final void Function() then;

  @override
  Future<bool> exists() => file.exists();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => file.delete();

  @override
  Future<File> rename(String newPath) => file.rename(newPath);

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    await file.writeAsBytes(bytes, mode: mode, flush: flush);
    then();
    return this;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
