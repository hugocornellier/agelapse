/// Renders date stamp texts and font paths with a real ffmpeg and checks
/// that drawtext draws exactly the text it was given.
///
/// Shared by `test/utils/drawtext_ffmpeg_render_test.dart` (Dart VM, any
/// ffmpeg it can find) and `ffmpeg_binary_test.dart` (the app's own ffmpeg
/// on each desktop platform). The file name has no `_test.dart` suffix so
/// `flutter test integration_test/` does not run it on its own.
///
/// How a text is checked: one frame of a solid color is rendered twice,
/// once with the graph the app builds (`text=<escaped text>`, through
/// [VideoUtils.dateStampDrawtextChain]) and once with the same drawtext
/// options but the text read verbatim from a file (`textfile=...` with
/// `expansion=none`, so no escaping is involved at all). The two encoded
/// frames must be byte-identical. The encode is deterministic (bitexact
/// flags, lossless or intra-only codecs), so equal input frames give equal
/// files and any difference in the drawn text (a missing or extra
/// character, trimmed spaces that change the box) gives different files.
///
/// With `sendcmd: true` the text goes the way of the sendcmd date stamp
/// ([VideoUtils.dateStampSendcmdGraph]): the graph's drawtext starts with
/// another text, and sendcmd sets the checked one from a commands file
/// written next to the font (so the file's path has the folder's
/// characters too) or in a folder of its own. If ffmpeg cannot open that
/// file the sendcmd filter fails to start and the check fails; if it reads
/// it wrongly, the frame shows the start text instead.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/utils/video_utils.dart';
import 'package:path/path.dart' as p;

/// Every kind of text a Date Stamp can show: the plain date formats, time
/// formats (the help text suggests `yyyy-MM-dd HH:mm` and
/// `h:mm a 'on' MMM d`), quoted literals with any character, and text in
/// other scripts.
const drawtextRenderTexts = <String>[
  'Jan 15, 2024',
  '2024-01-15',
  '01/15/2024',
  '12:30',
  '2024-01-15 14:45',
  '2:45 PM on Jan 5',
  "it's",
  "Jan 15 '24",
  '100%',
  '%{pts}',
  '%{localtime}',
  r'a\b',
  r'a\',
  r'\:',
  'a,b',
  'a;b',
  '[x]',
  'a=b',
  '{x}',
  '"q"',
  ' Jan 15 ',
  '  ',
  '15 янв. 2024',
  '2024年1月15日',
  '١٥ يناير ٢٠٢٤',
  '🎂 Jan 15',
  'Jan 15\n2024',
  "'\\''%{n}:,;[]=\"",
];

/// Folder names the font file is put in, one per check. Windows does not
/// allow `:` or `"` in a file name.
List<String> drawtextRenderFontDirs({required bool isWindows}) => [
  "it's",
  'two words',
  '[x]',
  'a,b',
  '100%',
  'a;b=c',
  '{x}',
  'Zoë',
  if (!isWindows) 'a:b',
  if (!isWindows) 'q"q',
];

/// Folder names the sendcmd commands file is put in, one per check. The
/// app writes that file to the system temp folder, which on Windows is in
/// the user's folder (and TMPDIR can name any folder elsewhere), so its
/// path can hold a user name with accents, another script, quotes, spaces
/// and the characters the filter graph syntax uses. Windows does not
/// allow `:`, `"` or `\` in a file name.
List<String> drawtextRenderCommandsDirs({required bool isWindows}) => [
  'Jürgen',
  '山田',
  "O'Brien",
  'John Smith',
  'a,b',
  'x;y',
  '[test]',
  '100%',
  'a&b',
  'q=1',
  '#1',
  if (!isWindows) 'a:b',
  if (!isWindows) 'q"q',
  if (!isWindows) r'a\b',
];

/// The (font folder, commands folder) pairs checked through sendcmd: each
/// commands folder with the font in a plain folder, and the non-ASCII ones
/// with the font in a non-ASCII folder too, as on Windows when the user
/// name is not ASCII (the app's font and its commands file are then both
/// under it, and ffmpeg runs in the font's folder).
List<({String? fontDir, String commandsDir})> drawtextRenderCommandsCases({
  required bool isWindows,
}) => [
  for (final d in drawtextRenderCommandsDirs(isWindows: isWindows))
    (fontDir: null, commandsDir: d),
  (fontDir: 'Zoë', commandsDir: 'Jürgen'),
  (fontDir: 'Zoë', commandsDir: '山田'),
];

