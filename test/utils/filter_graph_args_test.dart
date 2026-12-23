import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:agelapse/utils/video_utils.dart';
import 'package:path/path.dart' as path;

/// Unit tests for how the desktop encode passes its filter graph to ffmpeg.
///
/// With Date Stamp on, the graph has one drawtext filter per date. Passed on
/// the command line it went over the Windows limit (32,767 characters) at
/// about 100 dates and ffmpeg never started (#76). It now goes in a file.
void main() {
  group('filterGraphOptionFromVersion', () {
    test('Ubuntu 24.04 ffmpeg 6.1.1 uses -filter_complex_script', () {
      expect(
        VideoUtils.filterGraphOptionFromVersion(_ubuntu611),
        FilterGraphOption.scriptFile,
      );
    });

    test('ffmpeg n8.0.1 (bundled up to 2.8.0) uses -/filter_complex', () {
      expect(
        VideoUtils.filterGraphOptionFromVersion(_bundled801),
        FilterGraphOption.optionFile,
      );
    });

    test('bundled ffmpeg n9.1 uses -/filter_complex', () {
      expect(
        VideoUtils.filterGraphOptionFromVersion(_bundled91),
        FilterGraphOption.optionFile,
      );
    });

    test('ffmpeg 9.0.1 uses -/filter_complex', () {
      expect(
        VideoUtils.filterGraphOptionFromVersion(_homebrew901),
        FilterGraphOption.optionFile,
      );
    });

    test('ffmpeg 7.0 (libavfilter 10) uses -/filter_complex', () {
      expect(
        VideoUtils.filterGraphOptionFromVersion(
          _versionOutput('7.0.2', lavfi: '10.  1.100'),
        ),
        FilterGraphOption.optionFile,
      );
    });

    test('ffmpeg 5.1 (libavfilter 8) uses -filter_complex_script', () {
      expect(
        VideoUtils.filterGraphOptionFromVersion(
          _versionOutput('5.1.6-0+deb12u1', lavfi: ' 8. 44.100'),
        ),
        FilterGraphOption.scriptFile,
      );
    });

    test('git builds are decided by libavfilter', () {
      expect(
        VideoUtils.filterGraphOptionFromVersion(
          _versionOutput('N-118896-g9f0970ee35-20250327', lavfi: '10.  9.100'),
        ),
        FilterGraphOption.optionFile,
      );
      expect(
        VideoUtils.filterGraphOptionFromVersion(
          _versionOutput('N-112345-gabcdef0123', lavfi: ' 9. 13.100'),
        ),
        FilterGraphOption.scriptFile,
      );
    });

    test('Windows line endings parse the same', () {
      expect(
        VideoUtils.filterGraphOptionFromVersion(
          _bundled801.replaceAll('\n', '\r\n'),
        ),
        FilterGraphOption.optionFile,
      );
      expect(
        VideoUtils.filterGraphOptionFromVersion(
          _ubuntu611.replaceAll('\n', '\r\n'),
        ),
        FilterGraphOption.scriptFile,
      );
    });

    test('without a libavfilter line the release number decides', () {
      expect(
        VideoUtils.filterGraphOptionFromVersion(
          'ffmpeg version n8.0.1 Copyright (c) 2000-2025 the FFmpeg developers',
        ),
        FilterGraphOption.optionFile,
      );
      expect(
        VideoUtils.filterGraphOptionFromVersion(
          'ffmpeg version 6.1.1-3ubuntu5 Copyright (c) 2000-2023',
        ),
        FilterGraphOption.scriptFile,
      );
    });

    test('unknown output keeps the graph inline', () {
      for (final output in <String?>[
        null,
        '',
        '   \n',
        'garbage',
        'ffmpeg: command not found',
        'ffmpeg version N-12345-gabcdef Copyright (c) 2000-2025',
        'libavfilter    xx. 1.100',
      ]) {
        expect(
          VideoUtils.filterGraphOptionFromVersion(output),
          FilterGraphOption.inline,
          reason: 'output: $output',
        );
      }
    });
  });

  group('filterGraphArgs', () {
    const graph = "[0]drawtext=text='Jan 01\\\\, 2024'[dt0]";
    const file = r'C:\Users\Zoë Smith\AppData\Local\Temp\graph.txt';

    test('ffmpeg 7.0 and newer get -/filter_complex with the file', () {
      expect(
        VideoUtils.filterGraphArgs(graph, FilterGraphOption.optionFile, file),
        ['-/filter_complex', file],
      );
    });

    test('ffmpeg 6.x and older get -filter_complex_script with the file', () {
      expect(
        VideoUtils.filterGraphArgs(graph, FilterGraphOption.scriptFile, file),
        ['-filter_complex_script', file],
      );
    });

    test('an unknown ffmpeg gets the graph inline', () {
      expect(
        VideoUtils.filterGraphArgs(graph, FilterGraphOption.inline, file),
        ['-filter_complex', graph],
      );
    });

    test('without a file the graph goes inline', () {
      for (final option in FilterGraphOption.values) {
        expect(VideoUtils.filterGraphArgs(graph, option, null), [
          '-filter_complex',
          graph,
        ], reason: option.name);
      }
    });
  });

  group('writeFilterGraphFile', () {
    late Directory dir;

    setUp(() async {
      final base = await Directory.systemTemp.createTemp('filter_graph_test');
      // Like a Windows user folder with a space and non-ASCII letters.
      dir = await Directory(path.join(base.path, 'Zoë Ångström')).create();
    });

    tearDown(() async {
      await dir.parent.delete(recursive: true);
    });

    test(
      'writes a 300-date graph byte for byte as UTF-8 without BOM',
      () async {
        final (graph, label) = _dateStampGraph(300);
        expect(label, 'dt299');
        // Far over the Windows command line limit.
        expect(graph.length, greaterThan(32767));

        final written = await VideoUtils.writeFilterGraphFile(graph, dir.path);
        expect(written, isNotNull);
        expect(path.dirname(written!), dir.path);
        final bytes = await File(written).readAsBytes();
        expect(bytes, utf8.encode(graph));
        expect(bytes.take(3), isNot([0xEF, 0xBB, 0xBF]));
      },
    );

    test('keeps non-ASCII text and escapes intact', () async {
      const graph =
          "[0]drawtext=fontfile='C\\:/Users/Zoë/font.ttf'"
          ":text='13 déc. 2024 \\\\: 午後'[dt0]";
      final written = await VideoUtils.writeFilterGraphFile(graph, dir.path);
      expect(await File(written!).readAsString(), graph);
    });

    test('each call gets its own file', () async {
      final a = await VideoUtils.writeFilterGraphFile('a', dir.path);
      final b = await VideoUtils.writeFilterGraphFile('b', dir.path);
      expect(a, isNot(b));
      expect(await File(a!).readAsString(), 'a');
      expect(await File(b!).readAsString(), 'b');
    });

    test('returns null when the folder cannot be written', () async {
      final missing = path.join(dir.path, 'missing', 'deeper');
      expect(await VideoUtils.writeFilterGraphFile('x', missing), isNull);
    });
  });

  group('dateStampDrawtextChain', () {
    test('builds the chained drawtext filters', () {
      final (graph, label) = VideoUtils.dateStampDrawtextChain(
        dateRanges: [
          (date: 'Jan 01, 2024', startFrame: 0, endFrame: 1),
          (date: "It's 12:30; a\\b", startFrame: 2, endFrame: 2),
        ],
        fontFilePath: r'C:\Users\Zoë\Temp\font.ttf',
        fontSize: 40,
        xExpr: 'W-tw-10',
        yExpr: 'H-th-20',
        fps: 2,
        inputLabel: '0',
      );
      expect(label, 'dt1');
      const common =
          ':fontsize=40:fontcolor=white:shadowcolor=black@0.54'
          ':shadowx=1:shadowy=1:box=1:boxcolor=black@0.5:boxborderw=4'
          ':x=W-tw-10:y=H-th-20';
      expect(
        graph,
        "[0]drawtext=fontfile='C\\:/Users/Zoë/Temp/font.ttf'"
        ":text='Jan 01, 2024'$common"
        ":enable='gte(t\\,0.000000)*lt(t\\,0.999999)'[dt0];"
        "[dt0]drawtext=fontfile='C\\:/Users/Zoë/Temp/font.ttf'"
        ":text='It\\'\\''s 12\\:30; a\\\\\\\\b'$common"
        ":enable='gte(t\\,0.999999)*lt(t\\,1.499999)'[dt1]",
      );
    });

    test('names the font by file name only when asked to', () {
      final (graph, _) = VideoUtils.dateStampDrawtextChain(
        dateRanges: [(date: 'Jan 01, 2024', startFrame: 0, endFrame: 0)],
        fontFilePath: 'agelapse_drawtext_font.ttf',
        fontSize: 40,
        xExpr: '10',
        yExpr: '20',
        fps: 1,
        inputLabel: '0',
      );
      expect(
        graph,
        "[0]drawtext=fontfile='agelapse_drawtext_font.ttf'"
        ":text='Jan 01, 2024':fontsize=40:fontcolor=white"
        ':shadowcolor=black@0.54:shadowx=1:shadowy=1:box=1'
        ':boxcolor=black@0.5:boxborderw=4:x=10:y=20'
        ":enable='gte(t\\,0.000000)*lt(t\\,0.999999)'[dt0]",
      );
    });
  });

  group('drawtextFontLocation', () {
    const fontName = 'agelapse_drawtext_font.ttf';

    test('Windows, bundled font under a non-ASCII user folder', () {
      for (final user in ['Zoë Smith', 'Зоя Смирнова', '山田太郎']) {
        final dir = 'C:\\Users\\$user\\AppData\\Local\\Temp\\date_stamps_1';
        final font = VideoUtils.drawtextFontLocation(
          '$dir\\$fontName',
          isWindows: true,
        );
        expect(font.fontFileArg, fontName, reason: user);
        expect(font.workingDirectory, dir, reason: user);
      }
    });

    test('Windows, custom font under a non-ASCII user folder', () {
      const dir = r'C:\Users\Zoë\Documents\AgeLapse\custom_fonts';
      final font = VideoUtils.drawtextFontLocation(
        '$dir\\CustomFont_1796503291322.ttf',
        isWindows: true,
      );
      expect(font.fontFileArg, 'CustomFont_1796503291322.ttf');
      expect(font.workingDirectory, dir);
    });

    test('Windows, ASCII path keeps the full path', () {
      const fontPath =
          r'C:\Users\runneradmin\AppData\Local\Temp\date_stamps_1'
          r'\agelapse_drawtext_font.ttf';
      final font = VideoUtils.drawtextFontLocation(fontPath, isWindows: true);
      expect(font.fontFileArg, fontPath);
      expect(font.workingDirectory, isNull);
    });

    test('Windows, a file name that is not plain ASCII keeps the path', () {
      const fontPath = r'C:\Users\Zoë\fonts\Schrift Grüße.ttf';
      final font = VideoUtils.drawtextFontLocation(fontPath, isWindows: true);
      expect(font.fontFileArg, fontPath);
      expect(font.workingDirectory, isNull);
    });

    test('macOS, Linux and mobile keep the full path', () {
      for (final fontPath in [
        '/Users/Zoë Smith/Library/Caches/date_stamps_1/$fontName',
        '/home/зоя/.cache/date_stamps_1/$fontName',
        '/var/mobile/Containers/Data/tmp/date_stamps_1/$fontName',
      ]) {
        final font = VideoUtils.drawtextFontLocation(
          fontPath,
          isWindows: false,
        );
        expect(font.fontFileArg, fontPath);
        expect(font.workingDirectory, isNull);
      }
    });
  });
}

