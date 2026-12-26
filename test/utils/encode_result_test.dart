import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:agelapse/services/crash_loop_guard.dart';
import 'package:agelapse/services/video_compile_coordinator.dart';
import 'package:agelapse/services/video_frame_check.dart';
import 'package:agelapse/utils/video_utils.dart';
import 'package:path/path.dart' as p;

/// Unit tests for what decides whether a finished encode may replace the
/// project's video, and whether it is worth encoding again.
void main() {
  late Directory dir;
  late File output;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('encode_result_test');
    output = File('${dir.path}/out.mp4');
    await output.writeAsBytes(List.filled(1024, 1));
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  EncodeResult result({
    int exitCode = 0,
    bool cancelled = false,
    int expected = 690,
    int last = 690,
    int? written,
    String? suspectLine,
  }) => EncodeResult(
    exitCode: exitCode,
    cancelled: cancelled,
    expectedFrames: expected,
    lastFrame: last,
    framesWritten: () async => written,
    suspectLine: suspectLine,
  );

  /// What [EncodeMonitor] makes of an FFmpeg log.
  EncodeResult read(
    String log, {
    required int photos,
    int fps = 1,
    int exitCode = 0,
  }) {
    final monitor = EncodeMonitor(inputFrames: photos, inputFps: fps);
    // As the desktop encode reads it: FFmpeg ends progress lines with \r.
    const LineSplitter().convert(log).forEach(monitor.onLine);
    return monitor.result(
      exitCode: exitCode,
      cancelled: false,
      framesWritten: () =>
          monitor.waitForClosingReport(quiet: const Duration(milliseconds: 1)),
    );
  }

  group('problemWith', () {
    test('a clean encode can be published', () async {
      expect(await result().problemWith(output), isNull);
    });

    test('a non-zero exit code is rejected', () async {
      expect(await result(exitCode: 1).problemWith(output), contains('exited'));
    });

    test('a suspicious FFmpeg message is rejected despite exit 0', () async {
      for (final line in [
        '[h264_videotoolbox] VT session restarted because of a '
            'kVTInvalidSessionErr error.',
        '[mp4] Non-monotonous DTS in output stream 0:0',
        '[mp4] Non-monotonic DTS; previous: 5, current: 4',
        "[in#0/concat] Impossible to open 'small/p/5.png'",
        "[Parsed_sendcmd_3] Failed to process command '0.1 text'",
      ]) {
        final encode = read(line, photos: 3);
        expect(await encode.problemWith(output), contains(line));
      }
    });

    test('a missing or empty output is rejected', () async {
      expect(
        await result().problemWith(File('${dir.path}/missing.mp4')),
        'no output file',
      );
      await output.writeAsBytes([]);
      expect(await result().problemWith(output), 'no output file');
    });

    test('a count under 90 percent is rejected', () async {
      expect(await result(last: 621).problemWith(output), isNull);
      expect(
        await result(last: 620).problemWith(output),
        'encoded 620 of 690 frames',
      );
      // No progress reported at all, or a video too short to report any.
      expect(await result(last: 0).problemWith(output), isNull);
      expect(await result(expected: 29, last: 1).problemWith(output), isNull);
      expect(
        await result(expected: 30, last: 1).problemWith(output),
        isNotNull,
      );
    });

    test('the frames written never decide', () async {
      for (final written in [null, 0, 1, 400, 689, 690, 691]) {
        expect(await result(written: written).problemWith(output), isNull);
      }
    });

    // Every message an FFmpeg may have for a photo it cannot read, and one
    // that none has.
    test('nor do messages about photos or frames', () async {
      for (final line in [
        '[vist#0:0/png] [dec:png] Error submitting packet to decoder: Invalid '
            'data found when processing input',
        '[vist#0:0/png] [dec:png] Decoding error: Invalid data found',
        'Error while decoding stream #0:0: Invalid data found',
        '[dec:png] Error submitting EOF to decoder: Invalid data found',
        '[h264_videotoolbox] Error encoding frame: -12912',
        'A photo was eaten by a grue',
      ]) {
        for (final photos in [1, 2, 3, 16, 17, 60, 600]) {
          final frames = photos * 10;
          for (var unreadable = 1; unreadable <= photos; unreadable++) {
            final written = frames - unreadable * 10;
            if (frames >= 30 && written < frames * 0.9) break;
            final encode = read(
              '$line\n'
              'frame=$written fps=0.0 q=-0.0 Lsize=      14KiB\n',
              photos: photos,
            );
            expect(await encode.framesWritten(), written);
            expect(await encode.problemWith(output), isNull, reason: line);
          }
        }
      }
    });
  });

  group('the monitor', () {
    test('expects as many frames as the video repeats each photo', () {
      expect(EncodeMonitor(inputFrames: 69, inputFps: 1).expectedFrames, 690);
      expect(EncodeMonitor(inputFrames: 69, inputFps: 14).expectedFrames, 69);
    });

    test('names the version of the system FFmpeg', () {
      final monitor = EncodeMonitor(
        inputFrames: 1,
        inputFps: 14,
        systemFfmpeg: true,
        ffmpegVersion: '7.1.1',
      )..onLine("Unknown encoder 'libx264'");
      expect(
        monitor.result(exitCode: 1, cancelled: false).failureMessage,
        contains('FFmpeg 7.1.1'),
      );
    });
  });

  group('the closing report', () {
    const progress =
        'frame=   12 fps=0.0 q=-0.0 size=       0KiB time=00:00:01.00 '
        'bitrate=   0.3kbits/s dup=10 drop=0 speed=1.99x elapsed=0:00:00.50';
    const closing =
        'frame=   30 fps=0.0 q=-0.0 Lsize=      16KiB time=00:00:02.90 '
        'bitrate=  44.2kbits/s dup=27 drop=0 speed=5.93x elapsed=0:00:00.48';

    EncodeMonitor monitor() => EncodeMonitor(inputFrames: 3, inputFps: 1);

    test('a progress line is not one', () async {
      expect(await read(progress, photos: 3).framesWritten(), isNull);
      final both = read('$progress\r$closing\n', photos: 3);
      expect(await both.framesWritten(), 30);
    });

    test('is waited for when it comes after the exit code', () async {
      final late = monitor()..onLine(progress);
      final wait = late.waitForClosingReport();
      late.onLine(closing);
      expect(await wait, 30);
    });

    test('is not waited for forever', () async {
      final never = monitor()..onLine(progress);
      const quiet = Duration(milliseconds: 50);
      expect(await never.waitForClosingReport(quiet: quiet), isNull);
    });
  });

  group('encodeAndPublish', () {
    const hardware = 'h264_videotoolbox -allow_sw 0';
    const software = 'h264_videotoolbox -require_sw 1';
    const either = 'h264_videotoolbox -allow_sw 1';
    const damaged = 'decoded too few';
    late CompileJob job;
    late File published;
    late List<String> tried;
    late List<int?> checked;
    late List<String> steps;
    late Set<String> handedLogs;
    late int retries;
    late List<String> replaced;
    late int newVideoAsked;
    late bool newVideoNeeded;
    late _MemoryStore notes;
    late List<Object> unexpected;

    /// A new launch of the app, which finds [found].
    void reset([_MemoryStore? found]) {
      notes = found ?? _MemoryStore();
      unexpected = [];
      CrashLoopGuard.instance = CrashLoopGuard.forTesting(
        store: notes,
        markPhotoFailed: (_, _) async {},
        appVersion: () async => '2.9.0',
        active: true,
        guardCompiles: true,
      );
      job = CompileJob(5, 1, 'test');
      tried = [];
      checked = [];
      steps = [];
      handedLogs = {};
      retries = 0;
      replaced = [];
      newVideoAsked = 0;
      newVideoNeeded = false;
    }

    setUp(() {
      published = File(p.join(dir.path, 'agelapse.mp4'));
      final guard = CrashLoopGuard.instance;
      addTearDown(() => CrashLoopGuard.instance = guard);
      reset();
      final original = VideoUtils.askForNewVideo;
      VideoUtils.askForNewVideo = (projectId) async {
        expect(projectId, 1);
        newVideoAsked++;
      };
      addTearDown(() => VideoUtils.askForNewVideo = original);
      final originalNeeded = VideoUtils.newVideoNeeded;
      VideoUtils.newVideoNeeded = (projectId) async {
        expect(projectId, 1);
        return newVideoNeeded;
      };
      addTearDown(() => VideoUtils.newVideoNeeded = originalNeeded);
      final events = VideoCompileCoordinator.instance.replacements.listen((
        projectId,
      ) {
        expect(projectId, 1);
        replaced.add(published.readAsStringSync());
      });
      addTearDown(events.cancel);
    });

    /// One try: FFmpeg gets [handed] frames to encode (null: it did not say)
    /// and writes [written], of which [pictures] can be decoded.
    ({EncodeResult result, int? handed, FrameCheck check}) attempt({
      int? handed = 30,
      int? written = 30,
      int? pictures = 30,
      String? problem,
      int exitCode = 0,
      int expected = 30,
      int? last,
      String? suspectLine,
      bool cancelled = false,
    }) => (
      result: result(
        exitCode: exitCode,
        cancelled: cancelled,
        expected: expected,
        last: last ?? written ?? expected,
        written: written,
        suspectLine: suspectLine,
      ),
      handed: handed,
      check: FrameCheck(pictures: pictures, problem: problem),
    );

    final good = attempt();
    final lostOne = attempt(written: 29, pictures: 29);
    final lostTwo = attempt(written: 28, pictures: 28);
    final undecodable = attempt(pictures: 0, problem: damaged);
    final halfDecodable = attempt(pictures: 15, problem: damaged);
    final noEncoder = attempt(exitCode: 187, handed: 1, written: 0);
    final diskFull = attempt(exitCode: 228);
    // Reports a whole video but leaves none.
    final noFile = attempt();

    /// For what runs after the publish, where whatever is thrown is caught.
    void expectThere(Object? actual, Object? matcher, {String? reason}) {
      try {
        expect(actual, matcher, reason: reason);
      } catch (e) {
        unexpected.add(e);
      }
    }

    int waitedForTries(List<String> steps) => steps
        .takeWhile((s) => s != 'publish')
        .where((s) => s.startsWith('encode'))
        .length;

    /// Encodes with [attempts] in turn; null throws. Every try writes its own
    /// number to the file. Returns the number of the video in place at the
    /// end, or why there is none.
    Future<Object?> run(
      List<({EncodeResult result, int? handed, FrameCheck check})?> attempts, {
      List<String> encoders = const [hardware, software, either],
      void Function()? duringEncode,
      Future<void> Function()? duringCheck,
      Future<CompileOutcome> Function()? publish,
      Future<bool> Function()? replace,
      _MemoryStore? found,
    }) async {
      reset(found);
      if (await output.exists()) await output.delete();
      if (await published.exists()) await published.delete();
      final (:outcome, :problem) = await CrashLoopGuard.instance.runCompile(
        1,
        () => VideoUtils.encodeAndPublish(
          job: job,
          encoders: encoders,
          output: output,
          published: published,
          encode: (encoder, handedLog) async {
            tried.add(encoder);
            steps.add('encode ${tried.length}');
            expectThere(
              output.existsSync(),
              isFalse,
              reason: "another try's file",
            );
            expectThere(job.isPublished, steps.contains('publish'));
            if (encoder == encoders.last && !await published.exists()) {
              expectThere(
                handedLog,
                isNull,
                reason: 'a command that can refuse must be as plain as before',
              );
            } else {
              expectThere(handedLog, isNotNull);
            }
            duringEncode?.call();
            final attempt = attempts[tried.length - 1];
            if (!identical(attempt, noFile)) {
              await output.writeAsString('${tried.length}');
            }
            if (attempt == null) throw StateError('no session');
            if (handedLog != null) {
              expectThere(
                handedLogs.add(handedLog),
                isTrue,
                reason: 'name reused',
              );
              if (attempt.handed case final handed?) {
                await File(handedLog).writeAsString('0 0 1/30\n' * handed);
              }
            }
            return attempt.result;
          },
          publish: () async {
            steps.add('publish');
            if (publish != null) return publish();
            await output.rename(published.path);
            return CompileOutcome.published;
          },
          replace: () async {
            steps.add('replace');
            if (replace != null) return replace();
            await output.rename(published.path);
            return true;
          },
          checkFrames: (file, frames, _, _) async {
            steps.add('check');
            expectThere(job.isPublished, isTrue, reason: 'the user would wait');
            expectThere(notes.contents, isNot(contains('compilesUnfinished')));
            checked.add(frames);
            expectThere(
              file.path,
              checked.length == 1 && tried.length == 1
                  ? published.path
                  : anyOf(output.path, published.path),
            );
            await duringCheck?.call();
            return attempts[tried.length - 1]!.check;
          },
          onRetry: () => retries++,
        ),
      );
      expect(unexpected, isEmpty);
      // Tries after the publish are nobody's progress.
      expect(retries, waitedForTries(steps) - 1);
      expect(job.isPublished, outcome == CompileOutcome.published);
      await Future<void>.delayed(Duration.zero);
      expect(steps.where((s) => s == 'publish').length, lessThan(2));
      expect(problem != null, outcome == CompileOutcome.failed);
      if (outcome != CompileOutcome.published) return problem ?? outcome;
      expect(
        dir.listSync().map((e) => e.path).where((p) => p != published.path),
        isEmpty,
        reason: 'nothing may be left behind',
      );
      final inPlace = await published.readAsString();
      expect(replaced.lastOrNull ?? '${waitedForTries(steps)}', inPlace);
      return int.parse(inPlace);
    }

    test('a good video is published, then checked once', () async {
      expect(await run([good]), 1);
      expect(steps, ['encode 1', 'publish', 'check']);
      expect(checked, [30]);
    });

    test('a damaged video is published, then encoded again', () async {
      for (final bad in [
        undecodable,
        halfDecodable,
        attempt(handed: null, pictures: 29, problem: damaged),
        attempt(written: null, pictures: 0, problem: damaged),
      ]) {
        expect(await run([bad, good]), 2);
        expect(steps, [
          'encode 1', 'publish', 'check', //
          'encode 2', 'check', 'replace',
        ]);
        expect(tried, [hardware, software]);
      }
    });

    test('frames the encoder lost are proved by the counts', () async {
      for (final bad in [
        lostOne,
        // Decodable as far as it goes, or not decodable on this device.
        attempt(written: 29, pictures: 29),
        attempt(written: 29, pictures: null),
        attempt(written: 0, pictures: null, expected: 29),
      ]) {
        expect(await run([bad, good]), 2);
        expect(steps.last, 'replace');
      }
    });

    test('photos FFmpeg cannot read are not the encoder', () async {
      for (final (photos, unreadable) in [
        (1, 1),
        (2, 1),
        (2, 2),
        (16, 1),
        (17, 1),
        (60, 6),
        (600, 60),
      ]) {
        final frames = (photos - unreadable) * 10;
        final short = attempt(
          expected: photos * 10,
          handed: frames,
          written: frames,
          pictures: frames,
        );
        expect(await run([short]), 1);
        expect(tried, [hardware]);
      }
    });

    test('too few readable photos are refused without a retry', () async {
      final short = attempt(
        expected: 100,
        handed: 50,
        written: 50,
        pictures: 50,
      );
      expect(await run([short]), 'encoded 50 of 100 frames');
      expect(tried, [hardware]);
      expect(checked, isEmpty);
    });

    test('too few frames from the encoder are encoded again', () async {
      final short = attempt(written: 10, pictures: 10);
      expect(await run([short, good]), 2);
      expect(steps, ['encode 1', 'encode 2', 'publish', 'check']);
    });

    test('a check that cannot be made changes nothing', () async {
      for (final unknown in [
        attempt(handed: null, written: null, pictures: null),
        attempt(handed: null, pictures: null),
        // Short, but FFmpeg did not say how many frames it had.
        attempt(handed: null, written: 29, pictures: 29),
        // No encoder returns more than it got, so these counts are wrong.
        attempt(handed: 0),
        attempt(handed: 29),
      ]) {
        expect(await run([unknown]), 1);
        expect(tried, [hardware]);
      }
    });

    test('a damaged video stays when no other try works', () async {
      for (final failure in [
        noEncoder,
        attempt(suspectLine: 'VT session restarted'),
        attempt(written: 10),
      ]) {
        expect(await run([lostOne, failure, failure]), 1);
        expect(tried, [hardware, software, either]);
        expect(await run([lostOne, failure, good]), 3);
      }
      for (final failure in [
        diskFull,
        attempt(suspectLine: "Impossible to open '1.png'"),
        null,
      ]) {
        expect(await run([lostOne, failure]), 1);
        expect(tried, [hardware, software]);
      }
    });

    test('a video that shows more replaces the one in place', () async {
      expect(await run([undecodable, lostOne, good]), 3);
      expect(replaced, ['2', '3']);
      expect(await run([undecodable, lostOne, lostTwo]), 2);
      expect(await run([undecodable, halfDecodable, lostTwo]), 3);
      expect(await run([lostTwo, lostOne, halfDecodable]), 2);
      expect(await run([lostTwo, lostOne, good]), 3);
      expect(tried, [hardware, software, either]);
      expect(newVideoAsked, 0);
    });

    test('one that shows as much or less does not', () async {
      expect(await run([lostOne, lostTwo, undecodable]), 1);
      expect(steps, isNot(contains('replace')));
      expect(await run([lostOne, lostOne, lostOne]), 1);
      expect(steps, isNot(contains('replace')));
    });

    test('the same damage twice does not end it', () async {
      for (final bad in [undecodable, halfDecodable, lostOne]) {
        expect(await run([bad, bad, good]), 3);
        expect(replaced, ['3']);
      }
      expect(await run([undecodable, undecodable, lostOne]), 3);
    });

    test('a second video that cannot be decoded here', () async {
      final unknown = attempt(pictures: null);
      // Anything is better than a video known to show nothing.
      expect(await run([undecodable, unknown]), 2);
      // What is known to play is not given up for what may not.
      expect(await run([lostOne, unknown, unknown]), 1);
      expect(await run([halfDecodable, unknown, good]), 3);
      // Neither can be decoded: the frames written are all there is.
      final lostUnknown = attempt(written: 29, pictures: null);
      expect(await run([lostUnknown, unknown]), 2);
      expect(await run([lostUnknown, lostUnknown, good]), 3);
    });

    test('photos that have gone since do not shorten the video', () async {
      final photosGone = attempt(handed: 27, written: 27, pictures: 27);
      expect(await run([lostOne, photosGone, photosGone]), 1);
      final oneGone = attempt(handed: 29, written: 29, pictures: 29);
      expect(await run([lostOne, oneGone, oneGone]), 1);
      expect(await run([undecodable, photosGone]), 2);
    });

    test('nothing is refused before the last encoder had its try', () async {
      expect(await run([noEncoder, good]), 2);
      expect(await run([noEncoder, noEncoder, good]), 3);
      expect(tried, [hardware, software, either]);
      expect(
        await run([noEncoder, noEncoder, noEncoder]),
        'FFmpeg exited with 187',
      );
      expect(tried, [hardware, software, either]);
    });

    test('a full disk skips to the last encoder', () async {
      expect(await run([diskFull, good]), 2);
      expect(tried, [hardware, either]);
    });

    test('a missing photo or a rejected date stamp ends it', () async {
      for (final line in [
        "Impossible to open '1.png'",
        'Failed to process command',
      ]) {
        expect(
          await run([attempt(suspectLine: line)]),
          'FFmpeg reported: $line',
        );
        expect(tried, [hardware]);
      }
    });

    test('other encoders are neither decoded nor tried again', () async {
      for (final written in [27, 29, 30]) {
        final short = attempt(written: written);
        expect(await run([short], encoders: ['libx264']), 1);
        expect(steps, ['encode 1', 'publish']);
      }
      expect(
        await run([attempt(written: 26)], encoders: ['libx264']),
        'encoded 26 of 30 frames',
      );
      expect(await run([lostOne], encoders: ['libx264', 'libx265']), 1);
      expect(steps, ['encode 1', 'publish']);
    });

    test('the last encoder is not checked: nothing is left to try', () async {
      expect(await run([lostOne], encoders: [either]), 1);
      expect(steps, ['encode 1', 'publish']);
      expect(await run([noEncoder, noEncoder, lostOne]), 3);
      expect(steps, ['encode 1', 'encode 2', 'encode 3', 'publish']);
    });

    test('a video without frames is not decoded', () async {
      final empty = attempt(written: 0, pictures: null, expected: 29);
      expect(await run([empty, good]), 2);
      expect(steps, ['encode 1', 'publish', 'encode 2', 'check', 'replace']);
    });

    test('a video that could not be published is not checked', () async {
      for (final outcome in [CompileOutcome.failed, CompileOutcome.cancelled]) {
        reset();
        var touched = false;
        final answer = await VideoUtils.encodeAndPublish(
          job: job,
          encoders: [hardware, software],
          output: output,
          published: published,
          encode: (_, _) async {
            await output.writeAsString('1');
            return good.result;
          },
          publish: () async => outcome,
          replace: () async => touched = true,
          checkFrames: (_, _, _, _) async {
            touched = true;
            return good.check;
          },
        );
        expect(touched, isFalse);
        expect(answer, (outcome: outcome, problem: null));
        expect(job.isPublished, isFalse);
      }
    });

    /// What the user is told after tries that end with [results].
    Future<CompileOutcome> compile(List<EncodeResult> results) async {
      reset();
      var tries = 0;
      final answer = await VideoUtils.encodeAndPublish(
        job: job,
        encoders: [hardware, software],
        output: output,
        published: published,
        encode: (_, _) async {
          await output.writeAsString('1');
          return results[tries++];
        },
        publish: () async => CompileOutcome.published,
        replace: () async => true,
        checkFrames: (_, _, _, _) async => good.check,
      );
      return answer.outcome;
    }

    test('a refused video tells the user what the last try said', () async {
      EncodeResult failed(String message) =>
          EncodeResult(exitCode: 1, cancelled: false, failureMessage: message);

      expect(
        await compile([failed('first'), failed('second')]),
        CompileOutcome.failed,
      );
      expect(job.failureMessage, 'second');
      expect(
        await compile([failed('first'), good.result]),
        CompileOutcome.published,
      );
      expect(job.failureMessage, isNull);
    });

    for (final (exitCode, where) in [(228, 'macOS, Linux'), (-28, 'Windows')]) {
      test('a disk too full for the video is told apart ($where)', () async {
        final full = attempt(exitCode: exitCode);
        final (told, broken) = (full.result, noEncoder.result);
        expect(await compile([told, told]), CompileOutcome.diskFull);
        expect(await compile([broken, told]), CompileOutcome.diskFull);
        expect(await compile([told, broken]), CompileOutcome.failed);
        expect(await run([full, good]), 2);
        // Only the last encoder is tried, and a published video stays.
        expect(tried, [hardware, either]);
        expect(await run([lostOne, full]), 1);
        expect(tried, [hardware, software]);
      });
    }

    test('no other failure is taken for a full disk', () async {
      for (final exitCode in [1, 28, 69, 187, 254, 255, -1, -2]) {
        final broken = attempt(exitCode: exitCode).result;
        expect(
          await compile([broken, broken]),
          CompileOutcome.failed,
          reason: '$exitCode',
        );
      }
    });

    test('a video that cannot be replaced stays', () async {
      expect(await run([lostOne, good], replace: () async => false), 1);
      expect(tried, [hardware, software]);
      expect(replaced, isEmpty);
      expect(
        await run([
          lostOne,
          good,
        ], replace: () async => throw const FileSystemException('held open')),
        1,
      );
    });

    test('the time left starts over with the next encoder', () async {
      VideoUtils.resetVideoStopwatch(30);
      VideoUtils.calculateVideoEta(10);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(VideoUtils.calculateVideoEta(10), isNotNull);
      await run([noEncoder, good]);
      expect(VideoUtils.calculateVideoEta(10), isNull);
      VideoUtils.stopVideoStopwatch();
    });

    // From here on: whatever happens once the video is in place, the user has
    // what 2.8.0 gave.
    test('a cancel before that discards the encode', () async {
      expect(
        await run([good], duringEncode: () => job.token.cancel()),
        CompileOutcome.cancelled,
      );
      expect(steps, ['encode 1']);
    });

    test('a cancel during the check keeps the video', () async {
      final stopped = attempt(pictures: null);
      for (final (check, isProved) in [
        (stopped, false),
        (good, false),
        // Damaged in the first of the two decodes, cancelled in the second.
        (undecodable, true),
        // The counts alone prove it.
        (attempt(written: 29, pictures: null), true),
      ]) {
        expect(
          await run([check], duringCheck: () async => job.token.cancel()),
          1,
        );
        expect(tried, [hardware]);
        expect(newVideoAsked, isProved ? 1 : 0);
      }
    });

    test('a cancel during a later try keeps the video', () async {
      void Function() cancelIn(int encode) => () {
        if (tried.length == encode) job.token.cancel();
      };
      expect(await run([lostOne, good], duringEncode: cancelIn(2)), 1);
      expect(steps, ['encode 1', 'publish', 'check', 'encode 2']);
      expect(newVideoAsked, 1);

      Future<void> cancelInSecondCheck() async {
        if (checked.length == 2) job.token.cancel();
      }

      expect(await run([lostOne, good], duringCheck: cancelInSecondCheck), 1);
      expect(steps, isNot(contains('replace')));
      expect(newVideoAsked, 1);

      // The better of the two stays, but it is still not whole.
      expect(
        await run([undecodable, lostOne, good], duringEncode: cancelIn(3)),
        2,
      );
      expect(newVideoAsked, 1);
    });

    test('a video made because of such a cancel asks for no other', () async {
      final found = _MemoryStore();
      void leave() {
        if (tried.length == 2) job.token.cancel();
      }

      for (final asked in [1, 0, 1]) {
        expect(
          await run([lostOne, good], duringEncode: leave, found: found),
          1,
        );
        expect(newVideoAsked, asked);
      }

      // Nor is one that was published without a check still waited for.
      expect(newVideoAsked, 1);
      expect(await run([good], encoders: ['prores_ks'], found: found), 1);
      expect(steps, ['encode 1', 'publish']);
      expect(found.contents, isNot(contains('videoAskedFor')));
      await run([lostOne, good], duringEncode: leave, found: found);
      expect(newVideoAsked, 1);
    });

    test('notes that cannot be saved ask for none, and refuse none', () async {
      void leave() {
        if (tried.length == 2) job.token.cancel();
      }

      final found = _MemoryStore()..failWrites = true;
      for (var i = 0; i < 3; i++) {
        expect(
          await run([lostOne, good], duringEncode: leave, found: found),
          1,
        );
        expect(newVideoAsked, 0);
      }
      expect(await run([lostOne, good], found: found), 2);
    });

    test('without a cancel no new video is asked for', () async {
      for (final attempts in [
        [good],
        [lostOne, good],
        [lostOne, lostOne, lostOne],
        [lostOne, diskFull],
        [lostOne, null],
      ]) {
        await run(attempts);
        expect(newVideoAsked, 0);
        expect(notes.contents, isNot(contains('videoAskedFor')));
      }
    });

    test('a check that throws keeps the video', () async {
      expect(
        await run([good], duringCheck: () async => throw StateError('decoder')),
        1,
      );
    });

    test('the file of one try is never taken for that of the next', () async {
      expect(await run([noEncoder, noFile, good]), 3);
      expect(await run([noEncoder, noFile, noFile]), contains('no output'));
      expect(await run([lostTwo, lostTwo, noFile]), 1);
      expect(await run([undecodable, noFile, good]), 3);
    });

    test('photos that changed since end it', () async {
      // No other encode of them: it would mix old and new photos.
      expect(
        await run([
          undecodable,
          good,
        ], duringCheck: () async => newVideoNeeded = true),
        1,
      );
      expect(steps, ['encode 1', 'publish', 'check']);

      // Not even one that was already running.
      expect(
        await run([
          undecodable,
          good,
          good,
        ], duringEncode: () => newVideoNeeded = tried.length == 2),
        1,
      );
      expect(steps, ['encode 1', 'publish', 'check', 'encode 2', 'check']);
      expect(newVideoAsked, 0, reason: 'it already is');
    });

    test('a kill during the check or a later try finds the video', () async {
      // Nothing more runs after a kill, so look while the work hangs.
      final hang = Completer<void>();
      final hanging = Completer<void>();
      final checking = run(
        [good],
        duringCheck: () {
          hanging.complete();
          return hang.future;
        },
      );
      await hanging.future;
      expect(await published.readAsString(), '1');
      hang.complete();
      await checking;

      String? duringRetry;
      await run(
        [lostOne, good],
        duringEncode: () {
          if (tried.length == 2) duringRetry = published.readAsStringSync();
        },
      );
      expect(duringRetry, '1');
    });

    test('a full disk leaves no half video behind', () async {
      expect(await run([lostOne, diskFull]), 1);
      expect(await output.exists(), isFalse);
    });
  });
}

/// Notes that live as long as the test.
class _MemoryStore implements CrashGuardStore {
  String? contents;
  bool failWrites = false;

  @override
  Future<String?> read() async => contents;

  @override
  Future<void> write(String contents) async {
    if (failWrites) throw const FileSystemException('write failed');
    this.contents = contents;
  }
}
