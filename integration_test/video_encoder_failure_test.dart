import 'dart:async';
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
import 'package:agelapse/services/video_compile_coordinator.dart';
import 'package:agelapse/services/video_frame_check.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/utils/video_utils.dart';

import 'damaged_videos.dart';
import 'test_utils.dart';
import 'video_decoder.dart';

/// Regression test for videos VideoToolbox damages without FFmpeg noticing:
/// compiles a real project, puts a video damaged that way in place of the
/// encoder's output, and checks that it is published, as every video is, and
/// then replaced by an undamaged one, which looks the same whichever encoder
/// made it. Also that photos FFmpeg cannot read never count as such damage, on
/// any platform.
///
/// Run with: `flutter test integration_test/video_encoder_failure_test.dart -d <device>`
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  final skip = !(Platform.isMacOS || Platform.isIOS);
  const frames = 30; // 3 photos at 1 photo per second.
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

  /// A project of [photos] photos, of which [unreadable] are cut short.
  Future<int> setUpProject(
    VideoCodec codec, {
    int photos = 3,
    int framerate = 1,
    Set<int> unreadable = const {},
  }) async {
    final id = projectId = await DB.instance.addProject(
      'Encoder failure',
      'face',
      DateTime.now().millisecondsSinceEpoch,
    );
    for (final (title, value) in [
      ('video_resolution', '1080p'),
      ('project_orientation', 'portrait'),
      ('video_codec', codec.name),
      ('framerate', '$framerate'),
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
      img.fill(
        photo,
        color: img.ColorRgb8(60 + 60 * (i % 4), 200 - 60 * (i % 4), 120),
      );
      final png = File(p.join(dir.path, '$timestamp.png'));
      final bytes = img.encodePng(photo, level: 1);
      await png.writeAsBytes(
        unreadable.contains(i) ? bytes.sublist(0, bytes.length ~/ 2) : bytes,
      );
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
  /// encoder wrote. Returns once the video is checked too: whether one was
  /// published, and which encoders ran and wrote a file. [onPublished] runs
  /// when the app is told, [onRetry] before a retry's file is checked.
  Future<({bool published, List<String> encoders})> compile(
    int id, {
    List<Uint8List> damaged = const [],
    Future<void> Function()? onPublished,
    Future<void> Function()? onRetry,
  }) async {
    final encoders = <String>[];
    VideoUtils.debugAfterEncode = (encoder, output) async {
      // A Mac without a hardware encoder fails the first try on its own.
      if (!await output.exists() || await output.length() == 0) return;
      encoders.add(encoder);
      if (encoders.length <= damaged.length) {
        await output.writeAsBytes(damaged[encoders.length - 1], flush: true);
      }
      if (encoders.length > 1) await onRetry?.call();
    };
    final published = await VideoUtils.createTimelapseFromProjectId(id, null);
    await onPublished?.call();
    await VideoCompileCoordinator.instance.settled;
    return (published: published, encoders: encoders);
  }

  Future<File> videoOf(int id, VideoCodec codec) async =>
      File(await DirUtils.getVideoOutputPath(id, 'portrait', codec: codec));

  // The first decode of an app waits 30 s on a Mac whose hardware decoder is
  // gone, as on a CI runner after some hundred exports.
  Future<String?> check(File video, int frames) async =>
      (await VideoFrameCheck.check(
        video,
        frames,
        CancellationToken(),
        Duration.zero,
        shortest: const Duration(minutes: 2),
      )).problem;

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

  for (final codec in [VideoCodec.h264, VideoCodec.hevc]) {
    testWidgets('${codec.name}: the software encoder makes the same video', (
      tester,
    ) async {
      await launchApp(tester);
      final id = await setUpProject(codec);
      late String encoder;
      VideoUtils.debugAfterEncode = (name, output) async {
        encoder = name;
        // A Mac without a hardware encoder fails this try on its own.
        if (!name.contains('-allow_sw 0') || !await output.exists()) return;
        await output.writeAsBytes(lostFrameVideo, flush: true);
      };
      expect(await VideoUtils.createTimelapseFromProjectId(id, null), isTrue);
      await VideoCompileCoordinator.instance.settled;
      expect(encoder, contains('-require_sw 1'));

      final video = await videoOf(id, codec);
      expect(await check(video, frames), isNull);
      final format = await videoPixelFormat(video);
      final pictures = await decodeVideo(video);
      if (format == null || pictures == null) {
        markTestSkipped('No decoder to look at the video with');
        return;
      }
      expect(format, 'yuv420p');
      // The first photo, in the middle of the picture (a quarter of its size).
      final middle = (240 * 270 + 135) * 4;
      expect(pictures.sublist(middle, middle + 3), [
        for (final value in [60, 200, 120]) closeTo(value, 4),
      ]);
    }, skip: skip);
  }

  testWidgets('an undamaged video is encoded once', (tester) async {
    await launchApp(tester);
    final id = await setUpProject(VideoCodec.h264);
    final result = await compile(id);
    expect(result.published, isTrue);
    expect(result.encoders, hasLength(1));
  }, skip: skip);

  testWidgets('the video is in place and usable while it is made again', (
    tester,
  ) async {
    await launchApp(tester);
    final id = await setUpProject(VideoCodec.h264);
    final video = await videoOf(id, VideoCodec.h264);
    RandomAccessFile? player;
    final replaced = <int>[];
    final news = VideoCompileCoordinator.instance.replacements.listen(
      replaced.add,
    );
    addTearDown(news.cancel);
    final retry = Completer<void>();
    final result = await compile(
      id,
      damaged: [lostFrameVideo],
      onPublished: () async {
        expect(VideoCompileCoordinator.instance.isBusy, isFalse);
        expect(replaced, isEmpty);
        retry.complete();
      },
      onRetry: () async {
        // Nobody waits for this encode.
        await retry.future.timeout(const Duration(minutes: 1));
        // Also what a new launch would find, were the app to stop here.
        expect(await video.readAsBytes(), lostFrameVideo);
        expect(await DB.instance.getNewestVideoByProjectId(id), isNotNull);
        expect(await DB.instance.getNewVideoNeeded(id), 0);
        player = await video.open();
      },
    );
    expect(result.published, isTrue);
    expect(await check(video, frames), isNull);
    expect(replaced, [id]);
    // Whoever had it open keeps the old video to the end.
    expect(await player!.read(lostFrameVideo.length + 1), lostFrameVideo);
    await player!.close();
    final db = await DB.instance.database;
    expect(
      await db.query(DB.videoTable, where: 'projectID = ?', whereArgs: [id]),
      hasLength(1),
    );
  }, skip: skip);

  testWidgets('leaving while it is made again keeps the video, and the next '
      'compile repairs it', (tester) async {
    await launchApp(tester);
    final id = await setUpProject(VideoCodec.h264);
    final video = await videoOf(id, VideoCodec.h264);
    final cancelled = Completer<void>();
    final result = await compile(
      id,
      damaged: [lostFrameVideo],
      onRetry: () async {
        cancelled.complete(VideoCompileCoordinator.instance.cancelAll('test'));
      },
    );
    // Otherwise nothing was cancelled, and the wait below would never end.
    expect(result.encoders, hasLength(2));
    await cancelled.future;
    expect(result.published, isTrue);
    expect(await video.readAsBytes(), lostFrameVideo);
    expect(await DB.instance.getNewVideoNeeded(id), greaterThan(0));

    expect((await compile(id)).published, isTrue);
    expect(await check(video, frames), isNull);
    expect(await DB.instance.getNewVideoNeeded(id), 0);
  }, skip: skip);

  testWidgets('if every try is damaged the first video stays', (tester) async {
    await launchApp(tester);
    final id = await setUpProject(VideoCodec.h264);
    // Without a hardware encoder only the last two write a file.
    final result = await compile(
      id,
      damaged: [lostFrameVideo, foreignHeaderVideo, emptyFrameVideo],
    );
    expect(result.published, isTrue);
    expect(result.encoders.length, inInclusiveRange(1, 3));
    final video = await videoOf(id, VideoCodec.h264);
    expect(await video.readAsBytes(), lostFrameVideo);
    expect(await video.parent.list().map((e) => p.basename(e.path)).toList(), [
      p.basename(video.path),
    ], reason: 'no encode output may be left behind');
  }, skip: skip);

  for (final (photos, framerate, unreadable) in [
    (2, 30, {0}),
    (2, 30, {1}),
    (3, 30, {0}),
    (3, 30, {1}),
    (3, 30, {2}),
    (17, 1, {0}),
    (17, 1, {8}),
    (17, 1, {16}),
    (30, 30, {0, 15, 29}),
  ]) {
    testWidgets('$photos photos at $framerate per second, unreadable: '
        '${unreadable.join(', ')}', (tester) async {
      await launchApp(tester);
      final id = await setUpProject(
        VideoCodec.h264,
        photos: photos,
        framerate: framerate,
        unreadable: unreadable,
      );
      final result = await compile(id);
      expect(result.published, isTrue);
      expect(result.encoders, hasLength(1));
    });
  }
}
