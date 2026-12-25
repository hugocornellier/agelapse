import 'dart:io';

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

/// Throwaway: 10,000 photos whose kind changes at every photo, which makes the
/// longest filter graph there can be (508,000 characters).
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;
  const count = 10000, width = 256, height = 144;
  const orientation = 'landscape';
  // Seven colours and four kinds: a photo is like no other within 28.
  const colours = [
    [0, 0, 255],
    [255, 40, 0],
    [0, 200, 60],
    [12, 6, 20],
    [240, 200, 30],
    [128, 128, 128],
    [160, 0, 160],
  ];

  testWidgets('10,000 photos that alternate', (tester) async {
    initDatabase();
    await DB.instance.createTablesIfNotExist();
    await LogService.instance.initialize();
    await launchApp(tester);
    final id = await DB.instance.addProject('Long', 'face', 1700000000000);
    for (final MapEntry(:key, :value) in {
      'video_resolution': '1080p',
      'project_orientation': orientation,
      'video_codec': VideoCodec.h264.name,
      'framerate': '30',
      'framerate_is_default': 'false',
    }.entries) {
      await DB.instance.setSettingByTitle(key, value, '$id');
    }
    ({bool p3, bool deep}) kind(int i) => (p3: i.isOdd, deep: i % 4 > 1);
    final files = [
      for (var i = 0; i < 28; i++)
        () {
          final (:p3, :deep) = kind(i);
          final image = img.Image(
            width: width,
            height: height,
            format: deep ? img.Format.uint16 : img.Format.uint8,
          );
          final [r, g, b] = colours[i % 7];
          final unit = deep ? 257 : 1;
          for (final pixel in image) {
            pixel.setRgb(r * unit, g * unit, b * unit);
          }
          return tagFrame(
            img.encodePng(image),
            p3 ? FrameColour.displayP3 : FrameColour.srgb,
          );
        }(),
    ];
    final dir = Directory(
      p.join(await DirUtils.getStabilizedDirPath(id), orientation),
    );
    await dir.create(recursive: true);
    final setUp = Stopwatch()..start();
    for (var i = 0; i < count; i++) {
      final ts = '${1000000000000 + i * 86400000}';
      final bytes = files[i % 28];
      File(p.join(dir.path, '$ts.png')).writeAsBytesSync(bytes);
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
    debugPrint('LONG set up in ${setUp.elapsed}');
    final export = Stopwatch()..start();
    final made = await VideoUtils.createTimelapseFromProjectId(id, null);
    debugPrint('LONG exported: $made in ${export.elapsed}');
    await LogService.instance.flush();
    final log = (await LogService.instance.getLogContent())
        .split('\n')
        .where((l) => l.contains('[VIDEO]'))
        .map((l) => '${l.length} ${l.substring(0, l.length.clamp(0, 260))}');
    debugPrint(log.join('\n'));
    expect(made, isTrue);

    final pixels = await decodeVideo(
      File(
        await DirUtils.getVideoOutputPath(
          id,
          orientation,
          codec: VideoCodec.h264,
        ),
      ),
    );
    const size = (width ~/ 4) * (height ~/ 4) * 4;
    expect(pixels!.length, count * size);
    var worst = 0;
    final wrong = <String>[];
    for (var i = 0; i < count; i++) {
      final [r, g, b] = colours[i % 7];
      final bgr = Uint8List.fromList([b, g, r]);
      if (kind(i).p3) {
        convertPixels(
          bgr,
          channels: 3,
          is16Bit: false,
          from: ColourProfile.displayP3,
          to: FrameColour.srgb,
        );
      }
      final at = i * size + (height ~/ 8 * (width ~/ 4) + width ~/ 8) * 4;
      final actual = pixels.sublist(at, at + 3);
      final expected = bgr.reversed.toList();
      for (var c = 0; c < 3; c++) {
        final off = (actual[c] - expected[c]).abs();
        if (off > worst) worst = off;
        if (off > 4) wrong.add('photo $i ${kind(i)}: $actual, not $expected');
      }
    }
    debugPrint('LONG largest difference $worst in $count photos');
    expect(wrong.take(20), isEmpty);
    await deleteQuietly(Directory(await DirUtils.getProjectDirPath(id)));
  }, timeout: const Timeout(Duration(minutes: 30)));
}
