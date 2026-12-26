import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:agelapse/services/stabilization_service.dart';
import 'package:agelapse/utils/video_utils.dart';

/// Unit tests for how the desktop encode adapts to the ffmpeg it runs.
///
/// On Linux without a usable ffmpeg of the app's own that is the system's,
/// which can be any version from 4.4 (Ubuntu 22.04) up.
void main() {
  /// What the app learns from an ffmpeg with [lavfi] as its libavfilter.
  FfmpegCapabilities ffmpeg(String version, String lavfi, {String? longHelp}) =>
      FfmpegCapabilities.from(
        versionOutput: _versionOutput(version, lavfi: lavfi),
        longHelp: longHelp,
      );

  final releases =
      <
        ({
          String version,
          String lavfi,
          String shown,
          bool fpsMode,
          bool cutsFirstPhoto,
        })
      >[
        (
          version: '4.4.2-0ubuntu0.22.04.1',
          lavfi: ' 7.110.100',
          shown: '4.4.2',
          fpsMode: false,
          cutsFirstPhoto: true,
        ),
        (
          version: '5.0.1-3',
          lavfi: ' 8. 24.100',
          shown: '5.0.1',
          fpsMode: false,
          cutsFirstPhoto: true,
        ),
        (
          version: '5.1.9-0+deb12u1',
          lavfi: ' 8. 44.100',
          shown: '5.1.9',
          fpsMode: true,
          cutsFirstPhoto: true,
        ),
        (
          version: '6.0.1',
          lavfi: ' 9.  3.100',
          shown: '6.0.1',
          fpsMode: true,
          cutsFirstPhoto: false,
        ),
        (
          version: '6.1.1-3ubuntu5',
          lavfi: ' 9. 12.100',
          shown: '6.1.1',
          fpsMode: true,
          cutsFirstPhoto: false,
        ),
        (
          version: '7.1.1-1ubuntu4.2',
          lavfi: '10.  4.100',
          shown: '7.1.1',
          fpsMode: true,
          cutsFirstPhoto: false,
        ),
        (
          version: 'n8.0.1',
          lavfi: '11.  4.100',
          shown: '8.0.1',
          fpsMode: true,
          cutsFirstPhoto: false,
        ),
        (
          version: 'n9.1',
          lavfi: '12.  8.100',
          shown: '9.1',
          fpsMode: true,
          cutsFirstPhoto: false,
        ),
      ];

  group('FfmpegCapabilities.from', () {
    for (final r in releases) {
      test('FFmpeg ${r.version}', () {
        final capabilities = ffmpeg(r.version, r.lavfi);
        expect(capabilities.version, r.shown);
        expect(capabilities.hasFpsMode, r.fpsMode);
        expect(capabilities.cutsFirstPhoto, r.cutsFirstPhoto);
      });
    }

    test('the option list decides where the version leaves it open', () {
      // A git build from between 5.0 and 5.1.
      const version = 'N-107000-g1234567890';
      final before = ffmpeg(version, ' 8. 40.100', longHelp: _longHelp44);
      final after = ffmpeg(version, ' 8. 40.100', longHelp: _longHelp51);
      expect(before.version, version);
      expect(before.hasFpsMode, isFalse);
      expect(after.hasFpsMode, isTrue);
    });

    test('only an ffmpeg before 6.0 is asked for its options', () {
      bool asks(String lavfi) =>
          FfmpegCapabilities.needsLongHelp(_versionOutput('1', lavfi: lavfi));
      expect(asks(' 7.110.100'), isTrue);
      expect(asks(' 8. 44.100'), isTrue);
      expect(asks(' 9.  3.100'), isFalse);
      expect(asks('12.  8.100'), isFalse);
      expect(FfmpegCapabilities.needsLongHelp('no version here'), isTrue);
    });

    test('an ffmpeg that does not answer is taken for a current one', () {
      for (final output in [null, '', 'not ffmpeg']) {
        final capabilities = FfmpegCapabilities.from(versionOutput: output);
        expect(capabilities.version, isNull);
        expect(capabilities.filterGraphOption, FilterGraphOption.inline);
        expect(capabilities.hasFpsMode, isTrue);
        expect(capabilities.cutsFirstPhoto, isFalse);
      }
    });

    test('the options of overlay say how well it mixes', () {
      FfmpegCapabilities from(String? overlay, String? unpremultiply) =>
          FfmpegCapabilities.from(
            overlayHelp: overlay,
            unpremultiplyHelp: unpremultiply,
          );
      for (final eol in ['\n', '\r\n']) {
        String lines(String help) => help.replaceAll('\n', eol);
        final old = from(lines(_overlay60), lines(_unpremultiply));
        expect(old.mixesIn10Bit, isFalse);
        expect(old.unpremultiplies, isFalse);
        final later = from(lines(_overlay61), lines(_unpremultiply));
        expect(later.mixesIn10Bit, isTrue);
        expect(later.unpremultiplies, isFalse);
        final current = from(lines(_overlay90), lines(_unpremultiply));
        expect(current.mixesIn10Bit, isTrue);
        expect(current.unpremultiplies, isTrue);
      }
      // Only an option counts, not a word in the text.
      const text = 'Overlay in yuv444p10 or in an unknown format, inplace.\n';
      expect(from(text, text).mixesIn10Bit, isFalse);
      expect(from('$_overlay61$text', text).unpremultiplies, isFalse);
      expect(from('$_overlay61$text', _unpremultiply).unpremultiplies, isFalse);
      // A build without the filter says so elsewhere and prints nothing here.
      expect(from(_overlay90, '').unpremultiplies, isFalse);
      expect(from(null, null).mixesIn10Bit, isFalse);
      expect(from(null, null).unpremultiplies, isFalse);
    });

    test('Windows line endings parse the same', () {
      final capabilities = FfmpegCapabilities.from(
        versionOutput: _versionOutput(
          '5.0.1',
          lavfi: ' 8. 24.100',
        ).replaceAll('\n', '\r\n'),
        longHelp: _longHelp51.replaceAll('\n', '\r\n'),
      );
      expect(capabilities.version, '5.0.1');
      expect(capabilities.hasFpsMode, isTrue);
      expect(capabilities.cutsFirstPhoto, isTrue);
    });
  });

  test('the frame rate is set with the option the ffmpeg has', () {
    expect(ffmpeg('4.4.2', ' 7.110.100').frameRateArgs(12), [
      '-vsync',
      'cfr',
      '-r',
      '12',
    ]);
    for (final r in releases.where((r) => r.fpsMode)) {
      expect(ffmpeg(r.version, r.lavfi).frameRateArgs(14), [
        '-fps_mode',
        'cfr',
        '-r',
        '14',
      ], reason: r.version);
    }
  });

  group('withSecondInput', () {
    const graph = '[0:v]setpts=N/(1*TB),format=yuv420p[out]';

    test('adds a picture that is thrown away before 6.0', () {
      for (final r in releases.where((r) => r.cutsFirstPhoto)) {
        final result = ffmpeg(
          r.version,
          r.lavfi,
        ).withSecondInput(graph, inputCount: 1, fps: 2);
        expect(result.inputArgs, [
          '-f',
          'lavfi',
          '-i',
          'nullsrc=s=16x16:r=2:d=0.5',
        ], reason: r.version);
        expect(result.graph, '$graph;[1:v]nullsink', reason: r.version);
      }
    });

    test('changes nothing from 6.0 on', () {
      for (final r in releases.where((r) => !r.cutsFirstPhoto)) {
        for (final fps in [1, 3, 9, 14, 60]) {
          final result = ffmpeg(
            r.version,
            r.lavfi,
          ).withSecondInput(graph, inputCount: 1, fps: fps);
          expect(result.inputArgs, isEmpty, reason: r.version);
          expect(result.graph, graph, reason: r.version);
        }
      }
    });

    test('changes nothing when each photo is one frame', () {
      for (final fps in [10, 14, 30, 60]) {
        final result = ffmpeg(
          '4.4.2',
          ' 7.110.100',
        ).withSecondInput(graph, inputCount: 1, fps: fps);
        expect(result.inputArgs, isEmpty, reason: '$fps photos/s');
        expect(result.graph, graph, reason: '$fps photos/s');
      }
    });

    test('changes nothing when a watermark is the second input', () {
      final result = ffmpeg(
        '4.4.2',
        ' 7.110.100',
      ).withSecondInput(graph, inputCount: 2, fps: 2);
      expect(result.inputArgs, isEmpty);
      expect(result.graph, graph);
    });
  });

  group('FfmpegIssue', () {
    test('is read from the lines ffmpeg prints', () {
      void expectIssue(String line, FfmpegIssueKind kind, String detail) {
        final issue = FfmpegIssue.fromLogLine(line);
        expect(issue?.kind, kind, reason: line);
        expect(issue?.detail, detail, reason: line);
      }

      expectIssue(
        "Unknown encoder 'libx264'",
        FfmpegIssueKind.noEncoder,
        'libx264',
      );
      expectIssue(
        "[AVFilterGraph @ 0x55d0c8a4c0c0] No such filter: 'drawtext'",
        FfmpegIssueKind.noFilter,
        'drawtext',
      );
      expectIssue(
        "Unrecognized option 'fps_mode'.",
        FfmpegIssueKind.noOption,
        'fps_mode',
      );
      expectIssue(
        '/usr/bin/ffmpeg: error while loading shared libraries: '
            'libavdevice.so.58: cannot open shared object file: '
            'No such file or directory',
        FfmpegIssueKind.cannotRun,
        'libavdevice.so.58',
      );
      expectIssue(
        '/usr/bin/ffmpeg: symbol lookup error: '
            '/lib/x86_64-linux-gnu/libavfilter.so.9: undefined symbol: '
            'pl_log_create_349, version LIBPLACEBO_349',
        FfmpegIssueKind.cannotRun,
        'libavfilter.so.9',
      );
      expectIssue(
        "ffmpeg: /lib/x86_64-linux-gnu/libm.so.6: version `GLIBC_2.38' "
            'not found (required by ffmpeg)',
        FfmpegIssueKind.cannotRun,
        'GLIBC_2.38',
      );
    });

    test('is read from the error of starting ffmpeg', () {
      FfmpegIssue? issue(int code, {bool exists = true}) =>
          FfmpegIssue.fromStartError(code, exists: exists);

      expect(issue(2, exists: false)?.kind, FfmpegIssueKind.notFound);
      expect(issue(13)?.kind, FfmpegIssueKind.cannotRun);
      // Not about ffmpeg: a missing working directory, a command that is too
      // long, no memory.
      expect(issue(2), isNull);
      expect(issue(7), isNull);
      expect(issue(12), isNull);
    });

    test('is not read from other lines', () {
      for (final line in [
        'frame=   20 fps=0.0 q=-1.0 Lsize=      13kB time=00:00:01.70',
        '/tmp/list.txt: No such file or directory',
        'Error while decoding stream #0:0: Invalid data found',
        '',
      ]) {
        expect(FfmpegIssue.fromLogLine(line), isNull, reason: line);
      }
    });

    test('tells the user what to do, in the length the app shows', () {
      const issues = [
        FfmpegIssue(FfmpegIssueKind.notFound),
        FfmpegIssue(FfmpegIssueKind.cannotRun, 'libavdevice.so.58'),
        FfmpegIssue(FfmpegIssueKind.cannotRun, 'no permission'),
        FfmpegIssue(FfmpegIssueKind.noEncoder, 'libvpx-vp9'),
        FfmpegIssue(FfmpegIssueKind.noFilter, 'drawtext'),
        FfmpegIssue(FfmpegIssueKind.noFilter, 'colorchannelmixer'),
        FfmpegIssue(FfmpegIssueKind.noOption, 'filter_complex_script'),
      ];
      const versions = [
        '4.4.2',
        'N-118000-gabcdef1234',
        'N-71064-gd5e603ddc0-static-https://johnvansickle.com/ffmpeg/',
      ];
      for (final issue in issues) {
        for (final version in versions) {
          final message = issue.message(version: version);
          // MainNavigation cuts what it shows after 200 characters.
          final shown =
              '${StabilizationService.videoCompileFailedMessage}: $message';
          expect(shown.length, lessThanOrEqualTo(200), reason: shown);
          expect(message, isNot(endsWith('.')), reason: message);
        }
      }
    });

    test('leaves out a version that is a whole sentence', () {
      const version =
          'N-71064-gd5e603ddc0-static-https://johnvansickle.com/ffmpeg/';
      expect(
        const FfmpegIssue(
          FfmpegIssueKind.noEncoder,
          'libx264',
        ).message(version: version),
        startsWith('the FFmpeg of your system cannot write this codec'),
      );
    });

    test('only a system ffmpeg gives the user a reason', () {
      String? reason({required bool systemFfmpeg, int exitCode = 1}) {
        final monitor = EncodeMonitor(
          inputFrames: 1,
          inputFps: 14,
          systemFfmpeg: systemFfmpeg,
        )..onLine("Unknown encoder 'libx264'");
        return monitor
            .result(exitCode: exitCode, cancelled: false)
            .failureMessage;
      }

      expect(reason(systemFfmpeg: true), contains('libx264'));
      // Nobody can install another one for the ffmpeg that AgeLapse ships.
      expect(reason(systemFfmpeg: false), isNull);
      expect(reason(systemFfmpeg: true, exitCode: 0), isNull);
    });

    test('names the version, the missing part and the way out', () {
      expect(
        const FfmpegIssue(
          FfmpegIssueKind.noEncoder,
          'libx264',
        ).message(version: '7.1.1'),
        'the FFmpeg 7.1.1 of your system cannot write this codec. '
        'Install a full FFmpeg, one with libx264',
      );
      expect(
        const FfmpegIssue(FfmpegIssueKind.noOption, 'fps_mode').message(),
        contains('version 4.4 or newer'),
      );
    });
  });

  test('an ffmpeg that was replaced is asked again', () async {
    final dir = await Directory.systemTemp.createTemp('ffmpeg_key');
    addTearDown(() => dir.delete(recursive: true));
    final ffmpeg = File('${dir.path}/ffmpeg');
    expect(await VideoUtils.ffmpegKey(ffmpeg.path), isNull);

    await ffmpeg.writeAsString('4.4');
    await ffmpeg.setLastModified(DateTime(2022));
    final before = await VideoUtils.ffmpegKey(ffmpeg.path);
    expect(before, isNotNull);
    expect(await VideoUtils.ffmpegKey(ffmpeg.path), before);

    // Another file of the same size.
    await ffmpeg.writeAsString('9.1');
    await ffmpeg.setLastModified(DateTime(2026));
    expect(await VideoUtils.ffmpegKey(ffmpeg.path), isNot(before));
  });

  group('exitCodeOnceRead', () {
    test('waits for the last lines', () async {
      final output = Completer<void>();
      var done = false;
      final code = VideoUtils.exitCodeOnceRead(Future.value(1), output.future)
        ..then((_) => done = true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(done, isFalse);
      output.complete();
      expect(await code, 1);
    });

    test('does not wait forever', () async {
      final code = await VideoUtils.exitCodeOnceRead(
        Future.value(1),
        Completer<void>().future,
        limit: const Duration(milliseconds: 20),
      );
      expect(code, 1);
    });
  });
}

String _versionOutput(String version, {required String lavfi}) =>
    'ffmpeg version $version Copyright (c) 2000-2024 the FFmpeg developers\n'
    'built with gcc 12 (Debian 12.2.0-14)\n'
    'configuration: --prefix=/usr --enable-gpl\n'
    'libavutil      58. 29.100 / 58. 29.100\n'
    'libavfilter    $lavfi / $lavfi\n'
    'libswscale      7.  5.100 /  7.  5.100\n';

/// Part of `ffmpeg -h long` of FFmpeg 4.4 and of 5.1.
const _longHelp44 = '''
Advanced global options:
-vsync              video sync method
-frame_drop_threshold   frame drop threshold
''';

const _longHelp51 = '''
Advanced global options:
-vsync              set video sync method globally; deprecated, use -fps_mode

Advanced Video options:
-fps_mode           framerate mode for matching video streams; overrides vsync
''';

// Parts of `ffmpeg -h filter=overlay` and `-h filter=unpremultiply`.
const _overlay60 = '''
Filter overlay
  Overlay a video source on top of the input.
overlay AVOptions:
   format            <int>        ..FV....... set output format (from 0 to 8) (default yuv420)
     yuv422p10       4            ..FV.......
     yuv444          5            ..FV.......
     auto            8            ..FV.......
   alpha             <int>        ..FV....... alpha format (from 0 to 1) (default straight)
     straight        0            ..FV.......
     premultiplied   1            ..FV.......
''';
const _overlay61 = '''
Filter overlay
  Overlay a video source on top of the input.
overlay AVOptions:
   format            <int>        ..FV....... set output format (from 0 to 9) (default yuv420)
     yuv422p10       4            ..FV.......
     yuv444          5            ..FV.......
     yuv444p10       6            ..FV.......
     auto            9            ..FV.......
   alpha             <int>        ..FV....... alpha format (from 0 to 1) (default straight)
     straight        0            ..FV.......
     premultiplied   1            ..FV.......
''';
const _overlay90 = '''
Filter overlay
  Overlay a video source on top of the input.
overlay AVOptions:
   format            <int>        ..FV....... set output format (from 0 to 9) (default yuv420)
     yuv444p10       6            ..FV.......
     auto            9            ..FV.......
   alpha             <int>        ..FV....... alpha format (from 0 to 2) (default auto)
     auto            0            ..FV.......
     unknown         0            ..FV.......
     straight        2            ..FV.......
     premultiplied   1            ..FV.......
''';
const _unpremultiply = '''
Filter unpremultiply
  UnPreMultiply first stream with first plane of second stream.
(un)premultiply AVOptions:
   planes            <flags>      ..FV....... set planes (default F)
   inplace           <boolean>    ..FV....... enable inplace mode (default false)
''';
