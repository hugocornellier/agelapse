import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/services/frame_colour_service.dart';
import 'package:agelapse/utils/colour_profile.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('agelapse_frames_');
  });

  tearDown(() => dir.delete(recursive: true));

  Uint8List frame({
    bool alpha = false,
    bool deep = false,
    FrameColour? colour = FrameColour.srgb,
  }) {
    final png = img.encodePng(
      img.Image(
        width: 4,
        height: 4,
        format: deep ? img.Format.uint16 : img.Format.uint8,
        numChannels: alpha ? 4 : 3,
      ),
    );
    return colour == null ? png : tagFrame(png, colour);
  }

  Future<VideoFrames> prepare(List<Uint8List> frames) async {
    final paths = [
      for (var i = 0; i < frames.length; i++) p.join(dir.path, '$i.png'),
    ];
    for (final (i, png) in frames.indexed) {
      await File(paths[i]).writeAsBytes(png);
    }
    final found = await FrameColourService.instance.prepareForVideo(
      paths,
      isCancelled: () => false,
    );
    return found!;
  }

  group('the frames of a video together', () {
    test('are 8 bit without transparency when all are', () async {
      final frames = await prepare([frame(), frame(), frame(colour: null)]);
      expect(frames.pixelFormat, 'rgb24');
      expect(frames.hasDisplayP3, isFalse);
      expect(frames.kinds, isEmpty);
    });

    test('have the depth and transparency of any of them', () async {
      final plain = List.generate(5, (_) => frame());
      expect(
        (await prepare([...plain, frame(deep: true)])).pixelFormat,
        'rgb48',
      );
      expect(
        (await prepare([frame(alpha: true), ...plain])).pixelFormat,
        'rgba',
      );
    });

    test('hold what no single frame has', () async {
      final frames = await prepare([
        frame(deep: true),
        frame(alpha: true),
        frame(),
      ]);
      expect(frames.pixelFormat, 'rgba64');
    });

    test('are not decided by a broken file', () async {
      final frames = await prepare([Uint8List(0), Uint8List(64), frame()]);
      expect(frames.pixelFormat, 'rgb24');
    });

    test('are Display P3 when any is', () async {
      final frames = await prepare([
        frame(),
        frame(deep: true, colour: FrameColour.displayP3),
        frame(colour: null),
      ]);
      expect(frames.hasDisplayP3, isTrue);
      expect(frames.pixelFormat, 'rgb48');
      expect(frames.kinds, [
        (displayP3: false, highBitDepth: false),
        (displayP3: true, highBitDepth: true),
        (displayP3: false, highBitDepth: false),
      ]);
      final unmarked = p.join(dir.path, '2.png');
      expect(await readFileFrameColour(unmarked), FrameColour.srgb);
    }, skip: Platform.isLinux ? 'frames there are sRGB' : false);
  });
}
