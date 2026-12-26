import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max;

import 'package:flutter/foundation.dart' show visibleForTesting;
import '../models/video_background.dart';
import '../models/video_codec.dart';
import '../services/cancellation_token.dart';
import '../services/crash_loop_guard.dart';
import '../services/ffmpeg_process_manager.dart';
import '../services/frame_colour_service.dart';
import '../services/log_service.dart';
import '../services/video_compile_coordinator.dart';
import '../services/video_frame_check.dart';
import 'package:ffmpeg_kit_flutter_new/log.dart' as kitlog;

import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../utils/bundled_ffmpeg.dart';
import '../utils/platform_utils.dart';
import '../utils/settings_utils.dart';
import '../utils/utils.dart';
import '../utils/colour_profile.dart';
import '../utils/date_stamp_utils.dart';
import '../utils/capture_timezone.dart';
import '../services/custom_font_manager.dart';

import '../services/database_helper.dart';
import 'dir_utils.dart';
import 'gallery_utils.dart';

/// Data class for date stamp overlay filter info
class DateStampOverlayInfo {
  final String filterComplex;
  final List<String> pngInputPaths; // empty for drawtext mode
  final String? tempDir; // font temp dir if bundled font was extracted
  final String outputMapLabel;

  /// Folder ffmpeg must run in when the graph names the font by file name
  /// only; see [VideoUtils.drawtextFontLocation]. Null otherwise.
  final String? workingDirectory;

  /// The sendcmd commands file the graph reads (see
  /// [VideoUtils.dateStampSendcmdGraph]); null for the drawtext chain.
  /// Deleted with [tempDir] once the encode ends.
  final String? commandsFilePath;

  DateStampOverlayInfo({
    required this.filterComplex,
    this.pngInputPaths = const [],
    this.tempDir,
    required this.outputMapLabel,
    this.workingDirectory,
    this.commandsFilePath,
  });
}

/// What an FFmpeg encode reported, used to decide whether its output can be
/// published.
@visibleForTesting
class EncodeResult {
  const EncodeResult({
    required this.exitCode,
    required this.cancelled,
    this.expectedFrames = 0,
    this.lastFrame = 0,
    this.framesWritten = _unknown,
    this.suspectLine,
    this.failureMessage,
  });

  final int exitCode;
  final bool cancelled;

  /// What the user can do about a failed encode, if the FFmpeg of their
  /// system is the reason; see [FfmpegIssue].
  final String? failureMessage;

  /// Output frames the encode should produce; 0 if unknown.
  final int expectedFrames;

  /// Highest frame number FFmpeg reported; 0 if it reported none.
  final int lastFrame;

  /// Waits for FFmpeg's closing report, which can come after the exit code,
  /// and returns the number of frames in the file; null if there was none.
  /// Only for judging the hardware encoder: it never makes a video
  /// unpublishable.
  final Future<int?> Function() framesWritten;

  static Future<int?> _unknown() async => null;

  /// First log line showing the output can't be trusted despite exit code 0.
  final String? suspectLine;

  /// Whether the photos or the date stamp are to blame for [suspectLine].
  bool get failedOnInput =>
      exitCode == 0 &&
      suspectLine != null &&
      (suspectLine!.contains(EncodeMonitor.missingPhoto) ||
          suspectLine!.contains(EncodeMonitor.rejectedStamp));

  /// Whether FFmpeg reported far fewer frames than expected. The last
  /// progress line can trail the end slightly, and very short encodes may not
  /// report a count at all.
  bool get isFarTooShort =>
      expectedFrames >= 30 && lastFrame > 0 && lastFrame < expectedFrames * 0.9;

  /// Why [output] must not be published, or null if it can be.
  Future<String?> problemWith(File output) async {
    if (exitCode != 0) return 'FFmpeg exited with $exitCode';
    if (suspectLine != null) return 'FFmpeg reported: $suspectLine';
    if (!await output.exists() || await output.length() == 0) {
      return 'no output file';
    }
    if (isFarTooShort) return 'encoded $lastFrame of $expectedFrames frames';
    return null;
  }
}

/// Watches an encode's FFmpeg output for the frame count and for messages
/// that make the output untrustworthy even when FFmpeg exits with 0.
@visibleForTesting
class EncodeMonitor {
  EncodeMonitor({
    required int inputFrames,
    required int inputFps,
    this.systemFfmpeg = false,
    this.ffmpegVersion,
  }) : expectedFrames = inputFps > 0
           ? inputFrames * VideoUtils.outputFps(inputFps) ~/ inputFps
           : 0;

  /// Whether the encode runs an FFmpeg that AgeLapse does not ship.
  final bool systemFfmpeg;
  final String? ffmpegVersion;

  final int expectedFrames;
  int lastFrame = 0;
  int? framesWritten;
  String? suspectLine;
  DateTime _lastLineAt = DateTime.now();
  FfmpegIssue? ffmpegIssue;

  static final RegExp _frame = RegExp(r'frame=\s*(\d+)');

  // A frame disappeared while the concat demuxer was reading it.
  static const missingPhoto = 'Impossible to open';

  // drawtext rejected a date stamp command from sendcmd and kept drawing the
  // previous date.
  static const rejectedStamp = 'Failed to process command';

  static const List<String> _suspectMessages = [
    // iOS invalidated the VideoToolbox session mid-encode (the app went to
    // the background) and FFmpeg restarted it; timestamps after a restart
    // have been seen going backwards.
    'VT session restarted',
    'Non-monotonous DTS',
    'Non-monotonic DTS',
    missingPhoto,
    rejectedStamp,
  ];

  void onLine(String line) {
    _lastLineAt = DateTime.now();
    final match = _frame.firstMatch(line);
    if (match != null) {
      final frame = int.tryParse(match.group(1)!);
      if (frame != null && frame > lastFrame) lastFrame = frame;
      // Every FFmpeg since 4.4 marks its closing report with this L.
      if (line.contains('Lsize=')) framesWritten = frame;
    }
    if (systemFfmpeg) ffmpegIssue ??= FfmpegIssue.fromLogLine(line);
    if (suspectLine == null) {
      for (final message in _suspectMessages) {
        if (line.contains(message)) {
          suspectLine = line.trim();
          break;
        }
      }
    }
  }

  /// Waits for FFmpeg's closing report, which FFmpegKit can deliver after the
  /// session's return code. Gives up when no line arrives for [quiet].
  Future<int?> waitForClosingReport({
    Duration quiet = const Duration(seconds: 2),
  }) async {
    _lastLineAt = DateTime.now();
    while (framesWritten == null &&
        DateTime.now().difference(_lastLineAt) < quiet) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return framesWritten;
  }

  EncodeResult result({
    required int exitCode,
    required bool cancelled,
    Future<int?> Function()? framesWritten,
  }) => EncodeResult(
    exitCode: exitCode,
    cancelled: cancelled,
    expectedFrames: expectedFrames,
    lastFrame: lastFrame,
    framesWritten: framesWritten ?? EncodeResult._unknown,
    suspectLine: suspectLine,
    failureMessage: exitCode == 0
        ? null
        : ffmpegIssue?.message(version: ffmpegVersion),
  );
}

/// One finished encode and what is needed to judge the encoder's work.
class _EncodeTry {
  _EncodeTry(this.result, {required this.handed, required this.time});

  final EncodeResult result;

  /// Frames FFmpeg handed to the encoder; null if it did not say.
  final int? handed;

  final Duration time;

  late final Future<int?> framesWritten = result.framesWritten();

  /// Frames the encoder was given and did not return; null if unknown. No
  /// encoder returns more than it was given, so then [handed] is wrong.
  late final Future<int?> lostFrames = framesWritten.then(
    (written) => written == null || handed == null || written > handed!
        ? null
        : handed! - written,
  );
}

/// The frames of one encode, and what is wrong with them, if anything.
typedef _FrameCounts = ({int? written, int? pictures, String? fault});

/// Why the ffmpeg of the user's system could not make a video, as opposed to a
/// problem with the photos, the settings or the disk.
///
/// Only Linux outside the Flatpak runs an ffmpeg that AgeLapse does not ship,
/// so only there can it be missing, broken, too old, or built without
/// something a video needs.
@visibleForTesting
enum FfmpegIssueKind { notFound, cannotRun, noEncoder, noFilter, noOption }

@visibleForTesting
class FfmpegIssue {
  const FfmpegIssue(this.kind, [this.detail = '']);

  final FfmpegIssueKind kind;

  /// The encoder, filter, option or library that is missing.
  final String detail;

  static final List<(RegExp, FfmpegIssueKind)> _logLines = [
    // The same words in every FFmpeg from 4.4 to 9.1.
    (RegExp(r"Unknown encoder '([^']+)'"), FfmpegIssueKind.noEncoder),
    (RegExp(r"No such filter: '([^']+)'"), FfmpegIssueKind.noFilter),
    (RegExp(r"Unrecognized option '([^']+)'"), FfmpegIssueKind.noOption),
    // From the system's loader, when ffmpeg and its libraries do not match.
    (
      RegExp(r'error while loading shared libraries: ([^:]+)'),
      FfmpegIssueKind.cannotRun,
    ),
    (
      RegExp(r'symbol lookup error: (?:[^:]*/)?([^:/]+):'),
      FfmpegIssueKind.cannotRun,
    ),
    (RegExp(r"version `([^']+)' not found"), FfmpegIssueKind.cannotRun),
  ];

  /// The problem that [line] of ffmpeg's output reports, if any.
  static FfmpegIssue? fromLogLine(String line) {
    for (final (pattern, kind) in _logLines) {
      final match = pattern.firstMatch(line);
      if (match != null) return FfmpegIssue(kind, match.group(1)!);
    }
    return null;
  }

  /// The problem behind a Linux [errorCode] from starting ffmpeg, if it is
  /// one of ffmpeg itself. [exists] is whether the executable is there: the
  /// same code also stands for a missing working directory.
  static FfmpegIssue? fromStartError(int errorCode, {required bool exists}) {
    const noEntry = 2, noPermission = 13;
    return switch (errorCode) {
      noEntry when !exists => const FfmpegIssue(FfmpegIssueKind.notFound),
      noPermission => const FfmpegIssue(
        FfmpegIssueKind.cannotRun,
        'no permission',
      ),
      _ => null,
    };
  }

  /// What to tell the user, without a full stop at the end. [version] is the
  /// ffmpeg's version, if known.
  String message({String? version}) {
    // Some builds put a whole sentence there.
    final name = version == null || version.length > 24
        ? 'FFmpeg'
        : 'FFmpeg $version';
    return switch (kind) {
      FfmpegIssueKind.notFound =>
        'FFmpeg is not installed. Install the "ffmpeg" package of your '
            'system and try again',
      FfmpegIssueKind.cannotRun =>
        'the FFmpeg of your system does not start ($detail). '
            'Install its "ffmpeg" package again',
      FfmpegIssueKind.noEncoder =>
        'the $name of your system cannot write this codec. '
            'Install a full FFmpeg, one with $detail',
      FfmpegIssueKind.noFilter when detail == 'drawtext' =>
        'the $name of your system cannot draw text. Install a full FFmpeg '
            'or turn off the date stamp',
      FfmpegIssueKind.noFilter || FfmpegIssueKind.noOption =>
        'the $name of your system has no $detail. AgeLapse needs a full '
            'FFmpeg, version ${FfmpegCapabilities.oldestTested} or newer',
    };
  }
}

/// What the ffmpeg executable of a desktop encode can do, read from the
/// executable itself.
///
/// The ffmpeg the app comes with is known. On Linux the app uses the system's
/// when its own is missing (ARM) or does not start, and that one can be any
/// version.
class FfmpegCapabilities {
  const FfmpegCapabilities({
    this.version,
    this.filterGraphOption = FilterGraphOption.inline,
    this.hasFpsMode = true,
    this.cutsFirstPhoto = false,
    this.mixesIn10Bit = false,
    this.unpremultiplies = false,
  });

  /// The FFmpeg in the iOS app.
  static const FfmpegCapabilities ios = FfmpegCapabilities(
    mixesIn10Bit: true,
    unpremultiplies: true,
  );

  /// The oldest FFmpeg that the videos are checked with.
  static const String oldestTested = '4.4';

  /// The version ffmpeg prints, such as `6.1.1`; null if unknown.
  final String? version;

  final FilterGraphOption filterGraphOption;

  /// Whether the frame rate mode is set with `-fps_mode` (5.1 and newer).
  /// Before that it is `-vsync`, which FFmpeg 9 no longer has.
  final bool hasFpsMode;

  /// Whether a photo that is the command's only input stream gets too few
  /// frames; see [withSecondInput].
  final bool cutsFirstPhoto;

  /// Whether `overlay` can mix in 10 bit without halving the colours, its
  /// `yuv444p10` mode. FFmpeg has it since 6.1.
  final bool mixesIn10Bit;

  /// Whether the colours of a transparent picture can be multiplied by its
  /// transparency and divided by it again, with an `overlay` in between that
  /// sees it on the frames. FFmpeg's does since 9.0, and has `unknown` as a
  /// value of its `alpha` option since then.
  final bool unpremultiplies;

  /// Reads the output of `ffmpeg -version` and, for [hasFpsMode], of
  /// `ffmpeg -h long`; for the overlays, of `-h filter=overlay` and
  /// `-h filter=unpremultiply`. Each is null if ffmpeg could not be asked.
  ///
  /// The library version decides where it can: every build prints it,
  /// including git builds that have no release number. With no version at all
  /// the ffmpeg is taken for a current one.
  factory FfmpegCapabilities.from({
    String? versionOutput,
    String? longHelp,
    String? overlayHelp,
    String? unpremultiplyHelp,
  }) {
    final lavfi = _libavfilterVersion(versionOutput);
    final versionMatch = RegExp(
      r'^ffmpeg version (?:n?(\d+(?:\.\d+)+)|(\S+))',
      multiLine: true,
    ).firstMatch(versionOutput ?? '');
    return FfmpegCapabilities(
      version: versionMatch?.group(1) ?? versionMatch?.group(2),
      filterGraphOption: VideoUtils.filterGraphOptionFromVersion(versionOutput),
      hasFpsMode: longHelp != null
          ? RegExp(r'^\s*-fps_mode\b', multiLine: true).hasMatch(longHelp)
          // libavfilter 8.44 is FFmpeg 5.1.
          : lavfi == null || !lavfi.isBefore(8, 44),
      // libavfilter 9 is FFmpeg 6.0.
      cutsFirstPhoto: lavfi != null && lavfi.isBefore(9, 0),
      mixesIn10Bit: _hasOption(overlayHelp, 'yuv444p10'),
      unpremultiplies:
          _hasOption(overlayHelp, 'unknown') &&
          _hasOption(unpremultiplyHelp, 'inplace'),
    );
  }

  /// Whether [versionOutput] leaves open if ffmpeg has `-fps_mode`: 5.0 and
  /// 5.1 have the same major version, and so do the git builds between them.
  static bool needsLongHelp(String? versionOutput) {
    final lavfi = _libavfilterVersion(versionOutput);
    return lavfi == null || lavfi.isBefore(9, 0);
  }

  /// Whether [help], what ffmpeg prints about a filter, lists [option].
  static bool _hasOption(String? help, String option) =>
      RegExp('^\\s+$option\\s', multiLine: true).hasMatch(help ?? '');

  static _LibraryVersion? _libavfilterVersion(String? versionOutput) {
    final match = RegExp(
      r'^\s*libavfilter\s+(\d+)\.\s*(\d+)\.',
      multiLine: true,
    ).firstMatch(versionOutput ?? '');
    if (match == null) return null;
    return _LibraryVersion(
      int.parse(match.group(1)!),
      int.parse(match.group(2)!),
    );
  }

  /// The output options for a constant rate of [outFps] frames per second.
  List<String> frameRateArgs(int outFps) => [
    hasFpsMode ? '-fps_mode' : '-vsync',
    'cfr',
    '-r',
    '$outFps',
  ];

  /// The input arguments to add behind the [inputCount] inputs of a command
  /// at [fps] photos per second, and [graph] with that input connected.
  /// Nothing is added, and the graph is unchanged, unless the ffmpeg needs it.
  ///
  /// Below 10 photos per second each photo is repeated up to the output rate.
  /// Before 6.0, FFmpeg took a frame to last a single output frame whenever
  /// the filter graph had exactly one input (fftools/ffmpeg.c,
  /// `ost->source_index`; changed by FFmpeg commit bda06c60fe). The first
  /// photo was then one output frame short, and a second and last photo could
  /// be cut to two frames. With a second input, such as a watermark, FFmpeg
  /// goes by the frame rate of the photos. The one added here is a single tiny
  /// picture that the graph throws away.
  ({List<String> inputArgs, String graph}) withSecondInput(
    String graph, {
    required int inputCount,
    required int fps,
  }) {
    final repeatsPhotos = VideoUtils.outputFps(fps) != fps;
    if (!cutsFirstPhoto || inputCount != 1 || !repeatsPhotos) {
      return (inputArgs: const [], graph: graph);
    }
    return (
      inputArgs: ['-f', 'lavfi', '-i', 'nullsrc=s=16x16:r=$fps:d=${1 / fps}'],
      graph: '$graph;[1:v]nullsink',
    );
  }
}

class _LibraryVersion {
  const _LibraryVersion(this.major, this.minor);

  final int major;
  final int minor;

  bool isBefore(int otherMajor, int otherMinor) =>
      major < otherMajor || (major == otherMajor && minor < otherMinor);
}

/// Result of building an FFmpeg filter chain for video compilation.
class FilterChainResult {
  /// Raw filter_complex expression (without `-filter_complex` flag or quotes).
  final String filterComplex;

  /// Stream label for `-map`, e.g. `[vout]`.
  final String mapLabel;

  const FilterChainResult({
    required this.filterComplex,
    required this.mapLabel,
  });
}

/// How a desktop encode hands its filter graph to the ffmpeg executable.
///
/// The date stamp adds one drawtext filter per date, so the graph grows with
/// the project. Passed inline it hits the OS command line limit (Windows
/// caps the whole command at 32,767 characters, about 100 dates), and ffmpeg
/// never starts. Passing it in a file has no such limit.
enum FilterGraphOption {
  /// `-filter_complex <graph>`: the graph on the command line. Used when
  /// ffmpeg's version is unknown.
  inline,

  /// `-filter_complex_script <file>`: ffmpeg 6.x and older. Deprecated in
  /// 7.0 and removed in 9.0.
  scriptFile,

  /// `-/filter_complex <file>`: ffmpeg 7.0 and newer.
  optionFile,
}

class VideoUtils {
  static int currentFrame = 1;