/// A date stamp graph with [dates] dates, as the app builds it.
(String, String) _dateStampGraph(int dates) {
  final start = DateTime(2020, 1, 1);
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  return VideoUtils.dateStampDrawtextChain(
    dateRanges: [
      for (var i = 0; i < dates; i++)
        (
          date: () {
            final d = start.add(Duration(days: i));
            return '${months[d.month - 1]} ${d.day.toString().padLeft(2, '0')}'
                ', ${d.year}';
          }(),
          startFrame: i,
          endFrame: i,
        ),
    ],
    fontFilePath:
        r'C:\Users\Zoë Smith\AppData\Local\Temp\date_stamps_1796503291322'
        r'\agelapse_drawtext_font.ttf',
    fontSize: 130,
    xExpr: 'W-tw-77',
    yExpr: 'H-th-43',
    fps: 5,
    inputLabel: '0',
  );
}

String _versionOutput(String version, {required String lavfi}) =>
    'ffmpeg version $version Copyright (c) 2000-2024 the FFmpeg developers\n'
    'built with gcc 12 (Debian 12.2.0-14)\n'
    'configuration: --prefix=/usr --enable-gpl\n'
    'libavutil      58. 29.100 / 58. 29.100\n'
    'libavfilter    $lavfi / $lavfi\n'
    'libswscale      7.  5.100 /  7.  5.100\n';

