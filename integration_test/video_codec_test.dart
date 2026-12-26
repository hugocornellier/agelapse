import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:agelapse/main.dart' as app;
import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/models/video_background.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/database_import_ffi.dart';
import 'package:agelapse/utils/video_utils.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:path/path.dart' as p;
import 'package:image/image.dart' as img;

import 'test_utils.dart';
import 'video_decoder.dart';

/// The codec tag of the video track in the MP4 or MOV file [bytes], like
/// `avc1`: the type of the first sample entry in its `stsd` box.
String videoTag(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  String type(int at) => String.fromCharCodes(bytes, at, at + 4);

  var start = 0;
  var end = bytes.length;
  for (final wanted in ['moov', 'trak', 'mdia', 'minf', 'stbl', 'stsd']) {
    var at = start;
    while (type(at + 4) != wanted) {
      final size = data.getUint32(at);
      at += size == 1 ? data.getUint64(at + 8) : size;
      if (at + 8 > end) throw StateError('no $wanted box');
    }
    start = at + 8;
    end = at + data.getUint32(at);
  }
  // Version and flags, entry count, then the size and type of the entry.
  return type(start + 12);
}

/// Integration tests for video codec selection.
///
/// Tests all codec × resolution × transparency × orientation combinations
/// by compiling real videos via FFmpeg and verifying outputs.
///
/// Run with: `flutter test integration_test/video_codec_test.dart -d macos`
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  group('Video Codec Integration Tests', () {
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

    /// Creates opaque test PNG frames (RGB, no alpha).
    Future<void> setupOpaqueFrames(
      int projectId,
      String orientation,
      int width,
      int height,
      int frameCount, {
      bool sixteenBit = false,
    }) async {
      final stabDir = await DirUtils.getStabilizedDirPath(projectId);
      final orientationDir = Directory(p.join(stabDir, orientation));
      await orientationDir.create(recursive: true);

      for (int i = 0; i < frameCount; i++) {
        final timestamp = 1000000000 + (i * 1000);
        final framePath = p.join(orientationDir.path, '$timestamp.png');

        final image = img.Image(width: width, height: height);
        final color = img.ColorRgb8(
          (i * 80) % 256,
          (i * 60 + 100) % 256,
          (i * 40 + 50) % 256,
        );
        img.fill(image, color: color);

        final pngBytes = img.encodePng(
          sixteenBit ? image.convert(format: img.Format.uint16) : image,
        );
        await File(framePath).writeAsBytes(pngBytes);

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

    /// Creates transparent test PNG frames (RGBA with alpha channel).
    Future<void> setupTransparentFrames(
      int projectId,
      String orientation,
      int width,
      int height,
      int frameCount, {
      bool sixteenBit = false,
    }) async {
      final stabDir = await DirUtils.getStabilizedDirPath(projectId);
      final orientationDir = Directory(p.join(stabDir, orientation));
      await orientationDir.create(recursive: true);

      for (int i = 0; i < frameCount; i++) {
        final timestamp = 1000000000 + (i * 1000);
        final framePath = p.join(orientationDir.path, '$timestamp.png');

        // Create RGBA image with transparency in edges
        final image = img.Image(width: width, height: height, numChannels: 4);
        for (int y = 0; y < height; y++) {
          for (int x = 0; x < width; x++) {
            // Make edges transparent, center opaque
            final bool isEdge =
                x < 20 || x >= width - 20 || y < 20 || y >= height - 20;
            final alpha = isEdge ? 0 : 255;
            image.setPixelRgba(
              x,
              y,
              (i * 80 + x) % 256,
              (i * 60 + y) % 256,
              (i * 40 + 50) % 256,
              alpha,
            );
          }
        }

        final pngBytes = img.encodePng(
          sixteenBit ? image.convert(format: img.Format.uint16) : image,
        );
        await File(framePath).writeAsBytes(pngBytes);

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

    /// Helper to create a project, set codec + settings, compile, and verify output.
    /// Returns the video.
    Future<File> runCodecTest({
      required WidgetTester tester,
      required String testName,
      required VideoCodec codec,
      required String resolution,
      required String orientation,
      required int width,
      required int height,
      bool transparent = false,
      bool sixteenBit = false,
      VideoBackground? videoBackground,
      required void Function(int id) setProjectId,
    }) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 2));

      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final projectId = await DB.instance.addProject(
        testName,
        'face',
        timestamp,
      );
      setProjectId(projectId);

      final pid = projectId.toString();

      // Configure settings
      await DB.instance.setSettingByTitle('video_resolution', resolution, pid);
      await DB.instance.setSettingByTitle(
        'project_orientation',
        orientation,
        pid,
      );
      await DB.instance.setSettingByTitle('video_codec', codec.name, pid);

      if (transparent) {
        await DB.instance.setSettingByTitle(
          'background_color',
          '#TRANSPARENT',
          pid,
        );
      }

      if (videoBackground != null) {
        await DB.instance.setSettingByTitle(
          'video_background',
          videoBackground.toDbValue(),
          pid,
        );
      }

      // Create frames
      if (transparent) {
        await setupTransparentFrames(
          projectId,
          orientation,
          width,
          height,
          3,
          sixteenBit: sixteenBit,
        );
      } else {
        await setupOpaqueFrames(
          projectId,
          orientation,
          width,
          height,
          3,
          sixteenBit: sixteenBit,
        );
      }

      // Compile video
      final success = await VideoUtils.createTimelapseFromProjectId(
        projectId,
        null,
      );

      expect(success, isTrue, reason: '$testName compilation should succeed');

      // Verify output file
      final videoPath = await DirUtils.getVideoOutputPath(
        projectId,
        orientation,
        codec: codec,
      );
      final videoFile = File(videoPath);

      expect(
        await videoFile.exists(),
        isTrue,
        reason: '$testName output file should exist at $videoPath',
      );

      final videoSize = await videoFile.length();
      expect(
        videoSize,
        greaterThan(100),
        reason: '$testName output file should have reasonable size',
      );

      // Verify correct extension
      final ext = p.extension(videoPath);
      expect(
        ext,
        codec.containerExtension,
        reason: '$testName should use ${codec.containerExtension} extension',
      );

      // Players go by the tag: Apple's refuse HEVC tagged hev1. Windows makes
      // H.264 when HEVC is chosen.
      final expectedTag = switch (codec) {
        VideoCodec.h264 => 'avc1',
        VideoCodec.hevc => Platform.isWindows ? 'avc1' : 'hvc1',
        VideoCodec.prores422 => 'apcn',
        VideoCodec.prores422hq => 'apch',
        VideoCodec.prores4444 => 'ap4h',
        VideoCodec.vp9 => null, // WebM
      };
      if (expectedTag != null) {
        expect(videoTag(await videoFile.readAsBytes()), expectedTag);
      }
      return videoFile;
    }

    // ===== H.264 Tests =====

    testWidgets('H.264 1080p landscape', (tester) async {
      await runCodecTest(
        tester: tester,
        testName: 'H.264 1080p',
        codec: VideoCodec.h264,
        resolution: '1080p',
        orientation: 'landscape',
        width: 1920,
        height: 1080,
        setProjectId: (id) => testProjectId = id,
      );
    });

    testWidgets('H.264 4K landscape', (tester) async {
      await runCodecTest(
        tester: tester,
        testName: 'H.264 4K',
        codec: VideoCodec.h264,
        resolution: '4K',
        orientation: 'landscape',
        width: 4096,
        height: 2304,
        setProjectId: (id) => testProjectId = id,
      );
    });

    testWidgets('H.264 portrait', (tester) async {
      await runCodecTest(
        tester: tester,
        testName: 'H.264 portrait',
        codec: VideoCodec.h264,
        resolution: '1080p',
        orientation: 'portrait',
        width: 1080,
        height: 1920,
        setProjectId: (id) => testProjectId = id,
      );
    });

    // ===== HEVC Tests =====
    // HEVC VideoToolbox requires hardware encoder access which is
    // unavailable on GitHub Actions macOS runners. Skip on CI.

    testWidgets('HEVC 1080p landscape', (tester) async {
      if (Platform.isAndroid) {
        markTestSkipped('HEVC is not available on Android');
        return;
      }
      if ((Platform.isMacOS || Platform.isIOS) &&
          Platform.environment['CI'] == 'true') {
        markTestSkipped(
          'HEVC VideoToolbox unavailable on CI (no hardware encoder)',
        );
        return;
      }
      await runCodecTest(
        tester: tester,
        testName: 'HEVC 1080p',
        codec: VideoCodec.hevc,
        resolution: '1080p',
        orientation: 'landscape',
        width: 1920,
        height: 1080,
        setProjectId: (id) => testProjectId = id,
      );
    });

    testWidgets('HEVC 4K landscape', (tester) async {
      if (Platform.isAndroid) {
        markTestSkipped('HEVC is not available on Android');
        return;
      }
      if ((Platform.isMacOS || Platform.isIOS) &&
          Platform.environment['CI'] == 'true') {
        markTestSkipped(
          'HEVC VideoToolbox unavailable on CI (no hardware encoder)',
        );
        return;
      }
      await runCodecTest(
        tester: tester,
        testName: 'HEVC 4K',
        codec: VideoCodec.hevc,
        resolution: '4K',
        orientation: 'landscape',
        width: 4096,
        height: 2304,
        setProjectId: (id) => testProjectId = id,
      );
    });

    // ===== Bit Depth Tests =====
    // FFmpeg does not fail when an encoder lacks the format it is asked for: it
    // takes another one. So the format is read out of the finished video.

    for (final codec in VideoCodec.values) {
      for (final sixteenBit in [false, true]) {
        final photos = sixteenBit ? '16 bit' : '8 bit';
        testWidgets('${codec.displayName} bit depth, $photos photos', (
          tester,
        ) async {
          final transparent = codec.supportsAlpha;
          final offered = VideoCodec.availableCodecs(
            isTransparentVideo: transparent,
          );
          if (!offered.contains(codec)) {
            markTestSkipped(
              'The app does not offer ${codec.displayName} on '
              '${Platform.operatingSystem}',
            );
            return;
          }
          final video = await runCodecTest(
            tester: tester,
            testName: '${codec.displayName} $photos',
            codec: codec,
            resolution: '1080p',
            orientation: 'landscape',
            width: 1920,
            height: 1080,
            transparent: transparent,
            sixteenBit: sixteenBit,
            videoBackground: transparent
                ? const VideoBackground.transparent()
                : null,
            setProjectId: (id) => testProjectId = id,
          );
          final format = await videoPixelFormat(video);
          if (format == null) {
            markTestSkipped('No decoder to read the pixel format with');
            return;
          }
          expect(format, switch (codec) {
            VideoCodec.h264 => 'yuv420p',
            VideoCodec.hevc when sixteenBit => 'yuv420p10le',
            // Apple's software encoder, used where the hardware one is missing
            // or fails, makes 10 bit videos of 8 bit pictures.
            VideoCodec.hevc when Platform.isMacOS || Platform.isIOS => anyOf(
              'yuv420p',
              'yuv420p10le',
            ),
            VideoCodec.hevc => 'yuv420p',
            VideoCodec.prores422 || VideoCodec.prores422hq => 'yuv422p10le',
            // Made from 10 bit pictures. ProRes does not store that number, and
            // FFmpeg reads every 4444 video as 12 bit.
            VideoCodec.prores4444 => 'yuva444p12le',
            VideoCodec.vp9 => 'yuva420p',
          });
        });
      }
    }

    // ===== ProRes 422 Tests =====

    testWidgets('ProRes 422 1080p landscape', (tester) async {
      if (!Platform.isMacOS) {
        markTestSkipped('ProRes 422 tests only run on macOS');
        return;
      }
      await runCodecTest(
        tester: tester,
        testName: 'ProRes 422 1080p',
        codec: VideoCodec.prores422,
        resolution: '1080p',
        orientation: 'landscape',
        width: 1920,
        height: 1080,
        setProjectId: (id) => testProjectId = id,
      );
    });

    testWidgets('ProRes 422 portrait', (tester) async {
      if (!Platform.isMacOS) {
        markTestSkipped('ProRes 422 tests only run on macOS');
        return;
      }
      await runCodecTest(
        tester: tester,
        testName: 'ProRes 422 portrait',
        codec: VideoCodec.prores422,
        resolution: '1080p',
        orientation: 'portrait',
        width: 1080,
        height: 1920,
        setProjectId: (id) => testProjectId = id,
      );
    });

    // ===== ProRes 422 HQ Tests =====

    testWidgets('ProRes 422 HQ 1080p landscape', (tester) async {
      if (!Platform.isMacOS) {
        markTestSkipped('ProRes 422 tests only run on macOS');
        return;
      }
      await runCodecTest(
        tester: tester,
        testName: 'ProRes 422 HQ 1080p',
        codec: VideoCodec.prores422hq,
        resolution: '1080p',
        orientation: 'landscape',
        width: 1920,
        height: 1080,
        setProjectId: (id) => testProjectId = id,
      );
    });

    // ===== Transparent Video Tests =====

    testWidgets('ProRes 4444 transparent 1080p (macOS only)', (tester) async {
      if (!Platform.isMacOS && !Platform.isIOS) {
        markTestSkipped('ProRes 4444 test only runs on Apple platforms');
        return;
      }

      await runCodecTest(
        tester: tester,
        testName: 'ProRes 4444 transparent',
        codec: VideoCodec.prores4444,
        resolution: '1080p',
        orientation: 'landscape',
        width: 1920,
        height: 1080,
        transparent: true,
        videoBackground: const VideoBackground.transparent(),
        setProjectId: (id) => testProjectId = id,
      );
    });

    testWidgets('VP9 transparent 1080p (non-Apple platforms)', (tester) async {
      if (Platform.isMacOS || Platform.isIOS) {
        markTestSkipped(
          'VP9 transparent test skipped on Apple (use ProRes 4444)',
        );
        return;
      }

      await runCodecTest(
        tester: tester,
        testName: 'VP9 transparent',
        codec: VideoCodec.vp9,
        resolution: '1080p',
        orientation: 'landscape',
        width: 1920,
        height: 1080,
        transparent: true,
        videoBackground: const VideoBackground.transparent(),
        setProjectId: (id) => testProjectId = id,
      );
    });

    // ===== Transparent PNGs + Solid Video Background Tests =====

    testWidgets('transparent PNGs with solid black video background (H.264)', (
      tester,
    ) async {
      await runCodecTest(
        tester: tester,
        testName: 'Transparent PNGs + solid bg H.264',
        codec: VideoCodec.h264,
        resolution: '1080p',
        orientation: 'landscape',
        width: 1920,
        height: 1080,
        transparent: true,
        videoBackground: VideoBackground.solidColor('#000000'),
        setProjectId: (id) => testProjectId = id,
      );
    });

    testWidgets(
      'transparent PNGs with solid custom color video background (ProRes 422)',
      (tester) async {
        if (!Platform.isMacOS) {
          markTestSkipped('ProRes 422 tests only run on macOS');
          return;
        }
        await runCodecTest(
          tester: tester,
          testName: 'Transparent PNGs + custom bg ProRes 422',
          codec: VideoCodec.prores422,
          resolution: '1080p',
          orientation: 'landscape',
          width: 1920,
          height: 1080,
          transparent: true,
          videoBackground: VideoBackground.solidColor('#1A1A2E'),
          setProjectId: (id) => testProjectId = id,
        );
      },
    );

    // ===== Codec Change Cleanup Test =====

    testWidgets('codec change produces correct output extension', (
      tester,
    ) async {
      if (!Platform.isMacOS) {
        markTestSkipped('Extension change test requires ProRes (macOS only)');
        return;
      }
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 2));

      final timestamp = DateTime.now().millisecondsSinceEpoch;
      testProjectId = await DB.instance.addProject(
        'Codec Change Test',
        'face',
        timestamp,
      );
      final pid = testProjectId.toString();

      // Set up with H.264
      await DB.instance.setSettingByTitle('video_resolution', '1080p', pid);
      await DB.instance.setSettingByTitle(
        'project_orientation',
        'landscape',
        pid,
      );
      await DB.instance.setSettingByTitle('video_codec', 'h264', pid);

      await setupOpaqueFrames(testProjectId!, 'landscape', 1920, 1080, 3);

      // Compile as H.264
      var success = await VideoUtils.createTimelapseFromProjectId(
        testProjectId!,
        null,
      );
      expect(success, isTrue);

      final mp4Path = await DirUtils.getVideoOutputPath(
        testProjectId!,
        'landscape',
        codec: VideoCodec.h264,
      );
      expect(await File(mp4Path).exists(), isTrue);
      expect(p.extension(mp4Path), '.mp4');

      // Switch to ProRes 422
      await DB.instance.setSettingByTitle('video_codec', 'prores422', pid);

      success = await VideoUtils.createTimelapseFromProjectId(
        testProjectId!,
        null,
      );
      expect(success, isTrue);

      final movPath = await DirUtils.getVideoOutputPath(
        testProjectId!,
        'landscape',
        codec: VideoCodec.prores422,
      );
      expect(await File(movPath).exists(), isTrue);
      expect(p.extension(movPath), '.mov');
    });

    testWidgets('codec switch H.264 to HEVC produces valid output', (
      tester,
    ) async {
      if (Platform.isAndroid) {
        markTestSkipped('HEVC is not available on Android');
        return;
      }
      if ((Platform.isMacOS || Platform.isIOS) &&
          Platform.environment['CI'] == 'true') {
        markTestSkipped(
          'HEVC VideoToolbox unavailable on CI (no hardware encoder)',
        );
        return;
      }
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 2));

      final timestamp = DateTime.now().millisecondsSinceEpoch;
      testProjectId = await DB.instance.addProject(
        'Codec Switch Test',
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
      await DB.instance.setSettingByTitle('video_codec', 'h264', pid);

      await setupOpaqueFrames(testProjectId!, 'landscape', 1920, 1080, 3);

      // Compile as H.264
      var success = await VideoUtils.createTimelapseFromProjectId(
        testProjectId!,
        null,
      );
      expect(success, isTrue);

      // Switch to HEVC
      await DB.instance.setSettingByTitle('video_codec', 'hevc', pid);

      success = await VideoUtils.createTimelapseFromProjectId(
        testProjectId!,
        null,
      );
      expect(success, isTrue);

      final mp4Path = await DirUtils.getVideoOutputPath(
        testProjectId!,
        'landscape',
        codec: VideoCodec.hevc,
      );
      expect(await File(mp4Path).exists(), isTrue);
      expect(p.extension(mp4Path), '.mp4');
    });
  });
}
