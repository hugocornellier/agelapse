import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/services/frame_colour_service.dart';
import 'package:agelapse/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import '../../integration_test/drawtext_render_check.dart';

/// Encodes Date Stamp videos twice with a real ffmpeg, once with the
/// drawtext chain and once with the one drawtext driven by sendcmd, and
/// checks that every frame is identical: the same text on the same frames,
/// for every photos-per-second setting the app offers (1 to 120) and each
/// background layout (none, blurred, solid color).
///
/// Each video has the first and the last photo stamped, dates shared by
/// several photos, dates on a single photo, photos without a date between
/// them, and texts with every character the escaping handles. The frames
/// are also compared with an encode without a stamp: exactly the frames of
/// dated photos must differ from it, so a stamp drawn on no frame or on the
/// wrong ones cannot pass as equal.
///
/// The inputs, filter graphs, output rate and the options an older ffmpeg
/// needs are those of the app's desktop encode (the same builders); only the
/// encoder is replaced by a lossless or intra-only one that is deterministic,
/// and each frame is hashed: raw frames through framemd5 where this ffmpeg has
/// them, else each sample of an MP4 or MOV file (the bundled builds have
/// neither the raw encoder nor framemd5).
///
/// Uses the ffmpeg in AGELAPSE_TEST_FFMPEG, else the bundled binary on
/// macOS and Windows, else `ffmpeg` on the PATH on Linux. Skipped when it
/// has no sendcmd.
void main() {
  final ffmpeg = _findFfmpeg();
  final skip = ffmpeg == null ? 'no ffmpeg found' : _sendcmdSkip(ffmpeg);
  late Directory dir;
  late String fontPath;
  late FfmpegCapabilities capabilities;
  late _Hashing hashing;
  final frameDirs = <int, String>{};

  setUpAll(() async {
    if (skip != null) return;
    dir = await Directory.systemTemp.createTemp('agelapse_sendcmd_');
    fontPath = p.join(dir.path, 'font.ttf');
    await File(
      p.join('assets', 'fonts', 'Inter', 'Inter-Medium.ttf'),
    ).copy(fontPath);
    final version = await Process.run(ffmpeg!, ['-version']);
    final longHelp = FfmpegCapabilities.needsLongHelp('${version.stdout}')
        ? '${(await Process.run(ffmpeg, ['-hide_banner', '-h', 'long'])).stdout}'
        : null;
    capabilities = FfmpegCapabilities.from(
      versionOutput: '${version.stdout}',
      longHelp: longHelp,
    );
    hashing = await _Hashing.pick(ffmpeg);
    // ignore: avoid_print
    print(
      '${'${version.stdout}'.split('\n').first}; '
      '${capabilities.filterGraphOption.name}; '
      '${hashing.name}',
    );
  });

  tearDownAll(() async {
    if (skip != null) return;
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  /// [count] distinct, partly transparent photos (the solid color layout
  /// only applies to transparent frames), written once per count.
  Future<String> frames(int count) async {
    final existing = frameDirs[count];
    if (existing != null) return existing;
    final out = p.join(dir.path, 'frames$count');
    await Directory(out).create();
    // Drawn here rather than by an ffmpeg source filter: the bundled builds
    // only have the filters the app uses.
    for (var i = 0; i < count; i++) {
      final image = img.Image(width: 96, height: 64, numChannels: 4);
      for (var y = 0; y < 64; y++) {
        for (var x = 0; x < 96; x++) {
          image.setPixelRgba(
            x,
            y,
            (x * 2 + i * 37) & 255,
            (y * 3 + i * 11) & 255,
            (x + y + i * 59) & 255,
            179,
          );
        }
      }
      await File(
        p.join(out, '${(i + 1).toString().padLeft(5, '0')}.png'),
      ).writeAsBytes(img.encodePng(image));
    }
    return frameDirs[count] = out;
  }

  /// The concat list the app writes for [count] photos at [fps].
  Future<String> concatList(int count, int fps) async {
    final framesDir = await frames(count);
    final perFrame = (1.0 / fps).toStringAsFixed(6);
    final sb = StringBuffer();
    for (var i = 1; i <= count; i++) {
      final file = p
          .join(framesDir, '${i.toString().padLeft(5, '0')}.png')
          .replaceAll(r'\', '/')
          .replaceAll("'", r"'\''");
      sb.writeln("file '$file'");
      sb.writeln('duration $perFrame');
    }
    sb.writeln('duration $perFrame');
    final path = p.join(dir.path, 'list_${count}_$fps.txt');
    await File(path).writeAsString(sb.toString());
    return path;
  }

  /// The per-frame hashes of one encode, the way the app's desktop encode
  /// runs: [layout] picks the background, [stamp] the date stamp graph
  /// (null: no stamp).
  Future<List<String>> encode({
    required int count,
    required int fps,
    required _Layout layout,
    required DateStampOverlayInfo? stamp,
  }) async {
    final outFps = VideoUtils.outputFps(fps);
    final colorInput = layout == _Layout.color;
    final String? background = switch (layout) {
      _Layout.plain => null,
      _Layout.blur => VideoUtils.buildBlurFilter(64, 64),
      _Layout.color => '[0:v][1:v]overlay=shortest=1:format=gbrp[base]',
    };
    final chain = VideoUtils.buildFilterChain(
      colorOverlayFilter: background,
      dateStampOverlay: stamp,
      watermarkFilterPart: null,
      watermarkInputIndex: 0,
      pixelFormat: 'yuv420p',
      framesInput: colorInput ? 1 : 0,
      frames: const VideoFrames(),
      videoWidth: 96,
      videoHeight: 64,
    );
    final (:inputArgs, :graph) = capabilities.withSecondInput(
      chain.filterComplex,
      inputCount: colorInput ? 2 : 1,
      fps: fps,
    );
    final graphOption = capabilities.filterGraphOption;
    final map = chain.mapLabel;
    final outPath = p.join(dir.path, 'out.${hashing.ext}');
    String? graphFile;
    if (graphOption != FilterGraphOption.inline) {
      graphFile = await VideoUtils.writeFilterGraphFile(graph, dir.path);
    }
    try {
      final args = [
        '-hide_banner', '-nostdin', '-y', //
        if (colorInput) ...[
          '-f', 'lavfi', //
          '-i', VideoUtils.solidColorSource('#336699', 96, 64, fps),
        ],
        ...VideoUtils.framesInputArgs(fps),
        '-i', await concatList(count, fps),
        ...inputArgs,
        ...VideoUtils.filterGraphArgs(graph, graphOption, graphFile),
        '-map', map, ...capabilities.frameRateArgs(outFps),
        '-fflags', '+bitexact', '-flags', '+bitexact', '-map_metadata', '-1',
        ...hashing.outputArgs(outPath),
      ];
      final r = await Process.run(
        ffmpeg!,
        args,
        workingDirectory: stamp?.workingDirectory,
        stdoutEncoding: utf8,
        stderrEncoding: const Utf8Codec(allowMalformed: true),
      );
      final err = '${r.stderr}';
      if (r.exitCode != 0 ||
          err.contains('Failed to process command') ||
          err.contains('Error')) {
        throw StateError('ffmpeg exit ${r.exitCode}:\n$err');
      }
      return await hashing.frameHashes('${r.stdout}', outPath);
    } finally {
      if (graphFile != null) await File(graphFile).delete();
      final out = File(outPath);
      if (await out.exists()) await out.delete();
    }
  }

  /// Compares chain and sendcmd for [count] photos dated by [ranges].
  Future<void> compare({
    required int count,
    required int fps,
    required _Layout layout,
    required List<({String date, int startFrame, int endFrame})> ranges,
    String? commandsDir,
  }) async {
    final where =
        '$count photos at $fps/s, ${layout.name} layout'
        '${commandsDir == null ? '' : ', commands in ${jsonEncode(commandsDir)}'}';
    final inputLabel = layout == _Layout.plain ? '0:v' : 'base';
    const fontSize = 14;
    const xExpr = 'W-tw-4';
    const yExpr = 'H-th-4';
    final font = VideoUtils.drawtextFontLocation(
      fontPath,
      isWindows: Platform.isWindows,
    );
    final (chainGraph, chainLabel) = VideoUtils.dateStampDrawtextChain(
      dateRanges: ranges,
      fontFilePath: font.fontFileArg,
      fontSize: fontSize,
      xExpr: xExpr,
      yExpr: yExpr,
      fps: fps,
      inputLabel: inputLabel,
    );
    final commandsFolder = commandsDir == null
        ? dir.path
        : p.join(dir.path, 'cmd', commandsDir);
    await Directory(commandsFolder).create(recursive: true);
    final commandsFile = await VideoUtils.writeDateStampCommandsFile(
      VideoUtils.dateStampSendcmdCommands(dateRanges: ranges, fps: fps),
      commandsFolder,
    );
    if (commandsFile == null) throw StateError('commands file');
    if (commandsDir != null) {
      // ffmpeg must open exactly this path: the folder has that name.
      expect(p.basename(p.dirname(commandsFile)), commandsDir, reason: where);
    }
    try {
      final (sendcmdGraph, sendcmdLabel) = VideoUtils.dateStampSendcmdGraph(
        firstDate: ranges.first.date,
        commandsFilePath: commandsFile,
        fontFilePath: font.fontFileArg,
        fontSize: fontSize,
        xExpr: xExpr,
        yExpr: yExpr,
        inputLabel: inputLabel,
      );
      final viaChain = await encode(
        count: count,
        fps: fps,
        layout: layout,
        stamp: DateStampOverlayInfo(
          filterComplex: chainGraph,
          outputMapLabel: chainLabel,
          workingDirectory: font.workingDirectory,
        ),
      );
      final viaSendcmd = await encode(
        count: count,
        fps: fps,
        layout: layout,
        stamp: DateStampOverlayInfo(
          filterComplex: sendcmdGraph,
          outputMapLabel: sendcmdLabel,
          workingDirectory: font.workingDirectory,
          commandsFilePath: commandsFile,
        ),
      );
      final bare = await encode(
        count: count,
        fps: fps,
        layout: layout,
        stamp: null,
      );

      final perPhoto = VideoUtils.outputFps(fps) ~/ fps;
      expect(bare, hasLength(count * perPhoto), reason: where);
      expect(viaChain, hasLength(bare.length), reason: where);
      expect(viaSendcmd, hasLength(bare.length), reason: where);
      final dated = List.filled(count, false);
      for (final r in ranges) {
        for (var i = r.startFrame; i <= r.endFrame; i++) {
          dated[i] = true;
        }
      }
      for (var f = 0; f < bare.length; f++) {
        final photo = f ~/ perPhoto;
        expect(
          viaChain[f] != bare[f],
          dated[photo],
          reason: '$where: chain frame $f (photo $photo) stamped',
        );
        expect(
          viaSendcmd[f],
          viaChain[f],
          reason: '$where: sendcmd frame $f (photo $photo) as the chain',
        );
      }
    } finally {
      await File(commandsFile).delete();
    }
  }

  test(
    'sendcmd draws what the chain draws at every photos/s, '
    'with every background',
    () async {
      const count = 23;
      final ranges = _ranges(count, firstDated: true, lastDated: true);
      for (var fps = 1; fps <= 120; fps++) {
        for (final layout in _Layout.values) {
          await compare(count: count, fps: fps, layout: layout, ranges: ranges);
        }
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test(
    'sendcmd draws what the chain draws when the first and last photos '
    'have no date',
    () async {
      const count = 17;
      final ranges = _ranges(count, firstDated: false, lastDated: false);
      for (final fps in [1, 2, 3, 7, 9, 10, 14, 24, 30, 60, 120]) {
        for (final layout in _Layout.values) {
          await compare(count: count, fps: fps, layout: layout, ranges: ranges);
        }
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'sendcmd reads its commands file from folders with any name',
    () async {
      // A failure to open the file stops ffmpeg (sendcmd cannot start), and
      // a file read wrongly gives frames unlike the chain's.
      final dirs = drawtextRenderCommandsDirs(isWindows: Platform.isWindows);
      expect(dirs.where((d) => d.runes.any((c) => c > 127)), hasLength(2));
      const count = 9;
      final ranges = _ranges(count, firstDated: true, lastDated: true);
      var cases = 0;
      for (final commandsDir in dirs) {
        for (final fps in [3, 30]) {
          for (final layout in _Layout.values) {
            await compare(
              count: count,
              fps: fps,
              layout: layout,
              ranges: ranges,
              commandsDir: commandsDir,
            );
            cases++;
          }
        }
      }
      // ignore: avoid_print
      print(
        'commands dirs on ${Platform.operatingSystem}: ${dirs.length} '
        'folders, $cases identical encodes',
      );
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test(
    'sendcmd draws what the chain draws for a longer video',
    () async {
      const count = 400;
      final ranges = _ranges(count, firstDated: true, lastDated: true);
      for (final fps in [1, 3, 14, 30, 120]) {
        for (final layout in _Layout.values) {
          await compare(count: count, fps: fps, layout: layout, ranges: ranges);
        }
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );
}

enum _Layout { plain, blur, color }

/// How the frames of an encode are hashed.
class _Hashing {
  _Hashing._(this.name, this.ext, this._codecArgs);

  /// framemd5 of raw yuv420p frames where this ffmpeg has both; else each
  /// sample of a lossless intra-only libx264 MP4, or of a ProRes HQ MOV
  /// (every ProRes frame is intra, encoded on its own).
  static Future<_Hashing> pick(String ffmpeg) async {
    final encoders =
        '${(await Process.run(ffmpeg, ['-hide_banner', '-encoders'])).stdout}';
    final muxers =
        '${(await Process.run(ffmpeg, ['-hide_banner', '-muxers'])).stdout}';
    bool has(String list, String name) =>
        RegExp('^ *[A-Z.]+ +$name ', multiLine: true).hasMatch(list);
    if (has(encoders, 'rawvideo') && has(muxers, 'framemd5')) {
      return _Hashing._('framemd5', 'md5', [
        '-pix_fmt', 'yuv420p', '-c:v', 'rawvideo', //
      ]);
    }
    if (has(encoders, 'libx264') && has(muxers, 'mp4')) {
      return _Hashing._('libx264 lossless intra MP4 samples', 'mp4', [
        '-pix_fmt', 'yuv444p', '-c:v', 'libx264', '-qp', '0', //
        '-g', '1', '-preset', 'ultrafast', '-threads', '1', '-f', 'mp4',
      ]);
    }
    if (has(encoders, 'prores_ks') && has(muxers, 'mov')) {
      return _Hashing._('ProRes MOV samples', 'mov', [
        // Always 4:2:2 without alpha, like the app's yuv420p output: the
        // 4444 profile would keep the alpha of graphs that end in rgba.
        '-pix_fmt', 'yuv422p10le', '-c:v', 'prores_ks', '-profile:v', '3',
        '-qscale:v', '1', '-threads', '1', '-f', 'mov',
      ]);
    }
    throw StateError('$ffmpeg has no usable encoder');
  }

  final String name;
  final String ext;
  final List<String> _codecArgs;

  List<String> outputArgs(String outPath) => [
    ..._codecArgs,
    if (ext == 'md5') ...['-f', 'framemd5', '-'] else outPath,
  ];

  Future<List<String>> frameHashes(String stdout, String outPath) async {
    if (ext == 'md5') {
      return LineSplitter.split(stdout)
          .where((l) => l.isNotEmpty && !l.startsWith('#'))
          .map((l) => l.split(',').last.trim())
          .toList();
    }
    final bytes = await File(outPath).readAsBytes();
    return [
      for (final (offset, size) in _mp4Samples(bytes))
        base64.encode(_digest(bytes, offset, size)),
    ];
  }
}

/// A digest of bytes[offset, offset + size) and its length: FNV-1a in four
/// interleaved lanes, enough to tell frames apart in a test.
List<int> _digest(List<int> bytes, int offset, int size) {
  final lanes = [0x811c9dc5, 0x01000193, 0x12345678, 0x9abcdef0];
  for (var i = 0; i < size; i++) {
    final lane = i & 3;
    lanes[lane] = ((lanes[lane] ^ bytes[offset + i]) * 0x01000193) & 0xffffffff;
  }
  return [
    for (final l in lanes) ...[
      l >> 24,
      (l >> 16) & 255,
      (l >> 8) & 255,
      l & 255,
    ],
    size >> 24,
    (size >> 16) & 255,
    (size >> 8) & 255,
    size & 255,
  ];
}

/// The (offset, size) of every sample of the first video track of an MP4
/// or MOV file, from its sample tables (stsz, stsc, stco or co64).
List<(int, int)> _mp4Samples(Uint8List bytes) {
  const containers = {'moov', 'trak', 'mdia', 'minf', 'stbl'};
  final data = ByteData.sublistView(bytes);
  List<int>? sizes;
  List<(int, int)>? chunkRuns; // (first chunk, samples per chunk)
  List<int>? chunkOffsets;

  void walk(int start, int end) {
    var offset = start;
    while (offset + 8 <= end) {
      var size = data.getUint32(offset);
      var header = 8;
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
      } else if (type == 'stsz' && sizes == null) {
        final fixed = data.getUint32(body + 4);
        final n = data.getUint32(body + 8);
        sizes = [
          for (var i = 0; i < n; i++)
            fixed != 0 ? fixed : data.getUint32(body + 12 + i * 4),
        ];
      } else if (type == 'stsc' && chunkRuns == null) {
        final n = data.getUint32(body + 4);
        chunkRuns = [
          for (var i = 0; i < n; i++)
            (
              data.getUint32(body + 8 + i * 12),
              data.getUint32(body + 12 + i * 12),
            ),
        ];
      } else if (type == 'stco' && chunkOffsets == null) {
        final n = data.getUint32(body + 4);
        chunkOffsets = [
          for (var i = 0; i < n; i++) data.getUint32(body + 8 + i * 4),
        ];
      } else if (type == 'co64' && chunkOffsets == null) {
        final n = data.getUint32(body + 4);
        chunkOffsets = [
          for (var i = 0; i < n; i++) data.getUint64(body + 8 + i * 8),
        ];
      }
      offset += size;
    }
  }

  walk(0, bytes.length);
  if (sizes == null || chunkRuns == null || chunkOffsets == null) {
    throw StateError('no sample tables in the encoded file');
  }
  final samples = <(int, int)>[];
  var sample = 0;
  for (var c = 0; c < chunkOffsets!.length; c++) {
    final chunk = c + 1;
    var perChunk = 0;
    for (final (first, count) in chunkRuns!) {
      if (first <= chunk) perChunk = count;
    }
    var offset = chunkOffsets![c];
    for (var i = 0; i < perChunk && sample < sizes!.length; i++) {
      samples.add((offset, sizes![sample]));
      offset += sizes![sample];
      sample++;
    }
  }
  if (samples.length != sizes!.length) {
    throw StateError('${samples.length} of ${sizes!.length} samples found');
  }
  return samples;
}

/// Date ranges over [count] photos: runs of 1, 2, 3 and 5 photos sharing a
/// date, a photo without a date after every fourth run, and texts taken in
/// turn from every kind of Date Stamp text.
List<({String date, int startFrame, int endFrame})> _ranges(
  int count, {
  required bool firstDated,
  required bool lastDated,
}) {
  const runs = [1, 2, 1, 3, 1, 5];
  final ranges = <({String date, int startFrame, int endFrame})>[];
  var photo = firstDated ? 0 : 1;
  final last = lastDated ? count - 1 : count - 2;
  var n = 0;
  while (photo <= last) {
    final end = (photo + runs[n % runs.length] - 1).clamp(photo, last);
    final text = drawtextRenderTexts[n % drawtextRenderTexts.length];
    ranges.add((date: '$text #$n', startFrame: photo, endFrame: end));
    photo = end + 1;
    if (n % 4 == 3 && photo < last) photo++;
    n++;
  }
  return ranges;
}

/// Null when [ffmpeg] has sendcmd and drawtext, else why the tests are
/// skipped.
String? _sendcmdSkip(String ffmpeg) {
  final r = Process.runSync(ffmpeg, ['-hide_banner', '-filters']);
  final out = '${r.stdout}';
  if (r.exitCode != 0 ||
      !RegExp(r'^ *\S+ +drawtext ', multiLine: true).hasMatch(out)) {
    return '$ffmpeg has no drawtext filter';
  }
  if (!VideoUtils.ffmpegFiltersListSendcmd(out)) {
    return '$ffmpeg has no sendcmd filter';
  }
  return null;
}

String? _findFfmpeg() {
  final env = Platform.environment['AGELAPSE_TEST_FFMPEG'];
  if (env != null && env.isNotEmpty) return env;
  final bundled = Platform.isMacOS
      ? p.join('assets', 'ffmpeg', 'mac', 'ffmpeg')
      : Platform.isWindows
      ? p.join('assets', 'ffmpeg', 'windows', 'ffmpeg.exe')
      : null;
  if (bundled != null && File(bundled).existsSync()) return bundled;
  if (Platform.isLinux) {
    final r = Process.runSync('which', ['ffmpeg']);
    final path = '${r.stdout}'.trim();
    if (r.exitCode == 0 && path.isNotEmpty) return path;
  }
  return null;
}
