import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/services/cancellation_token.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/database_import_ffi.dart';
import 'package:agelapse/services/video_frame_check.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/utils/video_utils.dart';

import 'test_utils.dart';

/// Exports the same project again and again and counts damaged videos and retries.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;
  setUpAll(() async {
    initDatabase();
    await DB.instance.createTablesIfNotExist();
  });

  for (final codec in [VideoCodec.h264, VideoCodec.hevc]) {
    for (final deep in [false, true]) {
      testWidgets(
        '${codec.name} deep=$deep',
        (tester) async {
          await launchApp(tester);
          final id = await DB.instance.addProject('S', 'face', 1);
          for (final (title, value) in [
            ('video_resolution', '1080p'),
            ('project_orientation', 'portrait'),
            ('video_codec', codec.name),
            ('framerate', '30'),
            ('framerate_is_default', 'false'),
          ]) {
            await DB.instance.setSettingByTitle(title, value, '$id');
          }
          final dir = Directory(
            p.join(await DirUtils.getStabilizedDirPath(id), 'portrait'),
          );
          await dir.create(recursive: true);
          for (var i = 0; i < 30; i++) {
            final timestamp = '${1000000000 + i * 1000}';
            var photo = img.Image(width: 1080, height: 1920);
            for (final px in photo) {
              px.setRgb(
                (px.x + i * 9) & 255,
                (px.y ^ i * 5) & 255,
                (px.x * px.y + i) & 255,
              );
            }
            if (deep) photo = photo.convert(format: img.Format.uint16);
            final png = File(p.join(dir.path, '$timestamp.png'));
            await png.writeAsBytes(img.encodePng(photo, level: 1));
            await DB.instance.addPhoto(
              timestamp,
              id,
              '.png',
              await png.length(),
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
          var runs = 0, failed = 0, damaged = 0;
          final tries = <String, int>{};
          VideoUtils.debugAfterEncode = (encoder, output) async {
            final ok = await output.exists() && await output.length() > 0;
            tries['$encoder ${ok ? 'wrote' : 'nothing'}'] =
                (tries['$encoder ${ok ? 'wrote' : 'nothing'}'] ?? 0) + 1;
          };
          final clock = Stopwatch()..start();
          while (runs < 60 && clock.elapsed.inSeconds < 200) {
            runs++;
            if (!await VideoUtils.createTimelapseFromProjectId(id, null)) {
              failed++;
              continue;
            }
            final video = File(
              await DirUtils.getVideoOutputPath(id, 'portrait', codec: codec),
            );
            if ((await VideoFrameCheck.check(
                  video,
                  30,
                  CancellationToken(),
                  Duration.zero,
                )).problem !=
                null) {
              damaged++;
            }
          }
          // ignore: avoid_print
          print(
            'APPSUM ${codec.name} deep=$deep runs=$runs failed=$failed '
            'damaged=$damaged tries=$tries secs=${clock.elapsed.inSeconds}',
          );
          await deleteQuietly(Directory(await DirUtils.getProjectDirPath(id)));
          await DB.instance.deleteProject(id);
        },
        timeout: const Timeout(Duration(minutes: 10)),
        skip: !(Platform.isMacOS || Platform.isIOS),
      );
    }
  }
}
