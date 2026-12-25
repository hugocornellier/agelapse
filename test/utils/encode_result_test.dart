import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:agelapse/services/cancellation_token.dart';
import 'package:agelapse/utils/video_utils.dart';

/// Unit tests for what decides whether a finished encode may replace the
/// project's video, or has to be encoded again.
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
    int expectedFrames = 690,
    int lastFrame = 690,
    bool lastFrameIsFinal = false,
    int allowedMissing = 0,
    String? suspectLine,
    String? frameProblem,
  }) => EncodeResult(
    exitCode: exitCode,
    cancelled: false,
    expectedFrames: expectedFrames,
    lastFrame: lastFrame,
    lastFrameIsFinal: lastFrameIsFinal,
    allowedMissing: allowedMissing,
    suspectLine: suspectLine,
    frameProblem: frameProblem,
  );

  /// What [EncodeMonitor] makes of a recorded FFmpeg log.
  EncodeResult read(
    String log, {
    required int photos,
    required int fps,
    int exitCode = 0,
    bool isVideoToolbox = true,
  }) {
    final monitor = EncodeMonitor(
      inputFrames: photos,
      inputFps: fps,
      isVideoToolbox: isVideoToolbox,
    );
    // As the desktop encode reads it: FFmpeg ends progress lines with \r.
    const LineSplitter().convert(log).forEach(monitor.onLine);
    return monitor.result(exitCode: exitCode, cancelled: false);
  }

  group('problemWith', () {
    test('a clean encode can be published', () async {
      expect(await result().problemWith(output), isNull);
      expect(await result(lastFrameIsFinal: true).problemWith(output), isNull);
    });

    test('a non-zero exit code is rejected', () async {
      expect(await result(exitCode: 1).problemWith(output), contains('exited'));
    });

    test('a suspicious FFmpeg message is rejected despite exit 0', () async {
      final problem = await result(
        suspectLine:
            '[h264_videotoolbox] VT session restarted because of a '
            'kVTInvalidSessionErr error.',
      ).problemWith(output);
      expect(problem, contains('VT session restarted'));
    });

    test('a missing or empty output is rejected', () async {
      expect(
        await result().problemWith(File('${dir.path}/missing.mp4')),
        'no output file',
      );
      await output.writeAsBytes([]);
      expect(await result().problemWith(output), 'no output file');
    });

    test('one frame short of the closing count is rejected', () async {
      expect(
        await result(
          lastFrame: 689,
          lastFrameIsFinal: true,
        ).problemWith(output),
        'encoded 689 of 690 frames',
      );
      // Also in a video too short for the progress line rule.
      expect(
        await result(
          expectedFrames: 3,
          lastFrame: 2,
          lastFrameIsFinal: true,
        ).problemWith(output),
        'encoded 2 of 3 frames',
      );
      expect(
        await result(lastFrame: 0, lastFrameIsFinal: true).problemWith(output),
        'encoded 0 of 690 frames',
      );
    });

    test('frames of photos FFmpeg could not read may be missing', () async {
      Future<String?> problem(int lastFrame) => result(
        lastFrame: lastFrame,
        lastFrameIsFinal: true,
        allowedMissing: 3,
      ).problemWith(output);
      expect(await problem(687), isNull);
      expect(await problem(686), 'encoded 686 of 690 frames');
    });

    test('without a closing count a progress line may trail the end', () async {
      expect(await result(lastFrame: 660).problemWith(output), isNull);
      expect(
        await result(lastFrame: 400).problemWith(output),
        'encoded 400 of 690 frames',
      );
      // No progress reported at all, or a video too short to report any.
      expect(await result(lastFrame: 0).problemWith(output), isNull);
      expect(
        await result(expectedFrames: 3, lastFrame: 1).problemWith(output),
        isNull,
      );
    });

    test('a failed frame check is rejected', () async {
      expect(
        await result(frameProblem: 'decoded only 0').problemWith(output),
        'decoded only 0',
      );
    });
  });

  // From logs of the app's own FFmpeg on macOS.
  group('VideoToolbox failures', () {
    test('a frame lost while the encoder closes', () async {
      final encode = read(
        'frame=   12 fps=0.0 q=-0.0 size=       0KiB time=00:00:01.00 '
        'bitrate=   0.3kbits/s dup=10 drop=0 speed=1.99x elapsed=0:00:00.50\r'
        'frame=   29 fps=0.0 q=-0.0 Lsize=      16KiB time=00:00:02.90 '
        'bitrate=  44.2kbits/s dup=27 drop=0 speed=5.93x elapsed=0:00:00.48\n'
        '[h264_videotoolbox @ 0x78bac55180] Error encoding frame: -12912\n',
        photos: 3,
        fps: 1,
      );
      expect(encode.expectedFrames, 30);
      expect(encode.lastFrame, 29);
      expect(encode.lastFrameIsFinal, isTrue);
      expect(
        await encode.problemWith(output),
        contains('Error encoding frame: -12912'),
      );
      expect(encode.isEncoderFailure, isTrue);
    });

    test('a frame lost without a message', () async {
      final encode = read(
        'frame=   29 fps=0.0 q=-0.0 Lsize=      16KiB time=00:00:02.90 '
        'bitrate=  44.2kbits/s dup=27 drop=0 speed=5.93x elapsed=0:00:00.48\n',
        photos: 3,
        fps: 1,
      );
      expect(await encode.problemWith(output), 'encoded 29 of 30 frames');
      expect(encode.isEncoderFailure, isTrue);
    });

    test('a header that does not fit the frames leaves no trace', () async {
      // Why the finished file has to be decoded.
      final encode = read(
        'frame=  100 fps=0.0 q=-0.0 Lsize=      14KiB time=00:00:09.90 '
        'bitrate=  11.3kbits/s dup=90 drop=0 speed=16.4x elapsed=0:00:00.60\n',
        photos: 10,
        fps: 1,
      );
      expect(await encode.problemWith(output), isNull);
    });

    test('no hardware encoder', () async {
      final encode = read(
        '[h264_videotoolbox @ 0x78b4c28a80] Cannot create compression '
        'session: -12903\n'
        '[h264_videotoolbox @ 0x78b4c28a80] Try -allow_sw 1. The hardware '
        'encoder may be busy, or not supported.\n'
        '[vost#0:0/h264_videotoolbox @ 0x78b4c34000] [enc:h264_videotoolbox @ '
        '0x78b50380a0] Error while opening encoder - maybe incorrect '
        'parameters such as bit_rate, rate, width or height.\n'
        'frame=    0 fps=0.0 q=0.0 Lsize=       0KiB time=N/A bitrate=N/A '
        'speed=N/A elapsed=0:00:00.08\n'
        'Conversion failed!\n',
        photos: 10,
        fps: 1,
        exitCode: 187,
      );
      expect(await encode.problemWith(output), contains('-12903'));
      expect(encode.isEncoderFailure, isTrue);
    });

    test('a session restarted on iOS', () async {
      // Composed from FFmpeg's source: it takes an app going to the
      // background. The frames in the old session may be gone.
      final encode = read(
        '[h264_videotoolbox @ 0x7be7404000] VT session restarted because of a '
        'kVTInvalidSessionErr error.\n',
        photos: 10,
        fps: 1,
      );
      expect(await encode.problemWith(output), contains('restarted'));
      expect(encode.isEncoderFailure, isTrue);
    });
  });

  group('the closing report', () {
    const progress =
        'frame=   12 fps=0.0 q=-0.0 size=       0KiB time=00:00:01.00 '
        'bitrate=   0.3kbits/s dup=10 drop=0 speed=1.99x elapsed=0:00:00.50';
    const closing =
        'frame=   30 fps=0.0 q=-0.0 Lsize=      16KiB time=00:00:02.90 '
        'bitrate=  44.2kbits/s dup=27 drop=0 speed=5.93x elapsed=0:00:00.48';

    EncodeMonitor monitor() =>
        EncodeMonitor(inputFrames: 3, inputFps: 1, isVideoToolbox: true);

    test('a progress line is not one', () {
      expect(read(progress, photos: 3, fps: 1).lastFrameIsFinal, isFalse);
      expect(read(closing, photos: 3, fps: 1).lastFrameIsFinal, isTrue);
    });

    test('is waited for when it comes after the exit code', () async {
      final late = monitor()..onLine(progress);
      final wait = late.waitForFinalReport();
      late.onLine(closing);
      await wait;
      final result = late.result(exitCode: 0, cancelled: false);
      expect(result.lastFrame, 30);
      expect(result.lastFrameIsFinal, isTrue);
    });

    test('is not waited for forever', () async {
      final never = monitor()..onLine(progress);
      await never.waitForFinalReport(quiet: const Duration(milliseconds: 50));
      final result = never.result(exitCode: 0, cancelled: false);
      expect(result.lastFrameIsFinal, isFalse);
    });
  });

  group('not the encoder', () {
    test('a full disk', () {
      final encode = read(
        '[vost#0:0/h264_videotoolbox @ 0x7588c58000] Error submitting a packet '
        'to the muxer: No space left on device\n'
        '[out#0/mp4 @ 0x7588c3c0c0] Error muxing a packet\n'
        '[out#0/mp4 @ 0x7588c3c0c0] Error writing trailer: No space left on '
        'device\n'
        'frame=    1 fps=0.0 q=-0.0 Lsize=     768KiB time=00:00:00.00 '
        'bitrate=N/A dup=36 drop=0 speed=   0x elapsed=0:00:00.63\n'
        'Conversion failed!\n',
        photos: 10,
        fps: 1,
        exitCode: 228,
      );
      expect(encode.isEncoderFailure, isFalse);
    });

    test('a missing photo', () async {
      final encode = read(
        "[in#0/concat @ 0x75ab018000] Impossible to open 'small/p/5.png'\n"
        '[in#0/concat @ 0x75aac10000] Error during demuxing: No such file or '
        'directory\n'
        'frame=   40 fps=0.0 q=-0.0 Lsize=   24952KiB time=00:00:03.90 '
        'bitrate=52411.3kbits/s dup=36 drop=0 speed=6.48x elapsed=0:00:00.60\n',
        photos: 10,
        fps: 1,
      );
      expect(await encode.problemWith(output), contains('Impossible to open'));
      expect(encode.isEncoderFailure, isFalse);
    });

    test('settings the encoder does not support', () {
      final encode = read(
        '[hevc_videotoolbox @ 0x7be7404000] Error setting bitrate property: '
        '-12900\n'
        '[hevc_videotoolbox @ 0x7be7404000] Could not set gamma level: '
        '-12900\n',
        photos: 10,
        fps: 1,
        exitCode: 1,
      );
      expect(encode.encoderLine, isNull);
    });

    test('a photo cut short by an FFmpeg older than 6.0', () async {
      // Counts of FFmpeg 5.1.9 (Debian 12) for 1, 2 and 10 photos.
      for (final (photos, frames) in [(1, 1), (2, 11), (10, 99)]) {
        Future<String?> problem(int frames, {bool isVideoToolbox = false}) =>
            read(
              'frame=$frames fps=0.0 q=-0.0 Lsize=      14kB\n',
              photos: photos,
              fps: 1,
              isVideoToolbox: isVideoToolbox,
            ).problemWith(output);
        expect(await problem(frames), isNull);
        expect(await problem(frames, isVideoToolbox: true), isNotNull);
        // A whole photo less is not that.
        expect(await problem(photos * 10 - 10), isNotNull);
      }
      // From 10 photos per second on each has one frame, and none is cut.
      final encode = read(
        'frame=   29 fps=0.0 q=-0.0 Lsize=      14kB\n',
        photos: 30,
        fps: 30,
        isVideoToolbox: false,
      );
      expect(await encode.problemWith(output), 'encoded 29 of 30 frames');
    });

    test('photos FFmpeg cannot read', () async {
      const error =
          '[vist#0:0/png @ 0x600] [dec:png @ 0x700] Error submitting packet to '
          'decoder: Invalid data found when processing input\n';
      // At 4 photos per second each photo is shown for 3 frames.
      final one = read(
        '${error}frame=  117 fps=0.0 q=-0.0 Lsize=      14KiB\n',
        photos: 40,
        fps: 4,
      );
      expect(one.expectedFrames, 120);
      expect(one.allowedMissing, 3);
      expect(await one.problemWith(output), isNull);
      // Three in a row, which FFmpeg writes as one line and a repeat count.
      final three = read(
        '$error    Last message repeated 2 times\n'
        '[in#0 @ 0x600] another message\n'
        '    Last message repeated 5 times\n',
        photos: 40,
        fps: 4,
      );
      expect(three.allowedMissing, 9);
    });

    // Recorded from FFmpeg 9.1: photos 1, 20 and 40 of 40 cut short. Which of
    // the two messages FFmpeg writes depends on its decoder threads.
    test('the first, a middle and the last photo unreadable', () async {
      const input = '[vist#0:0/png @ 0x7c71018180] [dec:png @ 0x7c71020280] ';
      const reason = 'Invalid data found when processing input\n';
      final encode = read(
        '[png @ 0x7c71078000] chunk too big\n'
        '${input}Decoding error: $reason'
        '[png @ 0x7c71078a80] chunk too big\n'
        '${input}Error submitting packet to decoder: $reason'
        '[png @ 0x7c71079880] chunk too big\n'
        '${input}Decoding error: $reason'
        'frame=   37 fps=0.0 q=-0.0 Lsize=     594KiB time=00:00:01.20 '
        'bitrate=4053.3kbits/s speed=3.64x elapsed=0:00:00.32\n',
        photos: 40,
        fps: 30,
      );
      expect(encode.requiredFrames, 37);
      expect(await encode.problemWith(output), isNull);
    });
  });

  group('encodeWithFallback', () {
    const hardware = 'h264_videotoolbox -allow_sw 0';
    const software = 'h264_videotoolbox -require_sw 1';
    const either = 'h264_videotoolbox -allow_sw 1';
    late CancellationToken token;
    late List<String> tried;
    late List<int> checked;
    late int retries;

    setUp(() {
      token = CancellationToken();
      tried = [];
      checked = [];
      retries = 0;
    });

    final good = EncodeResult(
      exitCode: 0,
      cancelled: false,
      expectedFrames: 30,
      lastFrame: 30,
      lastFrameIsFinal: true,
    );
    final short = EncodeResult(
      exitCode: 0,
      cancelled: false,
      expectedFrames: 30,
      lastFrame: 29,
      lastFrameIsFinal: true,
    );

    /// Encodes that give [results] in turn, then frame checks that give
    /// [problems] in turn.
    Future<EncodeResult> run(
      List<EncodeResult> results, {
      List<String?> problems = const [],
      List<String> encoders = const [hardware, software, either],
      void Function()? duringEncode,
      void Function()? duringCheck,
    }) => VideoUtils.encodeWithFallback(
      encoders: encoders,
      output: output,
      token: token,
      encode: (encoder) async {
        tried.add(encoder);
        duringEncode?.call();
        return results[tried.length - 1];
      },
      checkFrames: (file, frames, _) async {
        expect(file.path, output.path);
        checked.add(frames);
        duringCheck?.call();
        return checked.length <= problems.length
            ? problems[checked.length - 1]
            : null;
      },
      onRetry: () => retries++,
    );

    test('a good video is checked once and kept', () async {
      final encode = await run([good]);
      expect(await encode.problemWith(output), isNull);
      expect(tried, [hardware]);
      expect(checked, [30]);
      expect(retries, 0);
    });

    test('a short count goes to the next encoder', () async {
      final encode = await run([short, good]);
      expect(await encode.problemWith(output), isNull);
      expect(tried, [hardware, software]);
      expect(checked, [30], reason: 'a short file needs no decoding');
      expect(retries, 1);
    });

    test('the time left starts over with the next encoder', () async {
      VideoUtils.resetVideoStopwatch(30);
      VideoUtils.calculateVideoEta(10);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(VideoUtils.calculateVideoEta(10), isNotNull);
      await run([short, good]);
      expect(VideoUtils.calculateVideoEta(10), isNull);
      VideoUtils.stopVideoStopwatch();
    });

    test('an undecodable video goes to the next encoder', () async {
      final encode = await run([good, good], problems: ['decoded only 0']);
      expect(await encode.problemWith(output), isNull);
      expect(tried, [hardware, software]);
      expect(checked, [30, 30]);
    });

    test('the last failure is returned when every encoder fails', () async {
      final encode = await run(
        [good, short, good],
        problems: ['first', 'third'],
      );
      expect(await encode.problemWith(output), 'third');
      expect(tried, [hardware, software, either]);
      expect(retries, 2);
    });

    test('another failure is not tried again', () async {
      const diskFull = EncodeResult(exitCode: 228, cancelled: false);
      final encode = await run([diskFull]);
      expect(await encode.problemWith(output), 'FFmpeg exited with 228');
      expect(tried, [hardware]);
      expect(checked, isEmpty);
    });

    test('other encoders are neither decoded nor tried again', () async {
      await run([good], encoders: ['libx264']);
      expect(checked, isEmpty);
      final encode = await run([good, short], encoders: ['libx264']);
      expect(await encode.problemWith(output), 'encoded 29 of 30 frames');
      expect(tried, ['libx264', 'libx264']);
    });

    test('a cancel ends it, while encoding or while checking', () async {
      await run([short], duringEncode: () => token.cancel());
      expect(tried, [hardware]);
      expect(checked, isEmpty);

      token = CancellationToken();
      tried.clear();
      await run([good], problems: ['cut off'], duringCheck: token.cancel);
      expect(tried, [hardware]);
      expect(retries, 0);
    });
  });
}
