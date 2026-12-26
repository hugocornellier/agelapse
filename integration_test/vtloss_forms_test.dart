import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/services/cancellation_token.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/database_import_ffi.dart';
import 'package:agelapse/services/video_compile_coordinator.dart';
import 'package:agelapse/services/video_frame_check.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/utils/video_utils.dart';

import 'test_utils.dart';

/// Measurements for the frame check: on good videos, does FFmpeg hand over
/// exactly the frames that are written and decoded, for every form of the
/// export command; and what does the check cost.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;
  final skip = !(Platform.isMacOS || Platform.isIOS);
  setUpAll(() async {
    initDatabase();
    await DB.instance.createTablesIfNotExist();
  });

  /// [photos] photos of [distinct] different pictures.
  Future<int> project({
    required int width,
    required int height,
    required int photos,
    required int distinct,
    bool alpha = false,
    bool deep = false,
    bool textured = false,
  }) async {
    final id = await DB.instance.addProject('F', 'face', 1);
    final dir = Directory(
      p.join(await DirUtils.getStabilizedDirPath(id), 'portrait'),
    );
    await dir.create(recursive: true);
    final pictures = Directory(
      p.join(await DirUtils.getProjectDirPath(id), 'x'),
    );
    await pictures.create(recursive: true);
    for (var i = 0; i < distinct; i++) {
      var photo = img.Image(
        width: width,
        height: height,
        numChannels: alpha ? 4 : 3,
      );
      if (textured) {
        for (final px in photo) {
          px.setRgb(
            (px.x + i * 9) & 255,
            (px.y ^ i * 5) & 255,
            ((px.x * px.y) >> 6) + i & 255,
          );
        }
      } else {
        final edge = alpha ? width ~/ 5 : 0;
        img.fillRect(
          photo,
          x1: edge,
          y1: edge,
          x2: width - 1 - edge,
          y2: height - 1 - edge,
          color: img.ColorRgba8(
            50 + 50 * (i % 4),
            200 - 40 * (i % 4),
            120,
            255,
          ),
        );
      }
      if (deep) photo = photo.convert(format: img.Format.uint16);
      await File(
        p.join(pictures.path, '$i.png'),
      ).writeAsBytes(img.encodePng(photo, level: 1));
    }
    for (var i = 0; i < photos; i++) {
      // A month apart, so that every photo has its own date stamp.
      final timestamp = '${1000000000000 + i * 2700000000}';
      await Link(
        p.join(dir.path, '$timestamp.png'),
      ).create(p.join(pictures.path, '${i % distinct}.png'));
      await DB.instance.addPhoto(
        timestamp,
        id,
        '.png',
        1000,
        '$timestamp.png',
        'portrait',
      );
      await DB.instance.setPhotoStabilized(
        timestamp,
        id,
        'portrait',
        '16:9',
        '1080p',
        0.065,
        0.421875,
      );
    }
    final wm = File(await DirUtils.getWatermarkFilePath(id));
    await wm.parent.create(recursive: true);
    final mark = img.Image(width: 100, height: 40, numChannels: 4);
    img.fill(mark, color: img.ColorRgba8(255, 255, 255, 200));
    await wm.writeAsBytes(img.encodePng(mark));
    await set(id, {
      'project_orientation': 'portrait',
      'framerate_is_default': 'false',
      'watermark_position': 'lower left',
    });
    return id;
  }

  Future<void> remove(int id) async {
    await deleteQuietly(Directory(await DirUtils.getProjectDirPath(id)));
    await DB.instance.deleteProject(id);
  }

  /// Compiles and says what every try gave.
  Future<
    ({
      String text,
      bool known,
      bool exact,
      int encodeMs,
      int checkMs,
      double cpu,
    })
  >
  compile(int id, VideoCodec codec) async {
    final tries = <(String, int?, int)>[];
    final clock = Stopwatch()..start();
    VideoUtils.debugAfterEncode = (encoder, output) async {
      int? handed;
      await for (final file in output.parent.list()) {
        if (file is File &&
            file.path.startsWith(output.path) &&
            file.path.endsWith('.frames')) {
          handed = (await file.readAsLines()).length;
        }
      }
      final wrote = await output.exists() ? await output.length() : 0;
      tries.add((encoder.split(' ').skip(1).join(' '), handed, wrote));
    };
    final published = await VideoUtils.createTimelapseFromProjectId(id, null);
    final encodeMs = clock.elapsedMilliseconds;
    final cpu = await cpuSeconds();
    final from = clock.elapsedMilliseconds;
    await VideoCompileCoordinator.instance.settled;
    final checkMs = clock.elapsedMilliseconds - from;
    final used = await cpuSeconds() - cpu;
    VideoUtils.debugAfterEncode = null;
    final wrote = tries.where((t) => t.$3 > 0).toList();
    final handed = wrote.isEmpty ? null : wrote.first.$2;
    final path = await DirUtils.getVideoOutputPath(
      id,
      'portrait',
      codec: codec,
    );
    final decoded = !published
        ? null
        : (await VideoFrameCheck.check(
            File(path),
            handed,
            CancellationToken(),
            const Duration(minutes: 10),
          )).pictures;
    return (
      text: 'handed=$handed decoded=$decoded published=$published tries=$tries',
      // The last command does not count the frames handed over.
      known: !published || handed != null,
      exact: published && wrote.length == 1 && handed == decoded,
      encodeMs: encodeMs,
      checkMs: checkMs,
      cpu: used,
    );
  }

  testWidgets(
    'every form of the command',
    (tester) async {
      await launchApp(tester);
      var runs = 0;
      var unknown = 0;
      final clock = Stopwatch()..start();
      final wrong = <String>[];
      for (final (kind, alpha, deep, photos) in [
        ('opaque', false, false, 8),
        ('opaque16', false, true, 8),
        ('alpha', true, false, 8),
        ('opaque', false, false, 1),
        ('opaque', false, false, 2),
        ('opaque', false, false, 70),
      ]) {
        final id = await project(
          width: 540,
          height: 960,
          photos: photos,
          distinct: 4,
          alpha: alpha,
          deep: deep,
        );
        for (final codec in [VideoCodec.h264, VideoCodec.hevc]) {
          for (final background in alpha ? ['#203040', 'BLURRED'] : ['none']) {
            for (final stamp in [
              'off',
              'on',
              if (Platform.isMacOS) 'drawtext',
            ]) {
              for (final watermark in ['false', 'true']) {
                // Every form with 8 photos; with other counts the plainest and
                // the fullest.
                if (photos != 8 && (stamp != 'off') != (watermark == 'true')) {
                  continue;
                }
                for (final fps in [1, 7, 24, 30, 60]) {
                  if (clock.elapsed >
                      Duration(minutes: Platform.isIOS ? 45 : 20)) {
                    continue;
                  }
                  await set(id, {
                    'video_codec': codec.name,
                    'background_color': alpha ? '#TRANSPARENT' : '#000000',
                    if (alpha) 'video_background': background,
                    'export_date_stamp_enabled': '${stamp != 'off'}',
                    'enable_watermark': watermark,
                    'framerate': '$fps',
                  });
                  // Without its commands file the sendcmd graph fails, and
                  // the app stamps with the drawtext chain.
                  VideoUtils.debugBeforeDesktopEncode = (overlay, _) async {
                    final commands = overlay?.commandsFilePath;
                    if (stamp == 'drawtext' && commands != null) {
                      await File(commands).delete();
                    }
                  };
                  final result = await compile(id, codec);
                  VideoUtils.debugBeforeDesktopEncode = null;
                  runs++;
                  final line =
                      '$kind $photos photos ${codec.name} $background '
                      'stamp=$stamp watermark=$watermark fps=$fps '
                      '${result.text}';
                  if (!result.known) {
                    unknown++;
                  } else if (!result.exact) {
                    wrong.add(line);
                  }
                  // ignore: avoid_print
                  print(
                    'FORM ${!result.known
                        ? 'unknown'
                        : result.exact
                        ? 'ok'
                        : 'WRONG'} $line',
                  );
                }
              }
            }
          }
        }
        await remove(id);
      }
      // ignore: avoid_print
      print('FORMSUM runs=$runs wrong=${wrong.length} unknown=$unknown');
      expect(wrong, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 60)),
    skip: skip,
  );

  testWidgets(
    'what the check costs',
    (tester) async {
      await launchApp(tester);
      final clock = Stopwatch()..start();
      for (final (width, height, photos, fps) in [
        (1080, 1920, 300, 30),
        (1080, 1920, 3000, 30),
        (1080, 1920, 300, 1),
        (2160, 3840, 300, 30),
        if (Platform.isMacOS) (2160, 3840, 300, 1),
        if (Platform.isMacOS) (2160, 3840, 3000, 30),
      ]) {
        final id = await project(
          width: width,
          height: height,
          photos: photos,
          distinct: 10,
          textured: true,
        );
        for (final codec in [VideoCodec.h264, VideoCodec.hevc]) {
          // Software HEVC on a runner is far slower than any user's Mac.
          if (clock.elapsed > const Duration(minutes: 40)) continue;
          await set(id, {
            'video_codec': codec.name,
            'video_resolution': width == 2160 ? '4K' : '1080p',
            'framerate': '$fps',
          });
          var peak = 0;
          final before = ProcessInfo.currentRss;
          final poll = Timer.periodic(const Duration(milliseconds: 50), (_) {
            final now = ProcessInfo.currentRss;
            if (now > peak) peak = now;
          });
          final started = DateTime.now();
          final result = await compile(id, codec);
          poll.cancel();
          // ignore: avoid_print
          print(
            'COST ${width}x$height ${codec.name} photos=$photos fps=$fps '
            'encode=${result.encodeMs} ms check=${result.checkMs} ms '
            '${(100 * result.checkMs / result.encodeMs).toStringAsFixed(1)} % '
            'cpu=${result.cpu.toStringAsFixed(1)} s '
            'rss before=${before >> 20} peak=${peak >> 20} MB '
            'started=${started.toIso8601String()} ${result.text}',
          );
          if (photos > 300) continue;
          // What a new export waits for when it comes during the check.
          await VideoUtils.createTimelapseFromProjectId(id, null);
          await Future<void>.delayed(const Duration(milliseconds: 100));
          final checking = VideoCompileCoordinator.instance.isChecking;
          final stop = Stopwatch()..start();
          await VideoCompileCoordinator.instance.cancelAll('test');
          // ignore: avoid_print
          print(
            'STOP ${width}x$height ${codec.name} checking=$checking '
            '${stop.elapsedMilliseconds} ms',
          );
        }
        await remove(id);
      }
    },
    timeout: const Timeout(Duration(minutes: 90)),
    skip: skip,
  );
}

/// Processor time used by the app and the system's decoder, on macOS.
Future<double> cpuSeconds() async {
  if (!Platform.isMacOS) return 0;
  final ps = await Process.run('ps', ['-axo', 'cputime=,comm=']);
  var total = 0.0;
  for (final line in '${ps.stdout}'.split('\n')) {
    if (!line.toLowerCase().contains('agelapse') &&
        !line.contains('VTDecoder')) {
      continue;
    }
    for (final (i, part)
        in line
            .trim()
            .split(RegExp(r'\s+'))
            .first
            .split(':')
            .reversed
            .indexed) {
      total += double.parse(part) * const [1, 60, 3600][i];
    }
  }
  return total;
}

Future<void> set(int id, Map<String, String> settings) async {
  for (final MapEntry(:key, :value) in settings.entries) {
    await DB.instance.setSettingByTitle(key, value, '$id');
  }
}