  /// Picks how to pass a filter graph to the ffmpeg that printed
  /// [versionOutput] (the output of `ffmpeg -version`).
  ///
  /// Decided by the libavfilter major version, which every build prints,
  /// including git builds whose version string (`N-12345-gabcdef`) has no
  /// release number: libavfilter 10 shipped with ffmpeg 7.0. Falls back to
  /// the `ffmpeg version` line, then to [FilterGraphOption.inline] when
  /// neither can be read.
  @visibleForTesting
  static FilterGraphOption filterGraphOptionFromVersion(String? versionOutput) {
    if (versionOutput == null) return FilterGraphOption.inline;
    final lavfi = RegExp(
      r'^\s*libavfilter\s+(\d+)\.',
      multiLine: true,
    ).firstMatch(versionOutput);
    if (lavfi != null) {
      final major = int.tryParse(lavfi.group(1)!);
      if (major != null) {
        return major >= 10
            ? FilterGraphOption.optionFile
            : FilterGraphOption.scriptFile;
      }
    }
    final release = RegExp(
      r'^ffmpeg version n?(\d+)\.\d',
      multiLine: true,
    ).firstMatch(versionOutput);
    if (release != null) {
      final major = int.tryParse(release.group(1)!);
      if (major != null) {
        return major >= 7
            ? FilterGraphOption.optionFile
            : FilterGraphOption.scriptFile;
      }
    }
    return FilterGraphOption.inline;
  }

  /// The ffmpeg arguments that pass [graph] using [option]. [graphFilePath]
  /// is the file holding [graph]; without it the graph goes inline.
  @visibleForTesting
  static List<String> filterGraphArgs(
    String graph,
    FilterGraphOption option,
    String? graphFilePath,
  ) {
    if (graphFilePath == null) return ['-filter_complex', graph];
    switch (option) {
      case FilterGraphOption.inline:
        return ['-filter_complex', graph];
      case FilterGraphOption.scriptFile:
        return ['-filter_complex_script', graphFilePath];
      case FilterGraphOption.optionFile:
        return ['-/filter_complex', graphFilePath];
    }
  }

  /// Writes [graph] to a new file in [dir] (UTF-8, no BOM, nothing added)
  /// and returns its path, or null if it could not be written.
  @visibleForTesting
  static Future<String?> writeFilterGraphFile(String graph, String dir) async {
    final file = File(
      path.join(
        dir,
        'agelapse_filtergraph_${DateTime.now().microsecondsSinceEpoch}.txt',
      ),
    );
    try {
      await file.writeAsString(graph, flush: true);
      return file.path;
    } catch (e) {
      LogService.instance.log("[VIDEO] Could not write filter graph file: $e");
      await _deleteQuietly(file.path);
      return null;
    }
  }

  /// [FfmpegCapabilities] per ffmpeg executable, probed once.
  static final Map<String, FfmpegCapabilities> _ffmpegCapabilities = {};

  /// The key of [ffmpegExe] in what is remembered about executables. It is
  /// another one once the file is replaced: a system's ffmpeg can be updated
  /// while the app runs. Null, and nothing to remember, if the file is not
  /// known (a system without `which`).
  @visibleForTesting
  static Future<String?> ffmpegKey(String ffmpegExe) async {
    final stat = await FileStat.stat(ffmpegExe);
    if (stat.type == FileSystemEntityType.notFound) return null;
    return '$ffmpegExe|${stat.modified.millisecondsSinceEpoch}|${stat.size}';
  }

  /// What [ffmpegExe] can do. Asks it the first time.
  static Future<FfmpegCapabilities> _ffmpegCapabilitiesOf(
    String ffmpegExe,
  ) async {
    final key = await ffmpegKey(ffmpegExe);
    final cached = _ffmpegCapabilities[key];
    if (cached != null) return cached;
    final versionOutput = await _askFfmpeg(ffmpegExe, ['-version']);
    final capabilities = FfmpegCapabilities.from(
      versionOutput: versionOutput,
      longHelp:
          versionOutput != null &&
              FfmpegCapabilities.needsLongHelp(versionOutput)
          ? await _askFfmpeg(ffmpegExe, ['-h', 'long'])
          : null,
      overlayHelp: await _askFfmpeg(ffmpegExe, ['-h', 'filter=overlay']),
      unpremultiplyHelp: await _askFfmpeg(ffmpegExe, [
        '-h',
        'filter=unpremultiply',
      ]),
    );
    LogService.instance.log(
      "[VIDEO] ${versionOutput?.split('\n').first.trim() ?? 'ffmpeg version unknown'}; "
      "filter graph passed as ${capabilities.filterGraphOption.name}, "
      "${capabilities.hasFpsMode ? '-fps_mode' : '-vsync'}"
      "${capabilities.cutsFirstPhoto ? ', needs a second input' : ''}, "
      "overlays ${capabilities.mixesIn10Bit ? 'up to 10 bit' : 'in 8 bit'}"
      "${capabilities.unpremultiplies ? ', also on transparent photos' : ''}",
    );
    // An unreadable probe is retried next compile.
    if (key != null &&
        capabilities.filterGraphOption != FilterGraphOption.inline) {
      _ffmpegCapabilities[key] = capabilities;
    }
    return capabilities;
  }

  /// The [exitCode] of a process, once what it wrote is read to the end
  /// ([output]). The exit can be reported before the last lines, and those say
  /// why an encode failed. Waits no longer than [limit] for them.
  @visibleForTesting
  static Future<int> exitCodeOnceRead(
    Future<int> exitCode,
    Future<void> output, {
    Duration limit = const Duration(seconds: 5),
  }) async {
    final code = await exitCode;
    await output.timeout(limit, onTimeout: () {});
    return code;
  }

