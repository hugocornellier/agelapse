import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/database_import_ffi.dart';
import 'package:agelapse/services/log_service.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

import 'test_utils.dart';

/// Compiles a video with Date Stamp on for a large library, one photo per
/// day, through the app's real desktop encode path.
///
/// Regression test for issue #76: the date stamp is one drawtext filter per
/// date (about 280 to 320 characters each), and the whole filter graph used
/// to be passed to FFmpeg inline as one command-line argument. Past about
/// 100 dates that is longer than the Windows command line (32,767
/// characters), and past about 450 dates longer than Linux's limit for a
/// single argument (MAX_ARG_STRLEN, 131,072 bytes), so the compile failed.
/// With [dateCount] dates the graph is about 170,000 to 195,000 characters
/// depending on the temp folder path: about 5.5 times the Windows limit and
/// about 1.3 times the Linux one. (macOS allows about 1 MB of arguments in
/// total, so the old inline code still compiled this many dates there.)
///
/// The second test is the scale check: [largeDateCount] dates must compile
/// within [largeDateBudget]. The chain of one drawtext per date grew slower
/// than linearly and used more memory with every date (3,000 dates took 67
/// to 202 seconds, and macOS crashed from about 3,700), so the stamp is now
/// one drawtext driven by sendcmd whenever the ffmpeg in use has that
/// filter. The test checks that this path is the one taken.
///
/// The frames are tiny so the compile takes seconds. The checks read the MP4
/// sample table directly, because the bundled FFmpeg builds cannot decode
/// H.264.
///
/// Run with: `flutter test integration_test/date_stamp_large_library_test.dart -d <desktop>`
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  /// Distinct dates in the project, one photo each.
  const int dateCount = 600;

  /// Dates in the scale test, and the time its compile may take.
  const int largeDateCount = 5000;
  const Duration largeDateBudget = Duration(seconds: 120);
  const String orientation = 'landscape';
  int? projectId;

  setUpAll(() async {
    initDatabase();
    await DB.instance.createTablesIfNotExist();
    // main() skips this in test mode; a failure message quotes the log.
    await LogService.instance.initialize();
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

  /// Filter graph files the desktop encoder writes to the system temp folder.
  Set<String> filterGraphFiles() {
    try {
      return Directory.systemTemp
          .listSync()
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .where(
            (name) =>
                name.startsWith('agelapse_filtergraph_') &&
                name.endsWith('.txt'),
          )
          .toSet();
    } catch (_) {
      return <String>{};
    }
  }

  /// The last lines the compile logged, to show why it failed. A failed
  /// process start repeats the whole command, so long lines are cut.
  Future<String> videoLogTail() async {
    try {
      await LogService.instance.flush();
      final lines = (await LogService.instance.getLogContent())
          .split('\n')
          .where((l) => l.contains('[VIDEO]'))
          .toList();
      return lines
          .skip(lines.length > 12 ? lines.length - 12 : 0)
          .map((l) => l.length > 300 ? '${l.substring(0, 300)}...' : l)
          .join('\n');
    } catch (e) {
      return 'could not read the log: $e';
    }
  }

  /// The video log lines after the line holding [marker].
  Future<List<String>> videoLogAfter(String marker) async {
    await LogService.instance.flush();
    final lines = (await LogService.instance.getLogContent()).split('\n');
    final at = lines.lastIndexWhere((l) => l.contains(marker));
    return lines.skip(at + 1).where((l) => l.contains('[VIDEO]')).toList();
  }

  /// Compiles [count] dated photos with Date Stamp on and checks the video.
  /// Returns how long the compile took and the video log lines it wrote.
  Future<(Duration, List<String>)> compileDated(
    WidgetTester tester,
    int count,
  ) async {
    await launchApp(tester);
    final id = await DB.instance.addProject(
      'Date stamp $count dates',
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
    await DB.instance.setSettingByTitle('framerate', '14', pid);
    await DB.instance.setSettingByTitle('framerate_is_default', 'false', pid);
    await DB.instance.setSettingByTitle(
      'export_date_stamp_enabled',
      'true',
      pid,
    );

    final dir = Directory(
      p.join(await DirUtils.getStabilizedDirPath(id), orientation),
    );
    await dir.create(recursive: true);
    // One small frame, written once per photo. At 14 photos/s every photo
    // is one frame, so each date is one drawtext filter.
    final image = img.Image(width: 320, height: 180);
    img.fill(image, color: img.ColorRgb8(40, 90, 160));
    final Uint8List bytes = img.encodePng(image);
    // Noon UTC on 1 Jan 2020, then one photo a day: a distinct local date
    // for every photo in any time zone.
    const int firstTs = 1577880000000;
    const int dayMs = 86400000;
    for (int i = 0; i < count; i++) {
      final ts = (firstTs + i * dayMs).toString();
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

    final graphFilesBefore = filterGraphFiles();
    final marker =
        'date stamp test compile ${DateTime.now().microsecondsSinceEpoch}';
    LogService.instance.log('[TEST] $marker');
    final stopwatch = Stopwatch()..start();
    final published = await VideoUtils.createTimelapseFromProjectId(id, null);
    stopwatch.stop();
    final elapsed = stopwatch.elapsed;
    final log = await videoLogAfter(marker);
    expect(
      published,
      isTrue,
      reason:
          'compile with $count date stamps should publish a video. '
          'Last video log lines:\n${published ? '' : await videoLogTail()}',
    );

    final videoFile = File(
      await DirUtils.getVideoOutputPath(
        id,
        orientation,
        codec: VideoCodec.h264,
      ),
    );
    expect(
      await videoFile.exists(),
      isTrue,
      reason: 'the compiled video should exist',
    );
    expect(
      _mp4SampleCount(await videoFile.readAsBytes()),
      count,
      reason: '$count photos at 14 photos/s should be $count frames',
    );

    final leftover = filterGraphFiles().difference(graphFilesBefore);
    expect(
      leftover,
      isEmpty,
      reason: 'the compile should delete its filter graph and commands files',
    );
    return (elapsed, log);
  }

  testWidgets('compiles $dateCount dated photos with Date Stamp on', (
    tester,
  ) async {
    await compileDated(tester, dateCount);
  }, timeout: const Timeout(Duration(minutes: 5)));

  testWidgets(
    'compiles $largeDateCount dated photos with Date Stamp on in time',
    (tester) async {
      final (elapsed, log) = await compileDated(tester, largeDateCount);
      final route = log.where((l) => l.contains('Date stamp using')).toList();
      // ignore: avoid_print
      print(
        '[date stamp scale] $largeDateCount dates compiled in '
        '${elapsed.inMilliseconds} ms; ${route.join(' | ')}',
      );
      expect(
        route.any((l) => l.contains('one drawtext driven by sendcmd')),
        isTrue,
        reason:
            'the bundled ffmpeg has sendcmd, so the stamp should be one '
            'drawtext driven by it. Route logged: $route',
      );
      expect(
        elapsed,
        lessThan(largeDateBudget),
        reason:
            '$largeDateCount dates should compile in under $largeDateBudget',
      );
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}

/// The number of samples (frames) in the first video track of an MP4, from
/// its time-to-sample table (`stts`).
int _mp4SampleCount(Uint8List bytes) {
  const containers = {'moov', 'trak', 'mdia', 'minf', 'stbl'};
  final data = ByteData.sublistView(bytes);
  int? count;

  void walk(int start, int end) {
    int offset = start;
    while (count == null && offset + 8 <= end) {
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
      if (containers.contains(type)) {
        walk(body, offset + size);
      } else if (type == 'stts') {
        final entryCount = data.getUint32(body + 4);
        int total = 0;
        for (int i = 0; i < entryCount; i++) {
          total += data.getUint32(body + 8 + i * 8);
        }
        count = total;
      }
      offset += size;
    }
  }

  walk(0, bytes.length);
  if (count == null) throw StateError('no stts table found in MP4');
  return count!;
}
