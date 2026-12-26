import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/database_import_ffi.dart';
import 'package:agelapse/utils/bundled_ffmpeg.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

import 'test_utils.dart';

/// Frame timing of compiled videos: every photo gets the same number of
/// frames, nothing is repeated or dropped, and the file is exactly
/// photos / fps long.
///
/// Regression test for the concat demuxer rounding photo start times to the
/// PNG stream's 1/25 s clock, which repeated and dropped photos above 25 fps,
/// made the pacing uneven below 10, and put frames into the wrong date-stamp
/// window. The checks read the MP4 sample table directly, because the
/// bundled FFmpeg builds cannot decode H.264.
///
/// Run with: `flutter test integration_test/video_frame_timing_test.dart -d macos`
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  const int photoCount = 20;
  const String orientation = 'landscape';
  int? projectId;

  setUpAll(() async {
    initDatabase();
    await DB.instance.createTablesIfNotExist();
  });

  tearDown(() async {
    if (projectId == null) return;
    try {
      final projectDir = await DirUtils.getProjectDirPath(projectId!);
      if (await Directory(projectDir).exists()) {
        await deleteQuietly(Directory(projectDir));
      }
      await DB.instance.deleteProject(projectId!);
    } catch (_) {}
    projectId = null;
  });

  /// The colour of photo [i]: one step of 12 from its neighbours in red and
  /// green, so that a decoded frame shows which photo it is.
  List<int> photoColour(int i) => [(i + 1) * 12, 255 - (i + 1) * 12, 128];

  /// A project with [photos] stabilized frames, one per day, each a
  /// different solid colour. With a [background] the left half of every
  /// frame is transparent and that is the video background.
  Future<int> setUpProject(
    WidgetTester tester, {
    required int fps,
    int photos = photoCount,
    bool dateStamp = false,
    String? background,
  }) async {
    await launchApp(tester);
    final id = await DB.instance.addProject(
      'Frame timing $fps fps',
      'face',
      DateTime.now().millisecondsSinceEpoch,
    );
    projectId = id;
    final pid = id.toString();
    await DB.instance.setSettingByTitle('video_resolution', '1080p', pid);
    await DB.instance.setSettingByTitle(
      'project_orientation',
      orientation,
      pid,
    );
    await DB.instance.setSettingByTitle(
      'video_codec',
      VideoCodec.h264.name,
      pid,
    );
    await DB.instance.setSettingByTitle('framerate', '$fps', pid);
    await DB.instance.setSettingByTitle('framerate_is_default', 'false', pid);
    if (dateStamp) {
      await DB.instance.setSettingByTitle(
        'export_date_stamp_enabled',
        'true',
        pid,
      );
    }
    if (background != null) {
      await DB.instance.setSettingByTitle(
        'background_color',
        '#TRANSPARENT',
        pid,
      );
      await DB.instance.setSettingByTitle('video_background', background, pid);
    }

    final dir = Directory(
      p.join(await DirUtils.getStabilizedDirPath(id), orientation),
    );
    await dir.create(recursive: true);
    const int dayMs = 86400000;
    for (int i = 0; i < photos; i++) {
      final ts = (1700000000000 + i * dayMs).toString();
      final image = img.Image(
        width: 1920,
        height: 1080,
        numChannels: background != null ? 4 : 3,
      );
      final [r, g, b] = photoColour(i);
      img.fillRect(
        image,
        x1: background != null ? 960 : 0,
        y1: 0,
        x2: 1919,
        y2: 1079,
        color: img.ColorRgba8(r, g, b, 255),
      );
      final bytes = img.encodePng(image);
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

  Future<(_Mp4Timing, File)> compileVideo(int id) async {
    final published = await VideoUtils.createTimelapseFromProjectId(id, null);
    expect(published, isTrue, reason: 'compile should publish a video');
    final videoPath = await DirUtils.getVideoOutputPath(
      id,
      orientation,
      codec: VideoCodec.h264,
    );
    final video = File(videoPath);
    return (_Mp4Timing.parse(await video.readAsBytes()), video);
  }

  Future<_Mp4Timing> compileAndRead(int id) async =>
      (await compileVideo(id)).$1;

  /// Decodes [video] and checks that its frames show the photos in order,
  /// [framesPerPhoto] frames each, beside the solid [background] if there is
  /// one. Only where ffmpeg can decode a video: the bundled ones cannot.
  Future<void> expectPhotos(
    File video, {
    required int photos,
    required int framesPerPhoto,
    List<int>? background,
  }) async {
    if (!Platform.isLinux) return;
    const width = 32, height = 18;
    Future<ProcessResult> decode(String frameRateOption) =>
        Process.run('ffmpeg', [
          '-v', 'error', '-i', video.path, frameRateOption, 'passthrough', //
          '-vf',
          'scale=$width:$height:flags=area:in_color_matrix=bt709:in_range=tv,'
              'format=rgb24',
          '-f', 'rawvideo', '-', //
        ], stdoutEncoding: null);
    var decoded = await decode('-fps_mode');
    // FFmpeg before 5.1 does not have that option yet.
    if (decoded.exitCode != 0) decoded = await decode('-vsync');
    final pixels = decoded.stdout as List<int>;
    const frameSize = width * height * 3;
    expect(pixels.length % frameSize, 0, reason: '${decoded.stderr}');

    // The middle of a half of the picture, away from the date stamp.
    List<int> at(int frame, int x) {
      final start = frame * frameSize + (height ~/ 2 * width + x) * 3;
      return pixels.sublist(start, start + 3);
    }

    final shown = <int>[];
    for (var f = 0; f < pixels.length ~/ frameSize; f++) {
      final [r, g, _] = at(f, 24);
      shown.add(((r + 255 - g) / 24).round() - 1);
      if (background == null) continue;
      final beside = at(f, 8);
      for (var c = 0; c < 3; c++) {
        expect(
          beside[c],
          closeTo(background[c], 8),
          reason: 'background of frame $f: $beside',
        );
      }
    }
    expect(shown, [
      for (var i = 0; i < photos; i++) ...List.filled(framesPerPhoto, i),
    ], reason: 'the photo that each frame shows');
  }

  void expectTiming(
    _Mp4Timing timing, {
    required int fps,
    required int outFps,
    required int framesPerPhoto,
    int photos = photoCount,
  }) {
    expect(
      timing.sampleCount,
      photos * framesPerPhoto,
      reason:
          '$photos photos at $fps photos/s should be '
          '${photos * framesPerPhoto} frames at $outFps fps',
    );
    expect(
      timing.sampleDeltas.toSet(),
      hasLength(1),
      reason:
          'every frame should last the same time (deltas: ${timing.sampleDeltas})',
    );
    final int delta = timing.sampleDeltas.first;
    expect(
      delta * outFps,
      timing.timescale,
      reason:
          'frame duration should be exactly 1/$outFps s '
          '(delta $delta, timescale ${timing.timescale})',
    );
    // FFmpeg 8.0.1 with libx264 declares the track one frame longer than its
    // samples at 3 photos/s: 80 samples of 1024 at a timescale of 12288, but an
    // mdhd duration of 82944. Ubuntu 26.04's system FFmpeg does this. The
    // samples are exact, and the declared length is exact with FFmpeg 6.1.1 on
    // Ubuntu 24.04 and with the FFmpeg 9.1 we bundle, so only a system's gets
    // one frame of slack.
    final int samplesLength = timing.sampleCount * delta;
    expect(
      timing.duration,
      usesSystemFfmpeg()
          ? anyOf(samplesLength, samplesLength + delta)
          : samplesLength,
      reason:
          'track duration should be the frames times their duration, '
          'so the video is exactly $photos/$fps s long',
    );
  }

  const cases = <({int fps, int outFps, int framesPerPhoto})>[
    // Below the 10 fps floor each photo is repeated a whole number of times.
    (fps: 1, outFps: 10, framesPerPhoto: 10),
    (fps: 3, outFps: 12, framesPerPhoto: 4),
    // From 10 up every photo is one frame.
    (fps: 14, outFps: 14, framesPerPhoto: 1),
    // Above 25 the concat demuxer's rounding used to repeat and drop photos.
    (fps: 60, outFps: 60, framesPerPhoto: 1),
  ];

  for (final c in cases) {
    testWidgets(
      '${c.fps} photos/s: ${c.framesPerPhoto} frame(s) per photo at ${c.outFps} fps',
      (tester) async {
        final id = await setUpProject(tester, fps: c.fps);
        final timing = await compileAndRead(id);
        expectTiming(
          timing,
          fps: c.fps,
          outFps: c.outFps,
          framesPerPhoto: c.framesPerPhoto,
        );
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }

  testWidgets(
    'date stamps keep one frame per photo at the default 14 photos/s',
    (tester) async {
      final id = await setUpProject(tester, fps: 14, dateStamp: true);
      final timing = await compileAndRead(id);
      expectTiming(timing, fps: 14, outFps: 14, framesPerPhoto: 1);
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  // Over a solid background the last photo had a single frame below 10
  // photos/s, and 3 photos at 1 photo/s (21 of 30 frames) had no video at all.
  const solidCases =
      <({int photos, int fps, int outFps, int framesPerPhoto, bool stamp})>[
        (photos: 3, fps: 1, outFps: 10, framesPerPhoto: 10, stamp: false),
        (photos: 1, fps: 1, outFps: 10, framesPerPhoto: 10, stamp: false),
        (photos: 7, fps: 2, outFps: 10, framesPerPhoto: 5, stamp: false),
        // Photos that do not last a whole number of milliseconds.
        (photos: 4, fps: 3, outFps: 12, framesPerPhoto: 4, stamp: false),
        (photos: 8, fps: 7, outFps: 14, framesPerPhoto: 2, stamp: true),
        // One frame per photo, never affected.
        (photos: 3, fps: 14, outFps: 14, framesPerPhoto: 1, stamp: false),
      ];

  for (final c in solidCases) {
    testWidgets('solid background, ${c.photos} photo(s) at ${c.fps} photos/s'
        '${c.stamp ? ' with date stamps' : ''}: '
        '${c.framesPerPhoto} frame(s) for every photo', (tester) async {
      final id = await setUpProject(
        tester,
        fps: c.fps,
        photos: c.photos,
        dateStamp: c.stamp,
        background: '#102030',
      );
      final (timing, video) = await compileVideo(id);
      expectTiming(
        timing,
        fps: c.fps,
        outFps: c.outFps,
        framesPerPhoto: c.framesPerPhoto,
        photos: c.photos,
      );
      await expectPhotos(
        video,
        photos: c.photos,
        framesPerPhoto: c.framesPerPhoto,
        background: [16, 32, 48],
      );
    }, timeout: const Timeout(Duration(minutes: 5)));
  }

  // FFmpeg before 6.0, which Linux systems can have, cut the first photo by a
  // frame below 10 photos/s when the photos were the command's only input: a
  // single photo had 1 frame, and the second of two photos had 2.
  const singleInputCases =
      <({int photos, int fps, int outFps, int framesPerPhoto, String look})>[
        (photos: 1, fps: 1, outFps: 10, framesPerPhoto: 10, look: 'plain'),
        (photos: 2, fps: 2, outFps: 10, framesPerPhoto: 5, look: 'plain'),
        (photos: 3, fps: 3, outFps: 12, framesPerPhoto: 4, look: 'plain'),
        (photos: 5, fps: 7, outFps: 14, framesPerPhoto: 2, look: 'plain'),
        (photos: 2, fps: 1, outFps: 10, framesPerPhoto: 10, look: 'date stamp'),
        (photos: 2, fps: 1, outFps: 10, framesPerPhoto: 10, look: 'blur'),
      ];

  for (final c in singleInputCases) {
    testWidgets('${c.look}, ${c.photos} photo(s) at ${c.fps} photos/s: '
        '${c.framesPerPhoto} frame(s) for every photo', (tester) async {
      final id = await setUpProject(
        tester,
        fps: c.fps,
        photos: c.photos,
        dateStamp: c.look == 'date stamp',
        background: c.look == 'blur' ? 'BLURRED' : null,
      );
      final (timing, video) = await compileVideo(id);
      expectTiming(
        timing,
        fps: c.fps,
        outFps: c.outFps,
        framesPerPhoto: c.framesPerPhoto,
        photos: c.photos,
      );
      await expectPhotos(
        video,
        photos: c.photos,
        framesPerPhoto: c.framesPerPhoto,
      );
    }, timeout: const Timeout(Duration(minutes: 5)));
  }
}

/// The parts of an MP4's first video track needed to check frame timing:
/// the media timescale, the track duration in that timescale, and one
/// duration entry per sample from the time-to-sample table (`stts`).
class _Mp4Timing {
  _Mp4Timing({
    required this.timescale,
    required this.duration,
    required this.sampleDeltas,
  });

  final int timescale;
  final int duration;
  final List<int> sampleDeltas;

  int get sampleCount => sampleDeltas.length;

  static const _containers = {'moov', 'trak', 'mdia', 'minf', 'stbl'};

  static _Mp4Timing parse(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    int? timescale;
    int? duration;
    List<int>? deltas;

    void walk(int start, int end) {
      int offset = start;
      while (offset + 8 <= end) {
        int size = data.getUint32(offset);
        int header = 8;
        if (size == 1) {
          size = data.getUint64(offset + 8);
          header = 16;
        } else if (size == 0) {
          size = end - offset;
        }
        if (size < header || offset + size > end) break;
        final type = String.fromCharCodes(bytes, offset + 4, offset + 8);
        final body = offset + header;
        if (_containers.contains(type)) {
          walk(body, offset + size);
        } else if (type == 'mdhd' && timescale == null) {
          final version = bytes[body];
          if (version == 1) {
            timescale = data.getUint32(body + 20);
            duration = data.getUint64(body + 24);
          } else {
            timescale = data.getUint32(body + 12);
            duration = data.getUint32(body + 16);
          }
        } else if (type == 'stts' && deltas == null) {
          final entryCount = data.getUint32(body + 4);
          final list = <int>[];
          for (int i = 0; i < entryCount; i++) {
            final count = data.getUint32(body + 8 + i * 8);
            final delta = data.getUint32(body + 12 + i * 8);
            list.addAll(List.filled(count, delta));
          }
          deltas = list;
        }
        offset += size;
      }
    }

    walk(0, bytes.length);
    if (timescale == null || duration == null || deltas == null) {
      throw StateError('no video track timing found in MP4');
    }
    return _Mp4Timing(
      timescale: timescale!,
      duration: duration!,
      sampleDeltas: deltas!,
    );
  }
}
