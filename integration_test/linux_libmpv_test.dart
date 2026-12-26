import 'dart:ffi';
import 'dart:io';

import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/screens/create_page.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/database_import_ffi.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path/path.dart' as p;

import 'test_utils.dart';

/// The video page on Linux, where the system's libmpv plays the video. Systems
/// have version 1 or 2 of it, or none: the page then says what to install.
///
/// Run with: `flutter test integration_test/linux_libmpv_test.dart -d linux`
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  test_config.isTestMode = true;

  testWidgets(
    'the video page plays the video, or says that libmpv is missing',
    (tester) async {
      initDatabase();
      await DB.instance.createTablesIfNotExist();
      await launchApp(tester);
      final id = await DB.instance.addProject(
        'Video page',
        'face',
        DateTime.now().millisecondsSinceEpoch,
      );
      try {
        await DB.instance.setSettingByTitle(
          'video_codec',
          VideoCodec.h264.name,
          '$id',
        );
        await _writeFrames(id);
        expect(await VideoUtils.createTimelapseFromProjectId(id, null), isTrue);

        await tester.pumpWidget(
          MaterialApp(home: Scaffold(body: _createPage(id))),
        );

        if (!_systemHasLibmpv()) {
          final message = find.textContaining('Install libmpv');
          for (var i = 0; i < 50 && message.evaluate().isEmpty; i++) {
            await tester.pump(const Duration(milliseconds: 200));
          }
          expect(message, findsOneWidget);
          expect(find.byType(Video), findsNothing);
          return;
        }

        VideoController? controller;
        // The plugin reports the size of the first frame it draws; the player
        // learns the size of the video by itself, sometimes a little later.
        bool drawn() =>
            (controller?.rect.value?.width ?? 0) > 1 &&
            controller!.player.state.height != null;
        for (var i = 0; i < 150 && !drawn(); i++) {
          await tester.pump(const Duration(milliseconds: 200));
          final video = find.byType(Video).evaluate();
          if (video.isNotEmpty) {
            controller = (video.first.widget as Video).controller;
          }
        }
        expect(drawn(), isTrue, reason: 'the video was never drawn');
        expect(controller!.player.state.width, 1920);
        expect(controller.player.state.height, 1080);
      } finally {
        // Closes the player before its video is deleted.
        await tester.pumpWidget(const SizedBox());
        await pumpFor(tester, const Duration(seconds: 1));
        await deleteQuietly(Directory(await DirUtils.getProjectDirPath(id)));
        await DB.instance.deleteProject(id);
      }
    },
    skip: !Platform.isLinux,
  );
}

bool _systemHasLibmpv() {
  for (final name in ['libmpv.so', 'libmpv.so.2', 'libmpv.so.1']) {
    try {
      DynamicLibrary.open(name);
      return true;
    } on ArgumentError {
      continue;
    }
  }
  return false;
}

Widget _createPage(int projectId) => CreatePage(
  projectId: projectId,
  projectName: 'Video page',
  stabilizingRunningInMain: false,
  unstabilizedPhotoCount: 0,
  photoIndex: 0,
  videoCreationActiveInMain: false,
  currentFrame: 0,
  cancelStabCallback: () async {},
  goToPage: (_) {},
  prevIndex: 0,
  hideNavBar: () async {},
  progressPercent: 0,
  stabCallback: () async {},
  refreshSettings: () async {},
  clearRawAndStabPhotos: () {},
  recompileVideoCallback: () async {},
  minutesRemaining: '',
);

/// Three seconds of finished photos, each one colour.
Future<void> _writeFrames(int projectId) async {
  const orientation = 'landscape';
  await DB.instance.setSettingByTitle(
    'project_orientation',
    orientation,
    '$projectId',
  );
  await DB.instance.setSettingByTitle('framerate', '10', '$projectId');
  await DB.instance.setSettingByTitle(
    'framerate_is_default',
    'false',
    '$projectId',
  );
  final folder = Directory(
    p.join(await DirUtils.getStabilizedDirPath(projectId), orientation),
  );
  await folder.create(recursive: true);
  for (var i = 0; i < 30; i++) {
    final frame = img.Image(width: 1920, height: 1080);
    img.fill(frame, color: img.ColorRgb8(40 + i * 7, 250 - i * 7, 128));
    final png = img.encodePng(frame, level: 1);
    final timestamp = '${1700000000000 + i * 86400000}';
    await File(p.join(folder.path, '$timestamp.png')).writeAsBytes(png);
    await DB.instance.addPhoto(
      timestamp,
      projectId,
      '.png',
      png.length,
      '$timestamp.png',
      orientation,
    );
    await DB.instance.setPhotoStabilized(
      timestamp,
      projectId,
      orientation,
      '16:9',
      '1080p',
      0.065,
      0.421875,
    );
  }
}