/// The signature of [VideoUtils.dateStampDrawtextChain], so a check can
/// also run an older escaping for comparison.
typedef DrawtextChainBuilder =
    (String, String) Function({
      required List<({String date, int startFrame, int endFrame})> dateRanges,
      required String fontFilePath,
      required int fontSize,
      required String xExpr,
      required String yExpr,
      required int fps,
      required String inputLabel,
    });

enum DrawtextRoute {
  /// `-filter_complex <graph>` on the command line.
  inline,

  /// The graph in a file, the way the app passes it to this ffmpeg.
  file,
}

enum DrawtextOutcome {
  /// Drew exactly the text.
  ok,

  /// ffmpeg ran but drew something else.
  wrong,

  /// ffmpeg failed.
  failed,
}

class DrawtextRenderResult {
  DrawtextRenderResult(this.label, this.route, this.outcome, this.detail);

  final String label;
  final DrawtextRoute route;
  final DrawtextOutcome outcome;

  /// The short ffmpeg error for [DrawtextOutcome.failed].
  final String detail;

  @override
  String toString() =>
      '${outcome.name.padRight(6)} ${route.name.padRight(6)} $label'
      '${detail.isEmpty ? '' : '  ($detail)'}';
}

/// Shows a text on one log line.
String drawtextShow(String s) => jsonEncode(s);

class DrawtextRenderChecker {
  DrawtextRenderChecker({
    required this.ffmpeg,
    required this.workDir,
    required this.fontSourcePath,
  });

  final String ffmpeg;
  final String workDir;

  /// A TTF file; it is copied wherever a check needs it.
  final String fontSourcePath;

  late final FilterGraphOption graphOption;
  late final List<String> _encodeArgs;
  late final String _outExt;
  late final String _refDir;
  late final Uint8List _background;
  final Map<String, Uint8List> _references = {};
  var _n = 0;

  String get versionLine => _version.split('\n').first.trim();
  String _version = '';

  Future<void> setUp() async {
    await Directory(workDir).create(recursive: true);
    _version = (await _run(['-version'])).stdout;
    graphOption = VideoUtils.filterGraphOptionFromVersion(_version);
    final encoders = (await _run(['-hide_banner', '-encoders'])).stdout;
    final muxers = (await _run(['-hide_banner', '-muxers'])).stdout;
    bool has(String list, String name) =>
        RegExp('^ *[A-Z.]+ +$name ', multiLine: true).hasMatch(list);
    if (has(encoders, 'rawvideo') && has(muxers, 'rawvideo')) {
      _encodeArgs = ['-pix_fmt', 'rgb24', '-c:v', 'rawvideo', '-f', 'rawvideo'];
      _outExt = 'rgb';
    } else if (has(encoders, 'libx264') && has(muxers, 'mp4')) {
      _encodeArgs = [
        '-pix_fmt', 'yuv444p', '-c:v', 'libx264', '-qp', '0', //
        '-preset', 'ultrafast', '-threads', '1', '-f', 'mp4',
      ];
      _outExt = 'mp4';
    } else if (has(encoders, 'prores_ks') && has(muxers, 'mov')) {
      _encodeArgs = [
        '-c:v', 'prores_ks', '-profile:v', '4', '-qscale:v', '1', //
        '-f', 'mov',
      ];
      _outExt = 'mov';
    } else {
      throw StateError('$versionLine has no usable encoder');
    }
    _refDir = p.join(workDir, 'ref');
    await Directory(_refDir).create(recursive: true);
    await File(fontSourcePath).copy(p.join(_refDir, 'font.ttf'));
    final bg = await _render(['-filter_complex', '[0]null[dt0]'], _refDir);
    if (bg.bytes == null) throw StateError('background: ${bg.error}');
    _background = bg.bytes!;
  }

