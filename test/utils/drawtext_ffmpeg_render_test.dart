import 'dart:io';

import 'package:agelapse/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../integration_test/drawtext_render_check.dart';

/// Draws every kind of Date Stamp text with a real ffmpeg and checks that
/// it comes out exactly as written (see drawtext_render_check.dart for the
/// method).
///
/// Uses the ffmpeg in AGELAPSE_TEST_FFMPEG, else the bundled binary on
/// macOS and Windows, else `ffmpeg` on the PATH on Linux. Skipped when
/// there is none.
void main() {
  final ffmpeg = _findFfmpeg();
  final skip = ffmpeg == null ? 'no ffmpeg found' : null;
  final sendcmdSkip = skip ?? _sendcmdSkip(ffmpeg!);
  late Directory dir;
  late DrawtextRenderChecker checker;

  setUpAll(() async {
    if (ffmpeg == null) return;
    dir = await Directory.systemTemp.createTemp('agelapse_drawtext_');
    checker = DrawtextRenderChecker(
      ffmpeg: ffmpeg,
      workDir: dir.path,
      fontSourcePath: p.join('assets', 'fonts', 'Inter', 'Inter-Medium.ttf'),
    );
    await checker.setUp();
    // ignore: avoid_print
    print('${checker.versionLine}; graph file: ${checker.graphOption.name}');
  });

  tearDownAll(() async {
    if (ffmpeg == null) return;
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<List<DrawtextRenderResult>> runAll(
    DrawtextChainBuilder chain, {
    bool sendcmd = false,
  }) async {
    final results = <DrawtextRenderResult>[];
    for (final route in DrawtextRoute.values) {
      for (final text in drawtextRenderTexts) {
        results.add(
          await checker.check(
            text: text,
            chain: chain,
            route: route,
            sendcmd: sendcmd,
          ),
        );
      }
      for (final fontDir in drawtextRenderFontDirs(
        isWindows: Platform.isWindows,
      )) {
        results.add(
          await checker.check(
            text: 'Jan 15, 2024',
            fontDir: fontDir,
            chain: chain,
            route: route,
            sendcmd: sendcmd,
          ),
        );
      }
    }
    return results;
  }

  test('the comparison sees a one-character change', () async {
    expect(await checker.tellsApart('Jan 15', 'Jan 16'), isTrue);
    expect(await checker.tellsApart('12:30', '1230'), isTrue);
    expect(await checker.tellsApart(' x', 'x'), isTrue);
    expect(await checker.tellsApart('x ', 'x'), isTrue);
    expect(await checker.tellsApart(r'a\b', 'ab'), isTrue);
    expect(await checker.tellsApart("it's", 'its'), isTrue);
    expect(await checker.tellsApart('100%', '100'), isTrue);
  }, skip: skip);

  test('every text and font path is drawn exactly as written', () async {
    final results = await runAll(VideoUtils.dateStampDrawtextChain);
    final bad = results.where((r) => r.outcome != DrawtextOutcome.ok);
    // ignore: avoid_print
    print('new escaping: ${results.length - bad.length}/${results.length} ok');
    for (final r in bad) {
      // ignore: avoid_print
      print('  $r');
    }
    expect(bad, isEmpty);
  }, skip: skip);

  test('every text and font path is drawn exactly as written through '
      'sendcmd', () async {
    final results = await runAll(
      VideoUtils.dateStampDrawtextChain,
      sendcmd: true,
    );
    final bad = results.where((r) => r.outcome != DrawtextOutcome.ok);
    // ignore: avoid_print
    print('sendcmd: ${results.length - bad.length}/${results.length} ok');
    for (final r in bad) {
      // ignore: avoid_print
      print('  $r');
    }
    // Every case ran: each text and font folder on both routes.
    final cases =
        drawtextRenderTexts.length +
        drawtextRenderFontDirs(isWindows: Platform.isWindows).length;
    expect(results, hasLength(DrawtextRoute.values.length * cases));
    expect(bad, isEmpty);
  }, skip: sendcmdSkip);

  test(
    'the sendcmd commands file is read from folders with any name',
    () async {
      final results = await checker.checkCommandsDirs();
      final bad = results.where((r) => r.outcome != DrawtextOutcome.ok);
      final cases = drawtextRenderCommandsCases(isWindows: Platform.isWindows);
      // ignore: avoid_print
      print(
        'commands dirs on ${Platform.operatingSystem}: ${cases.length} '
        'folders x ${DrawtextRoute.values.length} routes, '
        '${results.length - bad.length}/${results.length} ok',
      );
      for (final r in bad) {
        // ignore: avoid_print
        print('  $r');
      }
      expect(results, hasLength(DrawtextRoute.values.length * cases.length));
      expect(bad, isEmpty);
    },
    skip: sendcmdSkip,
  );

  test('the escaping before the fix broke a time format', () async {
    final results = await runAll(_oldDateStampDrawtextChain);
    final bad = results.where((r) => r.outcome != DrawtextOutcome.ok).toList();
    // ignore: avoid_print
    print('old escaping: ${results.length - bad.length}/${results.length} ok');
    for (final r in bad) {
      // ignore: avoid_print
      print('  $r');
    }
    DrawtextOutcome outcome(String label, DrawtextRoute route) =>
        results.firstWhere((r) => r.label == label && r.route == route).outcome;
    for (final route in DrawtextRoute.values) {
      // ffmpeg 7 and later reject the graph. 6.x accepts it and draws the
      // wrong text: after a named option its option parser starts the
      // positional names over, so the stray "30" is taken as fontfile.
      expect(outcome('text "12:30"', route), isNot(DrawtextOutcome.ok));
      expect(outcome('font dir "it\'s"', route), DrawtextOutcome.failed);
      expect(outcome('text "Jan 15, 2024"', route), DrawtextOutcome.ok);
    }
  }, skip: skip);
}

/// Null when [ffmpeg] has the sendcmd filter, else why the sendcmd test is
/// skipped.
String? _sendcmdSkip(String ffmpeg) {
  final r = Process.runSync(ffmpeg, ['-hide_banner', '-filters']);
  if (r.exitCode == 0 && VideoUtils.ffmpegFiltersListSendcmd('${r.stdout}')) {
    return null;
  }
  return '$ffmpeg has no sendcmd filter';
}

String? _findFfmpeg() {
  final fromEnv = Platform.environment['AGELAPSE_TEST_FFMPEG'];
  if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;
  if (Platform.isMacOS) {
    final bundled = p.join('assets', 'ffmpeg', 'mac', 'ffmpeg');
    if (File(bundled).existsSync()) return p.absolute(bundled);
  }
  if (Platform.isWindows) {
    final bundled = p.join('assets', 'ffmpeg', 'windows', 'ffmpeg.exe');
    if (File(bundled).existsSync()) return p.absolute(bundled);
  }
  if (Platform.isLinux) {
    final which = Process.runSync('which', ['ffmpeg']);
    final found = (which.stdout as String).trim();
    if (which.exitCode == 0 && found.isNotEmpty) return found;
  }
  return null;
}

/// dateStampDrawtextChain as it was before the fix (8a6bace), to show what
/// it did with these texts.
(String, String) _oldDateStampDrawtextChain({
  required List<({String date, int startFrame, int endFrame})> dateRanges,
  required String fontFilePath,
  required int fontSize,
  required String xExpr,
  required String yExpr,
  required int fps,
  required String inputLabel,
}) {
  final escapedFontPath = fontFilePath
      .replaceAll('\\', '/')
      .replaceAll(':', '\\:');
  final filterParts = <String>[];
  String currentLabel = inputLabel;
  for (int i = 0; i < dateRanges.length; i++) {
    final range = dateRanges[i];
    final enableExpr = VideoUtils.dateStampEnableExpr(
      startFrame: range.startFrame,
      endFrame: range.endFrame,
      fps: fps,
    );
    final escapedText = range.date
        .replaceAll('\\', '\\\\\\\\')
        .replaceAll("'", "'\\\\\\''")
        .replaceAll(':', '\\\\:')
        .replaceAll(';', '\\\\;');
    final nextLabel = 'dt$i';
    filterParts.add(
      '[$currentLabel]drawtext='
      "fontfile='$escapedFontPath'"
      ":text='$escapedText'"
      ':fontsize=$fontSize'
      ':fontcolor=white'
      ':shadowcolor=black@0.54'
      ':shadowx=1'
      ':shadowy=1'
      ':box=1'
      ':boxcolor=black@0.5'
      ':boxborderw=4'
      ':x=$xExpr'
      ':y=$yExpr'
      ":enable='$enableExpr'"
      '[$nextLabel]',
    );
    currentLabel = nextLabel;
  }
  return (filterParts.join(';'), currentLabel);
}
