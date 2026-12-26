import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/database_import_ffi.dart';
import 'package:agelapse/services/log_service.dart';
import 'package:agelapse/utils/colour_profile.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/utils/video_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

import 'test_utils.dart';
import 'video_decoder.dart' show decodeVideo;

/// Throwaway: how exact, how fast and how big the videos of Display P3 photos
/// are, with lutrgb, with the scaler alone, and of photos that were converted
/// beforehand (what the encoder alone changes).
enum Way { exact, scaler, converted }

const orientation = 'landscape';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  Future<int> project(
    List<img.Image> pictures,
    int count,
    bool converted,
    VideoCodec codec,
    int fps,
  ) async {
    final id = await DB.instance.addProject('Measure', 'face', 1700000000000);
    for (final MapEntry(:key, :value) in {
      'video_resolution': '1080p',
      'project_orientation': orientation,
      'video_codec': codec.name,
      'framerate': '$fps',
      'framerate_is_default': 'false',
    }.entries) {
      await DB.instance.setSettingByTitle(key, value, '$id');
    }
    final files = [
      for (final picture in pictures)
        tagFrame(
          img.encodePng(converted ? toSrgb(picture) : picture, level: 1),
          converted || Platform.isLinux
              ? FrameColour.srgb
              : FrameColour.displayP3,
        ),
    ];
    final dir = Directory(
      p.join(await DirUtils.getStabilizedDirPath(id), orientation),
    );
    await dir.create(recursive: true);
    for (var i = 0; i < count; i++) {
      final ts = '${1000000000000 + i * 86400000}';
      final bytes = files[i % files.length];
      await File(p.join(dir.path, '$ts.png')).writeAsBytes(bytes);
      await DB.instance.addPhoto(
        ts,
        id,
        '.png',
        bytes.length,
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

  Future<(File, Duration)> export(int id, VideoCodec codec, Way way) async {
    VideoUtils.debugScalerOnly = way == Way.scaler;
    final watch = Stopwatch()..start();
    final made = await VideoUtils.createTimelapseFromProjectId(id, null);
    watch.stop();
    VideoUtils.debugScalerOnly = false;
    expect(made, isTrue);
    return (
      File(await DirUtils.getVideoOutputPath(id, orientation, codec: codec)),
      watch.elapsed,
    );
  }

  setUpAll(() async {
    initDatabase();
    await DB.instance.createTablesIfNotExist();
    await LogService.instance.initialize();
  });

  // Linux converts the photos when it makes the frames: only the last way.
  final ways = Platform.isLinux ? [Way.converted] : Way.values;
  final codecs = [
    for (final codec in VideoCodec.availableCodecs(isTransparentVideo: false))
      if (codec == VideoCodec.h264 || codec == VideoCodec.hevc) codec,
  ];

  for (final codec in codecs) {
    for (final deep in [false, true]) {
      testWidgets('grid ${codec.name} ${deep ? 16 : 8} bit', (tester) async {
        await launchApp(tester);
        // 32 x 32 x 33 colours, 120 x 66 patches of 16 pixels in a picture.
        final grid = [
          for (var r = 0; r < 32; r++)
            for (var g = 0; g < 32; g++)
              for (var b = 0; b <= 32; b++)
                [
                  (r * 255 / 31).round(),
                  (g * 255 / 31).round(),
                  (b * 255 / 32).round(),
                ],
        ];
        const across = 120, perPicture = 120 * 66;
        final pictures = <img.Image>[];
        for (var first = 0; first < grid.length; first += perPicture) {
          final picture = img.Image(
            width: 1920,
            height: 1080,
            format: deep ? img.Format.uint16 : img.Format.uint8,
          );
          final unit = deep ? 257 : 1;
          for (final pixel in picture) {
            final i = first + pixel.y ~/ 16 * across + pixel.x ~/ 16;
            if (pixel.y >= 66 * 16 || i >= grid.length) continue;
            final [r, g, b] = grid[i];
            pixel.setRgb(r * unit, g * unit, b * unit);
          }
          pictures.add(picture);
        }
        final exact = Uint16List.fromList([
          for (final [r, g, b] in grid) ...[b * 257, g * 257, r * 257],
        ]);
        convertPixels(
          exact.buffer.asUint8List(),
          channels: 3,
          is16Bit: true,
          from: ColourProfile.displayP3,
          to: FrameColour.srgb,
        );
        for (final way in ways) {
          final id = await project(
            pictures,
            pictures.length,
            way == Way.converted,
            codec,
            10,
          );
          final (video, _) = await export(id, codec, way);
          final pixels = await decodeVideo(video);
          const width = 480, size = 480 * 270 * 4;
          final count = pixels!.length ~/ size;
          expect(count % pictures.length, 0);
          var sum = 0.0, worst = 0.0;
          var over2 = 0;
          var at = '';
          for (var i = 0; i < grid.length; i++) {
            // The last video frame of the photo.
            final f = (i ~/ perPicture + 1) * (count ~/ pictures.length) - 1;
            final row = i % perPicture ~/ across, column = i % across;
            for (var c = 0; c < 3; c++) {
              var v = 0;
              for (final (dx, dy) in [(1, 1), (2, 1), (1, 2), (2, 2)]) {
                v +=
                    pixels[f * size +
                        ((row * 4 + dy) * width + column * 4 + dx) * 4 +
                        c];
              }
              final off = (v / 4 - exact[i * 3 + 2 - c] / 257).abs();
              sum += off;
              if (off > 2) over2++;
              if (off > worst) {
                worst = off;
                at = '${grid[i]}';
              }
            }
          }
          debugPrint(
            'MEASURE grid ${codec.name} ${deep ? 16 : 8}bit ${way.name}: '
            'mean ${(sum / grid.length / 3).toStringAsFixed(2)}, '
            'max ${worst.toStringAsFixed(1)} at $at, '
            'over 2: ${(over2 / grid.length / 3 * 100).toStringAsFixed(2)} %, '
            '${await video.length()} bytes, $count frames',
          );
          await deleteQuietly(Directory(await DirUtils.getProjectDirPath(id)));
          await DB.instance.deleteProject(id);
        }
      }, timeout: const Timeout(Duration(minutes: 20)));
    }
  }

  for (final deep in [false, true]) {
    testWidgets('speed and size, ${deep ? 16 : 8} bit', (tester) async {
      await launchApp(tester);
      final random = math.Random(1);
      // Something like photos: smooth areas, edges, texture and some noise,
      // with strong colours.
      final pictures = [
        for (var n = 0; n < 6; n++)
          () {
            final picture = img.Image(
              width: 1920,
              height: 1080,
              format: deep ? img.Format.uint16 : img.Format.uint8,
            );
            final unit = deep ? 257 : 1;
            for (final pixel in picture) {
              final x = pixel.x / 1920, y = pixel.y / 1080;
              final edge = (x * 7 + n).floor().isEven == (y * 4).floor().isEven;
              final t = 14 * math.sin(pixel.x / 5 + n) * math.cos(pixel.y / 7);
              final noise = random.nextInt(9) - 4;
              int v(double base) =>
                  (base + t + noise).round().clamp(0, 255) * unit;
              pixel.setRgb(
                v(edge ? 230 * x : 40 + 30 * n * y),
                v(120 + 100 * math.sin(3 * x + n)),
                v(edge ? 40 + 200 * y : 220 - 150 * x),
              );
            }
            return picture;
          }(),
      ];
      const count = 60;
      final ids = {
        for (final way in ways)
          if (way != Way.scaler)
            way: await project(
              pictures,
              count,
              way == Way.converted,
              VideoCodec.h264,
              30,
            ),
      };
      // In turn, and back: a machine that gets slower or faster shows.
      for (var round = 1; round <= 4; round++) {
        for (final way in round.isEven ? ways.reversed : ways) {
          final (video, time) = await export(
            ids[way == Way.scaler ? Way.exact : way]!,
            VideoCodec.h264,
            way,
          );
          debugPrint(
            'MEASURE speed ${deep ? 16 : 8}bit round $round ${way.name}: '
            '${(time.inMilliseconds / count).toStringAsFixed(1)} ms a photo, '
            '${await video.length()} bytes',
          );
        }
      }
      for (final id in ids.values) {
        await deleteQuietly(Directory(await DirUtils.getProjectDirPath(id)));
        await DB.instance.deleteProject(id);
      }
    }, timeout: const Timeout(Duration(minutes: 40)));
  }
}

/// What the app itself would make of a Display P3 [picture] on Linux.
img.Image toSrgb(img.Image picture) {
  final deep = picture.format == img.Format.uint16;
  final result = picture.clone();
  final count = picture.width * picture.height;
  final Uint8List data;
  if (deep) {
    final values = Uint16List(count * 3);
    var i = 0;
    for (final pixel in picture) {
      values[i++] = pixel.b.toInt();
      values[i++] = pixel.g.toInt();
      values[i++] = pixel.r.toInt();
    }
    data = values.buffer.asUint8List();
  } else {
    data = Uint8List(count * 3);
    var i = 0;
    for (final pixel in picture) {
      data[i++] = pixel.b.toInt();
      data[i++] = pixel.g.toInt();
      data[i++] = pixel.r.toInt();
    }
  }
  convertPixels(
    data,
    channels: 3,
    is16Bit: deep,
    from: ColourProfile.displayP3,
    to: FrameColour.srgb,
  );
  final List<int> values = deep ? Uint16List.sublistView(data) : data;
  var i = 0;
  for (final pixel in result) {
    pixel.setRgb(values[i + 2], values[i + 1], values[i]);
    i += 3;
  }
  return result;
}
