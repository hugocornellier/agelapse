import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/models/video_background.dart';
import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/database_import_ffi.dart';
import 'package:agelapse/utils/colour_profile.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/settings_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

import 'test_utils.dart';

/// Videos of frames that are not alike: 8 bit frames of JPEGs next to 16 bit
/// ones of RAW photos, Display P3 next to sRGB, and frames from before the
/// project's background became transparent.
///
/// FFmpeg used to start a new filter graph at each change of pixel format, and
/// lost what was inside the old one: over a solid background photos were
/// missing or shown twice, and a watermark was gone for the rest of the video.
///
/// Which photo a frame shows, and its colours, are checked on Linux only: the
/// bundled FFmpegs cannot decode a video. Everywhere else this checks that
/// there is a video with the right number of frames.
///
/// Run with: `flutter test integration_test/mixed_frames_test.dart -d macos`
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  const orientation = 'landscape';
  const width = 1280, height = 720;

  // Strong colours, so one read in the wrong colour space is far off.
  const photoColours = [
    [200, 60, 40],
    [40, 160, 70],
    [50, 80, 200],
    [210, 180, 50],
    [150, 60, 170],
    [60, 180, 190],
    [90, 60, 40],
    [180, 200, 90],
  ];
  const videoBackground = [16, 32, 48];

  int? projectId;

  setUpAll(() async {
    initDatabase();
    await DB.instance.createTablesIfNotExist();
  });

  tearDown(() async {
    final id = projectId;
    projectId = null;
    if (id == null) return;
    try {
      await deleteQuietly(Directory(await DirUtils.getProjectDirPath(id)));
      await DB.instance.deleteProject(id);
    } catch (_) {}
  });

  /// A stabilized frame that shows [rgb] (sRGB). With transparency, the left
  /// quarter is transparent.
  Uint8List encodeFrame(List<int> rgb, _Kind kind) {
    final pixel = kind.deep
        ? Uint16List.fromList([for (final c in rgb.reversed) c * 257])
        : Uint8List.fromList(rgb.reversed.toList());
    if (kind.colour == FrameColour.displayP3) {
      convertPixels(
        Uint8List.sublistView(pixel),
        channels: 3,
        is16Bit: kind.deep,
        from: ColourProfile.srgb,
        to: FrameColour.displayP3,
      );
    }
    final frame = img.Image(
      width: width,
      height: height,
      format: kind.deep ? img.Format.uint16 : img.Format.uint8,
      numChannels: kind.alpha ? 4 : 3,
    );
    final [b, g, r] = pixel;
    final opaque = frame.maxChannelValue;
    for (final at in frame) {
      if (!kind.alpha || at.x >= width ~/ 4) at.setRgba(r, g, b, opaque);
    }
    final png = img.encodePng(frame, level: 1);
    final colour = kind.colour;
    return colour == null ? png : tagFrame(png, colour);
  }

  Future<int> setUpProject(WidgetTester tester, _Case c) async {
    await launchApp(tester);
    final id = projectId = await DB.instance.addProject(
      'Mixed frames',
      'face',
      DateTime.now().millisecondsSinceEpoch,
    );
    final settings = {
      'video_resolution': '1080p',
      'project_orientation': orientation,
      'video_codec': VideoCodec.h264.name,
      'framerate': '${c.fps}',
      'framerate_is_default': 'false',
      if (c.background != _Background.none) 'background_color': '#TRANSPARENT',
      'video_background': switch (c.background) {
        _Background.none => VideoBackground.keepTransparentValue,
        _Background.blur => VideoBackground.blurredValue,
        _Background.solid => '#102030',
      },
      if (c.dateStamp) 'export_date_stamp_enabled': 'true',
      if (c.watermark) 'enable_watermark': 'true',
    };
    for (final MapEntry(:key, :value) in settings.entries) {
      await DB.instance.setSettingByTitle(key, value, '$id');
    }
    if (c.watermark) {
      final mark = File(await DirUtils.getWatermarkFilePath(id));
      await mark.parent.create(recursive: true);
      final white = img.Image(width: 200, height: 120, numChannels: 4);
      img.fill(white, color: img.ColorRgba8(255, 255, 255, 255));
      await mark.writeAsBytes(img.encodePng(white));
    }

    final frames = p.join(await DirUtils.getStabilizedDirPath(id), orientation);
    await Directory(frames).create(recursive: true);
    // Left behind by a photo that is gone. The video must not take its size.
    await File(
      p.join(frames, '1600000000000.png'),
    ).writeAsBytes(img.encodePng(img.Image(width: 640, height: 480)));
    for (final (i, kind) in c.photos.indexed) {
      final ts = '${1700000000000 + i * 86400000}';
      final png = encodeFrame(photoColours[i], kind);
      await File(p.join(frames, '$ts.png')).writeAsBytes(png);
      await DB.instance.addPhoto(
        ts,
        id,
        '.png',
        png.length,
        '$ts.png',
        orientation,
      );
      await DB.instance.setPhotoStabilized(
        ts,
        id,
        orientation,
        '16:9',
        '1080p',
        0.065,
        0.421875,
      );
    }
    return id;
  }

  /// The number of frames and their size, from the tables of the only track.
  ({int count, int width, int height}) readVideo(Uint8List mp4) {
    final data = ByteData.sublistView(mp4);
    int find(String box) {
      for (var at = mp4.length - 32; at >= 4; at--) {
        if (String.fromCharCodes(mp4, at, at + 4) == box) return at;
      }
      throw StateError('no $box in the MP4');
    }

    final times = find('stts'), picture = find('avc1');
    var count = 0;
    for (var i = 0; i < data.getUint32(times + 8); i++) {
      count += data.getUint32(times + 12 + i * 8);
    }
    return (
      count: count,
      width: data.getUint16(picture + 28),
      height: data.getUint16(picture + 30),
    );
  }

  Future<void> expectPictures(File video, _Case c, double markOpacity) async {
    const w = width ~/ 4, h = height ~/ 4, frameSize = w * h * 3;
    final decoded = await Process.run('ffmpeg', [
      '-v', 'error', '-i', video.path, '-fps_mode', 'passthrough', //
      '-vf',
      'scale=$w:$h:flags=area:in_color_matrix=bt709:in_range=tv,format=rgb24',
      '-f', 'rawvideo', '-', //
    ], stdoutEncoding: null);
    final pixels = decoded.stdout as List<int>;
    expect(pixels.length % frameSize, 0, reason: '${decoded.stderr}');
    final count = pixels.length ~/ frameSize;

    /// A pixel of a decoded frame, by its place in the photo.
    List<int> at(int frame, int x, int y) {
      final start = frame * frameSize + (y ~/ 4 * w + x ~/ 4) * 3;
      return pixels.sublist(start, start + 3);
    }

    int distance(List<int> a, List<num> b) => [
      for (var i = 0; i < 3; i++) (a[i] - b[i]).abs().ceil(),
    ].reduce((a, b) => a > b ? a : b);

    final shown = <int>[];
    for (var f = 0; f < count; f++) {
      final photo = at(f, 800, 360);
      final near = [for (final colour in photoColours) distance(photo, colour)];
      shown.add(near.indexWhere((d) => d <= 8));
    }
    expect(shown, [
      for (var i = 0; i < c.photos.length; i++)
        ...List.filled(c.framesPerPhoto, i),
    ], reason: 'the photo that each frame shows, -1 for none');

    for (final (f, photo) in shown.indexed) {
      final colour = photoColours[photo];
      // The left quarter: what is behind the photo.
      final behind = c.photos[photo].alpha && c.background == _Background.solid
          ? videoBackground
          : colour;
      final left = at(f, 160, 360);
      expect(
        distance(left, behind),
        lessThanOrEqualTo(8),
        reason: 'left side of frame $f: $left, expected $behind',
      );
      final corner = at(f, 100, 650);
      final marked = [
        for (final v in behind)
          c.watermark ? v + (255 - v) * markOpacity : v.toDouble(),
      ];
      expect(
        distance(corner, marked),
        lessThanOrEqualTo(10),
        reason: 'watermark of frame $f: $corner, expected $marked',
      );
      var stamped = 0;
      for (var y = 640; y < height; y += 4) {
        for (var x = 960; x < width; x += 4) {
          if (distance(at(f, x, y), colour) > 40) stamped++;
        }
      }
      expect(
        stamped,
        c.dateStamp ? greaterThan(20) : 0,
        reason: 'date stamp of frame $f',
      );
    }
  }

  for (final c in _cases) {
    testWidgets(c.name, (tester) async {
      final id = await setUpProject(tester, c);
      final published = await VideoUtils.createTimelapseFromProjectId(id, null);
      expect(published, isTrue, reason: 'there should be a video');
      final video = File(
        await DirUtils.getVideoOutputPath(
          id,
          orientation,
          codec: VideoCodec.h264,
        ),
      );
      expect(readVideo(await video.readAsBytes()), (
        count: c.photos.length * c.framesPerPhoto,
        width: width,
        height: height,
      ));
      if (Platform.isLinux) {
        final opacity = await SettingsUtil.loadWatermarkOpacity();
        await expectPictures(video, c, double.parse(opacity));
      }
    }, timeout: const Timeout(Duration(minutes: 5)));
  }
}