  /// Checks one [text] drawn with the font in a folder named [fontDir]
  /// (or a plain folder when null), the graph built by [chain] and passed
  /// by [route]. With [sendcmd], the commands file is written next to the
  /// font, or in a folder named [commandsDir] inside the font's folder.
  Future<DrawtextRenderResult> check({
    required String text,
    String? fontDir,
    String? commandsDir,
    required DrawtextChainBuilder chain,
    required DrawtextRoute route,
    bool sendcmd = false,
  }) async {
    if (commandsDir != null && !sendcmd) {
      throw ArgumentError('commandsDir needs sendcmd');
    }
    final label =
        (fontDir == null
            ? (commandsDir == null ? 'text ${drawtextShow(text)}' : '')
            : 'font dir ${drawtextShow(fontDir)}') +
        (commandsDir == null
            ? ''
            : '${fontDir == null ? '' : ', '}'
                  'commands dir ${drawtextShow(commandsDir)}') +
        (sendcmd ? ' (sendcmd)' : '');
    final reference = await _reference(text);
    final dir = p.join(workDir, 'c${_n++}', fontDir ?? 'plain');
    await Directory(dir).create(recursive: true);
    final fontPath = p.join(dir, 'font.ttf');
    await File(fontSourcePath).copy(fontPath);
    // The same steps as the app's date stamp encode.
    final font = VideoUtils.drawtextFontLocation(
      fontPath,
      isWindows: Platform.isWindows,
    );
    final dateRanges = [(date: text, startFrame: 0, endFrame: 0)];
    final String graph;
    final String outLabel;
    if (sendcmd) {
      final commandsFolder = p.absolute(
        commandsDir == null ? dir : p.join(dir, commandsDir),
      );
      await Directory(commandsFolder).create(recursive: true);
      final commandsFile = await VideoUtils.writeDateStampCommandsFile(
        VideoUtils.dateStampSendcmdCommands(dateRanges: dateRanges, fps: 1),
        commandsFolder,
      );
      if (commandsFile == null) throw StateError('commands file');
      // The file must really be in a folder with that name (no other
      // spelling of it), so ffmpeg has to open exactly this path.
      if (commandsDir != null &&
          (p.basename(p.dirname(commandsFile)) != commandsDir ||
              !await File(commandsFile).exists())) {
        throw StateError('commands file not in ${drawtextShow(commandsDir)}');
      }
      (graph, outLabel) = VideoUtils.dateStampSendcmdGraph(
        firstDate: text == _sendcmdStartText ? '$text.' : _sendcmdStartText,
        commandsFilePath: commandsFile,
        fontFilePath: font.fontFileArg,
        fontSize: 40,
        xExpr: '10',
        yExpr: '(H-th)/2',
        inputLabel: '0',
      );
    } else {
      (graph, outLabel) = chain(
        dateRanges: dateRanges,
        fontFilePath: font.fontFileArg,
        fontSize: 40,
        xExpr: '10',
        yExpr: '(H-th)/2',
        fps: 1,
        inputLabel: '0',
      );
      if (outLabel != 'dt0') throw StateError('label $outLabel');
    }
    final List<String> graphArgs;
    if (route == DrawtextRoute.inline) {
      graphArgs = ['-filter_complex', graph];
    } else {
      if (graphOption == FilterGraphOption.inline) {
        throw StateError('$versionLine: no graph file option');
      }
      final file = await VideoUtils.writeFilterGraphFile(graph, workDir);
      if (file == null) throw StateError('could not write the graph file');
      graphArgs = VideoUtils.filterGraphArgs(graph, graphOption, file);
    }
    final out = await _render(
      graphArgs,
      font.workingDirectory,
      outLabel: outLabel,
    );
    if (out.bytes == null) {
      return DrawtextRenderResult(
        label,
        route,
        DrawtextOutcome.failed,
        out.error,
      );
    }
    final same = _equal(out.bytes!, reference);
    return DrawtextRenderResult(
      label,
      route,
      same ? DrawtextOutcome.ok : DrawtextOutcome.wrong,
      '',
    );
  }

  /// Runs every [drawtextRenderCommandsCases] case through sendcmd on
  /// every route.
  Future<List<DrawtextRenderResult>> checkCommandsDirs() async {
    final results = <DrawtextRenderResult>[];
    for (final route in DrawtextRoute.values) {
      for (final c in drawtextRenderCommandsCases(
        isWindows: Platform.isWindows,
      )) {
        results.add(
          await check(
            text: 'Jan 15, 2024',
            fontDir: c.fontDir,
            commandsDir: c.commandsDir,
            chain: VideoUtils.dateStampDrawtextChain,
            route: route,
            sendcmd: true,
          ),
        );
      }
    }
    return results;
  }

