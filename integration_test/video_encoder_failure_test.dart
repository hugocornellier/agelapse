import 'dart:io';
import 'dart:typed_data';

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

import 'damaged_videos.dart';
import 'test_utils.dart';

/// Regression test for videos VideoToolbox damages without FFmpeg noticing:
/// compiles a real project, puts a video damaged that way in place of the
/// encoder's output, and checks that it is never published.
///
/// Run with: `flutter test integration_test/video_encoder_failure_test.dart -d <device>`
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  final skip = !(Platform.isMacOS || Platform.isIOS);
  const photos = 3; // At 1 photo per second: 30 frames.
  const frames = 30;
  int? projectId;

  setUpAll(() async {
    initDatabase();
    await DB.instance.createTablesIfNotExist();
  });

  tearDown(() async {
    VideoUtils.debugAfterEncode = null;
    if (projectId == null) return;
    await deleteQuietly(
      Directory(await DirUtils.getProjectDirPath(projectId!)),
    );
    await DB.instance.deleteProject(projectId!);
    projectId = null;
  });

  Future<int> setUpProject(VideoCodec codec) async {
    final id = projectId = await DB.instance.addProject(
      'Encoder failure',
      'face',
      DateTime.now().millisecondsSinceEpoch,
    );
    for (final (title, value) in [
      ('video_resolution', '1080p'),
      ('project_orientation', 'portrait'),
      ('video_codec', codec.name),
      ('framerate', '1'),
      ('framerate_is_default', 'false'),
    ]) {
      await DB.instance.setSettingByTitle(title, value, '$id');
    }
    final dir = Directory(
      p.join(await DirUtils.getStabilizedDirPath(id), 'portrait'),
    );
    await dir.create(recursive: true);
    for (var i = 0; i < photos; i++) {
      final timestamp = '${1000000000 + i * 1000}';
      final photo = img.Image(width: 1080, height: 1920);
      img.fill(photo, color: img.ColorRgb8(60 + 60 * i, 200 - 60 * i, 120));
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
    return id;
  }

  /// Compiles, with [damaged] (while there are any left) in place of what the
  /// encoder wrote. Returns whether a video was published, and which encoders
  /// ran and wrote a file.
  Future<({bool published, List<String> encoders})> compile(
    int id, {
    List<Uint8List> damaged = const [],
  }) async {
    final encoders = <String>[];
    VideoUtils.debugAfterEncode = (encoder, output) async {
      // A Mac without a hardware encoder fails the first try on its own.
      if (!await output.exists() || await output.length() == 0) return;
      encoders.add(encoder);
      if (encoders.length <= damaged.length) {
        await output.writeAsBytes(damaged[encoders.length - 1], flush: true);
      }
    };
    final published = await VideoUtils.createTimelapseFromProjectId(id, null);
    return (published: published, encoders: encoders);
  }

  Future<File> videoOf(int id, VideoCodec codec) async =>
      File(await DirUtils.getVideoOutputPath(id, 'portrait', codec: codec));

  Future<String?> check(File video, int frames) =>
      VideoFrameCheck.problemWith(video, frames, CancellationToken());

  testWidgets('the frame check tells damaged videos from good ones', (
    tester,
  ) async {
    await launchApp(tester);
    final dir = await Directory.systemTemp.createTemp('damaged');
    addTearDown(() => dir.delete(recursive: true));
    final file = File(p.join(dir.path, 'video.mp4'));
    for (final (video, count) in [
      (foreignHeaderVideo, 100),
      (emptyFrameVideo, 30),
      (lostFrameVideo, 30),
      (Uint8List(5000), 30),
    ]) {
      await file.writeAsBytes(video, flush: true);
      expect(await check(file, count), isNotNull);
    }
    // Complete as far as it goes.
    await file.writeAsBytes(lostFrameVideo, flush: true);
    expect(await check(file, 29), isNull);
  }, skip: skip);

  for (final codec in [VideoCodec.h264, VideoCodec.hevc]) {
    testWidgets('${codec.name}: a damaged video is encoded again', (
      tester,
    ) async {
      await launchApp(tester);
      final id = await setUpProject(codec);
      for (final damaged in [
        foreignHeaderVideo,
        emptyFrameVideo,
        lostFrameVideo,
      ]) {
        final result = await compile(id, damaged: [damaged]);
        expect(result.published, isTrue);
        expect(result.encoders, hasLength(2));
        final video = await videoOf(id, codec);
        expect(await check(video, frames), isNull);
        expect(await check(video, frames + 1), isNotNull);
      }
    }, skip: skip);
  }

  testWidgets('an undamaged video is encoded once', (tester) async {
    await launchApp(tester);
    final id = await setUpProject(VideoCodec.h264);
    final result = await compile(id);
    expect(result.published, isTrue);
    expect(result.encoders, hasLength(1));
  }, skip: skip);

  testWidgets('if every try is damaged the previous video stays', (
    tester,
  ) async {
    await launchApp(tester);
    final id = await setUpProject(VideoCodec.h264);
    expect((await compile(id)).published, isTrue);
    final video = await videoOf(id, VideoCodec.h264);
    final before = await video.readAsBytes();

    final result = await compile(
      id,
      damaged: List.filled(3, foreignHeaderVideo),
    );
    expect(result.published, isFalse);
    expect(result.encoders.length, inInclusiveRange(2, 3));
    expect(await video.readAsBytes(), before);
    expect(await video.parent.list().map((e) => p.basename(e.path)).toList(), [
      p.basename(video.path),
    ], reason: 'no encode output may be left behind');
  }, skip: skip);
}