const _ubuntu611 = '''
ffmpeg version 6.1.1-3ubuntu5 Copyright (c) 2000-2023 the FFmpeg developers
built with gcc 13 (Ubuntu 13.2.0-23ubuntu3)
configuration: --prefix=/usr --extra-version=3ubuntu5 --toolchain=hardened --libdir=/usr/lib/x86_64-linux-gnu --incdir=/usr/include/x86_64-linux-gnu --arch=amd64 --enable-gpl --disable-stripping --enable-libx264 --enable-shared
libavutil      58. 29.100 / 58. 29.100
libavcodec     60. 31.102 / 60. 31.102
libavformat    60. 16.100 / 60. 16.100
libavdevice    60.  3.100 / 60.  3.100
libavfilter     9. 12.100 /  9. 12.100
libswscale      7.  5.100 /  7.  5.100
libswresample   4. 12.100 /  4. 12.100
libpostproc    57.  3.100 / 57.  3.100
''';

const _bundled801 = '''
ffmpeg version n8.0.1 Copyright (c) 2000-2025 the FFmpeg developers
built with gcc 15.2.0 (Rev8, Built by MSYS2 project)
configuration: --enable-gpl --enable-version3 --enable-static --disable-shared --enable-libx264 --enable-libx265 --enable-libvpx --enable-libfreetype
libavutil      60.  8.100 / 60.  8.100
libavcodec     62. 11.100 / 62. 11.100
libavformat    62.  3.100 / 62.  3.100
libavdevice    62.  1.100 / 62.  1.100
libavfilter    11.  4.100 / 11.  4.100
libswscale      9.  1.100 /  9.  1.100
libswresample   6.  1.100 /  6.  1.100
''';