enum _Background { none, blur, solid }

typedef _Kind = ({bool alpha, bool deep, FrameColour? colour});

typedef _Case = ({
  String name,
  _Background background,
  List<_Kind> photos,
  int fps,
  int framesPerPhoto,
  bool dateStamp,
  bool watermark,
});

// Frames as the app writes them: of a JPEG and of a RAW or 10 bit photo, with
// and without a transparent background, and as versions up to 2.8.0 left them.
const _Kind _jpeg = (alpha: false, deep: false, colour: FrameColour.srgb);
const _Kind _raw = (alpha: false, deep: true, colour: FrameColour.srgb);
const _Kind _jpegP3 = (
  alpha: false,
  deep: false,
  colour: FrameColour.displayP3,
);
const _Kind _rawP3 = (alpha: false, deep: true, colour: FrameColour.displayP3);
const _Kind _old = (alpha: false, deep: false, colour: null);
const _Kind _clear = (alpha: true, deep: false, colour: FrameColour.srgb);
const _Kind _clearRaw = (alpha: true, deep: true, colour: FrameColour.srgb);
const _Kind _clearP3 = (
  alpha: true,
  deep: false,
  colour: FrameColour.displayP3,
);
const _Kind _clearRawP3 = (
  alpha: true,
  deep: true,
  colour: FrameColour.displayP3,
);
const _Kind _clearOld = (alpha: true, deep: false, colour: null);

