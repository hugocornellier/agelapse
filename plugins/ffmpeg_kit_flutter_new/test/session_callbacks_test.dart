import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit_config.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_session.dart';
import 'package:ffmpeg_kit_flutter_new/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new/log.dart';
import 'package:ffmpeg_kit_flutter_new/media_information_session.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:ffmpeg_kit_flutter_new/session_state.dart';
import 'package:ffmpeg_kit_flutter_new/src/ffmpeg_kit_factory.dart';
import 'package:ffmpeg_kit_flutter_new/statistics.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final native = FakeNative();

  setUpAll(() async {
    native.install();
    await FFmpegKitConfig.init();
  });

  tearDown(() {
    FFmpegKitConfig.enableLogCallback(null);
    FFmpegKitConfig.enableStatisticsCallback(null);
  });

  test('executeAsync creates a session from the command and runs it', () async {
    final session = await FFmpegKit.executeAsync(
      '-i "in put.mp4" -c copy out.mp4',
    );

    expect(session.getArguments(), [
      '-i',
      'in put.mp4',
      '-c',
      'copy',
      'out.mp4',
    ]);
    expect(native.executed, contains(session.getSessionId()));
    expect(await session.getState(), SessionState.running);
  });

  test(
    'each session gets only its own logs and statistics, also interleaved',
    () async {
      final logsA = <String>[], logsB = <String>[];
      final statsA = <int>[], statsB = <int>[];
      final a = await FFmpegKit.executeAsync(
        '-i a.mp4 a.mkv',
        null,
        (Log log) => logsA.add(log.getMessage()),
        (Statistics s) => statsA.add(s.getVideoFrameNumber()),
      );
      final b = await FFmpegKit.executeAsync(
        '-i b.mp4 b.mkv',
        null,
        (Log log) => logsB.add(log.getMessage()),
        (Statistics s) => statsB.add(s.getVideoFrameNumber()),
      );
      final ida = a.getSessionId()!, idb = b.getSessionId()!;

      native
        ..log(ida, 'a1')
        ..log(idb, 'b1')
        ..statistics(idb, frame: 10)
        ..log(ida, 'a2')
        ..statistics(ida, frame: 5)
        ..statistics(ida, frame: 6)
        ..log(idb, 'b2');
      await settle();

      expect(logsA, ['a1', 'a2']);
      expect(logsB, ['b1', 'b2']);
      expect(statsA, [5, 6]);
      expect(statsB, [10]);
    },
  );

  test('statistics carry the event\'s values', () async {
    Statistics? last;
    final session = await FFmpegKit.executeAsync(
      '-i a.mp4 a.mkv',
      null,
      null,
      (s) => last = s,
    );

    native.statistics(session.getSessionId()!, frame: 42, time: 1680);
    await settle();

    expect(last!.getSessionId(), session.getSessionId());
    expect(last!.getVideoFrameNumber(), 42);
    expect(last!.getTime(), 1680);
    expect(last!.getSize(), 42000);
    expect(last!.getVideoFps(), 25.0);
    expect(last!.getSpeed(), 1.0);
  });

  test(
    'the complete callback gets the session, its state and return code',
    () async {
      FFmpegSession? completed;
      final session = await FFmpegKit.executeAsync(
        '-i a.mp4 a.mkv',
        (s) => completed = s,
      );

      native.complete(session.getSessionId()!, 0);
      await settle();

      expect(completed, isNotNull);
      expect(completed!.getSessionId(), session.getSessionId());
      expect(completed!.getCommand(), '-i a.mp4 a.mkv');
      expect(await completed!.getState(), SessionState.completed);
      expect(ReturnCode.isSuccess(await completed!.getReturnCode()), isTrue);
    },
  );

  test(
    'a session dropped from the history gets its complete callback, once',
    () async {
      final completed = <FFmpegSession>[];
      final session = await FFmpegKit.executeAsync(
        '-i a.mp4 a.mkv',
        completed.add,
      );
      final id = session.getSessionId()!;

      native
        ..evict(id)
        ..complete(id, 0)
        ..complete(id, 0);
      await settle();

      expect(completed, hasLength(1));
      expect(completed.single, same(session));
    },
  );

  test(
    'a session\'s callbacks are released once its last events have arrived',
    () async {
      final logs = <String>[];
      final session = await FFmpegKit.executeAsync(
        '-i a.mp4 a.mkv',
        (_) {},
        (Log log) => logs.add(log.getMessage()),
        (_) {},
      );
      final id = session.getSessionId()!;

      native.inTransmit[id] = 1;
      native
        ..complete(id, 0)
        ..log(id, 'after the completion');
      await settle();

      expect(logs, ['after the completion']);
      expect(ffmpegSessionCompleteCallbackMap, isNot(contains(id)));
      expect(logCallbackMap, contains(id));

      native.inTransmit[id] = 0;
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(logCallbackMap, isNot(contains(id)));
      expect(statisticsCallbackMap, isNot(contains(id)));
    },
  );

  test(
    'the complete callback gets the session it started, with its start time',
    () async {
      FFmpegSession? completed;
      final session = await FFmpegKit.executeAsync(
        '-i a.mp4 a.mkv',
        (s) => completed = s,
      );
      expect(session.getStartTime(), isNull);

      native.complete(session.getSessionId()!, 0);
      await settle();

      expect(completed, same(session));
      expect(session.getStartTime(), DateTime(2026, 12, 1, 0, 0, 1));
    },
  );

  test(
    'a media information session\'s complete callback has its information',
    () async {
      MediaInformationSession? completed;
      final session = await FFprobeKit.getMediaInformationAsync(
        'in.mp4',
        (s) => completed = s,
      );

      native.complete(
        session.getSessionId()!,
        0,
        mediaInformation: {
          'format': {'filename': 'in.mp4'},
        },
        wholeSession: true,
      );
      await settle();

      expect(completed, same(session));
      expect(session.getMediaInformation()?.getFilename(), 'in.mp4');
    },
  );

  test('a cancelled session completes with the cancel return code', () async {
    FFmpegSession? completed;
    final session = await FFmpegKit.executeAsync(
      '-i a.mp4 a.mkv',
      (s) => completed = s,
    );

    native.complete(session.getSessionId()!, ReturnCode.cancel);
    await settle();

    final code = await completed!.getReturnCode();
    expect(ReturnCode.isCancel(code), isTrue);
    expect(ReturnCode.isSuccess(code), isFalse);
  });

  test('the global log and statistics callbacks see every session', () async {
    final logs = <int>[], stats = <int>[];
    FFmpegKitConfig.enableLogCallback((log) => logs.add(log.getSessionId()));
    FFmpegKitConfig.enableStatisticsCallback(
      (s) => stats.add(s.getSessionId()),
    );
    final a = await FFmpegKit.executeAsync('-i a.mp4 a.mkv');
    final b = await FFmpegKit.executeAsync('-i b.mp4 b.mkv');
    final ida = a.getSessionId()!, idb = b.getSessionId()!;

    native
      ..log(ida, 'a')
      ..log(idb, 'b')
      ..statistics(idb, frame: 1);
    await settle();

    expect(logs, [ida, idb]);
    expect(stats, [idb]);
  });

  test(
    'a session callback that throws an Exception doesn\'t stop the next events',
    () async {
      final logs = <String>[];
      final session = await FFmpegKit.executeAsync('-i a.mp4 a.mkv', null, (
        Log log,
      ) {
        logs.add(log.getMessage());
        if (log.getMessage() == 'first') throw Exception('thrown by the test');
      });

      native
        ..log(session.getSessionId()!, 'first')
        ..log(session.getSessionId()!, 'second');
      await settle();

      expect(logs, ['first', 'second']);
    },
  );

  test('events for an unknown session are ignored', () async {
    final logs = <String>[];
    FFmpegKitConfig.enableLogCallback((log) => logs.add(log.getMessage()));

    native.log(9999, 'nobody\'s');
    await settle();

    expect(logs, ['nobody\'s']); // the global callback still sees it
  });

  test(
    'a session is released on the native side once its object is collected',
    () async {
      final id = await _createSessionAndDropIt();
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!native.released.contains(id) &&
          DateTime.now().isBefore(deadline)) {
        _churn();
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(native.released, contains(id));
    },
  );
}

Future<int> _createSessionAndDropIt() async =>
    (await FFmpegSession.create(['-version'])).getSessionId()!;

// Allocates enough short-lived memory for the VM to collect young objects.
int _churn() {
  final garbage = <List<int>>[];
  for (var i = 0; i < 64; i++) {
    garbage.add(List<int>.filled(1 << 14, i));
  }
  return garbage.length;
}
