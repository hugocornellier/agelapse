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
    return (await FrameColourService.instance.prepareForVideo(
      paths,
      isCancelled: () => false,
    ))!;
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

    // The photo of a frame can be deleted while the video is being made.
    test('leave out one that is gone', () async {
      final frames = await FrameColourService.instance.prepareForVideo([
        for (final (i, colour) in FrameColour.values.indexed)
          (File(
            p.join(dir.path, '$i.png'),
          )..writeAsBytesSync(frame(deep: true, colour: colour))).path,
        p.join(dir.path, 'gone.png'),
      ], isCancelled: () => false);
      expect(frames?.pixelFormat, 'rgb48');
      expect(frames?.hasDisplayP3, !Platform.isLinux);
      expect(frames?.kinds, hasLength(Platform.isLinux ? 0 : 2));
    });

    test('are Display P3 when any is', () async {
      final frames = await prepare([
        frame(),
        frame(deep: true, colour: FrameColour.displayP3),
        frame(colour: null),
      ]);
      expect(frames.hasDisplayP3, isTrue);
      expect(frames.pixelFormat, 'rgb48');
      expect(frames.kinds, {
        p.join(dir.path, '0.png'): (displayP3: false, highBitDepth: false),
        p.join(dir.path, '1.png'): (displayP3: true, highBitDepth: true),
        p.join(dir.path, '2.png'): (displayP3: false, highBitDepth: false),
      });
      final unmarked = p.join(dir.path, '2.png');
      expect(await readFileFrameColour(unmarked), FrameColour.srgb);
    }, skip: Platform.isLinux ? 'frames there are sRGB' : false);

    // A photo can also be deleted later, just before FFmpeg starts. What is
    // converted goes by the place of a photo in the video.
    test('can be fewer than were looked at', () {
      const p3 = (displayP3: true, highBitDepth: false);
      const srgb = (displayP3: false, highBitDepth: false);
      const frames = VideoFrames(
        hasDisplayP3: true,
        hasAlpha: true,
        highBitDepth: true,
        kinds: {'a': srgb, 'b': p3, 'c': srgb, 'd': p3},
      );
      final left = frames.only(['b', 'c', 'new', 'd']);
      expect(left.kinds.values, [p3, srgb, srgb, p3]);
      expect(left.hasDisplayP3, isTrue);
      expect(left.pixelFormat, 'rgba64');
      expect(frames.only(['a', 'c']).hasDisplayP3, isFalse);

      const plain = VideoFrames(highBitDepth: true);
      expect(plain.only(['a']), same(plain));
    });
  });
}