  /// True when a render of [a] and of [b] gives different frames, and a
  /// render of [a] differs from the bare background: proves the comparison
  /// can see a one-character change.
  Future<bool> tellsApart(String a, String b) async {
    final ra = await _reference(a);
    final rb = await _reference(b);
    return !_equal(ra, rb) && !_equal(ra, _background);
  }

  Future<Uint8List> _reference(String text) async {
    final cached = _references[text];
    if (cached != null) return cached;
    final name = 'text${_references.length}.txt';
    await File(p.join(_refDir, name)).writeAsBytes(utf8.encode(text));
    const placeholder = 'AGELAPSEREFERENCETEXT';
    final (graph, _) = VideoUtils.dateStampDrawtextChain(
      dateRanges: [(date: placeholder, startFrame: 0, endFrame: 0)],
      fontFilePath: 'font.ttf',
      fontSize: 40,
      xExpr: '10',
      yExpr: '(H-th)/2',
      fps: 1,
      inputLabel: '0',
    );
    const textOption = ":text='$placeholder'";
    if (!graph.contains(textOption)) throw StateError('reference graph');
    final refGraph = graph.replaceFirst(
      textOption,
      ':textfile=$name:expansion=none',
    );
    final out = await _render(['-filter_complex', refGraph], _refDir);
    if (out.bytes == null) {
      throw StateError('reference for ${drawtextShow(text)}: ${out.error}');
    }
    return _references[text] = out.bytes!;
  }

  /// The text the sendcmd graph's drawtext starts with, replaced by the
  /// checked text through sendcmd.
  static const _sendcmdStartText = 'AGELAPSESTART';

  Future<({Uint8List? bytes, String error})> _render(
    List<String> graphArgs,
    String? workingDirectory, {
    String outLabel = 'dt0',
  }) async {
    final outPath = p.join(workDir, 'out${_n++}.$_outExt');
    final result = await _run([
      '-hide_banner', '-nostdin', '-loglevel', 'error', '-y', //
      '-f', 'lavfi', '-i', 'color=c=0x204060:s=480x160:r=1:d=1',
      ...graphArgs,
      '-map', '[$outLabel]', '-frames:v', '1', '-an',
      '-fflags', '+bitexact', '-flags', '+bitexact', '-map_metadata', '-1',
      ..._encodeArgs,
      outPath,
    ], workingDirectory: workingDirectory);
    final file = File(outPath);
    // drawtext logs this (and keeps its old text) when it rejects a command.
    if (result.exitCode != 0 ||
        !await file.exists() ||
        result.stderr.contains('Failed to process command')) {
      return (bytes: null, error: _shortError(result));
    }
    final bytes = await file.readAsBytes();
    await file.delete();
    return (bytes: bytes, error: '');
  }

  Future<({int exitCode, String stdout, String stderr})> _run(
    List<String> args, {
    String? workingDirectory,
  }) async {
    final proc = await Process.start(
      ffmpeg,
      args,
      workingDirectory: workingDirectory,
    );
    final out = proc.stdout.transform(utf8.decoder).join();
    final err = proc.stderr.transform(const Utf8Decoder(allowMalformed: true));
    final errText = err.join();
    final code = await proc.exitCode.timeout(
      const Duration(seconds: 60),
      onTimeout: () {
        proc.kill();
        return -1;
      },
    );
    return (exitCode: code, stdout: await out, stderr: await errText);
  }

  static String _shortError(({int exitCode, String stdout, String stderr}) r) {
    final lines = r.stderr
        .split(RegExp(r'\r?\n'))
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    final key = RegExp(
      r'no option|stray|error|invalid|unable|cannot|could not|not found|'
      r'no such|failed',
      caseSensitive: false,
    );
    final picked = lines.where(key.hasMatch).take(2).toList();
    final text = (picked.isEmpty ? lines.take(1) : picked)
        .map((l) => l.length > 100 ? '${l.substring(0, 100)}...' : l)
        .join(' | ');
    return 'exit ${r.exitCode}: $text';
  }

  static bool _equal(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