  /// What [ffmpegExe] prints for [args], or null if it fails.
  static Future<String?> _askFfmpeg(String ffmpegExe, List<String> args) async {
    try {
      final proc = await Process.start(ffmpegExe, ['-hide_banner', ...args]);
      final stdoutText = proc.stdout.transform(utf8.decoder).join();
      unawaited(proc.stderr.drain<void>());
      final code = await proc.exitCode.timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          proc.kill();
          return -1;
        },
      );
      if (code == 0) return await stdoutText;
      LogService.instance.log(
        "[VIDEO] ffmpeg ${args.join(' ')} exited with $code",
      );
    } catch (e) {
      LogService.instance.log("[VIDEO] ffmpeg ${args.join(' ')} failed: $e");
    }
    return null;
  }

  // Minimum output fps to ensure broad player/browser compatibility.
  // Videos below ~10fps can cause jittery playback in VLC, seeking issues
  // in QuickTime, and hardware decoder quirks in some browsers.
  static const int _minOutputFps = 10;

  /// Calculates the output fps for video encoding from [inputFps], the
  /// photos-per-second setting.
  ///
  /// At or above [_minOutputFps] every photo is one frame, so the output rate
  /// is the setting itself. Below it each photo is repeated to reach the
  /// floor, and the output rate is the smallest multiple of [inputFps] that
  /// is at least [_minOutputFps], so every photo gets the same whole number
  /// of frames: 3 photos/s becomes 12 fps with 4 frames per photo, not 10 fps
  /// with a 3-3-4 pattern.
  static int outputFps(int inputFps) {
    if (inputFps <= 0) return _minOutputFps;
    if (inputFps >= _minOutputFps) return inputFps;
    final int framesPerPhoto = (_minOutputFps + inputFps - 1) ~/ inputFps;
    return inputFps * framesPerPhoto;
  }

  /// The lavfi input that lies behind transparent photos: a plain [hexColor]
  /// picture for each photo, at [fps] photos per second.
  ///
  /// Not at [outputFps]: the overlay ends with the photos (`shortest=1`), and
  /// the last photo is one input picture at its start time. With more pictures
  /// than photos, the video ended one output frame into the last photo below
  /// 10 photos/s. One picture per photo leaves the repeating to the output's
  /// `-fps_mode cfr`, as in a video without a background.
  ///
  /// With [in10Bit] the picture is small, as [buildSolidFilter] stretches it,
  /// and in RGB. FFmpeg would hand over 8 bit YUV, where most colours are
  /// already a little off.
  @visibleForTesting
  static String solidColorSource(
    String hexColor,
    int width,
    int height,
    int fps, {
    bool in10Bit = false,
  }) {
    final size = in10Bit ? '64x64' : '${width}x$height';
    return 'color=c=${hexColor.replaceFirst('#', '0x')}:s=$size:r=$fps'
        '${in10Bit ? ',format=gbrp' : ''}';
  }

  /// Formats [seconds] for an FFmpeg `enable` expression, truncated (not
  /// rounded) to microseconds. Frame timestamps are exact multiples of 1/fps;
  /// rounding a boundary up past the frame it belongs to (2/3 s would become
  /// "0.666667") pushes that frame into the previous window.
  @visibleForTesting
  static String formatFilterSeconds(double seconds) =>
      ((seconds * 1e6).floor() / 1e6).toStringAsFixed(6);

  /// `enable` expression selecting the frames of photos [startFrame] through
  /// [endFrame] (inclusive) at [fps] photos per second.
  ///
  /// Each boundary sits half a microsecond before the exact photo start, so a
  /// frame whose timestamp comes out one rounding error below k/fps (FFmpeg
  /// computes it as pts * (1/fps) in doubles; 49 * (1/49) is 0.999...) still
  /// lands in its own window. The previous photo's frames are a full 1/fps
  /// earlier, so they never reach it.
  @visibleForTesting
  static String dateStampEnableExpr({
    required int startFrame,
    required int endFrame,
    required int fps,
  }) {
    const double margin = 0.5e-6;
    final double startSec = startFrame == 0 ? 0 : startFrame / fps - margin;
    final String start = formatFilterSeconds(startSec);
    final String end = formatFilterSeconds((endFrame + 1) / fps - margin);
    return 'gte(t\\,$start)*lt(t\\,$end)';
  }

  /// How the drawtext filter should name the font at [fontFilePath], and the
  /// folder ffmpeg must then run in (null: wherever it is started).
  ///
  /// On Windows, ffmpeg's freetype opens the font with the ANSI fopen, so a
  /// path with non-ASCII letters (a user folder like C:\Users\Zoë) is not
  /// found and the encode fails. There the font is named by its file name
  /// and ffmpeg runs in its folder, so no non-ASCII path reaches freetype.
  /// Every other case keeps the full path, as before.
  @visibleForTesting
  static ({String fontFileArg, String? workingDirectory}) drawtextFontLocation(
    String fontFilePath, {
    required bool isWindows,
  }) {
    if (isWindows && fontFilePath.codeUnits.any((c) => c > 0x7F)) {
      final name = path.windows.basename(fontFilePath);
      if (RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(name)) {
        return (
          fontFileArg: name,
          workingDirectory: path.windows.dirname(fontFilePath),
        );
      }
    }
    return (fontFileArg: fontFilePath, workingDirectory: null);
  }

  // Escaping for the drawtext values in the date stamp graph.
  //
  // A text reaches the screen through three parsers, each with its own
  // escaping (ffmpeg-filters, "Notes on filtergraph escaping", and the
  // drawtext "Text expansion" section). They undo the escaping in this
  // order, so it is applied in the reverse one:
  //   2. the filter graph: av_get_token with the separators [],; reads
  //      the whole option string of a filter;
  //   1. the filter options: av_get_token with the separator : reads each
  //      option value;
  //   0. drawtext's text expansion (expansion=normal, the default).
  // av_get_token (ffmpeg-utils, "Quoting and escaping") keeps anything
  // between '' literally, takes the character after a \ literally, and
  // trims unescaped leading and trailing whitespace. The graph reaches
  // the parser byte for byte whether it is passed inline, in a
  // -/filter_complex file or in a -filter_complex_script file. On mobile
  // it goes through FFmpegKit's command tokenizer first; see
  // [filterGraphQuote].

  static bool _isFfmpegWhitespace(int c) =>
      c == 0x20 || c == 0x0A || c == 0x09 || c == 0x0D;

  /// Level 0: escapes [text] for drawtext's text expansion, where a `\`
  /// makes the next character literal and a `%` starts a `%{...}` sequence
  /// (a lone `%` fails the encode with "Stray %"). Both are written with
  /// a `\` in front, so the text is drawn verbatim.
  @visibleForTesting
  static String drawtextExpansionEscape(String text) =>
      text.replaceAllMapped(RegExp(r'[\\%]'), (m) => '\\${m[0]}');

  /// Level 1: escapes [value] as one filter option value. `\`, `'` and `:`
  /// (the option separator) get a `\` in front, and so does leading and
  /// trailing whitespace, which would otherwise be trimmed.
  @visibleForTesting
  static String filterOptionEscape(String value) {
    var start = 0;
    var end = value.length;
    while (start < end && _isFfmpegWhitespace(value.codeUnitAt(start))) {
      start++;
    }
    while (end > start && _isFfmpegWhitespace(value.codeUnitAt(end - 1))) {
      end--;
    }
    final out = StringBuffer();
    for (var i = 0; i < value.length; i++) {
      final c = value.codeUnitAt(i);
      if (i < start ||
          i >= end ||
          c == 0x5C /* \ */ ||
          c == 0x27 /* ' */ ||
          c == 0x3A /* : */ ) {
        out.write(r'\');
      }
      out.writeCharCode(c);
    }
    return out.toString();
  }

  /// Level 2: quotes [value] for the filter graph. Inside `'...'` every
  /// character is literal, `[],;` and `\` included. A `'` cannot be quoted,
  /// so it closes the quote, is written as `\'` and the quote reopens.
  ///
  /// A `"` is written the same way, as `'\"'`. The graph means the same
  /// to ffmpeg, and on mobile, where the whole command is one string that
  /// FFmpegKit's tokenizer splits, the graph sits inside `"..."`: that
  /// tokenizer drops a `"` unless a `\` precedes it, and changes nothing
  /// else inside double quotes. So no character of the graph is lost there.
  @visibleForTesting
  static String filterGraphQuote(String value) {
    final quoted = value.replaceAll("'", r"'\''").replaceAll('"', r"""'\"'""");
    return "'$quoted'";
  }

  /// The drawtext `text` value that draws [text] exactly as given.
  /// NUL characters are dropped: ffmpeg reads the graph as a C string.
  @visibleForTesting
  static String drawtextTextValue(String text) => filterGraphQuote(
    filterOptionEscape(drawtextExpansionEscape(text.replaceAll('\u0000', ''))),
  );

  /// The drawtext `fontfile` value for [fontPath]. Windows backslashes
  /// become `/`, which Windows accepts as well. The font path is not
  /// subject to text expansion.
  @visibleForTesting
  static String drawtextFontFileValue(String fontPath) =>
      filterGraphQuote(filterOptionEscape(fontPath.replaceAll(r'\', '/')));

  /// Builds the date stamp's chained drawtext filters, one per date range,
  /// starting from [inputLabel]. Returns the graph and its output label.
  @visibleForTesting
  static (String, String) dateStampDrawtextChain({
    required List<({String date, int startFrame, int endFrame})> dateRanges,
    required String fontFilePath,
    required int fontSize,
    required String xExpr,
    required String yExpr,
    required int fps,
    required String inputLabel,
  }) {
    final fontOption = drawtextFontFileValue(fontFilePath);

    // Build chained drawtext filters: one per date range with enable expressions.
    // Each drawtext renders text for its time window. This uses zero extra inputs
    // (unlike the old overlay approach) while correctly showing per-frame dates.
    final filterParts = <String>[];
    String currentLabel = inputLabel;

    for (int i = 0; i < dateRanges.length; i++) {
      final range = dateRanges[i];
      final enableExpr = dateStampEnableExpr(
        startFrame: range.startFrame,
        endFrame: range.endFrame,
        fps: fps,
      );

      final nextLabel = 'dt$i';
      filterParts.add(
        '[$currentLabel]drawtext='
        'fontfile=$fontOption'
        ':text=${drawtextTextValue(range.date)}'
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

  // The sendcmd route: one drawtext whose text the sendcmd filter changes at
  // each date, read from a commands file. The chain above adds one drawtext
  // per date and every frame passes through all of them, so its cost grows
  // with dates times frames, and past a few thousand dates ffmpeg runs for
  // many minutes or crashes. The sendcmd graph has two filters whatever the
  // number of dates. Used only where ffmpeg lists sendcmd; see
  // [ffmpegFiltersListSendcmd].
  //
  // How the commands file is read (libavfilter/f_sendcmd.c, the same in
  // ffmpeg 6.1, 8.0 and 9.1):
  //   S. each interval is "START-END [flags] target command arg, ...;".
  //      START and END go through av_parse_time as durations; target,
  //      command and arg are each read with av_get_token, ending at
  //      whitespace , or ;. Commands with [enter] run on the first frame
  //      inside [START, END) and [leave] on the first frame after it;
  //      intervals are visited in START order, so one interval's [leave]
  //      runs before the next one's [enter] on the same frame.
  //   1. drawtext's "reinit" command reads its arg with
  //      av_set_options_string: av_get_token with the separator : reads
  //      each option value, as for options in the graph.
  //   0. reinit runs drawtext's init again with the new text (text
  //      expansion and, where ffmpeg has it, bidi shaping), exactly as the
  //      chain's drawtext does at start-up, then config_input.
  // So the text is escaped for levels 0 and 1 as in the chain and quoted
  // for level S with [filterGraphQuote], since av_get_token reads level S
  // as it reads level 2.

  /// Instance name of the one drawtext in the sendcmd graph, the target of
  /// every command.
  static const String dateStampDrawtextTarget = 'drawtext@ds';

  /// True if [filtersOutput] (the output of `ffmpeg -filters`) lists the
  /// sendcmd filter. Null (the probe failed) means false.
  @visibleForTesting
  static bool ffmpegFiltersListSendcmd(String? filtersOutput) =>
      ffmpegFilterNames(filtersOutput).contains('sendcmd');

  /// The filters in [filtersOutput], the output of `ffmpeg -filters`.
  @visibleForTesting
  static Set<String> ffmpegFilterNames(String? filtersOutput) => {
    for (final line in const LineSplitter().convert(filtersOutput ?? ''))
      if (line.trim().split(RegExp(r'\s+')) case [_, final name, _, ...]) name,
  };

  /// Start of photo [photoIndex]'s window in the sendcmd intervals, in
  /// microseconds: half an output frame before the photo's first frame
  /// (0 for the first photo).
  ///
  /// drawtext sees each photo once, at exactly photoIndex/fps. The nearest
  /// frame of another photo is at least a whole output frame away, so a
  /// frame time rounded to the microsecond (sendcmd compares
  /// av_rescale_q(pts) against these) never crosses a boundary.
  @visibleForTesting
  static int dateStampBoundaryMicros(int photoIndex, int fps) {
    if (photoIndex <= 0) return 0;
    final int outFps = outputFps(fps);
    final int framesPerPhoto = outFps ~/ fps;
    return (1000000 * (2 * framesPerPhoto * photoIndex - 1)) ~/ (2 * outFps);
  }

  static String _sendcmdSeconds(int micros) =>
      '${micros ~/ 1000000}.${(micros % 1000000).toString().padLeft(6, '0')}';

  /// The drawtext reinit argument that sets the text to [text], quoted for
  /// the commands file.
  @visibleForTesting
  static String dateStampReinitArg(String text) => filterGraphQuote(
    'text=${filterOptionEscape(drawtextExpansionEscape(text.replaceAll('\u0000', '')))}',
  );

  /// The sendcmd commands file for [dateRanges]: one interval per range,
  /// which sets the drawtext's text and enables it, and disables it after
  /// the range. Frames outside every range (photos without a date) are
  /// drawn without a stamp, as in the chain.
  @visibleForTesting
  static String dateStampSendcmdCommands({
    required List<({String date, int startFrame, int endFrame})> dateRanges,
    required int fps,
  }) {
    const t = dateStampDrawtextTarget;
    final sb = StringBuffer();
    for (final range in dateRanges) {
      final start = _sendcmdSeconds(
        dateStampBoundaryMicros(range.startFrame, fps),
      );
      final end = _sendcmdSeconds(
        dateStampBoundaryMicros(range.endFrame + 1, fps),
      );
      sb.write(
        '$start-$end '
        '[enter] $t reinit ${dateStampReinitArg(range.date)}, '
        '[enter] $t enable 1, '
        '[leave] $t enable 0;\n',
      );
    }
    return sb.toString();
  }

  /// The date stamp graph for the sendcmd route, starting from
  /// [inputLabel]: sendcmd reads [commandsFilePath] and drives one
  /// drawtext, which starts disabled with [firstDate]'s text and the same
  /// options as each drawtext of [dateStampDrawtextChain]. Returns the graph
  /// and its output label.
  ///
  /// The drawtext is written first so it is created first: when several
  /// frames are waiting (ffmpeg can queue them behind an overlay), ffmpeg
  /// runs the filter created first among those ready, so drawtext draws
  /// each frame before sendcmd sends the next frame's commands.
  @visibleForTesting
  static (String, String) dateStampSendcmdGraph({
    required String firstDate,
    required String commandsFilePath,
    required String fontFilePath,
    required int fontSize,
    required String xExpr,
    required String yExpr,
    required String inputLabel,
  }) {
    const outLabel = 'ds';
    final graph =
        '[dsc]$dateStampDrawtextTarget='
        'fontfile=${drawtextFontFileValue(fontFilePath)}'
        ':text=${drawtextTextValue(firstDate)}'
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
        ':enable=0'
        '[$outLabel];'
        '[$inputLabel]sendcmd='
        'f=${filterGraphQuote(filterOptionEscape(commandsFilePath))}'
        '[dsc]';
    return (graph, outLabel);
  }

  /// Writes [commands] to a new file in [dir] named like the filter graph
  /// files, so the same leftover checks cover it, and returns its path, or
  /// null if it could not be written.
  @visibleForTesting
  static Future<String?> writeDateStampCommandsFile(
    String commands,
    String dir,
  ) async {
    final file = File(
      path.join(
        dir,
        'agelapse_filtergraph_${DateTime.now().microsecondsSinceEpoch}_dates.txt',
      ),
    );
    try {
      await file.writeAsString(commands, flush: true);
      return file.path;
    } catch (e) {
      LogService.instance.log("[VIDEO] Could not write date commands file: $e");
      await _deleteQuietly(file.path);
      return null;
    }
  }

  /// Called before each desktop encode with its date stamp (null when off)
  /// and its job, so a test can break or cancel that encode. Null in the
  /// app.
  @visibleForTesting
  static Future<void> Function(DateStampOverlayInfo? overlay, CompileJob job)?
  debugBeforeDesktopEncode;

  /// Called with each finished encode's encoder and file, before the file is
  /// checked, so a test can damage it. Null in the app.
  @visibleForTesting
  static Future<void> Function(String encoder, File output)? debugAfterEncode;

  /// The filters of each ffmpeg executable, probed once.
  static final Map<String, Set<String>> _ffmpegFilters = {};

  /// Whether [ffmpegExe] has [filter]. Runs `ffmpeg -filters` the first time;
  /// if that fails the answer is no, and the probe runs again next time.
  static Future<bool> _ffmpegHas(String ffmpegExe, String filter) async {
    final key = await ffmpegKey(ffmpegExe);
    final cached = _ffmpegFilters[key];
    if (cached != null) return cached.contains(filter);
    final output = await _askFfmpeg(ffmpegExe, ['-filters']);
    final filters = ffmpegFilterNames(output);
    final has = filters.contains(filter);
    LogService.instance.log(
      "[VIDEO] ffmpeg filters probe: "
      "${output == null ? 'failed' : '${has ? '' : 'no '}$filter'}",
    );
    if (key != null && output != null) _ffmpegFilters[key] = filters;
    return has;
  }

  /// Calculates Gaussian blur sigma based on video height and optional
  /// [strength] multiplier.  Produces ~20 at 1080p, ~40 at 4K with the
  /// default strength of 1.0.  Clamped to [1, 100].
  @visibleForTesting
  static int blurSigma(int videoHeight, {double strength = 1.0}) =>
      (videoHeight / 54 * strength).round().clamp(1, 100);

  /// How many of the [size] pixels along one side the blurred background is
  /// made from, and how many those become when zoomed in by [zoom]. The rest is
  /// never scaled: FFmpeg refuses a picture as large as 8K at 3x.
  ///
  /// The scaler looks at neighbouring pixels, so the cut has 4 more on each
  /// side than end up in the picture. Both numbers are odd or even like [size],
  /// which keeps the middle of the photo in the middle.
  @visibleForTesting
  static (int cut, int zoomed) blurZoomSizes(int size, double zoom) {
    const margin = 4;
    final hidden = ((size - size / zoom) / 2).round();
    final int cut = size - 2 * max(0, hidden - margin);
    return (cut, size + 2 * ((cut * zoom - size) / 2).round());
  }

  /// Builds the FFmpeg filter for blurred background.
  /// Splits input, scales up the middle of the background copy by [blurZoom]x
  /// (leaving out the transparent black edges), crops to the video size, blurs,
  /// then overlays the original frame (with alpha) on top.
  ///
  /// FFmpeg gives both copies one format. Were it free to choose, as it is
  /// after another filter, the `rgb24` of the background would take the
  /// transparency from the photo too. `gbrap` is what `overlay` works in, or
  /// `yuva444p10` with [in10Bit]; see [mixesIn10Bit].
  @visibleForTesting
  static String buildBlurFilter(
    int videoWidth,
    int videoHeight, {
    double blurZoom = 3.0,
    double blurStrength = 1.0,
    bool in10Bit = false,
  }) {
    final sigma = blurSigma(videoHeight, strength: blurStrength);
    final (cutWidth, zoomedWidth) = blurZoomSizes(videoWidth, blurZoom);
    final (cutHeight, zoomedHeight) = blurZoomSizes(videoHeight, blurZoom);
    final (photo, opaque, mix) = in10Bit
        ? (_to10Bit('yuva444p10'), 'yuv444p10', 'yuv444p10')
        : ('format=gbrap', 'rgb24', 'gbrp');
    return '[0:v]$photo,split=2[orig][bg];'
        '[bg]format=$opaque,crop=$cutWidth:$cutHeight,scale=$zoomedWidth:$zoomedHeight,crop=$videoWidth:$videoHeight,gblur=sigma=$sigma[blurred];'
        '[blurred][orig]overlay=0:0:format=$mix[base]';
  }

  /// Lays the photos, input 1, over the plain colour of input 0
  /// ([solidColorSource]). With [in10Bit] that input can have any size:
  /// stretching a small one takes less memory than a large one.
  @visibleForTesting
  static String buildSolidFilter(
    int videoWidth,
    int videoHeight, {
    bool in10Bit = false,
  }) {
    if (!in10Bit) return '[0:v][1:v]overlay=shortest=1:format=gbrp[base]';
    return '[0:v]${_to10Bit('yuv444p10')},'
        'scale=$videoWidth:$videoHeight:flags=neighbor[colour];'
        '[1:v]${_to10Bit('yuva444p10')}[front];'
        '[colour][front]overlay=shortest=1:format=yuv444p10[base]';
  }

  /// Turns RGB into [format], a 10 bit one, as the video itself will have it.
  static String _to10Bit(String format) =>
      'scale=out_color_matrix=bt709:out_range=tv,format=$format';

  /// Whether the background and the watermark of a video are mixed in 10 bit.
  /// In RGB, `overlay` only has 8 bit, which leaves about 250 of the 880
  /// shades that a 10 bit video gets from 16 bit frames.
  ///
  /// It has other 10 bit modes, but only `yuv444p10` gives every pixel its own
  /// colour. The others move a watermark that starts at an odd pixel by one,
  /// and mix the colours around the edge of a photo into it.
  ///
  /// A watermark on a transparent photo needs more. FFmpeg (9.1 too) works out
  /// its share there with an 8 bit transparency, and the colours come out
  /// wrong. With colours that are multiplied by the transparency beforehand
  /// there is no share to work out.
  ///
  /// It takes up to a fifth more memory. iOS ends an app that takes too much,
  /// and 8K is near that already, so an iPhone does it up to 4K.
  @visibleForTesting
  static bool mixesIn10Bit({
    required FfmpegCapabilities ffmpeg,
    required VideoFrames frames,
    required String pixelFormat,
    required bool hasBackground,
    required bool hasWatermark,
    required int videoWidth,
    required int videoHeight,
    bool? isPhone,
  }) {
    if (!ffmpeg.mixesIn10Bit) return false;
    if (!frames.highBitDepth || !pixelFormat.contains('p10')) return false;
    if (!hasBackground && !hasWatermark) return false;
    if ((isPhone ?? Platform.isIOS || Platform.isAndroid) &&
        videoWidth * videoHeight > 3840 * 2160) {
      return false;
    }
    return hasBackground || !frames.hasAlpha || ffmpeg.unpremultiplies;
  }

  // Throttling for progress updates (max 10 updates/sec = 100ms interval)
  static DateTime _lastProgressUpdate = DateTime.fromMillisecondsSinceEpoch(0);
  static const Duration _progressThrottleInterval = Duration(milliseconds: 100);

  // Throttling for FFmpeg log output
  static int _logLineCount = 0;
  static const int _logEveryNthLine =
      5; // Log every 5th line for progress visibility

  // ETA tracking for video compilation
  static final Stopwatch _videoStopwatch = Stopwatch();
  static final Stopwatch _encodingStopwatch = Stopwatch();
  static int _totalFramesForEta = 0;

  /// Resets the video compilation stopwatch. Call before starting compilation.
  static void resetVideoStopwatch(int totalFrames) {
    _videoStopwatch.reset();
    _videoStopwatch.start();
    _encodingStopwatch.reset();
    _totalFramesForEta = totalFrames;
  }

  /// Stops the video compilation stopwatch. Call after compilation completes.
  static void stopVideoStopwatch() {
    _videoStopwatch.stop();
    _encodingStopwatch.stop();
  }

  /// Resets the progress throttle state. For testing only.
  @visibleForTesting
  static void resetProgressThrottle() {
    _lastProgressUpdate = DateTime.fromMillisecondsSinceEpoch(0);
  }

  /// Turns Display P3 frames into the colours of the video with the scaler, for
  /// an FFmpeg that is not ours and has no `lutrgb`. The scaler looks colours up
  /// in a coarse table: a pure blue comes out as (0, 58, 243), and dark colours
  /// are up to 7 off. It leaves sRGB frames alone, as it reads the colour space
  /// of each frame.
  static const String _roughFromDisplayP3 =
      'scale=out_primaries=bt709:out_transfer=iec61966-2-1';

  /// Turns Display P3 frames into the colours of the video, with the numbers of
  /// [convertPixels]: to linear light, through the matrix, and back.
  ///
  /// These filters do not read the colour space of a frame, so `enable` turns
  /// them off for the sRGB frames in between.
  ///
  /// 16 bit RGB is 256 times the 8 bit value to the scaler of FFmpeg, which adds
  /// some noise when it makes one from the other; rounding takes that out. A
  /// 16 bit photo does use the whole range. The filters cut decimals off, hence
  /// the halves. In a planar format `lutrgb` stops at 65280.
  static String _fromDisplayP3(VideoFrames frames) {
    String curves(String curve, String enable) =>
        "lutrgb=r='$curve':g='$curve':b='$curve'$enable";
    String toLinear(String x) =>
        '65535*if(lte($x,0.04045),$x/12.92,pow(($x+0.055)/1.055,2.4))+0.5';
    const fromLinear =
        '65280*if(lte(val/65535,0.0031308),val/65535*12.92,'
        '1.055*pow(val/65535,1/2.4)-0.055)+0.5';

    final kinds = frames.kinds.isEmpty
        ? [(displayP3: true, highBitDepth: frames.highBitDepth)]
        : frames.kinds.values;
    String? enable(bool Function(FrameKind kind) test) =>
        _enableFor([for (final kind in kinds) test(kind)]);
    final all = enable((k) => k.displayP3)!;
    final from8 = enable((k) => k.displayP3 && !k.highBitDepth);
    final from16 = enable((k) => k.displayP3 && k.highBitDepth);

    const names = ['r', 'g', 'b'];
    final matrix = [
      for (var i = 0; i < 9; i++)
        '${names[i ~/ 3]}${names[i % 3]}='
            '${displayP3ToSrgb[i].toStringAsFixed(9)}',
    ].join(':');
    return [
      'format=${frames.hasAlpha ? 'rgba64' : 'rgb48'}',
      if (from8 != null) curves(toLinear('(round(val/256)/255)'), from8),
      if (from16 != null) curves(toLinear('(val/65535)'), from16),
      'colorchannelmixer=$matrix$all',
      curves(fromLinear, all),
      // Back in 8 bit, transparency would otherwise be one more in its upper
      // half.
      if (frames.hasAlpha && !frames.highBitDepth)
        "lutrgb=a='256*round(val/257)'",
      // Only says that the frames are sRGB now; the pixels stay.
      'scale=in_primaries=bt709:in_transfer=iec61966-2-1:'
          'out_primaries=bt709:out_transfer=iec61966-2-1',
    ].join(',');
  }

  /// The `enable` option that turns a filter on for the photos where [on] is
  /// true: nothing if that is all of them, and null if it is none.
  ///
  /// `n` counts the photos: the filter comes before anything that adds or drops
  /// frames, and `-reinit_filter 0` keeps FFmpeg from starting the graph again.
  /// The expression halves the video at each step, so FFmpeg takes a dozen steps
  /// to find a photo among thousands of changes, and stays far from the 100
  /// levels it allows.
  static String? _enableFor(List<bool> on) {
    if (!on.contains(true)) return null;
    final changes = [
      for (var i = 1; i < on.length; i++)
        if (on[i] != on[i - 1]) i,
    ];
    if (changes.isEmpty) return '';
    String find(int from, int to) {
      if (from == to) return on[from == 0 ? 0 : changes[from - 1]] ? '1' : '0';
      final middle = (from + to) ~/ 2;
      return 'if(lt(n,${changes[middle]}),'
          '${find(from, middle)},${find(middle + 1, to)})';
    }

    return ":enable='${find(0, changes.length)}'";
  }

  /// Input options for the frames, before their `-i`.
  ///
  /// The input `-r` stamps each photo at an exact multiple of 1/[fps]. Without
  /// it the concat demuxer rounds the list's durations to the PNG stream's
  /// 1/25 s clock, which repeats or drops photos above 25 fps, makes the pacing
  /// uneven below 10, and lands frames in the wrong date-stamp window.
  ///
  /// `-reinit_filter 0` keeps one filter graph for the whole video. By default
  /// FFmpeg builds a new one whenever a photo has another pixel format than the
  /// one before it, like a 16 bit RAW photo after an 8 bit JPEG. Whatever waits
  /// inside the old graph is lost with it: photos over a solid background, and
  /// the watermark for the rest of the video. [oneFrameFormat] has to come
  /// first in the graph then.
  @visibleForTesting
  static List<String> framesInputArgs(int fps) => [
    '-reinit_filter',
    '0',
    '-r',
    '$fps',
    '-f',
    'concat',
    '-safe',
    '0',
  ];

  /// The filters that make every frame alike, so that the rest of the graph
  /// sees no change. The pixel format is the richest of them all, which holds
  /// every frame without loss. Frames that have it already pass untouched.
  ///
  /// The frames of a project all have the size of the video, as new settings
  /// delete the old ones. One that has not is fitted to it as a safeguard. The
  /// size has to be named for that: FFmpeg 7.1 and 8.0 may set the graph up
  /// from a later photo.
  ///
  /// Without [hasLutrgb], [_roughFromDisplayP3] is a scaler of its own, which
  /// has nothing to do for an sRGB frame. One scaler for all of it would make its
  /// Display P3 table again, about a second of work, whenever the frame format
  /// changes.
  @visibleForTesting
  static String oneFrameFormat(
    VideoFrames frames,
    int width,
    int height, {
    required bool hasLutrgb,
  }) {
    final format = 'format=${frames.pixelFormat}';
    final alike = 'scale=$width:$height,$format';
    if (!frames.hasDisplayP3) return alike;
    final convert = hasLutrgb ? _fromDisplayP3(frames) : _roughFromDisplayP3;
    return '$alike,$convert,$format';
  }

  /// The pixels keep the sRGB curve of the photos all the way into the video,
  /// but the video says BT.709, as nearly every video does. YouTube converts
  /// one that says sRGB, which makes it darker.
  static const List<String> _videoColourArgs = [
    '-color_primaries',
    'bt709',
    '-color_trc',
    'bt709',
    '-colorspace',
    'bt709',
  ];

  /// Builds the FFmpeg filter_complex string from overlay components.
  ///
  /// The frames are input [framesInput], and [frames] says what they are; the
  /// first step makes them all alike. [hasLutrgb] is whether the FFmpeg has that
  /// filter, as the bundled builds do. Overlays work on RGB, and the last step
  /// converts to [pixelFormat] with the BT.709 matrix the video is tagged with.
  /// Older versions of FFmpeg use BT.601 when they are not told.
  ///
  /// [systemFfmpeg] is whether the graph is for the FFmpeg installed on the
  /// system, as on Linux. That one has every filter, but may be too old for
  /// `out_primaries`. The bundled builds are recent, but only have the filters
  /// listed in `.github/workflows/build-ffmpeg-*.yml`. Those for Linux
  /// (`tool/ffmpeg_linux`) and the Flatpak can run both graphs and get the same
  /// one as the system's.
  ///
  /// With [in10Bit] (see [mixesIn10Bit]) the overlays work on 10 bit YUV
  /// instead, and [colorOverlayFilter] has to be made for that too. The last
  /// step then only makes fewer colour pixels of it, with the same average as
  /// from RGB (`area`).
  ///
  /// Pure function; all async work (loading settings, generating PNGs) must
  /// be done by the caller before invoking this.
  @visibleForTesting
  static FilterChainResult buildFilterChain({
    required String? colorOverlayFilter,
    required DateStampOverlayInfo? dateStampOverlay,
    required String? watermarkFilterPart,
    required int watermarkInputIndex,
    required String pixelFormat,
    required VideoFrames frames,
    required int videoWidth,
    required int videoHeight,
    bool hasLutrgb = true,
    int framesInput = 0,
    bool? systemFfmpeg,
    bool in10Bit = false,
  }) {
    final String input = '[$framesInput:v]';
    String label = '[photo]';
    final List<String> steps = [
      '$input${oneFrameFormat(frames, videoWidth, videoHeight, hasLutrgb: hasLutrgb)}$label',
    ];

    if (colorOverlayFilter != null && colorOverlayFilter.isNotEmpty) {
      steps.add(colorOverlayFilter.replaceFirst(input, label));
      label = '[base]';
    }
    if (dateStampOverlay != null) {
      steps.add(dateStampOverlay.filterComplex.replaceFirst(input, label));
      label = '[${dateStampOverlay.outputMapLabel}]';
    }
    if (watermarkFilterPart != null && watermarkFilterPart.isNotEmpty) {
      final marked = watermarkFilterPart
          .replaceFirst('[0:v]', label)
          .replaceFirst('[1:v]', '[$watermarkInputIndex:v]');
      final hasBackground = colorOverlayFilter?.isNotEmpty ?? false;
      steps.add(
        in10Bit
            ? _markIn10Bit(
                marked,
                on: label,
                isRgb: !hasBackground,
                isTransparent: frames.hasAlpha && !hasBackground,
              )
            : '$marked:format=gbrp[marked]',
      );
      label = '[marked]';
    }
    // The encoder options alone don't tag the video: frames that carry no
    // colour space, like a solid background, override them. Naming the same
    // colour space for both sides changes what they say, not the pixels.
    var toVideo = 'scale=out_color_matrix=bt709:out_range=tv';
    if (in10Bit) {
      // Half as wide first, by averaging two pixels: how FFmpeg turns RGB into
      // these formats. In one step it would blur the edges of colours.
      if (!pixelFormat.startsWith('yuva')) {
        label += 'scale=flags=area,format=yuv422p10le,';
      }
      toVideo += ':in_color_matrix=bt709:in_range=tv';
    }
    steps.add(
      systemFfmpeg ?? Platform.isLinux
          ? '$label$toVideo,format=$pixelFormat,'
                'setparams=color_primaries=bt709:color_trc=bt709'
                '[vout]'
          : '$label$toVideo:in_primaries=bt709:in_transfer=bt709:'
                'out_primaries=bt709:out_transfer=bt709,'
                'format=$pixelFormat[vout]',
    );
    return FilterChainResult(
      filterComplex: steps.join(';'),
      mapLabel: '[vout]',
    );
  }

  /// [marked] (see [getWatermarkFilter]) with its overlay in 10 bit; see
  /// [mixesIn10Bit]. [on] is the label of the picture below the watermark.
  static String _markIn10Bit(
    String marked, {
    required String on,
    required bool isRgb,
    required bool isTransparent,
  }) {
    final mark = '${_to10Bit('yuva444p10')}[watermark];';
    if (isTransparent) {
      return '${marked.replaceFirst('[watermark];$on', ',$mark'
              '$on${_to10Bit('yuva444p10')},premultiply=inplace=1[unmarked];'
              '[unmarked]')}'
          ':format=yuv444p10:alpha=straight,unpremultiply=inplace=1[marked]';
    }
    final below = isRgb
        ? '$on${_to10Bit('yuv444p10')}[unmarked];[unmarked]'
        : on;
    return '${marked.replaceFirst('[watermark];$on', ',$mark$below')}'
        ':format=yuv444p10[marked]';
  }

  /// Calculates the ETA for video compilation based on frames processed.
  /// Returns a formatted string like "2m 30s" or null if not enough data.
  static String? calculateVideoEta(int framesProcessed) {
    if (framesProcessed <= 0 || _totalFramesForEta <= 0) return null;
    if (!_videoStopwatch.isRunning) return null;
    if (!_encodingStopwatch.isRunning) _encodingStopwatch.start();

    final elapsedMs = _encodingStopwatch.elapsedMilliseconds;
    if (elapsedMs < 200 || framesProcessed < 3) {
      return null; // Wait for at least 200ms of encoding data AND at least 3 frames
    }

    final avgTimePerFrame = elapsedMs / framesProcessed;
    final remainingFrames = _totalFramesForEta - framesProcessed;
    if (remainingFrames <= 0) return "0m 0s";

    final estimatedRemainingMs = (avgTimePerFrame * remainingFrames).toInt();
    return _formatDuration(estimatedRemainingMs);
  }

  /// Formats milliseconds into a human-readable duration string.
  static String _formatDuration(int milliseconds) {
    final hours = milliseconds ~/ (1000 * 60 * 60);
    final minutes = (milliseconds % (1000 * 60 * 60)) ~/ (1000 * 60);
    final seconds = (milliseconds % (1000 * 60)) ~/ 1000;

    if (hours > 0) {
      return '${hours}h ${minutes}m ${seconds}s';
    }
    return '${minutes}m ${seconds}s';
  }

  /// Generate date stamp overlay info using FFmpeg's drawtext filter.
  /// Returns DateStampOverlayInfo with a single drawtext filter string and the
  /// frame→date map (for embedding file_packet_meta in the concat list), or
  /// null if date stamps are disabled.
  static Future<DateStampOverlayInfo?> _generateDateStampOverlay({
    required int projectId,
    required String framesDir,
    required String orientation,
    required int videoWidth,
    required int videoHeight,
    required int fps,
    String videoInputLabel = '0:v',
    int inputIndexOffset = 0,
    Future<bool> Function()? sendcmdAvailable,
  }) async {
    if (fps <= 0) {
      LogService.instance.log("[VIDEO] ERROR: fps must be > 0, got $fps");
      return null;
    }
    LogService.instance.log(
      "[VIDEO] _generateDateStampOverlay started for project $projectId",
    );
    final projectIdStr = projectId.toString();

    // Check if date stamp is enabled
    final dateStampEnabled = await SettingsUtil.loadExportDateStampEnabled(
      projectIdStr,
    );
    if (!dateStampEnabled) {
      LogService.instance.log("[VIDEO] Date stamp disabled, skipping overlay");
      return null;
    }

    // Load date stamp settings
    final dateFormat = await SettingsUtil.loadExportDateStampFormat(
      projectIdStr,
    );
    final datePosition = await SettingsUtil.loadExportDateStampPosition(
      projectIdStr,
    );
    final dateSize = await SettingsUtil.loadExportDateStampSize(projectIdStr);
    final gallerySize = await SettingsUtil.loadGalleryDateStampSize(
      projectIdStr,
    );
    final resolvedSize = DateStampUtils.resolveExportSize(
      dateSize,
      gallerySize,
    );
    final exportFont = await SettingsUtil.loadExportDateStampFont(projectIdStr);
    final galleryFont = await SettingsUtil.loadGalleryDateStampFont(
      projectIdStr,
    );
    final resolvedFont = DateStampUtils.resolveExportFont(
      exportFont,
      galleryFont,
    );
    LogService.instance.log(
      "[VIDEO] Date stamp settings: enabled=$dateStampEnabled, format=$dateFormat, "
      "position=$datePosition, size=$resolvedSize, font=$resolvedFont",
    );

    // Load watermark settings for collision avoidance
    final watermarkEnabled = await SettingsUtil.loadWatermarkSetting(
      projectIdStr,
    );
    final String? watermarkPos = watermarkEnabled
        ? (await DB.instance.getSettingValueByTitle(
            'watermark_position',
          )).toLowerCase()
        : null;

    // Get list of PNG files
    final allFiles = await _listSortedPngFiles(Directory(framesDir));
    if (allFiles == null) {
      LogService.instance.log(
        "[VIDEO] No PNG files found in $framesDir, skipping date stamp overlay",
      );
      return null;
    }

    // Filter to only include files that exist in the database (same as concat list)
    final validTimestamps = await _getValidTimestampsFromDB(
      projectId,
      orientation,
    );
    final files = allFiles.where((filePath) {
      final filename = path.basenameWithoutExtension(filePath);
      final timestamp = int.tryParse(filename);
      return timestamp != null && validTimestamps.contains(timestamp);
    }).toList();
    LogService.instance.log(
      "[VIDEO] Date stamp frames: ${allFiles.length} total, ${files.length} valid",
    );

    if (files.isEmpty) {
      LogService.instance.log(
        "[VIDEO] No valid frames after DB filter, skipping date stamp overlay",
      );
      return null;
    }

    // Load timezone offsets for accurate date stamps
    final captureOffsetMap = await CaptureTimezone.loadOffsetsForFiles(
      files,
      projectId,
    );

    // Build list of dates for each frame
    final List<String> frameDates = [];
    for (final filePath in files) {
      final filename = path.basenameWithoutExtension(filePath);
      final timestampMs = int.tryParse(filename);
      if (timestampMs == null) {
        frameDates.add('');
        continue;
      }
      final int? offsetMinutes = captureOffsetMap[filename];
      final dateText = DateStampUtils.formatTimestamp(
        timestampMs,
        dateFormat,
        captureOffsetMinutes: offsetMinutes,
      );
      frameDates.add(dateText);
    }

    // Group consecutive frames with the same date to minimize filter count
    final List<({String date, int startFrame, int endFrame})> dateRanges = [];
    String? currentDate;
    int rangeStart = 0;
    for (int i = 0; i < frameDates.length; i++) {
      if (frameDates[i] != currentDate) {
        if (currentDate != null && currentDate.isNotEmpty) {
          dateRanges.add((
            date: currentDate,
            startFrame: rangeStart,
            endFrame: i - 1,
          ));
        }
        currentDate = frameDates[i];
        rangeStart = i;
      }
    }
    if (currentDate != null && currentDate.isNotEmpty) {
      dateRanges.add((
        date: currentDate,
        startFrame: rangeStart,
        endFrame: frameDates.length - 1,
      ));
    }

    LogService.instance.log(
      "[VIDEO] Date stamp: ${dateRanges.length} date ranges from ${frameDates.length} frames",
    );

    if (dateRanges.isEmpty) {
      LogService.instance.log(
        "[VIDEO] No date ranges generated, skipping date stamp overlay",
      );
      return null;
    }

    // Resolve font file path on disk for FFmpeg's drawtext filter
    final fontResolution = await _resolveFontFilePath(resolvedFont);
    if (fontResolution == null) {
      LogService.instance.log(
        "[VIDEO] Could not resolve font file path for $resolvedFont, skipping date stamp overlay",
      );
      return null;
    }
    final (fontFilePath, fontTempDir) = fontResolution;
    LogService.instance.log("[VIDEO] Resolved font file: $fontFilePath");

    // Calculate margins
    final (marginSettingH, marginSettingV) =
        await SettingsUtil.loadResolvedMargin(projectIdStr);
    int marginV = (videoHeight * marginSettingV / 100).round();
    int marginH = (videoWidth * marginSettingH / 100).round();

    // Check for watermark collision and adjust margin
    final bool sameCornerAsWatermark =
        watermarkPos != null && datePosition.toLowerCase() == watermarkPos;
    if (sameCornerAsWatermark) {
      marginV += (videoHeight * 0.05).round();
    }

    // Calculate font size
    final int fontSize = (videoHeight * resolvedSize / 100)
        .clamp(12, 200)
        .round();

    // Calculate position expressions
    String xExpr, yExpr;
    switch (datePosition.toLowerCase()) {
      case 'lower right':
        xExpr = 'W-tw-$marginH';
        yExpr = 'H-th-$marginV';
        break;
      case 'lower left':
        xExpr = '$marginH';
        yExpr = 'H-th-$marginV';
        break;
      case 'upper right':
        xExpr = 'W-tw-$marginH';
        yExpr = '$marginV';
        break;
      case 'upper left':
        xExpr = '$marginH';
        yExpr = '$marginV';
        break;
      default:
        xExpr = 'W-tw-$marginH';
        yExpr = 'H-th-$marginV';
    }

    final font = drawtextFontLocation(
      fontFilePath,
      isWindows: Platform.isWindows,
    );
    if (font.workingDirectory != null) {
      LogService.instance.log(
        "[VIDEO] Font path is not ASCII: ffmpeg runs in "
        "${font.workingDirectory} and loads ${font.fontFileArg}",
      );
    }

    // One drawtext driven by sendcmd where this ffmpeg has it; otherwise
    // (or if its commands file cannot be written) the chain.
    String? commandsFilePath;
    if (sendcmdAvailable != null && await sendcmdAvailable()) {
      commandsFilePath = await writeDateStampCommandsFile(
        dateStampSendcmdCommands(dateRanges: dateRanges, fps: fps),
        Directory.systemTemp.path,
      );
    }

    final String filterComplex;
    final String currentLabel;
    if (commandsFilePath != null) {
      (filterComplex, currentLabel) = dateStampSendcmdGraph(
        firstDate: dateRanges.first.date,
        commandsFilePath: commandsFilePath,
        fontFilePath: font.fontFileArg,
        fontSize: fontSize,
        xExpr: xExpr,
        yExpr: yExpr,
        inputLabel: videoInputLabel,
      );
      LogService.instance.log(
        "[VIDEO] Date stamp using one drawtext driven by sendcmd for "
        "${dateRanges.length} dates (font=$resolvedFont, size=$fontSize, "
        "commands in $commandsFilePath)",
      );
    } else {
      (filterComplex, currentLabel) = dateStampDrawtextChain(
        dateRanges: dateRanges,
        fontFilePath: font.fontFileArg,
        fontSize: fontSize,
        xExpr: xExpr,
        yExpr: yExpr,
        fps: fps,
        inputLabel: videoInputLabel,
      );
      LogService.instance.log(
        "[VIDEO] Date stamp using ${dateRanges.length} chained drawtext filters "
        "(font=$resolvedFont, size=$fontSize)",
      );
    }
    LogService.instance.log(
      "[VIDEO] _generateDateStampOverlay complete. Filter length: ${filterComplex.length} chars",
    );

    return DateStampOverlayInfo(
      filterComplex: filterComplex,
      pngInputPaths: const [],
      tempDir: fontTempDir,
      outputMapLabel: currentLabel,
      workingDirectory: font.workingDirectory,
      commandsFilePath: commandsFilePath,
    );
  }

  /// Resolves a font family name to a file path on disk for FFmpeg's drawtext filter.
  /// For bundled fonts, extracts the asset to a temp directory.
  /// For custom fonts, returns the existing file path.
  /// Returns (filePath, tempDir) or null if the font cannot be resolved.
  /// tempDir is non-null only when a temp directory was created for the font file.
  static Future<(String, String?)?> _resolveFontFilePath(
    String fontFamily,
  ) async {
    const bundledFontAssets = {
      'Inter': 'assets/fonts/Inter/Inter-Medium.ttf',
      'Roboto': 'assets/fonts/Roboto/Roboto-Medium.ttf',
      'SourceSans3': 'assets/fonts/SourceSans3/SourceSans3-Medium.ttf',
      'Nunito': 'assets/fonts/Nunito/Nunito-Variable.ttf',
      'JetBrainsMono': 'assets/fonts/JetBrainsMono/JetBrainsMono-Medium.ttf',
    };

    if (bundledFontAssets.containsKey(fontFamily)) {
      final assetPath = bundledFontAssets[fontFamily]!;
      try {
        final bytes = await rootBundle.load(assetPath);
        final tempBase = (await getTemporaryDirectory()).path;
        final timestamp = DateTime.now().millisecondsSinceEpoch;
        final fontTempDir = path.join(tempBase, 'date_stamps_$timestamp');
        await Directory(fontTempDir).create(recursive: true);
        final fontFile = File(
          path.join(fontTempDir, 'agelapse_drawtext_font.ttf'),
        );
        await fontFile.writeAsBytes(bytes.buffer.asUint8List(), flush: true);
        return (fontFile.path, fontTempDir);
      } catch (e) {
        LogService.instance.log(
          '[VIDEO] Failed to extract bundled font $fontFamily: $e',
        );
        return null;
      }
    }

    // Custom font: get file path from CustomFontManager
    if (DateStampUtils.isCustomFont(fontFamily)) {
      final customFont = await CustomFontManager.instance
          .getCustomFontByFamilyName(fontFamily);
      if (customFont != null && customFont.filePath.isNotEmpty) {
        final file = File(customFont.filePath);
        if (await file.exists()) {
          return (customFont.filePath, null);
        }
      }
      LogService.instance.log(
        '[VIDEO] Custom font file not found for $fontFamily',
      );
      return null;
    }

    return null;
  }

  /// Lists all PNG files in [dir], sorted by numeric basename.
  /// Returns null if the directory doesn't exist, can't be read, or contains no PNGs.
  static Future<List<String>?> _listSortedPngFiles(Directory dir) async {
    try {
      if (!await dir.exists()) return null;
      final files = await dir
          .list()
          .where((e) => e is File && e.path.toLowerCase().endsWith('.png'))
          .map((e) => e.path)
          .toList();
      if (files.isEmpty) return null;
      files.sort(GalleryUtils.compareByNumericBasename);
      return files;
    } catch (_) {
      return null;
    }
  }

  /// Loads the three core watermark settings shared by all encoding paths.
  static Future<({bool enabled, String pos, String filePath})>
  _loadWatermarkSettings(int projectId) async {
    final bool enabled = await SettingsUtil.loadWatermarkSetting(
      projectId.toString(),
    );
    final String pos = (await DB.instance.getSettingValueByTitle(
      'watermark_position',
    )).toLowerCase();
    final String filePath = await DirUtils.getWatermarkFilePath(projectId);
    return (enabled: enabled, pos: pos, filePath: filePath);
  }

  /// Builds the watermark filter string and returns the active file path,
  /// or returns nulls when the watermark is disabled / file is missing.
  static Future<({String? filterPart, String? filePath})> _resolveWatermark(
    int projectId,
    String pos,
    String filePath,
  ) async {
    if (!Utils.isImage(filePath) || !await File(filePath).exists()) {
      return (filterPart: null, filePath: null);
    }
    final String opacityVal = await DB.instance.getSettingValueByTitle(
      'watermark_opacity',
    );
    final double opacity = double.tryParse(opacityVal) ?? 0.8;
    return (
      filterPart: getWatermarkFilter(opacity, pos, 10),
      filePath: filePath,
    );
  }

  /// Deletes the date stamp's temporary files: the sendcmd commands file and
  /// the directory used for date stamp assets (font or PNGs).
  static Future<void> _cleanupDateStampTemp(
    DateStampOverlayInfo? overlay,
  ) async {
    if (overlay == null) return;
    if (overlay.commandsFilePath != null) {
      await _deleteQuietly(overlay.commandsFilePath!);
    }
    if (overlay.tempDir == null) return;
    try {
      final tempDir = Directory(overlay.tempDir!);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    } catch (e) {
      LogService.instance.log(
        "[VIDEO] Failed to clean up date stamp temp dir: $e",
      );
    }
  }

  /// Reads the PNG signature + IHDR chunk from [filePath].
  /// Returns `({width, height})` or null if the file is not a valid PNG.
  static Future<({int width, int height})?> _readPngIhdr(
    String filePath,
  ) async {
    try {
      final raf = await File(filePath).open();
      final bytes = await raf.read(24);
      await raf.close();
      if (bytes.length < 24) return null;
      // Verify PNG signature (first 4 bytes of the 8-byte signature)
      if (bytes[0] != 0x89 ||
          bytes[1] != 0x50 ||
          bytes[2] != 0x4E ||
          bytes[3] != 0x47) {
        return null;
      }
      final width =
          (bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19];
      final height =
          (bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23];
      return (width: width, height: height);
    } catch (_) {
      return null;
    }
  }

  /// The size of a video of [frames], which is that of the first one.
  static Future<(int, int)?> _getFrameDimensions(List<String> frames) async {
    if (frames.isEmpty) return null;

    final ihdr = await _readPngIhdr(frames.first);
    if (ihdr == null) return null;

    LogService.instance.log(
      "[VIDEO] Frame dimensions: ${ihdr.width}x${ihdr.height}",
    );
    return (ihdr.width, ihdr.height);
  }

  static int pickBitrateKbps(String resolution) {
    // Handle resolution setting strings (e.g., "8K", "4K", "1080p")
    if (resolution == "8K") return 100000; // 8K: 100 Mbps
    if (resolution == "4K") return 50000; // 4K: 50 Mbps
    if (resolution == "1080p") return 14000; // 1080p: 14 Mbps

    // Handle custom resolution (short side as number, e.g., "1728")
    final shortSide = double.tryParse(resolution);
    if (shortSide != null) {
      // Estimate pixels assuming 16:9 aspect ratio for bitrate calculation
      final longSide = shortSide * (16 / 9);
      final pixels = (shortSide * longSide).toInt();
      return _bitrateFromPixels(pixels);
    }

    // Handle dimension strings (e.g., "7680x4320", "1920x1080")
    final m = RegExp(r'(\d+)x(\d+)').firstMatch(resolution);
    if (m == null) return 12000; // safer default
    final w = int.parse(m.group(1)!);
    final h = int.parse(m.group(2)!);
    return _bitrateFromPixels(w * h);
  }

  static int _bitrateFromPixels(int pixels) {
    if (pixels >= 5760 * 4320) return 100000; // 8K: 100 Mbps
    if (pixels >= 3840 * 2160) return 50000; // 4K: 50 Mbps
    if (pixels >= 2560 * 1440) return 20000; // 1440p: 20 Mbps
    if (pixels >= 1920 * 1080) return 14000; // 1080p: 14 Mbps
    if (pixels >= 1280 * 720) return 8000; // 720p: 8 Mbps
    return 5000; // lower
  }

  /// Check if resolution requires HEVC encoder (H.264 VideoToolbox doesn't support 8K)
  /// Returns true for 8K preset or custom resolutions with any dimension > 4096
  static bool _resolutionNeedsHevc(
    String resolution, {
    int? actualWidth,
    int? actualHeight,
  }) {
    // Check actual frame dimensions first (most accurate)
    if (actualWidth != null && actualHeight != null) {
      // VideoToolbox H.264 limit is ~4096 on any dimension
      if (actualWidth > 4096 || actualHeight > 4096) return true;
    }

    if (resolution == "8K") return true;
    if (resolution == "4K" || resolution == "1080p") return false;

    // Handle WIDTHxHEIGHT format (e.g., "1920x1080")
    final match = RegExp(r'^(\d+)x(\d+)$').firstMatch(resolution);
    if (match != null) {
      final w = int.parse(match.group(1)!);
      final h = int.parse(match.group(2)!);
      // Check if either dimension exceeds H.264 VideoToolbox limit
      return w > 4096 || h > 4096;
    }

    // Custom resolution: parse short side and estimate long side
    final shortSide = double.tryParse(resolution);
    if (shortSide != null) {
      // Estimate long side assuming 16:9 aspect ratio
      final estimatedLongSide = shortSide * (16 / 9);
      if (shortSide > 4096 || estimatedLongSide > 4096) return true;
    }

    return false;
  }

  /// Encodes [job]'s project into a private file next to the video, then
  /// publishes it over the video only if the encode finished cleanly and the
  /// job is still wanted. Until then the previous video is untouched.
  ///
  /// Runs inside [VideoCompileCoordinator]; use [compileVideo] or
  /// [createTimelapseFromProjectId] instead of calling this directly.
  ///
  /// [newVideoNeededAtStart] is the project's rebuild flag, read before any
  /// of the compile's inputs were loaded. It is cleared after publishing only
  /// if unchanged, so a request made during the compile survives it.
  static Future<CompileOutcome> createTimelapse(
    CompileJob job,
    framerate,
    totalPhotoCount,
    Function(int currentFrame)? setCurrentFrame, {
    required int newVideoNeededAtStart,
    String? orientation,
  }) async {
    final int projectId = job.projectId;
    String? privateOutputPath;
    try {
      LogService.instance.log(
        "[VIDEO] createTimelapse called: projectId: $projectId, framerate: $framerate, totalPhotoCount: $totalPhotoCount, job: ${job.id}",
      );
      LogService.instance.log(
        "[VIDEO] Platform: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}",
      );

      String projectOrientation =
          orientation ??
          await SettingsUtil.loadProjectOrientation(projectId.toString());
      final String stabilizedDirPath = await DirUtils.getStabilizedDirPath(
        projectId,
      );

      // Check if transparent background is enabled
      final String bgColor = await SettingsUtil.loadBackgroundColor(
        projectId.toString(),
      );
      final bool isTransparent = SettingsUtil.isTransparent(bgColor);
      if (isTransparent) {
        LogService.instance.log("[VIDEO] Transparent background enabled");
      }

      // Load codec and video background settings
      final VideoCodec userCodec = await SettingsUtil.loadVideoCodec(
        projectId.toString(),
      );
      final VideoBackground videoBg = isTransparent
          ? await SettingsUtil.loadVideoBackground(projectId.toString())
          : VideoBackground.solidColor(bgColor);

      // Determine if the OUTPUT video itself has alpha
      final bool videoHasAlpha = isTransparent && videoBg.keepTransparent;

      // Resolve effective codec: if transparent video, lock to platform codec
      final VideoCodec effectiveCodec = videoHasAlpha
          ? VideoCodec.defaultCodec(isTransparentVideo: true)
          : userCodec;

      // Whether transparent PNGs need compositing onto a solid color
      final bool needsColorOverlay =
          isTransparent && !videoHasAlpha && !videoBg.isBlurred;
      final bool needsBlurOverlay =
          isTransparent && !videoHasAlpha && videoBg.isBlurred;
      final bool needsBackgroundComposite =
          needsColorOverlay || needsBlurOverlay;

      LogService.instance.log(
        "[VIDEO] Codec: ${effectiveCodec.name}, videoHasAlpha: $videoHasAlpha, needsColorOverlay: $needsColorOverlay, needsBlurOverlay: $needsBlurOverlay",
      );

      final String videoOutputPath = await DirUtils.getVideoOutputPath(
        projectId,
        projectOrientation,
        codec: effectiveCodec,
      );
      // FFmpeg writes here; the result is moved over videoOutputPath only
      // once it is complete (see encodeAndPublish).
      privateOutputPath = privateOutputPathFor(videoOutputPath, job.id);
      LogService.instance.log("[VIDEO] orientation: $projectOrientation");
      LogService.instance.log("[VIDEO] stabilizedDirPath: $stabilizedDirPath");
      LogService.instance.log("[VIDEO] videoOutputPath: $videoOutputPath");
      LogService.instance.log("[VIDEO] encoding to: $privateOutputPath");

      // Check available disk space (fire-and-forget: informational only)
      try {
        final outputDir = Directory(path.dirname(videoOutputPath));
        if (await outputDir.exists()) {
          if (Platform.isWindows) {
            Process.run('wmic', [
                  'logicaldisk',
                  'where',
                  'DeviceID="${path.rootPrefix(videoOutputPath).replaceAll('\\', '')}"',
                  'get',
                  'FreeSpace',
                  '/value',
                ], runInShell: true)
                .then((result) {
                  LogService.instance.log(
                    "[VIDEO] Disk space check: ${result.stdout.toString().trim()}",
                  );
                })
                .catchError((e) {
                  LogService.instance.log(
                    "[VIDEO] Disk space check failed: $e",
                  );
                });
          } else if (Platform.isLinux || Platform.isMacOS) {
            // df works in both .deb and Flatpak (available in freedesktop runtime)
            Process.run('df', ['-h', videoOutputPath])
                .then((result) {
                  if (result.exitCode == 0) {
                    LogService.instance.log(
                      "[VIDEO] Disk space check:\n${result.stdout}",
                    );
                  } else {
                    LogService.instance.log(
                      "[VIDEO] Disk space check unavailable (exit ${result.exitCode})",
                    );
                  }
                })
                .catchError((dfError) {
                  LogService.instance.log(
                    "[VIDEO] Disk space check unavailable: $dfError",
                  );
                });
          }
        }
      } catch (e) {
        LogService.instance.log("[VIDEO] Could not check disk space: $e");
      }

      await DirUtils.createDirectoryIfNotExists(videoOutputPath);

      // Record the video this compile replaces, so a playback problem reported
      // later can be matched to the file that was on disk before.
      try {
        final existing = File(videoOutputPath);
        if (await existing.exists()) {
          final stat = await existing.stat();
          LogService.instance.log(
            "[VIDEO] Replacing existing video: ${stat.size} bytes, modified ${stat.modified.toIso8601String()}",
          );
        }
      } catch (_) {}

      final Directory dir = Directory(
        path.join(stabilizedDirPath, projectOrientation),
      );
      LogService.instance.log("[VIDEO] Source directory: ${dir.path}");

      // Check if directory exists
      if (!await dir.exists()) {
        LogService.instance.log(
          "[VIDEO] ERROR: Stabilized directory does not exist: ${dir.path}",
        );
        return CompileOutcome.failed;
      }

      // The size and the format of the video come from the frames that are in
      // it, not from others that may still be in the folder.
      final List<String> framePaths = await _framesToEncode(
        dir.path,
        projectId,
        projectOrientation,
      );
      final dimensions = await _getFrameDimensions(framePaths);
      if (dimensions == null) {
        LogService.instance.log(
          "[VIDEO] ERROR: Could not get frame dimensions",
        );
        return CompileOutcome.failed;
      }
      final (videoWidth, videoHeight) = dimensions;
      final VideoFrames? frames = await FrameColourService.instance
          .prepareForVideo(framePaths, isCancelled: () => job.isCancelled);
      if (job.isCancelled) return CompileOutcome.cancelled;
      if (frames == null) return CompileOutcome.diskFull;
      LogService.instance.log(
        "[VIDEO] Frames: ${frames.pixelFormat}, "
        "displayP3=${frames.hasDisplayP3}",
      );

      final bool framerateIsDefault = await SettingsUtil.loadFramerateIsDefault(
        projectId.toString(),
      );
      if (framerateIsDefault) {
        framerate = await getOptimalFramerateFromStabPhotoCount(projectId);
        // Stored for the settings UI and change detection, without marking
        // it user-chosen: the next compile must be free to pick again.
        await DB.instance.setAutoFramerate(framerate, projectId.toString());
        LogService.instance.log("[VIDEO] Using optimal framerate: $framerate");
      }

      if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
        final String platformName = Platform.isMacOS
            ? 'macOS'
            : 'Windows/Linux';
        LogService.instance.log("[VIDEO] Using $platformName encoding path");
        DateStampOverlayInfo? dateStampOverlay;
        try {
          final String framesDir = path.join(
            stabilizedDirPath,
            projectOrientation,
          );

          // Input index offset: 0 normally, 1 when color overlay is present
          final int idxOffset = needsColorOverlay ? 1 : 0;

          // Platform-specific ffmpeg path resolution
          final String ffmpegExe;
          if (Platform.isMacOS) {
            final exeDir = path.dirname(Platform.resolvedExecutable);
            final resourcesDir = path.normalize(
              path.join(exeDir, '..', 'Resources'),
            );
            ffmpegExe = path.join(resourcesDir, 'ffmpeg');
          } else {
            ffmpegExe = await resolveFfmpegPath();
            final exeFile = File(ffmpegExe);
            if (!ffmpegExe.contains(path.separator) ||
                !await exeFile.exists()) {
              LogService.instance.log(
                "[VIDEO] WARNING: ffmpeg path '$ffmpegExe' may not exist as a file (might be a PATH command)",
              );
            }
          }

          Future<DateStampOverlayInfo?> dateStamp({required bool sendcmd}) =>
              _generateDateStampOverlay(
                projectId: projectId,
                framesDir: framesDir,
                orientation: projectOrientation,
                videoWidth: videoWidth,
                videoHeight: videoHeight,
                fps: framerate,
                videoInputLabel: needsBackgroundComposite ? 'base' : '0:v',
                inputIndexOffset: idxOffset,
                sendcmdAvailable: sendcmd
                    ? () => _ffmpegHas(ffmpegExe, 'sendcmd')
                    : null,
              );
          dateStampOverlay = await dateStamp(sendcmd: true);

          // Load watermark settings
          final wmSettings = await _loadWatermarkSettings(projectId);
          int wmInputIndex =
              1 + idxOffset + (dateStampOverlay?.pngInputPaths.length ?? 0);
          final wm = wmSettings.enabled
              ? await _resolveWatermark(
                  projectId,
                  wmSettings.pos,
                  wmSettings.filePath,
                )
              : (filterPart: null, filePath: null);

          // Captured before encoding so the video record describes what was
          // actually encoded, even if settings change meanwhile.
          final String resolution = await SettingsUtil.loadVideoResolution(
            projectId.toString(),
          );

          final String encodedPath = privateOutputPath;
          Future<({CompileOutcome outcome, String? problem})> encodeWith(
            DateStampOverlayInfo? overlay,
          ) async {
            await debugBeforeDesktopEncode?.call(overlay, job);
            final result = await _encodeDesktop(
              job: job,
              publishPath: videoOutputPath,
              publish: () => _publishAndRecord(
                job: job,
                privatePath: encodedPath,
                publishPath: videoOutputPath,
                newVideoNeededAtStart: newVideoNeededAtStart,
                addRecord: () => DB.instance.addVideo(
                  projectId,
                  resolution,
                  wmSettings.enabled.toString(),
                  wmSettings.pos,
                  totalPhotoCount,
                  framerate,
                ),
              ),
              onRetry: () => setCurrentFrame?.call(0),
              ffmpegExe: ffmpegExe,
              isMacOS: Platform.isMacOS,
              framePaths: framePaths,
              orientation: projectOrientation,
              outputPath: encodedPath,
              fps: framerate,
              projectId: projectId,
              onLog: (line) => LogService.instance.log("[FFMPEG] $line"),
              onProgress: setCurrentFrame,
              dateStampOverlay: overlay,
              effectiveCodec: effectiveCodec,
              videoHasAlpha: videoHasAlpha,
              needsColorOverlay: needsColorOverlay,
              needsBlurOverlay: needsBlurOverlay,
              videoBg: videoBg,
              videoWidth: videoWidth,
              videoHeight: videoHeight,
              watermarkFilterPart: wm.filterPart,
              watermarkFilePath: wm.filePath,
              watermarkInputIndex: wmInputIndex,
              frames: frames,
            );
            LogService.instance.log(
              "[VIDEO] _encodeDesktop: ${result.outcome.name}",
            );
            return result;
          }

          var encode = await encodeWith(dateStampOverlay);

          // An encode that stamped through sendcmd and failed (not because
          // it was cancelled) is run once more with the drawtext chain, the
          // route every ffmpeg has. Whether sendcmd works is not remembered:
          // a failure for another reason (a full disk, a frame deleted
          // meanwhile) would otherwise move every later compile to the
          // chain, which is far slower for large libraries, while a sendcmd
          // that cannot work (a commands file it cannot open or parse)
          // fails as ffmpeg starts, so the retry costs little.
          if (dateStampOverlay?.commandsFilePath != null &&
              encode.problem != null &&
              !job.isCancelled) {
            LogService.instance.log(
              "[VIDEO] Date stamp through sendcmd failed (${encode.problem}); "
              "encoding once more with the drawtext chain",
            );
            await _cleanupDateStampTemp(dateStampOverlay);
            dateStampOverlay = null;
            dateStampOverlay = await dateStamp(sendcmd: false);
            // No stamp now (turned off meanwhile): keep the failure
            // rather than publish a video without the stamp.
            if (dateStampOverlay != null && !job.isCancelled) {
              setCurrentFrame?.call(0);
              encode = await encodeWith(dateStampOverlay);
            }
          }
          return job.isCancelled && encode.outcome != CompileOutcome.published
              ? CompileOutcome.cancelled
              : encode.outcome;
        } catch (e, stackTrace) {
          LogService.instance.log(
            "[VIDEO] ERROR in $platformName encoding: $e",
          );
          LogService.instance.log("[VIDEO] Stack trace: $stackTrace");
          return CompileOutcome.failed;
        } finally {
          // Every way out: encoded, failed, cancelled or thrown.
          await _cleanupDateStampTemp(dateStampOverlay);
        }
      }

      final wmSettingsMobile = await _loadWatermarkSettings(projectId);

      final String framesDir = path.join(stabilizedDirPath, projectOrientation);

      // Generate date stamp overlay with PNG assets (if enabled)
      // When color overlay is present, video input shifts and indices offset by 1.
      final dateStampOverlay = await _generateDateStampOverlay(
        projectId: projectId,
        framesDir: framesDir,
        orientation: projectOrientation,
        videoWidth: videoWidth,
        videoHeight: videoHeight,
        fps: framerate,
        videoInputLabel: needsBackgroundComposite ? 'base' : '0:v',
        inputIndexOffset: needsColorOverlay ? 1 : 0,
      );
      LogService.instance.log(
        "[VIDEO] Date stamp overlay: ${dateStampOverlay != null ? 'drawtext enabled' : 'disabled'}",
      );

      // Input index offset: 0 normally, 1 when color overlay is present
      final int idxOffset = needsColorOverlay ? 1 : 0;

      // Build input arguments (video frames + date stamp PNGs + watermark)
      final dateStampInputs = dateStampOverlay != null
          ? '${dateStampOverlay.pngInputPaths.map((p) => '-i "$p"').join(' ')} '
          : "";

      // Build watermark input
      String watermarkInput = "";
      int watermarkInputIndex =
          1 + idxOffset + (dateStampOverlay?.pngInputPaths.length ?? 0);
      String? watermarkFilterPart;
      if (wmSettingsMobile.enabled) {
        final wm = await _resolveWatermark(
          projectId,
          wmSettingsMobile.pos,
          wmSettingsMobile.filePath,
        );
        if (wm.filePath != null) {
          watermarkInput = "-i \"${wm.filePath}\"";
          watermarkFilterPart = wm.filterPart;
        }
      }

      final resolution = await SettingsUtil.loadVideoResolution(
        projectId.toString(),
      );
      final kbps = pickBitrateKbps(resolution);

      // Check if resolution exceeds H.264 VideoToolbox limits (4096px on any dimension)
      // In that case, upgrade h264 -> hevc automatically
      VideoCodec finalCodec = effectiveCodec;
      if (isApple &&
          effectiveCodec == VideoCodec.h264 &&
          _resolutionNeedsHevc(
            resolution,
            actualWidth: videoWidth,
            actualHeight: videoHeight,
          )) {
        LogService.instance.log(
          "[VIDEO] 8K resolution detected, upgrading H.264 to HEVC (h264_videotoolbox doesn't support 8K)",
        );
        finalCodec = VideoCodec.hevc;
      }

      // Use codec model for all encoding parameters
      final String codecTag = finalCodec.codecTag;
      final String pixFmt = finalCodec.pixelFormatForSource(
        highBitDepth: frames.highBitDepth,
      );
      final List<String> encoders = finalCodec.encoders(pixFmt);

      final List<String> videoPaths = await _stillInVideo(
        framePaths,
        projectId,
        projectOrientation,
      );

      final bool in10Bit = mixesIn10Bit(
        ffmpeg: Platform.isIOS
            ? FfmpegCapabilities.ios
            : const FfmpegCapabilities(),
        frames: frames,
        pixelFormat: pixFmt,
        hasBackground: needsBackgroundComposite,
        hasWatermark: watermarkFilterPart != null,
        videoWidth: videoWidth,
        videoHeight: videoHeight,
      );

      // Build color overlay filter prefix (transparent PNGs on solid video bg)
      String backgroundFilter = "";
      if (needsColorOverlay && videoBg.solidColorHex != null) {
        // [0:v] = color source, [1:v] = concat frames → overlay → [base]
        backgroundFilter = buildSolidFilter(
          videoWidth,
          videoHeight,
          in10Bit: in10Bit,
        );
      } else if (needsBlurOverlay) {
        final blurZoom = await SettingsUtil.loadBlurZoom(projectId.toString());
        final blurStrength = await SettingsUtil.loadBlurStrength(
          projectId.toString(),
        );
        backgroundFilter = buildBlurFilter(
          videoWidth,
          videoHeight,
          blurZoom: blurZoom,
          blurStrength: blurStrength,
          in10Bit: in10Bit,
        );
      }

      // Build combined filter chain
      final filterResult = buildFilterChain(
        colorOverlayFilter: backgroundFilter.isNotEmpty
            ? backgroundFilter
            : null,
        dateStampOverlay: dateStampOverlay,
        watermarkFilterPart: watermarkFilterPart,
        watermarkInputIndex: watermarkInputIndex,
        pixelFormat: pixFmt,
        framesInput: idxOffset,
        frames: frames.only(videoPaths),
        videoWidth: videoWidth,
        videoHeight: videoHeight,
        in10Bit: in10Bit,
      );
      LogService.instance.log(
        "[VIDEO] Filter chain length: ${filterResult.filterComplex.length}, "
        "overlays in ${in10Bit ? '10' : '8'} bit",
      );

      final String listPath = await _writeConcatList(videoPaths, framerate);
      LogService.instance.log("[VIDEO] Concat list: $listPath");

      final String rateControl;

      if (finalCodec == VideoCodec.vp9) {
        rateControl = "-b:v ${kbps}k -crf 30 -row-mt 1 -auto-alt-ref 0";
      } else if (finalCodec.usesBitrateControl) {
        rateControl =
            "-b:v ${kbps}k -maxrate ${(kbps * 1.5).round()}k -bufsize ${(kbps * 3).round()}k";
      } else {
        rateControl = ''; // ProRes doesn't use bitrate control
      }

      LogService.instance.log(
        "[VIDEO] Encoding config: codec=${finalCodec.displayName}, encoder=${encoders.first}, "
        "resolution=$resolution, bitrate=${kbps}k, pixFmt=$pixFmt, "
        "highBitDepth=${frames.highBitDepth}, rateControl=$rateControl",
      );

      // Build movflags
      final String movFlags = finalCodec.usesMovFlags
          ? '-movflags +faststart'
          : '';

      // The graph goes through -filter_complex rather than -vf: on FFmpeg 6.1
      // the simple-graph path gives the first photo one frame too few below 10
      // photos/s (199 frames for 20 photos at 1 fps), the complex-graph path
      // gives it the full count.
      // Build the color source input (before concat) when needed
      final int outFps = outputFps(framerate);
      final String colorSourceInput =
          needsColorOverlay && videoBg.solidColorHex != null
          ? '-f lavfi -i "${solidColorSource(videoBg.solidColorHex!, videoWidth, videoHeight, framerate, in10Bit: in10Bit)}" '
          : '';

      // -fps_mode is the current spelling of -vsync, which FFmpeg 9 no longer
      // accepts.
      String commandFor(String encoder, String? handedLog) =>
          "-y "
          "$colorSourceInput"
          "${framesInputArgs(framerate).join(' ')} "
          "-i \"$listPath\" "
          "$dateStampInputs"
          "$watermarkInput "
          "-fps_mode cfr -r $outFps "
          '-filter_complex "${filterResult.filterComplex}" '
          '-map "${filterResult.mapLabel}" '
          "-c:v $encoder $rateControl "
          "${handedLog != null ? '$_handedOption "$handedLog" ' : ''}"
          "${videoHasAlpha ? '' : '-g 240 '}$movFlags $codecTag "
          "${_videoColourArgs.join(' ')} "
          "-pix_fmt $pixFmt "
          "\"$privateOutputPath\"";

      LogService.instance.log(
        "[VIDEO] Command stats: "
        "filter_complex=${filterResult.filterComplex.length} chars",
      );

      try {
        LogService.instance.log(
          "[VIDEO] Using mobile (FFmpegKit) encoding path",
        );

        final int inputFrames = await _countConcatFrames(listPath);

        // Verify date stamp PNGs still exist on disk before FFmpeg reads them.
        // Android can evict temp/cache files at any time.
        if (dateStampOverlay != null) {
          int missing = 0;
          for (final pngPath in dateStampOverlay.pngInputPaths) {
            if (!await File(pngPath).exists()) {
              missing++;
              LogService.instance.log(
                "[VIDEO] WARNING: Date stamp PNG missing: $pngPath",
              );
            }
          }
          LogService.instance.log(
            "[VIDEO] Date stamp PNG check: "
            "${dateStampOverlay.pngInputPaths.length - missing}/${dateStampOverlay.pngInputPaths.length} exist on disk",
          );
        }

        Future<EncodeResult> encodeWith(
          String encoder,
          String? handedLog,
        ) async {
          final String ffmpegCommand = commandFor(encoder, handedLog);
          LogService.instance.log(
            "[VIDEO] Executing ffmpeg command: $ffmpegCommand",
          );
          await LogService.instance.flush();

          // Reset throttle counters for new compilation
          _logLineCount = 0;
          _lastProgressUpdate = DateTime.now();
          final monitor = EncodeMonitor(
            inputFrames: inputFrames,
            inputFps: framerate,
          );

          // This session's logs only: progress from another session must never
          // reach this compile's callback.
          final run = FFmpegProcessManager.instance.startSession(
            ffmpegCommand,
            onLog: (kitlog.Log log) {
              final String output = log.getMessage();
              monitor.onLine(output);
              // Always parse for progress (internally throttled)
              parseFFmpegOutput(output, framerate, setCurrentFrame);
              // Throttle logging to reduce UI thread load
              _logLineCount++;
              // Log every line for the first 20 lines (catch early native crashes),
              // then every 5th line after that. Warnings and errors always.
              final bool shouldLog =
                  _logLineCount <= 20 ||
                  _logLineCount % _logEveryNthLine == 0 ||
                  log.getLevel() <= _avLogWarning;
              if (shouldLog) {
                LogService.instance.log("[FFMPEG] $output");
                // Flush early lines so we know FFmpeg started, then periodically
                // so crash logs survive. Fire-and-forget (callback is sync).
                if (_logLineCount <= 20 || _logLineCount % 50 == 0) {
                  LogService.instance.flush();
                }
              }
            },
          );
          void cancelRun() => unawaited(run.cancel());
          job.token.addListener(cancelRun);
          final int exitCode;
          try {
            exitCode = await run.exitCode;
          } finally {
            job.token.removeListener(cancelRun);
          }
          LogService.instance.log("[VIDEO] FFmpegKit return code: $exitCode");

          return monitor.result(
            exitCode: exitCode,
            cancelled: run.cancelRequested,
            framesWritten: monitor.waitForClosingReport,
          );
        }

        final String encodedPath = privateOutputPath;
        final (:outcome, problem: _) = await encodeAndPublish(
          job: job,
          encoders: encoders,
          output: File(encodedPath),
          published: File(videoOutputPath),
          encode: encodeWith,
          publish: () => _publishAndRecord(
            job: job,
            privatePath: encodedPath,
            publishPath: videoOutputPath,
            newVideoNeededAtStart: newVideoNeededAtStart,
            addRecord: () => DB.instance.addVideo(
              projectId,
              resolution,
              wmSettingsMobile.enabled.toString(),
              wmSettingsMobile.pos,
              totalPhotoCount,
              framerate,
            ),
          ),
          replace: () => _publishVideo(job, encodedPath, videoOutputPath),
          onRetry: () => setCurrentFrame?.call(0),
        );

        await _cleanupDateStampTemp(dateStampOverlay);
        await _deleteQuietly(listPath);
        return outcome;
      } catch (e, stackTrace) {
        LogService.instance.log("[VIDEO] ERROR in video compilation: $e");
        LogService.instance.log("[VIDEO] Stack trace: $stackTrace");
        await _cleanupDateStampTemp(dateStampOverlay);
        await _deleteQuietly(listPath);
        return CompileOutcome.failed;
      }
    } catch (e, stackTrace) {
      LogService.instance.log("[VIDEO] ERROR in createTimelapse: $e");
      LogService.instance.log("[VIDEO] Stack trace: $stackTrace");
      return CompileOutcome.failed;
    } finally {
      // Anything not published (cancelled, failed, rejected) is discarded.
      // After a publish the private file has already been renamed away.
      if (privateOutputPath != null) await _deleteQuietly(privateOutputPath);
    }
  }

  /// FFmpeg's AV_LOG_WARNING level; lower values are more severe.
  static const int _avLogWarning = 24;

  static const String _privateOutputPrefix = '.agelapse-job';

  /// Where job [jobId] encodes before its result is published over
  /// [videoOutputPath]. Same folder, so publishing is a same-volume rename.
  static String privateOutputPathFor(String videoOutputPath, int jobId) =>
      path.join(
        path.dirname(videoOutputPath),
        '$_privateOutputPrefix$jobId${path.extension(videoOutputPath)}',
      );

  /// Makes FFmpeg list each frame it hands to the encoder in a file.
  static const String _handedOption = '-stats_enc_pre';

  /// Whether FFmpeg ended with "No space left on device" (-ENOSPC): -28 on
  /// Windows, its low byte on macOS and Linux. On iOS and Android, and with an
  /// FFmpeg older than 6 on Linux, it is 1 like other failures, so a full disk
  /// cannot be told apart there.
  static bool _isDiskFull(int exitCode) => exitCode == -28 || exitCode == 228;

  /// Encodes into [output] with each of [encoders] in turn until one gives a
  /// video that may be published, and publishes it.
  ///
  /// [EncodeResult.problemWith] alone decides what may be published. Only
  /// then, with the video in place and the job announced as published, is
  /// VideoToolbox's work checked and, if it damaged frames, done again (see
  /// [_repairPublished]), unless there is no other encoder left. Nobody waits
  /// for that, and whatever interrupts it, the user has the video.
  ///
  /// [encode] gets the encoder and, except where a failure would refuse the
  /// video, a file for FFmpeg to list the frames it hands to that encoder.
  /// [publish] moves [output] to [published] and records it; [replace] only
  /// moves it. [problem] in the answer says why nothing could be published;
  /// it is null if the encode was not to blame.
  @visibleForTesting
  static Future<({CompileOutcome outcome, String? problem})> encodeAndPublish({
    required CompileJob job,
    required List<String> encoders,
    required File output,
    required File published,
    required Future<EncodeResult> Function(String encoder, String? handedLog)
    encode,
    required Future<CompileOutcome> Function() publish,
    required Future<bool> Function() replace,
    Future<FrameCheck> Function(
          File output,
          int? frames,
          CancellationToken token,
          Duration encodeTime,
        )
        checkFrames =
        VideoFrameCheck.check,
    void Function()? onRetry,
  }) async {
    Future<_EncodeTry> tryEncoder(int index, {required bool countHanded}) =>
        _tryEncoder(
          encoders[index],
          output: output,
          // A new name every time: inside the app (iOS), FFmpeg keeps these
          // files by name, and one left by a broken session would be reused.
          handedLog: countHanded ? File('${output.path}.$index.frames') : null,
          encode: encode,
        );

    final int last = encoders.length - 1;
    var index = 0;
    late _EncodeTry encoded;
    while (true) {
      encoded = await tryEncoder(index, countHanded: index < last);
      final EncodeResult result = encoded.result;
      if (result.cancelled || job.isCancelled) {
        LogService.instance.log(
          "[VIDEO] Job ${job.id} was cancelled; discarding its output",
        );
        return (outcome: CompileOutcome.cancelled, problem: null);
      }
      final String? problem = await result.problemWith(output);
      if (problem == null) break;
      if (index == last ||
          result.failedOnInput ||
          // Another encoder would get the same photos.
          (result.isFarTooShort && await encoded.lostFrames == 0)) {
        LogService.instance.log(
          "[VIDEO] Job ${job.id} rejected ($problem); keeping the previous video",
        );
        job.failureMessage = result.failureMessage;
        return (
          outcome: _isDiskFull(result.exitCode)
              ? CompileOutcome.diskFull
              : CompileOutcome.failed,
          problem: problem,
        );
      }
      // Room will not come from another encoder, so only the last is tried.
      final int next = _isDiskFull(result.exitCode) ? last : index + 1;
      LogService.instance.log(
        "[VIDEO] Encoder '${encoders[index]}' failed ($problem); "
        "encoding again with '${encoders[next]}'",
      );
      index = next;
      _restartProgress(onRetry);
    }

    final CompileOutcome outcome = await publish();
    if (outcome == CompileOutcome.published) {
      // Before anyone is told, so that no crash while they watch the video
      // counts against the compile.
      await CrashLoopGuard.instance.compileFinished(job.projectId);
      job.announcePublished();
    }
    if (outcome == CompileOutcome.published &&
        index < last &&
        VideoCodec.isVideoToolbox(encoders[index])) {
      await CrashLoopGuard.instance.runVideoCheck(
        job.projectId,
        () => _repairPublished(
          job: job,
          encoded: encoded,
          published: published,
          output: output,
          retries: [
            for (var i = index + 1; i < encoders.length; i++)
              () => tryEncoder(i, countHanded: true),
          ],
          replace: replace,
          checkFrames: checkFrames,
        ),
      );
    }
    return (outcome: outcome, problem: null);
  }

  /// Checks the video just published, and while VideoToolbox damaged the one
  /// in place, encodes again and replaces it with any that shows more.
  ///
  /// VideoToolbox can lose a frame, write one without a picture, or give the
  /// file a header that does not fit its frames, all with exit code 0. Only
  /// counts prove it: fewer frames written than FFmpeg handed over, or fewer
  /// pictures decoded than written. Never throws.
  ///
  /// Stops once a new video is needed: the photos have changed since, and
  /// another encode would mix old and new ones.
  static Future<void> _repairPublished({
    required CompileJob job,
    required _EncodeTry encoded,
    required File published,
    required File output,
    required List<Future<_EncodeTry> Function()> retries,
    required Future<bool> Function() replace,
    required Future<FrameCheck> Function(
      File output,
      int? frames,
      CancellationToken token,
      Duration encodeTime,
    )
    checkFrames,
  }) async {
    Future<_FrameCounts> count(_EncodeTry encoded, File video) async {
      final int? written = await encoded.framesWritten;
      final int lost = await encoded.lostFrames ?? 0;
      final check = written == 0
          ? const FrameCheck(pictures: 0)
          : await checkFrames(video, written, job.token, encoded.time);
      return (
        written: written,
        pictures: check.pictures,
        fault: lost > 0
            ? 'wrote $written of ${encoded.handed} frames'
            : check.problem,
      );
    }

    _FrameCounts? inPlace;
    try {
      inPlace = await count(encoded, published);
      for (final retry in retries) {
        final String? fault = inPlace!.fault;
        if (fault == null || job.isCancelled) return;
        if (await newVideoNeeded(job.projectId)) return;
        LogService.instance.log(
          "[VIDEO] Published video is damaged ($fault); encoding again",
        );
        final again = await retry();
        if (again.result.cancelled || job.isCancelled) return;
        final String? problem = await again.result.problemWith(output);
        if (problem != null) {
          LogService.instance.log("[VIDEO] That one failed ($problem)");
          if (_isDiskFull(again.result.exitCode) ||
              again.result.failedOnInput) {
            break;
          }
          continue;
        }
        final counts = await count(again, output);
        if (job.isCancelled) return;
        if (_showsMore(counts, inPlace)) {
          if (await newVideoNeeded(job.projectId)) return;
          // What kept this one from its place would keep the next one too.
          if (!await replace()) break;
          inPlace = counts;
          LogService.instance.log(
            "[VIDEO] Job ${job.id} replaced its damaged video",
          );
          VideoCompileCoordinator.instance.announceReplacement(job.projectId);
        }
      }
      if (inPlace?.fault case final fault?) {
        LogService.instance.log(
          "[VIDEO] WARNING: the published video is damaged ($fault), and no "
          "other encode was better",
        );
      }
    } catch (e, stackTrace) {
      LogService.instance.log(
        "[VIDEO] Checking the published video failed: $e\n$stackTrace",
      );
    } finally {
      // First, so that there is room for the note.
      await _deleteQuietly(output.path);
      // The user left the app, or asked for something else: next time.
      if (inPlace?.fault != null &&
          job.isCancelled &&
          await CrashLoopGuard.instance.mayAskForVideo(job.projectId)) {
        await askForNewVideo(job.projectId);
      }
    }
  }

  /// Whether [again] is known to show more pictures than [inPlace]. Where
  /// none of the two could be decoded, the frames written stand in for them.
  static bool _showsMore(_FrameCounts again, _FrameCounts inPlace) {
    final int before = inPlace.pictures ?? inPlace.written ?? 0;
    final int? now = inPlace.pictures == null || before == 0
        ? again.pictures ?? again.written
        : again.pictures;
    return now != null && now > before;
  }

  /// Has the next run make [projectId]'s video again. Replaced in tests.
  @visibleForTesting
  static Future<void> Function(int projectId) askForNewVideo = _askForNewVideo;

  static Future<void> _askForNewVideo(int projectId) async {
    try {
      await DB.instance.setNewVideoNeeded(projectId);
    } catch (e) {
      LogService.instance.log("[VIDEO] Could not ask for a new video: $e");
    }
  }

  /// Whether [projectId]'s video no longer matches its photos or settings.
  /// Replaced in tests.
  @visibleForTesting
  static Future<bool> Function(int projectId) newVideoNeeded = _newVideoNeeded;

  static Future<bool> _newVideoNeeded(int projectId) async {
    try {
      return (await DB.instance.getNewVideoNeeded(projectId) ?? 0) != 0;
    } catch (e) {
      LogService.instance.log("[VIDEO] Could not tell if photos changed: $e");
      return false;
    }
  }

  /// The time left is worked out from the speed of the encode that runs.
  static void _restartProgress(void Function()? onRetry) {
    _encodingStopwatch
      ..stop()
      ..reset();
    onRetry?.call();
  }

  static Future<_EncodeTry> _tryEncoder(
    String encoder, {
    required File output,
    required File? handedLog,
    required Future<EncodeResult> Function(String encoder, String? handedLog)
    encode,
  }) async {
    // What an earlier try left must not pass for this one's.
    await _deleteQuietly(output.path);
    final watch = Stopwatch()..start();
    try {
      final result = await encode(encoder, handedLog?.path);
      watch.stop();
      await debugAfterEncode?.call(encoder, output);
      return _EncodeTry(
        result,
        handed: handedLog == null ? null : await _countLines(handedLog),
        time: watch.elapsed,
      );
    } finally {
      if (handedLog != null) await _deleteQuietly(handedLog.path);
    }
  }

  /// Lines in [file], or null if it cannot be read.
  static Future<int?> _countLines(File file) async {
    try {
      var lines = 0;
      await for (final chunk in file.openRead()) {
        for (final byte in chunk) {
          if (byte == 0x0A) lines++;
        }
      }
      return lines;
    } catch (_) {
      return null;
    }
  }

  /// Moves a finished encode over the project's video and records it.
  static Future<CompileOutcome> _publishAndRecord({
    required CompileJob job,
    required String privatePath,
    required String publishPath,
    required int newVideoNeededAtStart,
    required Future<void> Function() addRecord,
  }) async {
    if (!await _publishVideo(job, privatePath, publishPath)) {
      return job.isCancelled ? CompileOutcome.cancelled : CompileOutcome.failed;
    }
    await addRecord();
    if (newVideoNeededAtStart != 0) {
      await DB.instance.clearNewVideoNeededIfUnchanged(
        job.projectId,
        newVideoNeededAtStart,
      );
    }
    LogService.instance.log(
      "[VIDEO] Job ${job.id} published $publishPath, record added to database",
    );
    return CompileOutcome.published;
  }

  /// Moves a checked encode over the project's video. Returns false, leaving
  /// the previous video in place, if the job was cancelled, the project was
  /// deleted, or the move fails.
  static Future<bool> _publishVideo(
    CompileJob job,
    String privatePath,
    String publishPath,
  ) async {
    if (job.isCancelled) return false;
    if (await DB.instance.getProjectNameById(job.projectId) == null) {
      LogService.instance.log(
        "[VIDEO] Project ${job.projectId} no longer exists; not publishing job ${job.id}",
      );
      return false;
    }
    // A rename replaces the old file in one step. On Windows it can fail
    // while a player still holds the old file, so retry briefly.
    const retryDelays = [
      Duration(milliseconds: 200),
      Duration(milliseconds: 500),
      Duration(seconds: 1),
    ];
    for (var attempt = 0; ; attempt++) {
      if (job.isCancelled) return false;
      try {
        await File(privatePath).rename(publishPath);
        break;
      } on FileSystemException catch (e) {
        if (attempt >= retryDelays.length) {
          LogService.instance.log(
            "[VIDEO] Could not publish job ${job.id}: $e; keeping the previous video",
          );
          return false;
        }
        await Future.delayed(retryDelays[attempt]);
      }
    }
    // Only now that the new video is in place: remove the project's video in
    // other containers (e.g. the .mp4 after switching to ProRes .mov).
    final videoDir = path.dirname(publishPath);
    final currentExt = path.extension(publishPath);
    for (final ext in ['.mp4', '.mov', '.webm']) {
      if (ext == currentExt) continue;
      final oldFile = File(path.join(videoDir, 'agelapse$ext'));
      if (await oldFile.exists()) {
        LogService.instance.log(
          "[VIDEO] Removing old video file: ${oldFile.path}",
        );
        await _deleteQuietly(oldFile.path);
      }
    }
    return true;
  }

  /// Deletes encode output left behind by compiles that never finished (the
  /// app was killed or suspended mid-encode). Only call while no compile is
  /// running.
  static Future<void> deleteAbandonedOutputs(int projectId) async {
    final videosDir = Directory(
      path.join(await DirUtils.getProjectDirPath(projectId), 'videos'),
    );
    if (!await videosDir.exists()) return;
    await for (final entity in videosDir.list(recursive: true)) {
      if (entity is File &&
          path.basename(entity.path).startsWith(_privateOutputPrefix)) {
        LogService.instance.log(
          "[VIDEO] Deleting abandoned encode output: ${entity.path}",
        );
        await _deleteQuietly(entity.path);
      }
    }
  }

  static Future<int> _countConcatFrames(String listPath) async {
    try {
      final lines = await File(listPath).readAsLines();
      return lines.where((line) => line.startsWith('file ')).length;
    } catch (_) {
      return 0;
    }
  }

  static Future<void> _deleteQuietly(String filePath) async {
    try {
      final file = File(filePath);
      if (await file.exists()) await file.delete();
    } catch (e) {
      LogService.instance.log("[VIDEO] Could not delete $filePath: $e");
    }
  }

  /// Compiles [projectId]'s video and returns true if a new video was
  /// published. Serialized with every other compile; see [compileVideo].
  static Future<bool> createTimelapseFromProjectId(
    int projectId,
    Function(int currentFrame)? setCurrentFrame,
  ) async {
    final outcome = await compileVideo(
      projectId,
      setCurrentFrame,
      reason: 'createTimelapseFromProjectId',
    );
    return outcome == CompileOutcome.published;
  }

  /// Compiles [projectId]'s video through [VideoCompileCoordinator]: any
  /// running compile is cancelled and awaited first, and the result only
  /// replaces the current video if it finishes cleanly.
  static Future<CompileOutcome> compileVideo(
    int projectId,
    Function(int currentFrame)? setCurrentFrame, {
    void Function(int done, int total)? onColourProgress,
    required String reason,
  }) {
    LogService.instance.log(
      "[VIDEO] compileVideo called: projectId: $projectId, reason: $reason",
    );
    return VideoCompileCoordinator.instance.compile(
      projectId,
      onProgress: setCurrentFrame == null
          ? null
          : (frame) => setCurrentFrame(frame),
      onColourProgress: onColourProgress,
      reason: reason,
    );
  }

  /// Runs one compile for [VideoCompileCoordinator].
  static Future<CompileOutcome> compileForJob(
    CompileJob job,
    void Function(int frame)? setCurrentFrame,
  ) async {
    final int projectId = job.projectId;
    try {
      // Before the flag is read: repaired frames ask for a new video, and this
      // compile is the one that makes it.
      final hasSpace = await FrameColourService.instance.repairProject(
        projectId,
        isCancelled: () => job.isCancelled,
        onProgress: job.onColourProgress,
      );
      if (job.isCancelled) return CompileOutcome.cancelled;
      if (!hasSpace) return CompileOutcome.diskFull;

      // First, so a rebuild request made while inputs load isn't cleared.
      final int newVideoNeededAtStart =
          await DB.instance.getNewVideoNeeded(projectId) ?? 0;
      String projectOrientation = await SettingsUtil.loadProjectOrientation(
        projectId.toString(),
      );
      final List<Map<String, dynamic>> stabilizedPhotos = await DB.instance
          .getStabilizedPhotosByProjectID(projectId, projectOrientation);
      LogService.instance.log(
        "[VIDEO] Found ${stabilizedPhotos.length} stabilized photos for orientation: $projectOrientation",
      );
      if (stabilizedPhotos.isEmpty) {
        LogService.instance.log("[VIDEO] No stabilized photos found, aborting");
        return CompileOutcome.failed;
      }

      final int framerate = await SettingsUtil.loadFramerate(
        projectId.toString(),
      );
      LogService.instance.log("[VIDEO] Loaded framerate: $framerate");

      if (job.isCancelled) return CompileOutcome.cancelled;
      return await createTimelapse(
        job,
        framerate,
        stabilizedPhotos.length,
        setCurrentFrame,
        newVideoNeededAtStart: newVideoNeededAtStart,
        orientation: projectOrientation,
      );
    } catch (e, stackTrace) {
      LogService.instance.log("[VIDEO] ERROR in compileForJob: $e");
      LogService.instance.log("[VIDEO] Stack trace: $stackTrace");
      return CompileOutcome.failed;
    }
  }

  static Future<int> getOptimalFramerateFromStabPhotoCount(
    int projectId,
  ) async {
    final int stabPhotoCount = await getStabilizedPhotoCount(projectId);
    const List<int> thresholds = [2, 4, 6, 8, 12, 16];
    const List<int> framerates = [2, 3, 4, 6, 8, 10, 14];

    for (int i = 0; i < thresholds.length; i++) {
      if (stabPhotoCount < thresholds[i]) {
        return framerates[i];
      }
    }
    return framerates.last;
  }

  /// Parses FFmpeg output to extract frame progress.
  /// Throttled to max 10 updates/second to prevent UI lag.
  static void parseFFmpegOutput(
    String output,
    int framerate,
    Function(int currentFrame)? setCurrentFrame,
  ) {
    final RegExp frameRegex = RegExp(r'frame=\s*(\d+)');
    final matches = frameRegex.allMatches(output);
    final match = matches.isNotEmpty ? matches.last : null;
    if (match == null) return;

    final int videoFrame = int.parse(match.group(1)!);
    final int outFps = outputFps(framerate);
    final int currFrame = (videoFrame * framerate) ~/ outFps;
    currentFrame = currFrame;

    // Throttle callback to prevent UI lag (max 10 updates/sec)
    if (setCurrentFrame != null) {
      final now = DateTime.now();
      if (now.difference(_lastProgressUpdate) >= _progressThrottleInterval) {
        _lastProgressUpdate = now;
        setCurrentFrame(currentFrame);
      }
    }
  }

  static Future<int> getStabilizedPhotoCount(int projectId) async {
    String projectOrientation = await SettingsUtil.loadProjectOrientation(
      projectId.toString(),
    );
    return await DB.instance.getStabilizedPhotoCountByProjectID(
      projectId,
      projectOrientation,
    );
  }

  static Future<bool> videoOutputSettingsChanged(
    int projectId,
    Map<String, dynamic>? newestVideo,
  ) async {
    if (newestVideo == null) return false;

    final bool newPhotos =
        newestVideo['photoCount'] !=
        await _getTotalPhotoCountByProjectId(projectId);
    if (newPhotos) {
      return true;
    }

    final framerateSetting = await _getFramerate(projectId);
    final bool framerateChanged = newestVideo['framerate'] != framerateSetting;
    if (framerateChanged) {
      return true;
    }

    final String watermarkEnabled = (await SettingsUtil.loadWatermarkSetting(
      projectId.toString(),
    )).toString();
    if (newestVideo['watermarkEnabled'] != watermarkEnabled) {
      return true;
    }

    final String watermarkPos = (await DB.instance.getSettingValueByTitle(
      'watermark_position',
    )).toLowerCase();
    if (newestVideo['watermarkPos'] != watermarkPos) {
      return true;
    }

    return false;
  }

  static Future<int> _getTotalPhotoCountByProjectId(int projectId) async {
    String projectOrientation = await SettingsUtil.loadProjectOrientation(
      projectId.toString(),
    );
    List<Map<String, dynamic>> allStabilizedPhotos = await DB.instance
        .getStabilizedPhotosByProjectID(projectId, projectOrientation);
    return allStabilizedPhotos.length;
  }

  static Future<int> _getFramerate(int projectId) async =>
      await SettingsUtil.loadFramerate(projectId.toString());

  static String getWatermarkFilter(
    double opacity,
    String watermarkPos,
    int offset,
  ) {
    String watermarkFilter =
        "[1:v]format=rgba,colorchannelmixer=aa=$opacity[watermark];[0:v][watermark]overlay=";

    switch (watermarkPos) {
      case "lower left":
        watermarkFilter += "$offset:main_h-overlay_h-$offset";
        break;
      case "lower right":
        watermarkFilter += "main_w-overlay_w-$offset:main_h-overlay_h-$offset";
        break;
      case "upper left":
        watermarkFilter += "$offset:$offset";
        break;
      case "upper right":
        watermarkFilter += "main_w-overlay_w-$offset:$offset";
        break;
      default:
        watermarkFilter += "$offset:main_h-overlay_h-$offset";
        break;
    }

    return watermarkFilter;
  }

  static const String _winFfmpegAssetPath = 'assets/ffmpeg/windows/ffmpeg.exe';
  static const String _winMarkerName = 'ffmpeg.version';
  static const List<String> _winFfmpegDlls = [
    'libgcc_s_seh-1.dll',
    'libwinpthread-1.dll',
  ];

  /// Identifies the bundled Windows ffmpeg files: the first 16 hex digits of
  /// the SHA-256 of ffmpeg.exe and its DLLs, one after the other. Replacing
  /// the files changes it, and an upgraded app then extracts the new ones.
  @visibleForTesting
  static const String winFfmpegId = '18ea3c54a9f6323a';

  @visibleForTesting
  static List<String> get winFfmpegAssets => [
    _winFfmpegAssetPath,
    for (final dll in _winFfmpegDlls) 'assets/ffmpeg/windows/$dll',
  ];

  static Future<String> _ensureBundledFfmpeg() async {
    if (!Platform.isWindows) {
      return '';
    }
    final dir = await getApplicationSupportDirectory();
    return extractBundledFfmpeg(
      Directory(path.join(dir.path, 'bin')),
      (asset) async => (await rootBundle.load(asset)).buffer.asUint8List(),
    );
  }

  /// Puts the bundled Windows ffmpeg in [binDir] unless this same one is
  /// already there, and returns the path of ffmpeg.exe.
  @visibleForTesting
  static Future<String> extractBundledFfmpeg(
    Directory binDir,
    Future<List<int>> Function(String asset) load,
  ) async {
    LogService.instance.log("[VIDEO] Ensuring bundled ffmpeg is extracted...");
    if (!await binDir.exists()) {
      LogService.instance.log("[VIDEO] Creating bin directory: ${binDir.path}");
      await binDir.create(recursive: true);
    }
    final exePath = path.join(binDir.path, 'ffmpeg.exe');
    final marker = File(path.join(binDir.path, _winMarkerName));
    final exeExists = await File(exePath).exists();
    final extractedId = await marker.exists()
        ? (await marker.readAsString()).trim()
        : null;
    final needsWrite = !exeExists || extractedId != winFfmpegId;
    LogService.instance.log(
      "[VIDEO] ffmpeg.exe exists: $exeExists, marker: $extractedId, "
      "bundled: $winFfmpegId, needs extraction: $needsWrite",
    );
    if (needsWrite) {
      LogService.instance.log(
        "[VIDEO] Extracting bundled ffmpeg from assets...",
      );
      try {
        await File(
          exePath,
        ).writeAsBytes(await load(_winFfmpegAssetPath), flush: true);
        // Extract required DLLs alongside ffmpeg.exe.
        for (final dll in _winFfmpegDlls) {
          try {
            await File(path.join(binDir.path, dll)).writeAsBytes(
              await load('assets/ffmpeg/windows/$dll'),
              flush: true,
            );
            LogService.instance.log("[VIDEO] Extracted DLL: $dll");
          } catch (e) {
            LogService.instance.log(
              "[VIDEO] WARNING: Could not extract $dll: $e",
            );
          }
        }
        await marker.writeAsString(winFfmpegId, flush: true);
        LogService.instance.log(
          "[VIDEO] Bundled ffmpeg extracted successfully to: $exePath",
        );
      } catch (e) {
        LogService.instance.log("[VIDEO] ERROR extracting bundled ffmpeg: $e");
        rethrow;
      }
    }
    return exePath;
  }

  static Future<String> _findFfmpegOnPath() async {
    final cmd = Platform.isWindows ? 'where' : 'which';
    LogService.instance.log(
      "[VIDEO] Searching for ffmpeg on PATH using '$cmd'...",
    );
    try {
      final result = await Process.run(cmd, ['ffmpeg'], runInShell: true);
      if (result.exitCode == 0) {
        final lines = (result.stdout as String).trim().split(RegExp(r'\r?\n'));
        for (final line in lines) {
          final p = line.trim();
          if (p.isNotEmpty && await File(p).exists()) {
            LogService.instance.log("[VIDEO] Found ffmpeg on PATH: $p");
            return p;
          }
        }
      }
      LogService.instance.log(
        "[VIDEO] ffmpeg not found on PATH (exit code: ${result.exitCode})",
      );
    } catch (e) {
      LogService.instance.log("[VIDEO] Error searching PATH for ffmpeg: $e");
    }
    return '';
  }

  /// The ffmpeg that makes the videos on Windows and Linux.
  @visibleForTesting
  static Future<String> resolveFfmpegPath() async {
    LogService.instance.log("[VIDEO] Resolving ffmpeg path...");
    if (Platform.isWindows) {
      try {
        final bundled = await _ensureBundledFfmpeg();
        if (bundled.isNotEmpty && await File(bundled).exists()) {
          LogService.instance.log("[VIDEO] Using bundled ffmpeg: $bundled");
          return bundled;
        }
      } catch (e) {
        LogService.instance.log("[VIDEO] Failed to use bundled ffmpeg: $e");
      }
      final onPathWin = await _findFfmpegOnPath();
      if (onPathWin.isNotEmpty) {
        LogService.instance.log("[VIDEO] Using ffmpeg from PATH: $onPathWin");
        return onPathWin;
      }
      LogService.instance.log(
        "[VIDEO] WARNING: No ffmpeg found, falling back to 'ffmpeg' command",
      );
      return 'ffmpeg';
    } else {
      // Linux/macOS path resolution
      if (Platform.isLinux) {
        final bundled = bundledLinuxFfmpeg();
        if (bundled != null) {
          LogService.instance.log("[VIDEO] Using bundled ffmpeg: $bundled");
          return bundled;
        }

        // The Flatpak has its own (flatpak/ffmpeg.yaml). The runtime's
        // ffmpeg, also on PATH there, cannot draw date stamps.
        const flatpakBundled = '/app/bin/ffmpeg';
        if (await File(flatpakBundled).exists()) {
          LogService.instance.log(
            "[VIDEO] Using Flatpak bundled ffmpeg: $flatpakBundled",
          );
          return flatpakBundled;
        }
      }

      // Standard PATH lookup for macOS and Linux without the bundled ffmpeg
      final onPath = await _findFfmpegOnPath();
      if (onPath.isNotEmpty) return onPath;

      // Final fallback; rely on ffmpeg being in PATH
      LogService.instance.log(
        "[VIDEO] Using 'ffmpeg' command (assuming it's in PATH)",
      );
      return 'ffmpeg';
    }
  }

  static Future<void> _ensureOutDir(String outputPath) async {
    final outDir = Directory(path.dirname(outputPath));
    if (!await outDir.exists()) {
      await outDir.create(recursive: true);
    }
  }

  /// Returns a set of valid timestamps from the database for the given project and orientation.
  /// Used to validate filesystem files against the database to prevent orphaned files from appearing in videos.
  static Future<Set<int>> _getValidTimestampsFromDB(
    int projectId,
    String orientation,
  ) async {
    final photos = await DB.instance.getStabilizedPhotosByProjectID(
      projectId,
      orientation,
    );
    final Set<int> timestamps = {};
    for (final photo in photos) {
      final ts = int.tryParse(photo['timestamp']?.toString() ?? '');
      if (ts != null) {
        timestamps.add(ts);
      }
    }
    return timestamps;
  }

  /// The frames in [framesDir], apart by whether their photo is still in the
  /// project.
  static Future<({List<String> valid, List<String> orphaned})> _framesByPhoto(
    String framesDir,
    int projectId,
    String orientation,
  ) async {
    final validTimestamps = await _getValidTimestampsFromDB(
      projectId,
      orientation,
    );
    final List<String> valid = [];
    final List<String> orphaned = [];
    await for (final entry in Directory(framesDir).list()) {
      if (entry is! File || !entry.path.toLowerCase().endsWith('.png')) {
        continue;
      }
      final timestamp = int.tryParse(path.basenameWithoutExtension(entry.path));
      (validTimestamps.contains(timestamp) ? valid : orphaned).add(entry.path);
    }
    return (valid: valid, orphaned: orphaned);
  }

  /// The frames of the photos in the project, in the order of the video. Tries
  /// to delete the frames that outlived their photo.
  static Future<List<String>> _framesToEncode(
    String framesDir,
    int projectId,
    String orientation,
  ) async {
    final (:valid, :orphaned) = await _framesByPhoto(
      framesDir,
      projectId,
      orientation,
    );
    valid.sort(GalleryUtils.compareByNumericBasename);
    if (orphaned.isEmpty) return valid;
    LogService.instance.log(
      "[VIDEO] Cleaning up ${orphaned.length} orphaned files",
    );
    // Batched to avoid overwhelming the filesystem.
    const int batchSize = 20;
    for (int i = 0; i < orphaned.length; i += batchSize) {
      await Future.wait(
        orphaned.skip(i).take(batchSize).map((filePath) async {
          try {
            await File(filePath).delete();
          } catch (e) {
            LogService.instance.log(
              "[VIDEO] Failed to delete orphaned file: $e",
            );
          }
        }),
      );
    }
    return valid;
  }

  /// The [framePaths] without those whose photo was deleted since they were
  /// listed. The video is made without them.
  static Future<List<String>> _stillInVideo(
    List<String> framePaths,
    int projectId,
    String orientation,
  ) async {
    final (:valid, orphaned: _) = await _framesByPhoto(
      path.dirname(framePaths.first),
      projectId,
      orientation,
    );
    final there = valid.toSet();
    final left = framePaths.where(there.contains).toList();
    if (left.isEmpty) throw StateError('All photos of the video are gone');
    return left;
  }

  /// Writes the list of [files], the frames of the video, that FFmpeg reads.
  static Future<String> _writeConcatList(List<String> files, int fps) async {
    if (fps <= 0) {
      throw ArgumentError('fps must be positive, got $fps');
    }
    LogService.instance.log(
      "[VIDEO] Building concat list of ${files.length} PNG files",
    );

    // Log sample files for debugging
    if (files.length >= 2) {
      LogService.instance.log(
        "[VIDEO] Frame range: ${path.basename(files.first)} → ${path.basename(files.last)}",
      );
    }

    // Log first few files to compare with ASS file
    for (int i = 0; i < files.length && i < 5; i++) {
      LogService.instance.log(
        "[VIDEO] Concat frame $i: ${path.basename(files[i])}",
      );
    }

    final tmpPath = path.join(
      Directory.systemTemp.path,
      'ffconcat_${DateTime.now().millisecondsSinceEpoch}.txt',
    );
    final f = File(tmpPath);
    // The durations record the intended pacing and keep the list usable on
    // its own. The encode passes input -r, which regenerates the timestamps
    // at exact multiples of 1/fps; the concat demuxer alone rounds these
    // durations to the PNG stream's 1/25 s clock.
    final String perFrame = (1.0 / fps).toStringAsFixed(6);
    LogService.instance.log("[VIDEO] Frame duration: ${perFrame}s (fps: $fps)");

    final sb = StringBuffer();
    for (final fp in files) {
      final norm = fp.replaceAll(r'\', '/');
      final esc = norm.replaceAll("'", r"'\''");
      sb.writeln("file '$esc'");
      sb.writeln('duration $perFrame');
    }
    sb.writeln('duration $perFrame');

    await f.writeAsString(sb.toString(), flush: true);
    LogService.instance.log("[VIDEO] Concat list written to: $tmpPath");
    return tmpPath;
  }

  /// Determines H.264 profile and level based on resolution.
  /// H.264 Level 4.1 only supports up to ~1920x1080.
  /// Level 5.1 supports up to 4096x2304 (4K).
  /// Level 6.0+ supports up to 8192x4320 (8K).
  static (String, String) _getH264ProfileAndLevel(String resolution) {
    if (resolution == "8K" || _resolutionNeedsHevc(resolution)) {
      // 8K or custom resolution above 4K needs Level 6.0, High profile
      return ('high', '6.0');
    }
    if (resolution == "4K") {
      // 4K needs Level 5.1, High profile
      return ('high', '5.1');
    }
    // 1080p and below: Level 4.1, Main profile
    return ('main', '4.1');
  }

  /// Encodes with FFmpeg's executable and publishes the result; see
  /// [encodeAndPublish] for what it returns.
  static Future<({CompileOutcome outcome, String? problem})> _encodeDesktop({
    required CompileJob job,
    required String publishPath,
    required Future<CompileOutcome> Function() publish,
    required String ffmpegExe,
    required bool isMacOS,
    required List<String> framePaths,
    required String orientation,
    required String outputPath,
    required int fps,
    required int projectId,
    void Function(String line)? onLog,
    void Function(int frameIndex)? onProgress,
    DateStampOverlayInfo? dateStampOverlay,
    required VideoCodec effectiveCodec,
    required bool videoHasAlpha,
    bool needsColorOverlay = false,
    bool needsBlurOverlay = false,
    VideoBackground? videoBg,
    required int videoWidth,
    required int videoHeight,
    String? watermarkFilterPart,
    String? watermarkFilePath,
    int watermarkInputIndex = 0,
    required VideoFrames frames,
    void Function()? onRetry,
  }) async {
    LogService.instance.log(
      "[VIDEO] _encodeDesktop started (${isMacOS ? 'macOS' : 'Windows/Linux'})",
    );
    LogService.instance.log("[VIDEO] outputPath: $outputPath");
    LogService.instance.log("[VIDEO] fps: $fps");
    if (dateStampOverlay != null) {
      LogService.instance.log("[VIDEO] Date stamp overlay enabled (drawtext)");
    }

    LogService.instance.log("[VIDEO] Resolved ffmpeg executable: $ffmpegExe");

    await _ensureOutDir(outputPath);
    framePaths = await _stillInVideo(framePaths, projectId, orientation);
    frames = frames.only(framePaths);
    final listPath = await _writeConcatList(framePaths, fps);

    // Get resolution setting
    final resolution = await SettingsUtil.loadVideoResolution(
      projectId.toString(),
    );
    final kbps = pickBitrateKbps(resolution);

    // macOS-specific: auto-upgrade H.264 to HEVC for 8K (VideoToolbox limit)
    VideoCodec codec = effectiveCodec;
    if (isMacOS &&
        effectiveCodec == VideoCodec.h264 &&
        _resolutionNeedsHevc(
          resolution,
          actualWidth: videoWidth,
          actualHeight: videoHeight,
        )) {
      LogService.instance.log(
        "[VIDEO] 8K resolution detected, upgrading H.264 to HEVC (h264_videotoolbox doesn't support 8K)",
      );
      codec = VideoCodec.hevc;
    }

    LogService.instance.log(
      "[VIDEO] Resolution: $resolution, Codec: ${codec.name}, Bitrate: ${kbps}k",
    );

    // Video encoding settings based on codec model
    final pixFmt = codec.pixelFormatForSource(
      highBitDepth: frames.highBitDepth,
    );
    final List<String> encoders = codec.encoders(pixFmt);

    final ffmpeg = await _ffmpegCapabilitiesOf(ffmpegExe);
    final bool in10Bit = mixesIn10Bit(
      ffmpeg: ffmpeg,
      frames: frames,
      pixelFormat: pixFmt,
      hasBackground: needsColorOverlay || needsBlurOverlay,
      hasWatermark: watermarkFilterPart != null,
      videoWidth: videoWidth,
      videoHeight: videoHeight,
    );

    // Build FFmpeg arguments
    final args = <String>['-y'];

    // Add color source input (input 0) when compositing transparent PNGs onto solid bg
    if (needsColorOverlay && videoBg != null && videoBg.solidColorHex != null) {
      args.addAll([
        '-f',
        'lavfi',
        '-i',
        solidColorSource(
          videoBg.solidColorHex!,
          videoWidth,
          videoHeight,
          fps,
          in10Bit: in10Bit,
        ),
      ]);
    }

    // Add video frames input (input 0 normally, input 1 with color overlay).
    args.addAll([...framesInputArgs(fps), '-i', listPath]);

    // Add date stamp PNG inputs
    if (dateStampOverlay != null) {
      for (final pngPath in dateStampOverlay.pngInputPaths) {
        args.addAll(['-i', pngPath]);
      }
    }

    // Add watermark input
    if (watermarkFilePath != null) {
      args.addAll(['-i', watermarkFilePath]);
    }

    // Build filter_complex via shared filter chain builder
    final String? backgroundFilterStr;
    if (needsColorOverlay) {
      backgroundFilterStr = buildSolidFilter(
        videoWidth,
        videoHeight,
        in10Bit: in10Bit,
      );
    } else if (needsBlurOverlay) {
      final blurZoom = await SettingsUtil.loadBlurZoom(projectId.toString());
      final blurStrength = await SettingsUtil.loadBlurStrength(
        projectId.toString(),
      );
      backgroundFilterStr = buildBlurFilter(
        videoWidth,
        videoHeight,
        blurZoom: blurZoom,
        blurStrength: blurStrength,
        in10Bit: in10Bit,
      );
    } else {
      backgroundFilterStr = null;
    }

    final filterResult = buildFilterChain(
      colorOverlayFilter: backgroundFilterStr,
      dateStampOverlay: dateStampOverlay,
      watermarkFilterPart: watermarkFilterPart,
      watermarkInputIndex: watermarkInputIndex,
      pixelFormat: pixFmt,
      framesInput: needsColorOverlay ? 1 : 0,
      frames: frames,
      videoWidth: videoWidth,
      videoHeight: videoHeight,
      // On Windows any FFmpeg on the PATH stands in if ours cannot be used.
      hasLutrgb: !frames.hasDisplayP3 || await _ffmpegHas(ffmpegExe, 'lutrgb'),
      in10Bit: in10Bit,
    );
    // The graph goes to ffmpeg in a file: with a date stamp it can be far
    // longer than the OS allows on a command line. Deleted with the concat
    // list once the encode ends.
    // Always a complex graph, never -vf: on FFmpeg 6.1 (the Linux distro
    // builds) the simple-graph path gives the first photo one frame too few
    // below 10 photos/s.
    String? graphFile;
    final (:inputArgs, :graph) = ffmpeg.withSecondInput(
      filterResult.filterComplex,
      inputCount: args.where((arg) => arg == '-i').length,
      fps: fps,
    );
    args.addAll(inputArgs);
    final option = ffmpeg.filterGraphOption;
    if (option != FilterGraphOption.inline) {
      graphFile = await writeFilterGraphFile(graph, Directory.systemTemp.path);
    }
    args.addAll(filterGraphArgs(graph, option, graphFile));
    LogService.instance.log(
      "[VIDEO] Filter graph: ${graph.length} chars, "
      "${graphFile != null ? 'passed in $graphFile' : 'passed inline'}, "
      "overlays in ${in10Bit ? '10' : '8'} bit",
    );
    args.addAll(['-map', filterResult.mapLabel]);

    LogService.instance.log(
      "[VIDEO] Using ${codec.displayName} encoder: ${encoders.first}",
    );

    final int outFps = outputFps(fps);
    args.addAll([...ffmpeg.frameRateArgs(outFps), '-pix_fmt', pixFmt]);

    // Color space metadata for correct rendering in all players
    args.addAll(_videoColourArgs);

    // The encoder itself (e.g. h264_videotoolbox, prores_ks, libx264) goes in
    // here; see [encodeAndPublish].
    final int encoderIndex = args.length;

    // VideoToolbox (macOS) chooses the level, and for H.264 the profile, on
    // its own. Do NOT set them here: explicit Level 5.1 causes VideoToolbox to
    // reject 4K@30fps (exceeds macroblock throughput limit).
    if (!isMacOS && codec == VideoCodec.h264) {
      final (profile, level) = _getH264ProfileAndLevel(resolution);
      args.addAll(['-profile:v', profile, '-level', level]);
    }

    if (codec == VideoCodec.vp9) {
      args.addAll([
        '-b:v',
        '${kbps}k',
        '-crf',
        '30',
        '-row-mt',
        '1',
        '-auto-alt-ref',
        '0',
      ]);
    } else if (codec.usesBitrateControl) {
      args.addAll([
        '-b:v',
        '${kbps}k',
        '-maxrate',
        '${(kbps * 1.5).round()}k',
        '-bufsize',
        '${(kbps * 3).round()}k',
      ]);
    }

    if (codec.usesMovFlags) {
      args.addAll(['-movflags', '+faststart']);
    }

    // Codec tag (-tag:v hvc1 for HEVC, -tag:v avc1 for H.264 on Apple).
    final tag = codec.codecTag;
    if (tag.isNotEmpty) {
      args.addAll(tag.split(' '));
    }

    if (!videoHasAlpha) {
      args.addAll(['-g', '240']);
    }

    args.add(outputPath);

    final int inputFrames = await _countConcatFrames(listPath);
    try {
      return await encodeAndPublish(
        job: job,
        encoders: encoders,
        output: File(outputPath),
        published: File(publishPath),
        publish: publish,
        replace: () => _publishVideo(job, outputPath, publishPath),
        onRetry: onRetry,
        encode: (encoder, handedLog) => _runDesktopEncode(
          job: job,
          ffmpegExe: ffmpegExe,
          ffmpegVersion: ffmpeg.version,
          args: [
            ...args.take(encoderIndex),
            '-c:v',
            ...encoder.split(' '),
            if (handedLog != null) ...[_handedOption, handedLog],
            ...args.skip(encoderIndex),
          ],
          outputPath: outputPath,
          fps: fps,
          inputFrames: inputFrames,
          workingDirectory: dateStampOverlay?.workingDirectory,
          onLog: onLog,
          onProgress: onProgress,
        ),
      );
    } finally {
      await _deleteQuietly(listPath);
      if (graphFile != null) await _deleteQuietly(graphFile);
      LogService.instance.log("[VIDEO] Cleaned up concat list file");
    }
  }

  /// Runs ffmpeg once with [args] and reports how it went.
  static Future<EncodeResult> _runDesktopEncode({
    required CompileJob job,
    required String ffmpegExe,
    required String? ffmpegVersion,
    required List<String> args,
    required String outputPath,
    required int fps,
    required int inputFrames,
    String? workingDirectory,
    void Function(String line)? onLog,
    void Function(int frameIndex)? onProgress,
  }) async {
    LogService.instance.log("[VIDEO] ffmpeg arguments: ${args.join(' ')}");
    LogService.instance.log("[VIDEO] Starting ffmpeg process...");

    final monitor = EncodeMonitor(
      inputFrames: inputFrames,
      inputFps: fps,
      systemFfmpeg: usesSystemFfmpeg(),
      ffmpegVersion: ffmpegVersion,
    );
    try {
      final run = await FFmpegProcessManager.instance.startProcess(
        ffmpegExe,
        args,
        workingDirectory: workingDirectory,
      );
      final proc = run.process!;
      LogService.instance.log(
        "[VIDEO] ffmpeg process started with PID: ${proc.pid}",
      );

      // A file name in the log need not be valid UTF-8.
      Stream<String> linesOf(Stream<List<int>> stream) => stream
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter());
      linesOf(proc.stdout).listen((line) => onLog?.call(line));
      final stderrRead = linesOf(proc.stderr)
          .listen((line) {
            onLog?.call(line);
            monitor.onLine(line);
            final m = RegExp(r'frame=\s*(\d+)').firstMatch(line);
            if (m != null && onProgress != null) {
              final videoFrame = int.tryParse(m.group(1)!);
              if (videoFrame != null) {
                final int outFps = outputFps(fps);
                final int f = (videoFrame * fps) ~/ outFps;
                onProgress(f);
              }
            }
          })
          .asFuture<void>()
          .onError((_, _) {});

      void cancelRun() => unawaited(run.cancel());
      job.token.addListener(cancelRun);
      final int code;
      try {
        code = await exitCodeOnceRead(run.exitCode, stderrRead);
      } finally {
        job.token.removeListener(cancelRun);
      }
      LogService.instance.log("[VIDEO] ffmpeg process exited with code: $code");

      // Check if output file was created
      final outputFile = File(outputPath);
      if (await outputFile.exists()) {
        final size = await outputFile.length();
        LogService.instance.log(
          "[VIDEO] Output file created: $outputPath (${(size / 1024 / 1024).toStringAsFixed(2)} MB)",
        );
      } else {
        LogService.instance.log(
          "[VIDEO] WARNING: Output file was not created: $outputPath",
        );
      }

      return monitor.result(
        exitCode: code,
        cancelled: run.cancelRequested,
        framesWritten: monitor.waitForClosingReport,
      );
    } catch (e, stackTrace) {
      LogService.instance.log("[VIDEO] ERROR starting ffmpeg process: $e");
      LogService.instance.log("[VIDEO] Stack trace: $stackTrace");
      if (e is ProcessException && monitor.systemFfmpeg) {
        monitor.ffmpegIssue = FfmpegIssue.fromStartError(
          e.errorCode,
          exists: await File(ffmpegExe).exists(),
        );
      }
      return monitor.result(exitCode: -1, cancelled: job.isCancelled);
    }
  }
}
