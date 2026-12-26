import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:agelapse/models/video_background.dart';
import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/database_import_ffi.dart';
import 'package:agelapse/utils/bundled_ffmpeg.dart';
import 'package:agelapse/utils/colour_profile.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

import 'test_utils.dart';
import 'video_decoder.dart' show decodeBrightness, videoPixelFormat;

/// A 10 bit video of 16 bit frames keeps its shades under a watermark and over
/// a background. FFmpeg used to mix these in 8 bit, which left about 250 of the
/// 877 shades that a 10 bit video has.
///
/// Each frame has slopes with every shade. What the video should show in them
/// is computed here, and the video is compared with that, column by column.
/// `test/utils/overlay_precision_ffmpeg_test.dart` compares every pixel, but
/// not through the app and its encoders.
///
/// Run with: `flutter test integration_test/overlay_precision_test.dart
/// -d macos`, and the decoder that video_decoder.dart describes.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  const orientation = 'landscape';
  const width = 1280, height = 720;
  const solid = [16, 32, 48];
  const mark = [255, 160, 0];
  const markOpacity = 0.6;
  const markWidth = 900, markHeight = 121;

  // The rows of the slopes, a little inside them. The first is opaque. In the
  // second one grey fades out to the left. The watermark is over the third.
  const opaqueRows = (60, 180);
  const fadingRows = (260, 380);
  const markedRows = (600, 700);
  const fadingGrey = 0.75;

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

  Uint8List encodeFrame({
    required bool deep,
    required bool alpha,
    required FrameColour colour,
  }) {
    final frame = img.Image(
      width: width,
      height: height,
      format: deep ? img.Format.uint16 : img.Format.uint8,
      numChannels: alpha ? 4 : 3,
    );
    final top = frame.maxChannelValue;
    for (final at in frame) {
      final slope = at.x / (width - 1);
      final fades = alpha && at.y >= 220 && at.y < 420;
      // Grey is the same in sRGB and Display P3.
      final grey = ((fades ? fadingGrey : slope) * top).round();
      at.setRgba(grey, grey, grey, fades ? (slope * top).round() : top);
    }
    return tagFrame(img.encodePng(frame, level: 1), colour);
  }

  Future<int> setUpProject(WidgetTester tester, _Case c) async {
    await launchApp(tester);
    final id = projectId = await DB.instance.addProject(
      'Overlay precision',
      'face',
      DateTime.now().millisecondsSinceEpoch,
    );
    final settings = {
      'video_resolution': '1080p',
      'project_orientation': orientation,
      'video_codec': c.codec.name,
      'framerate': '14',
      'framerate_is_default': 'false',
      if (c.background != _Background.none) 'background_color': '#TRANSPARENT',
      'video_background': switch (c.background) {
        _Background.none ||
        _Background.transparent => VideoBackground.keepTransparentValue,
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
      // All projects share these two.
      await DB.instance.setSettingByTitle('watermark_position', 'lower left');
      await DB.instance.setSettingByTitle('watermark_opacity', '$markOpacity');
      final file = File(await DirUtils.getWatermarkFilePath(id));
      await file.parent.create(recursive: true);
      final [r, g, b] = mark;
      final logo = img.Image(
        width: markWidth,
        height: markHeight,
        numChannels: 4,
      );
      img.fill(logo, color: img.ColorRgba8(r, g, b, 255));
      await file.writeAsBytes(img.encodePng(logo));
    }

    final frames = p.join(await DirUtils.getStabilizedDirPath(id), orientation);
    await Directory(frames).create(recursive: true);
    for (final (i, photo) in _photos.indexed) {
      final ts = '${1700000000000 + i * 86400000}';
      final png = encodeFrame(
        deep: photo.deep,
        alpha: c.background != _Background.none,
        colour: photo.colour,
      );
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

  double brightness(List<int> rgb) =>
      (0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]) / 255;

  /// Compares the columns from [from] to [to] in [rows] with what [expected]
  /// gives for each (0 to 1, or null to leave it out). [scale] has the values
  /// of 0 and 1 in the 10 bit video. Returns the number of shades, and how far
  /// the columns are from the exact values on average, in steps of that video.
  ({int shades, double error, double worst}) compare(
    Uint16List plane,
    (int, int) rows,
    (double, double) scale,
    double? Function(double slope) expected, {
    int from = 0,
    int to = width,
  }) {
    final shades = <int>{};
    var sum = 0.0, worst = 0.0, count = 0;
    for (var x = from; x < to; x++) {
      final exact = expected(x / (width - 1));
      if (exact == null) continue;
      var column = 0;
      for (var y = rows.$1; y < rows.$2; y++) {
        column += plane[y * width + x];
      }
      final value = column / (rows.$2 - rows.$1) / 65535 * 1023.984375;
      final error = (value - (scale.$1 + exact * (scale.$2 - scale.$1))).abs();
      shades.add(value.round());
      worst = max(worst, error);
      sum += error;
      count++;
    }
    return (shades: shades.length, error: sum / count, worst: worst);
  }

  for (final c in _cases) {
    testWidgets(c.name, (tester) async {
      final transparent = c.background == _Background.transparent;
      final codecs = VideoCodec.availableCodecs(
        isTransparentVideo: transparent,
      );
      if (!codecs.contains(c.codec)) {
        markTestSkipped('The app does not offer ${c.codec.name} here');
        return;
      }
      if (c.codec == VideoCodec.hevc &&
          (Platform.isMacOS || Platform.isIOS) &&
          Platform.environment['CI'] == 'true') {
        markTestSkipped(
          'HEVC VideoToolbox unavailable on CI (no hardware encoder)',
        );
        return;
      }

      final id = await setUpProject(tester, c);
      final published = await VideoUtils.createTimelapseFromProjectId(id, null);
      expect(published, isTrue, reason: 'there should be a video');
      final video = File(
        await DirUtils.getVideoOutputPath(id, orientation, codec: c.codec),
      );
      final values = await decodeBrightness(video);
      if (values == null) {
        markTestSkipped('No decoder: the pictures were not checked');
        return;
      }
      final format = await videoPixelFormat(video);
      expect(format, matches('p1[02]le'), reason: 'at least 10 bit');
      const size = width * height;
      expect(values, hasLength(_photos.length * size * 2));

      // An older FFmpeg of a Linux system mixes in 8 bit.
      final mixesIn10Bit =
          !Platform.isLinux ||
          '${(await Process.run(bundledLinuxFfmpeg() ?? 'ffmpeg', ['-h', 'filter=overlay'])).stdout}'
              .contains('yuv444p10');

      for (final (i, photo) in _photos.indexed) {
        // FFmpeg takes 65280 as the white of 16 bit pictures. The conversion
        // from Display P3 ends there, but the white of a 16 bit photo is 65535.
        final converted =
            photo.colour != FrameColour.srgb &&
            frameColourFor(ColourProfile.displayP3) != FrameColour.srgb;
        final white = photo.deep && !converted ? 65535 / 65280 : 1;
        final scale = (64.0, 64 + 876.0 * white);
        final y = values.sublist(i * size * 2, i * size * 2 + size);
        final alpha = values.sublist(i * size * 2 + size, (i + 1) * size * 2);
        void check(
          String what,
          ({int shades, double error, double worst}) got, {
          required int shades,
          double limit = 0.7,
        }) {
          // ignore: avoid_print
          print('PRECISION ${c.name}, photo $i, $what: $got, needs $shades');
          final deep = photo.deep && (mixesIn10Bit || !c.hasOverlay);
          // One step of 8 bits is 3.5 of the 10 bit video.
          final most = deep ? 6 : 8;
          expect(got.worst, lessThan(most), reason: '$what of photo $i');
          if (!deep) return;
          expect(got.error, lessThan(limit), reason: '$what of photo $i');
          expect(
            got.shades,
            greaterThan(shades * 0.95),
            reason: 'shades: $what of photo $i',
          );
        }

        check(
          'opaque slope',
          compare(y, opaqueRows, scale, (slope) => slope),
          shades: 877,
        );
        if (c.watermark) {
          final light = brightness(mark);
          // Clear of the edges of the watermark, which encoders soften.
          const from = 24, to = markWidth - 16;
          check(
            'under the watermark',
            compare(
              y,
              markedRows,
              scale,
              (slope) => light * markOpacity + slope * (1 - markOpacity),
              from: from,
              to: to,
            ),
            shades: (876 * (1 - markOpacity) * (to - from) / width).round(),
            // The white of the 8 bit watermark is 65280 too.
            limit: 2.5,
          );
        }
        if (c.background == _Background.solid) {
          final behind = brightness(solid);
          check(
            'fading photo',
            compare(
              y,
              fadingRows,
              scale,
              (slope) => fadingGrey * slope + behind * (1 - slope),
            ),
            shades: (876 * (fadingGrey - behind)).round(),
          );
        }
        if (transparent) {
          check(
            'transparency',
            compare(alpha, fadingRows, (0, 1023), (slope) => slope),
            shades: 1024,
            // As far off without any overlay.
            limit: 1.5,
          );
          // Colours that are hardly seen cannot be exact.
          check(
            'colour of the fading photo',
            compare(
              y,
              fadingRows,
              scale,
              (slope) => slope < 0.25 ? null : fadingGrey,
            ),
            shades: 1,
            limit: 1.5,
          );
        }
      }
    }, timeout: const Timeout(Duration(minutes: 5)));
  }
}

/// What is behind the photos. With [none] they fill the video, with
/// [transparent] the video itself has transparency.
enum _Background { none, solid, blur, transparent }

/// A RAW photo, a JPEG and a RAW photo in Display P3.
const _photos = [
  (deep: true, colour: FrameColour.srgb),
  (deep: false, colour: FrameColour.srgb),
  (deep: true, colour: FrameColour.displayP3),
];

class _Case {
  const _Case(
    this.codec, {
    this.background = _Background.none,
    this.watermark = false,
    this.dateStamp = false,
  });

  final VideoCodec codec;
  final _Background background;
  final bool watermark;
  final bool dateStamp;

  bool get hasOverlay =>
      watermark ||
      background == _Background.solid ||
      background == _Background.blur;

  String get name => [
    codec.name,
    if (background != _Background.none) '${background.name} background',
    if (watermark) 'watermark',
    if (dateStamp) 'date stamp',
  ].join(', ');
}

const _cases = [
  _Case(VideoCodec.hevc),
  _Case(VideoCodec.hevc, watermark: true),
  _Case(VideoCodec.hevc, background: _Background.solid),
  _Case(VideoCodec.hevc, background: _Background.blur),
  _Case(
    VideoCodec.hevc,
    background: _Background.solid,
    watermark: true,
    dateStamp: true,
  ),
  _Case(VideoCodec.prores422, watermark: true),
  _Case(
    VideoCodec.prores422,
    background: _Background.solid,
    watermark: true,
    dateStamp: true,
  ),
  _Case(VideoCodec.prores422hq, dateStamp: true),
  _Case(VideoCodec.prores422hq, watermark: true, dateStamp: true),
  _Case(VideoCodec.prores422hq, background: _Background.solid),
  _Case(
    VideoCodec.prores422hq,
    background: _Background.blur,
    watermark: true,
    dateStamp: true,
  ),
  _Case(VideoCodec.prores4444, background: _Background.transparent),
  _Case(
    VideoCodec.prores4444,
    background: _Background.transparent,
    dateStamp: true,
  ),
  _Case(
    VideoCodec.prores4444,
    background: _Background.transparent,
    watermark: true,
  ),
  _Case(
    VideoCodec.prores4444,
    background: _Background.transparent,
    watermark: true,
    dateStamp: true,
  ),
];
