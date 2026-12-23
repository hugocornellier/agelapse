import 'dart:io';
import 'dart:math';

import 'package:agelapse/utils/video_utils.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit_config.dart';
import 'package:flutter_test/flutter_test.dart';

/// Unit tests for how the date stamp text and font path are escaped in the
/// drawtext filters.
///
/// A date stamp with a time format (`12:30`) failed every export: the colon
/// was escaped one level too deep and ffmpeg read it as an option separator.
/// The escaping is now one function per parser level; these tests pin its
/// output and decode it again with a copy of ffmpeg's parsers.
void main() {
  group('drawtextTextValue', () {
    // Each text with the exact value written into the graph.
    const table = <String, String>{
      // Plain dates: unchanged from before.
      'Jan 15, 2024': "'Jan 15, 2024'",
      '2024-01-15': "'2024-01-15'",
      '01/15/2024': "'01/15/2024'",
      // Time formats (yyyy-MM-dd HH:mm, h:mm a 'on' MMM d).
      '12:30': r"'12\:30'",
      '2024-01-05 14:45': r"'2024-01-05 14\:45'",
      '2:45 PM on Jan 5': r"'2\:45 PM on Jan 5'",
      "it's": r"'it\'\''s'",
      "Jan 15 '24": r"'Jan 15 \'\''24'",
      '100%': r"'100\\%'",
      '%{pts}': r"'\\%{pts}'",
      r'a\b': r"'a\\\\b'",
      r'a\': r"'a\\\\'",
      'a,b': "'a,b'",
      'a;b': "'a;b'",
      '[x]': "'[x]'",
      'a=b': "'a=b'",
      '"q"': r"""''\"'q'\"''""",
      ' Jan 15 ': r"'\ Jan 15\ '",
      '': "''",
      ' ': r"'\ '",
      '15 янв. 2024': "'15 янв. 2024'",
      '2024年1月15日': "'2024年1月15日'",
      '١٥ يناير ٢٠٢٤': "'١٥ يناير ٢٠٢٤'",
      '🎂 Jan 15': "'🎂 Jan 15'",
      'Jan 15\n2024': "'Jan 15\n2024'",
      '\tJan\t': "'\\\tJan\\\t'",
    };

    for (final MapEntry(key: text, value: expected) in table.entries) {
      test('${_show(text)} is written as ${_show(expected)}', () {
        expect(VideoUtils.drawtextTextValue(text), expected);
      });
    }

    test('every text in the table decodes back to itself', () {
      for (final text in table.keys) {
        expect(
          _decodeTextValue(VideoUtils.drawtextTextValue(text)),
          text,
          reason: _show(text),
        );
      }
    });

    test('a NUL character is dropped', () {
      expect(VideoUtils.drawtextTextValue('a\u0000b'), "'ab'");
    });
  });

  group('drawtextFontFileValue', () {
    const table = <String, String>{
      r'C:\Users\Zoë\Temp\font.ttf': r"'C\:/Users/Zoë/Temp/font.ttf'",
      'agelapse_drawtext_font.ttf': "'agelapse_drawtext_font.ttf'",
      r'C:\Users\O'
              "'"
              r'Brien\AppData\Local\Temp\font.ttf':
          r"'C\:/Users/O\'\''Brien/AppData/Local/Temp/font.ttf'",
      '/Users/Zoë Smith/Library/Caches/font.ttf':
          "'/Users/Zoë Smith/Library/Caches/font.ttf'",
      r'C:\Users\Jo [x]\font.ttf': r"'C\:/Users/Jo [x]/font.ttf'",
      r'C:\Users\Smith, Jo\font.ttf': r"'C\:/Users/Smith, Jo/font.ttf'",
      r'C:\Users\100%\font.ttf': r"'C\:/Users/100%/font.ttf'",
      '/home/a;b=c/font.ttf': "'/home/a;b=c/font.ttf'",
      '/home/{x}/font.ttf': "'/home/{x}/font.ttf'",
    };

    for (final MapEntry(key: fontPath, value: expected) in table.entries) {
      test('${_show(fontPath)} is written as ${_show(expected)}', () {
        expect(VideoUtils.drawtextFontFileValue(fontPath), expected);
        expect(_decodeOptionValue(expected), fontPath.replaceAll(r'\', '/'));
      });
    }
  });

  group('dateStampDrawtextChain', () {
    // Every character the escaping cares about, plus whitespace and
    // non-ASCII text.
    const alphabet = [
      r'\', "'", '"', ':', '%', '{', '}', ',', ';', '[', ']', '=', //
      ' ', '\t', '\n', '\r', 'a', '1', 'é', 'я', '日', '😀', //
    ];

    test('random texts and font paths decode back to themselves', () {
      final random = Random(20261206);
      for (var i = 0; i < 3000; i++) {
        String randomString() => [
          for (var n = random.nextInt(12); n > 0; n--)
            alphabet[random.nextInt(alphabet.length)],
        ].join();
        final text = randomString();
        final fontPath = '/fonts/${randomString()}/font.ttf';
        final (graph, _) = _chain([text], fontPath);
        final filters = _parseGraph(graph);
        expect(filters, hasLength(1));
        expect(filters.single.name, 'drawtext');
        expect(filters.single.options['text'], [
          _drawtextExpansionUndo(text),
        ], reason: _show(text));
        expect(_expand(filters.single.options['text']!.single), text);
        expect(filters.single.options['fontfile'], [
          fontPath.replaceAll(r'\', '/'),
        ], reason: _show(fontPath));
        expect(filters.single.options['fontsize'], ['40']);
        expect(filters.single.options['enable'], [
          r'gte(t,0.000000)*lt(t,0.999999)',
        ]);
      }
    });

    test('a chain of nasty dates keeps every filter apart', () {
      final dates = ['12:30', "it's", '100%', '[x];a,b', r'a\', '"q"', ' '];
      final (graph, label) = _chain(dates, r'C:\Users\Zoë\Temp\font.ttf');
      expect(label, 'dt${dates.length - 1}');
      final filters = _parseGraph(graph);
      expect(filters, hasLength(dates.length));
      for (var i = 0; i < dates.length; i++) {
        expect(filters[i].inputs, [i == 0 ? '0' : 'dt${i - 1}']);
        expect(filters[i].outputs, ['dt$i']);
        expect(_expand(filters[i].options['text']!.single), dates[i]);
        expect(filters[i].options['fontfile'], ['C:/Users/Zoë/Temp/font.ttf']);
      }
    });

    test('mobile: FFmpegKit hands the graph to ffmpeg unchanged', () {
      // On Android and iOS the command is one string, with the graph inside
      // "...", which FFmpegKit splits into arguments itself.
      final random = Random(7);
      const alphabet = [r'\', "'", '"', ':', '%', ' ', ';', 'a', 'é'];
      final texts = [
        '12:30',
        "it's",
        '"q"',
        r'a\"b',
        r'\"',
        '" "',
        "'\"'",
        for (var i = 0; i < 2000; i++)
          [
            for (var n = random.nextInt(10); n > 0; n--)
              alphabet[random.nextInt(alphabet.length)],
          ].join(),
      ];
      for (final text in texts) {
        final (graph, label) = _chain([
          text,
          'Jan 15, 2024',
        ], '/var/mobile/Containers/Data/tmp/date_stamps_1/font.ttf');
        final command =
            '-y -r 2 -f concat -safe 0 -i "/tmp/list.txt" '
            '-filter_complex "$graph" -map "[$label]" -c:v libx264 "/tmp/o.mp4"';
        final args = FFmpegKitConfig.parseArguments(command);
        expect(args, [
          '-y', '-r', '2', '-f', 'concat', '-safe', '0', '-i', //
          '/tmp/list.txt', '-filter_complex', graph, '-map', '[$label]',
          '-c:v', 'libx264', '/tmp/o.mp4',
        ], reason: _show(text));
      }
    });
  });

  group('date stamp through sendcmd', () {
    const alphabet = [
      r'\', "'", '"', ':', '%', '{', '}', ',', ';', '[', ']', '=', '#', //
      '-', ' ', '\t', '\n', '\r', '\f', 'a', '1', 'é', 'я', '日', '😀', //
    ];

    test('the filters list probe finds sendcmd only as a filter name', () {
      // Listing formats of ffmpeg 8.0 (two flag columns) and 6.1 (three).
      const v8 =
          'Filters:\n'
          '  T.. = Timeline support\n'
          '  .S. = Slice threading\n'
          ' T. drawtext          V->V       Draw text on top of video.\n'
          ' .. asendcmd          A->A       Send commands to filters.\n'
          ' .. sendcmd           V->V       Send commands to filters.\n';
      const v61 =
          'Filters:\n'
          '  ..C = Command support\n'
          ' T.C drawtext          V->V       Draw text on top of video.\n'
          ' ... sendcmd           V->V       Send commands to filters.\n';
      expect(VideoUtils.ffmpegFiltersListSendcmd(v8), isTrue);
      expect(VideoUtils.ffmpegFiltersListSendcmd(v61), isTrue);
      expect(
        VideoUtils.ffmpegFiltersListSendcmd(v8.replaceAll('\n', '\r\n')),
        isTrue,
      );
      // Builds without the filter: only names that contain the word, or a
      // description that mentions it.
      const without =
          'Filters:\n'
          ' T. drawtext          V->V       Draw text on top of video.\n'
          ' .. asendcmd          A->A       Send commands to filters.\n'
          ' .. zmq               V->V       Receive commands (like sendcmd).\n';
      expect(VideoUtils.ffmpegFiltersListSendcmd(without), isFalse);
      expect(VideoUtils.ffmpegFiltersListSendcmd(''), isFalse);
      expect(VideoUtils.ffmpegFiltersListSendcmd(null), isFalse);
    });

    test('each photo starts its date exactly, at every photos/s', () {
      for (var fps = 1; fps <= 120; fps++) {
        final outFps = VideoUtils.outputFps(fps);
        final perPhoto = outFps ~/ fps;
        expect(outFps % fps, 0, reason: 'fps $fps');
        // A frame's time as sendcmd sees it: its pts rescaled to
        // microseconds, rounded to nearest. Frames come at the photo rate
        // (plain and blur) or at the output rate (solid color).
        int frameMicros(int frame, int rate) =>
            (frame * 1000000 + rate ~/ 2) ~/ rate;
        expect(VideoUtils.dateStampBoundaryMicros(0, fps), 0);
        for (var k = 1; k <= 20000; k++) {
          final b = VideoUtils.dateStampBoundaryMicros(k, fps);
          final where = 'fps $fps, photo $k';
          // Photo k starts at frame k (photo rate) or k * perPhoto (output
          // rate); the frame before it belongs to photo k - 1. An interval
          // holds start <= t < end.
          expect(frameMicros(k - 1, fps) < b, isTrue, reason: where);
          expect(b <= frameMicros(k, fps), isTrue, reason: where);
          expect(
            frameMicros(k * perPhoto - 1, outFps) < b,
            isTrue,
            reason: where,
          );
          expect(b <= frameMicros(k * perPhoto, outFps), isTrue, reason: where);
        }
      }
    });

    test('every date decodes back to itself from the commands file', () {
      final random = Random(20261207);
      final texts = <String>[
        '12:30', "it's", "Jan 15 '24", '100%', '%{pts}', r'a\b', r'a\', //
        'a,b', 'a;b', '[x]', 'a=b', '"q"', ' Jan 15 ', '', ' ', '#1', //
        '1-2', '15 янв. 2024', '2024年1月15日', '🎂 Jan 15', 'Jan 15\n2024',
        '\tJan\t', 'a\u0000b',
        for (var i = 0; i < 3000; i++)
          [
            for (var n = random.nextInt(12); n > 0; n--)
              alphabet[random.nextInt(alphabet.length)],
          ].join(),
      ];
      const fps = 7;
      final ranges = [
        for (var i = 0; i < texts.length; i++)
          (date: texts[i], startFrame: 3 * i, endFrame: 3 * i + i % 3),
      ];
      final intervals = _parseSendcmd(
        VideoUtils.dateStampSendcmdCommands(dateRanges: ranges, fps: fps),
      );
      expect(intervals, hasLength(texts.length));
      for (var i = 0; i < texts.length; i++) {
        final interval = intervals[i];
        final range = ranges[i];
        final where = _show(texts[i]);
        expect(interval.start, _seconds(range.startFrame, fps), reason: where);
        expect(interval.end, _seconds(range.endFrame + 1, fps), reason: where);
        expect(interval.commands, hasLength(3), reason: where);
        final [reinit, enable, disable] = interval.commands;
        expect(
          (reinit.flags, reinit.target, reinit.command),
          ('enter', 'drawtext@ds', 'reinit'),
          reason: where,
        );
        // drawtext reinit reads its argument as an option string ('=' and
        // ':'), then expands the text.
        final options = _parseOptions(reinit.arg);
        expect(options.keys, ['text'], reason: where);
        expect(
          _expand(options['text']!.single),
          texts[i].replaceAll('\u0000', ''),
          reason: where,
        );
        expect(
          (enable.flags, enable.target, enable.command, enable.arg),
          ('enter', 'drawtext@ds', 'enable', '1'),
        );
        expect(
          (disable.flags, disable.target, disable.command, disable.arg),
          ('leave', 'drawtext@ds', 'enable', '0'),
        );
      }
    });

    test('the graph keeps the commands file and font paths whole', () {
      const paths = [
        '/tmp/agelapse_filtergraph_1_dates.txt',
        r'C:\Users\Zoë\AppData\Local\Temp\agelapse_filtergraph_1_dates.txt',
        r"C:\Users\O'Brien\Temp\agelapse_filtergraph_1_dates.txt",
        r'D:\Фото [1];a,b\Temp\agelapse_filtergraph_1_dates.txt',
        '/Users/ユーザー/it\'s "here"/100%/agelapse_filtergraph_1_dates.txt',
        ' /lead and trail/ ',
      ];
      const firstDate = "12:30 on it's 100%";
      for (final commandsPath in paths) {
        for (final fontPath in [
          r'C:\Windows\Fonts\arial.ttf',
          "/fonts/O'Brien: [1]/font.ttf",
        ]) {
          final (graph, label) = VideoUtils.dateStampSendcmdGraph(
            firstDate: firstDate,
            commandsFilePath: commandsPath,
            fontFilePath: fontPath,
            fontSize: 40,
            xExpr: 'W-tw-10',
            yExpr: 'H-th-20',
            inputLabel: 'base',
          );
          final where = _show(commandsPath);
          expect(label, 'ds');
          final filters = _parseGraph(graph);
          expect(filters, hasLength(2), reason: where);
          final sendcmd = filters.firstWhere((f) => f.name == 'sendcmd');
          final drawtext = filters.firstWhere((f) => f.name != 'sendcmd');
          expect(sendcmd.inputs, ['base'], reason: where);
          expect(sendcmd.outputs, ['dsc'], reason: where);
          expect(sendcmd.options, {
            'f': [commandsPath],
          }, reason: where);
          expect(drawtext.name, VideoUtils.dateStampDrawtextTarget);
          expect(drawtext.inputs, ['dsc']);
          expect(drawtext.outputs, ['ds']);
          expect(drawtext.options['fontfile'], [
            fontPath.replaceAll(r'\', '/'),
          ], reason: where);
          expect(_expand(drawtext.options['text']!.single), firstDate);
          // Hidden until the first date's interval enables it.
          expect(drawtext.options['enable'], ['0']);
        }
      }
    });

    test('the commands file is named like the filter graph files', () async {
      final dir = await Directory.systemTemp.createTemp('ds_cmds_test_');
      try {
        final path = await VideoUtils.writeDateStampCommandsFile(
          'x;\n',
          dir.path,
        );
        expect(path, isNotNull);
        expect(
          RegExp(r'agelapse_filtergraph_[^/\\]*\.txt$').hasMatch(path!),
          isTrue,
          reason: path,
        );
        expect(await File(path).readAsString(), 'x;\n');
        expect(
          await VideoUtils.writeDateStampCommandsFile(
            'x;\n',
            '${dir.path}/missing/dir',
          ),
          isNull,
        );
        expect(dir.listSync(), hasLength(1));
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });
}

String _seconds(int frame, int fps) {
  final micros = VideoUtils.dateStampBoundaryMicros(frame, fps);
  return '${micros ~/ 1000000}.${(micros % 1000000).toString().padLeft(6, '0')}';
}

typedef _SendcmdCommand = ({
  String flags,
  String target,
  String command,
  String arg,
});

typedef _Interval = ({
  String start,
  String end,
  List<_SendcmdCommand> commands,
});

/// A copy of libavfilter/f_sendcmd.c parse_intervals (the same in ffmpeg
/// 6.1, 8.0 and 9.1), keeping the interval times as written.
List<_Interval> _parseSendcmd(String file) {
  const spaces = ' \f\t\n\r';
  const delims = ' \f\t\n\r,;';
  final intervals = <_Interval>[];
  var p = 0;
  void skipSpaces() {
    while (p < file.length && spaces.contains(file[p])) {
      p++;
    }
  }

  while (true) {
    // skip_comments
    while (true) {
      skipSpaces();
      if (p < file.length && file[p] == '#') {
        while (p < file.length && file[p] != '\n') {
          p++;
        }
      } else {
        break;
      }
    }
    if (p >= file.length) break;
    final (interval, afterInterval) = _getToken(file, p, delims);
    p = afterInterval;
    final dash = interval.indexOf('-');
    expect(dash, greaterThan(0), reason: 'interval $interval');
    final commands = <_SendcmdCommand>[];
    while (p < file.length) {
      skipSpaces();
      expect(file[p], '[', reason: 'flags at $p');
      final close = file.indexOf(']', p);
      final flags = file.substring(p + 1, close);
      p = close + 1;
      skipSpaces();
      final (target, afterTarget) = _getToken(file, p, delims);
      p = afterTarget;
      skipSpaces();
      final (command, afterCommand) = _getToken(file, p, delims);
      p = afterCommand;
      skipSpaces();
      final (arg, afterArg) = _getToken(file, p, delims);
      p = afterArg;
      expect(target, isNotEmpty);
      expect(command, isNotEmpty);
      commands.add((flags: flags, target: target, command: command, arg: arg));
      skipSpaces();
      expect(
        p < file.length && (file[p] == ';' || file[p] == ','),
        isTrue,
        reason: 'separator after $command $arg',
      );
      if (file[p] == ';') break;
      p++;
    }
    expect(p < file.length && file[p] == ';', isTrue, reason: 'interval end');
    p++;
    intervals.add((
      start: interval.substring(0, dash),
      end: interval.substring(dash + 1),
      commands: commands,
    ));
  }
  return intervals;
}

(String, String) _chain(List<String> dates, String fontPath) =>
    VideoUtils.dateStampDrawtextChain(
      dateRanges: [
        for (var i = 0; i < dates.length; i++)
          (date: dates[i], startFrame: i, endFrame: i),
      ],
      fontFilePath: fontPath,
      fontSize: 40,
      xExpr: 'W-tw-10',
      yExpr: 'H-th-20',
      fps: 1,
      inputLabel: '0',
    );

String _show(String s) =>
    s.replaceAll('\n', r'\n').replaceAll('\t', r'\t').replaceAll('\r', r'\r');

// A copy of the ffmpeg parsers the graph goes through (libavutil/avstring.c
// av_get_token, libavfilter/graphparser.c parse_filter, libavutil/opt.c
// av_opt_get_key_value, and the drawtext text expansion), the same in
// ffmpeg 6.1, 8.0 and 9.1. They work on bytes, but every special character is
// ASCII and UTF-8 never uses ASCII bytes inside a multi-byte character, so
// working on UTF-16 code units gives the same result.

const _whitespace = ' \n\t\r';

/// av_get_token: reads one token from [s] at [pos] up to a character in
/// [term]. Returns the token and the position after it.
(String, int) _getToken(String s, int pos, String term) {
  final out = StringBuffer();
  var p = pos;
  while (p < s.length && _whitespace.contains(s[p])) {
    p++;
  }
  // Length of `out` up to the last escaped or quoted character: trailing
  // whitespace after it is trimmed.
  var end = 0;
  while (p < s.length && !term.contains(s[p])) {
    final c = s[p++];
    if (c == r'\' && p < s.length) {
      out.write(s[p++]);
      end = out.length;
    } else if (c == "'") {
      while (p < s.length && s[p] != "'") {
        out.write(s[p++]);
      }
      if (p < s.length) {
        p++;
        end = out.length;
      }
    } else {
      out.write(c);
    }
  }
  var token = out.toString();
  var len = token.length;
  while (len > end && _whitespace.contains(token[len - 1])) {
    len--;
  }
  token = token.substring(0, len);
  return (token, p);
}

typedef _Filter = ({
  List<String> inputs,
  String name,
  Map<String, List<String>> options,
  List<String> outputs,
});

(List<String>, int) _labels(String s, int pos) {
  final labels = <String>[];
  var p = pos;
  while (p < s.length && s[p] == '[') {
    final (name, next) = _getToken(s, p + 1, ']');
    expect(next < s.length && s[next] == ']', isTrue, reason: 'label at $p');
    labels.add(name);
    p = next + 1;
    while (p < s.length && _whitespace.contains(s[p])) {
      p++;
    }
  }
  return (labels, p);
}

List<_Filter> _parseGraph(String graph) {
  final filters = <_Filter>[];
  var p = 0;
  while (p < graph.length) {
    final (inputs, afterIn) = _labels(graph, p);
    final (name, afterName) = _getToken(graph, afterIn, '=,;[');
    expect(afterName < graph.length && graph[afterName] == '=', isTrue);
    final (args, afterArgs) = _getToken(graph, afterName + 1, '[],;');
    final (outputs, afterOut) = _labels(graph, afterArgs);
    filters.add((
      inputs: inputs,
      name: name,
      options: _parseOptions(args),
      outputs: outputs,
    ));
    p = afterOut;
    if (p < graph.length) {
      expect(graph[p], ';', reason: 'filter separator at $p');
      p++;
    }
  }
  return filters;
}

/// ff_filter_opt_parse with explicit keys: key=value pairs split by ':'.
Map<String, List<String>> _parseOptions(String args) {
  final options = <String, List<String>>{};
  var p = 0;
  while (p < args.length) {
    final keyStart = p;
    while (p < args.length && RegExp(r'[A-Za-z0-9_./-]').hasMatch(args[p])) {
      p++;
    }
    final key = args.substring(keyStart, p);
    expect(key, isNotEmpty, reason: 'No option name near ${args.substring(p)}');
    expect(args[p], '=', reason: 'No option name near ${args.substring(p)}');
    final (value, next) = _getToken(args, p + 1, ':');
    options.putIfAbsent(key, () => []).add(value);
    p = next < args.length ? next + 1 : next;
  }
  return options;
}

/// The value one `key=<value>` option gets from [quoted] after the graph and
/// option levels.
String _decodeOptionValue(String quoted) {
  final options = _parseOptions(_getToken('x=$quoted', 0, '[],;').$1);
  return options['x']!.single;
}

String _decodeTextValue(String quoted) => _expand(_decodeOptionValue(quoted));

/// drawtext text expansion (expansion=normal) for a text without `%{...}`.
String _expand(String text) {
  final out = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    if (text[i] == r'\' && i + 1 < text.length) {
      out.write(text[++i]);
    } else {
      expect(text[i], isNot('%'), reason: 'Stray % in ${_show(text)}');
      out.write(text[i]);
    }
  }
  return out.toString();
}

/// The text with drawtext's expansion escapes added (for comparing the
/// parsed option value directly).
String _drawtextExpansionUndo(String text) =>
    VideoUtils.drawtextExpansionEscape(text);