const _bundled91 = '''
ffmpeg version n9.1 Copyright (c) 2000-2026 the FFmpeg developers
built with gcc 16.2.0 (Rev1, Built by MSYS2 project)
configuration: --enable-gpl --enable-libx264 --enable-libx265 --enable-libvpx --enable-libfreetype
libavutil       61. 19.100 /  61. 19.100
libavcodec      63. 24.100 /  63. 24.100
libavformat     63. 16.100 /  63. 16.100
libavdevice     63.  5.100 /  63.  5.100
libavfilter     12.  8.100 /  12.  8.100
libswscale      10.  5.100 /  10.  5.100
libswresample    7.  6.100 /   7.  6.100
''';

const _homebrew901 = '''
ffmpeg version 9.0.1 Copyright (c) 2000-2026 the FFmpeg developers
built with Apple clang version 21.0.0 (clang-2100.1.1.101)
configuration: --prefix=/opt/homebrew/Cellar/ffmpeg/9.0.1 --enable-shared --enable-pthreads --enable-version3 --enable-gpl --enable-libx264
libavutil      61.  1.101 / 61.  1.101
libavcodec     63.  1.101 / 63.  1.101
libavformat    63.  1.101 / 63.  1.101
libavdevice    63.  1.101 / 63.  1.101
libavfilter    12.  1.101 / 12.  1.101
libswscale     10.  1.101 / 10.  1.101
libswresample   7.  1.101 /  7.  1.101

Exiting with exit code 0
''';