const _cases = <_Case>[
  (
    name: 'solid background, every other photo is RAW',
    background: _Background.solid,
    photos: [_clear, _clearRaw, _clear, _clearRaw, _clear, _clearRaw],
    fps: 1,
    framesPerPhoto: 10,
    dateStamp: false,
    watermark: false,
  ),
  (
    name: 'solid background, one RAW photo in the middle, with date stamps',
    background: _Background.solid,
    photos: [
      ...[_clear, _clear, _clear, _clearRaw],
      ...[_clear, _clear, _clear, _clear],
    ],
    fps: 3,
    framesPerPhoto: 4,
    dateStamp: true,
    watermark: false,
  ),
  (
    name: 'solid background, the first and last photos are RAW',
    background: _Background.solid,
    photos: [
      ...[_clearRaw, _clear, _clear, _clear],
      ...[_clear, _clear, _clear, _clearRaw],
    ],
    fps: 14,
    framesPerPhoto: 1,
    dateStamp: false,
    watermark: true,
  ),
  (
    name: 'solid background, Display P3 and sRGB photos of the same format',
    background: _Background.solid,
    photos: [_clearP3, _clear, _clearP3, _clearOld, _clearP3, _clear],
    fps: 3,
    framesPerPhoto: 4,
    dateStamp: false,
    watermark: false,
  ),
  (
    name: 'solid background, everything at once',
    background: _Background.solid,
    photos: [
      ...[_clear, _rawP3, _clearRaw, _jpeg],
      ...[_clearP3, _raw, _clearRawP3, _clearOld],
    ],
    fps: 3,
    framesPerPhoto: 4,
    dateStamp: true,
    watermark: true,
  ),
  (
    name: 'blurred background, everything at once',
    background: _Background.blur,
    photos: [
      ...[_clear, _rawP3, _clearRaw, _jpeg],
      ...[_clearP3, _raw, _clearRawP3, _clearOld],
    ],
    fps: 1,
    framesPerPhoto: 10,
    dateStamp: true,
    watermark: true,
  ),
  (
    name: 'no background, RAW and Display P3 photos, date stamps and watermark',
    background: _Background.none,
    photos: [_jpeg, _raw, _jpegP3, _rawP3, _old, _jpeg, _raw, _jpeg],
    fps: 3,
    framesPerPhoto: 4,
    dateStamp: true,
    watermark: true,
  ),
];
