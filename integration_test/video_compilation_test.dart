import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:agelapse/main.dart' as app;
import 'package:agelapse/models/video_background.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/database_import_ffi.dart';
import 'package:agelapse/utils/video_utils.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/settings_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:path/path.dart' as p;
import 'package:image/image.dart' as img;

import 'test_utils.dart';
import 'video_decoder.dart';

/// Integration tests for video compilation with ffmpeg.
///
/// These tests verify that video encoding works correctly across
/// different resolutions and codecs (h264_videotoolbox, hevc_videotoolbox, libx264).
///
/// Run with: `flutter test integration_test/video_compilation_test.dart -d macos`
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  group('Video Compilation Tests', () {
    int? testProjectId;

    setUpAll(() async {
      initDatabase();
      await DB.instance.createTablesIfNotExist();
    });

    setUp(() async {
      testProjectId = null;
    });

    tearDown(() async {
      if (testProjectId != null) {
        try {
          // Clean up project directory (includes videos, stabilized, etc.)
          final projectDir = await DirUtils.getProjectDirPath(testProjectId!);
          if (await Directory(projectDir).exists()) {
            await deleteQuietly(Directory(projectDir));
          }
          await DB.instance.deleteProject(testProjectId!);
        } catch (_) {}
      }
    });

    tearDownAll(() async {
      await cleanupFixtures();
    });

    /// Creates test PNG frames in the stabilized directory
    Future<void> setupTestFrames(
      int projectId,
      String orientation,
      int width,
      int height,
      int frameCount, {
      List<int>? timestamps,
      List<int>? png,
    }) async {
      final stabDir = await DirUtils.getStabilizedDirPath(projectId);
      final orientationDir = Directory(p.join(stabDir, orientation));
      await orientationDir.create(recursive: true);

      // Generate simple colored frames
      for (int i = 0; i < frameCount; i++) {
        final timestamp = timestamps != null
            ? timestamps[i]
            : 1000000000 + (i * 1000);
        final framePath = p.join(orientationDir.path, '$timestamp.png');

        // A simple colored image, a gradient based on the frame number
        final pngBytes =
            png ??
            img.encodePng(
              img.fill(
                img.Image(width: width, height: height),
                color: img.ColorRgb8(
                  (i * 80) % 256,
                  (i * 60 + 100) % 256,
                  (i * 40 + 50) % 256,
                ),
              ),
            );
        await File(framePath).writeAsBytes(pngBytes);

        // Add to database
        await DB.instance.addPhoto(
          timestamp.toString(),
          projectId,
          '.png',
          pngBytes.length,
          '$timestamp.png',
          orientation,
        );
        await DB.instance.setPhotoStabilized(
          timestamp.toString(),
          projectId,
          orientation,
          '16:9',
          '1080p',
          0.065,
          0.421875,
        );
      }
    }

    testWidgets('compiles video at 1080p resolution', (tester) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 2));

      // Create project
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      testProjectId = await DB.instance.addProject(
        'Video Test 1080p',
        'face',
        timestamp,
      );

      // Set resolution to 1080p
      await DB.instance.setSettingByTitle(
        'video_resolution',
        '1080p',
        testProjectId.toString(),
      );
      await DB.instance.setSettingByTitle(
        'project_orientation',
        'landscape',
        testProjectId.toString(),
      );

      // Create test frames (1920x1080)
      await setupTestFrames(testProjectId!, 'landscape', 1920, 1080, 3);

      // Compile video
      final success = await VideoUtils.createTimelapseFromProjectId(
        testProjectId!,
        null,
      );

      expect(success, isTrue, reason: '1080p video compilation should succeed');

      // Verify output file exists
      final videoPath = await DirUtils.getVideoOutputPath(
        testProjectId!,
        'landscape',
      );
      final videoFile = File(videoPath);
      expect(
        await videoFile.exists(),
        isTrue,
        reason: 'Video output file should exist',
      );

      final videoSize = await videoFile.length();
      expect(
        videoSize,
        greaterThan(1000),
        reason: 'Video file should have reasonable size',
      );
    });

    testWidgets('compiles video at 4K resolution', (tester) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 2));

      // Create project
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      testProjectId = await DB.instance.addProject(
        'Video Test 4K',
        'face',
        timestamp,
      );

      // Set resolution to 4K
      await DB.instance.setSettingByTitle(
        'video_resolution',
        '4K',
        testProjectId.toString(),
      );
      await DB.instance.setSettingByTitle(
        'project_orientation',
        'landscape',
        testProjectId.toString(),
      );

      // Create test frames (3840x2160, actual 4K, but use smaller for speed)
      // Using 2304 as short side per app's 4K definition
      await setupTestFrames(testProjectId!, 'landscape', 4096, 2304, 3);

      // Compile video
      final success = await VideoUtils.createTimelapseFromProjectId(
        testProjectId!,
        null,
      );

      expect(success, isTrue, reason: '4K video compilation should succeed');

      // Verify output file exists
      final videoPath = await DirUtils.getVideoOutputPath(
        testProjectId!,
        'landscape',
      );
      final videoFile = File(videoPath);
      expect(
        await videoFile.exists(),
        isTrue,
        reason: 'Video output file should exist',
      );
    });

    testWidgets('compiles video at 8K resolution using HEVC', (tester) async {
      // Skip on non-macOS for now (8K uses hevc_videotoolbox on macOS)
      if (!Platform.isMacOS) {
        markTestSkipped('8K HEVC test only runs on macOS');
        return;
      }
      if (Platform.environment['CI'] == 'true') {
        markTestSkipped(
          'HEVC VideoToolbox unavailable on CI (no hardware encoder)',
        );
        return;
      }

      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 2));

      // Create project
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      testProjectId = await DB.instance.addProject(
        'Video Test 8K',
        'face',
        timestamp,
      );

      // Set resolution to 8K
      await DB.instance.setSettingByTitle(
        'video_resolution',
        '8K',
        testProjectId.toString(),
      );
      await DB.instance.setSettingByTitle(
        'project_orientation',
        'landscape',
        testProjectId.toString(),
      );

      // Create test frames at 8K (7680x4320)
      // These are synthetic solid-color frames, so they compress very small
      await setupTestFrames(testProjectId!, 'landscape', 7680, 4320, 3);

      // Compile video; this should use hevc_videotoolbox
      final success = await VideoUtils.createTimelapseFromProjectId(
        testProjectId!,
        null,
      );

      expect(
        success,
        isTrue,
        reason: '8K video compilation should succeed using HEVC encoder',
      );

      // Verify output file exists
      final videoPath = await DirUtils.getVideoOutputPath(
        testProjectId!,
        'landscape',
      );
      final videoFile = File(videoPath);
      expect(
        await videoFile.exists(),
        isTrue,
        reason: 'Video output file should exist',
      );

      final videoSize = await videoFile.length();
      expect(
        videoSize,
        greaterThan(1000),
        reason: 'Video file should have reasonable size',
      );
    });

    testWidgets('compiles portrait video', (tester) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 2));

      // Create project
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      testProjectId = await DB.instance.addProject(
        'Video Test Portrait',
        'face',
        timestamp,
      );

      // Set portrait orientation
      await DB.instance.setSettingByTitle(
        'video_resolution',
        '1080p',
        testProjectId.toString(),
      );
      await DB.instance.setSettingByTitle(
        'project_orientation',
        'portrait',
        testProjectId.toString(),
      );

      // Create portrait test frames (1080x1920)
      await setupTestFrames(testProjectId!, 'portrait', 1080, 1920, 3);

      // Compile video
      final success = await VideoUtils.createTimelapseFromProjectId(
        testProjectId!,
        null,
      );

      expect(
        success,
        isTrue,
        reason: 'Portrait video compilation should succeed',
      );

      // Verify output file exists
      final videoPath = await DirUtils.getVideoOutputPath(
        testProjectId!,
        'portrait',
      );
      final videoFile = File(videoPath);
      expect(
        await videoFile.exists(),
        isTrue,
        reason: 'Video output file should exist',
      );
    });

    testWidgets('compiles video with date stamp overlay', (tester) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 2));

      final timestamp = DateTime.now().millisecondsSinceEpoch;
      testProjectId = await DB.instance.addProject(
        'Video Test DateStamp',
        'face',
        timestamp,
      );

      final pid = testProjectId.toString();
      await DB.instance.setSettingByTitle('video_resolution', '1080p', pid);
      await DB.instance.setSettingByTitle(
        'project_orientation',
        'landscape',
        pid,
      );
      await DB.instance.setSettingByTitle(
        'export_date_stamp_enabled',
        'true',
        pid,
      );

      // Timestamps on different days to produce unique date stamp PNGs.
      const frameCount = 3;
      final dateStampTimestamps = [
        DateTime(2024, 1, 15, 12, 0, 0).millisecondsSinceEpoch,
        DateTime(2024, 6, 15, 12, 0, 0).millisecondsSinceEpoch,
        DateTime(2024, 11, 15, 12, 0, 0).millisecondsSinceEpoch,
      ];

      await setupTestFrames(
        testProjectId!,
        'landscape',
        1920,
        1080,
        frameCount,
        timestamps: dateStampTimestamps,
      );

      final success = await VideoUtils.createTimelapseFromProjectId(
        testProjectId!,
        null,
      );

      expect(
        success,
        isTrue,
        reason: 'Video compilation with date stamp overlay should succeed',
      );

      final videoPath = await DirUtils.getVideoOutputPath(
        testProjectId!,
        'landscape',
      );
      final videoFile = File(videoPath);
      expect(
        await videoFile.exists(),
        isTrue,
        reason: 'Video output file should exist',
      );

      final videoSize = await videoFile.length();
      expect(
        videoSize,
        greaterThan(1000),
        reason: 'Video file should have reasonable size',
      );
    });

    testWidgets('compiles video with a time format date stamp', (tester) async {
      // A time format puts ':' in the text, and quoted literals can add
      // any character. Each of these broke the encode or drew the wrong
      // text before the drawtext values were escaped per ffmpeg's levels.
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 2));

      final timestamp = DateTime.now().millisecondsSinceEpoch;
      testProjectId = await DB.instance.addProject(
        'Video Test TimeStamp',
        'face',
        timestamp,
      );

      final pid = testProjectId.toString();
      await DB.instance.setSettingByTitle('video_resolution', '1080p', pid);
      await DB.instance.setSettingByTitle(
        'project_orientation',
        'landscape',
        pid,
      );
      await DB.instance.setSettingByTitle(
        'export_date_stamp_enabled',
        'true',
        pid,
      );
      // Draws for example: 12:30 it's 100% a\b '24
      await DB.instance.setSettingByTitle(
        'export_date_stamp_format',
        r"HH:mm 'it''s 100% a\b' ''yy",
        pid,
      );

      final timestamps = [
        DateTime(2024, 1, 15, 12, 30, 0).millisecondsSinceEpoch,
        DateTime(2024, 6, 15, 18, 45, 0).millisecondsSinceEpoch,
      ];
      await setupTestFrames(
        testProjectId!,
        'landscape',
        1920,
        1080,
        timestamps.length,
        timestamps: timestamps,
      );

      final success = await VideoUtils.createTimelapseFromProjectId(
        testProjectId!,
        null,
      );
      expect(
        success,
        isTrue,
        reason: 'Video compilation with a time format date stamp should work',
      );

      final videoPath = await DirUtils.getVideoOutputPath(
        testProjectId!,
        'landscape',
      );
      final videoFile = File(videoPath);
      expect(await videoFile.exists(), isTrue);
      expect(await videoFile.length(), greaterThan(1000));
    });

    /// Compiles photos with transparent edges over their own blurred copy and
    /// checks the size and the pictures of the video.
    Future<void> compileBlurred(
      WidgetTester tester, {
      required String resolution,
      required int width,
      required int height,
      required double zoom,
    }) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 2));

      testProjectId = await DB.instance.addProject(
        'Video Test Blur',
        'face',
        DateTime.now().millisecondsSinceEpoch,
      );
      for (final MapEntry(:key, :value) in {
        'video_resolution': resolution,
        'project_orientation': 'landscape',
        'background_color': '#TRANSPARENT',
        'video_background': const VideoBackground.blurred().toDbValue(),
        'blur_zoom': '$zoom',
      }.entries) {
        await DB.instance.setSettingByTitle(key, value, '$testProjectId');
      }

      // Red is dark in the middle fifth of the width, green in the middle fifth
      // of the height, and nothing is there near the edges.
      const light = 200, dark = 40, blue = 120;
      final image = img.Image(width: width, height: height, numChannels: 4);
      final edgeX = width ~/ 25, edgeY = height ~/ 25;
      int value(int at, int size) =>
          at >= size * 0.4 && at < size * 0.6 ? dark : light;
      for (var y = edgeY; y < height - edgeY; y++) {
        for (var x = edgeX; x < width - edgeX; x++) {
          image.setPixelRgba(
            x,
            y,
            value(x, width),
            value(y, height),
            blue,
            255,
          );
        }
      }
      await setupTestFrames(
        testProjectId!,
        'landscape',
        width,
        height,
        2,
        png: img.encodePng(image, level: 1),
      );

      final success = await VideoUtils.createTimelapseFromProjectId(
        testProjectId!,
        null,
      );
      expect(success, isTrue, reason: 'blurred background at zoom $zoom');

      final file = File(
        await DirUtils.getVideoOutputPath(testProjectId!, 'landscape'),
      );
      final video = await file.readAsBytes();
      // The sample description holds the size of the encoded picture.
      final stsd = latin1.decode(video).indexOf('stsd');
      expect(stsd, isPositive);
      final size = ByteData.sublistView(video, stsd + 44, stsd + 48);
      expect((size.getUint16(0), size.getUint16(2)), (width, height));

      final pixels = await decodeVideo(file);
      if (pixels == null) return;
      final columns = width ~/ 4, rows = height ~/ 4;
      expect(pixels.length, greaterThanOrEqualTo(2 * columns * rows * 4));
      void expectColour(double x, double y, List<int> expected, num tolerance) {
        final at = ((y * rows).floor() * columns + (x * columns).floor()) * 4;
        for (var i = 0; i < 3; i++) {
          expect(
            pixels[at + i],
            closeTo(expected[i], tolerance),
            reason: 'got ${pixels.sublist(at, at + 3)} at ($x, $y)',
          );
        }
      }

      // The photo itself.
      expectColour(0.5, 0.5, [dark, dark, blue], 8);
      expectColour(0.2, 0.5, [light, dark, blue], 8);
      expectColour(0.5, 0.2, [dark, light, blue], 8);
      // Its blurred copy around it, where the dark parts are [zoom] times as
      // large and still in the middle.
      const between = (light + dark) ~/ 2;
      for (final edge in [0.02, 0.98]) {
        for (final (at, expected, tolerance) in [
          (0.5, dark, 8),
          (0.5 - 0.1 * zoom, between, 24),
          (0.5 + 0.1 * zoom, between, 24),
          (0.25 - 0.05 * zoom, light, 8),
          (0.75 + 0.05 * zoom, light, 8),
        ]) {
          expectColour(edge, at, [light, expected, blue], tolerance);
          expectColour(at, edge, [expected, light, blue], tolerance);
        }
      }
    }

    testWidgets('blurred background keeps the size at any zoom', (
      tester,
    ) async {
      await compileBlurred(
        tester,
        resolution: '1080p',
        width: 1920,
        height: 1080,
        zoom: 1.11,
      );
    });

    testWidgets('blurred background at 8K', (tester) async {
      if (!Platform.isLinux && !Platform.isWindows) {
        markTestSkipped('No 8K encoder on Apple CI and on the emulator');
        return;
      }
      await compileBlurred(
        tester,
        resolution: '8K',
        width: 7680,
        height: 4320,
        zoom: SettingsUtil.fallbackBlurZoom,
      );
    });

    testWidgets('handles empty project gracefully', (tester) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 2));

      // Create project with no photos
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      testProjectId = await DB.instance.addProject(
        'Empty Project',
        'face',
        timestamp,
      );

      // Attempt to compile; should return false, not crash
      final success = await VideoUtils.createTimelapseFromProjectId(
        testProjectId!,
        null,
      );

      expect(
        success,
        isFalse,
        reason: 'Empty project should return false, not crash',
      );
    });
  });
}
