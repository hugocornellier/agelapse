import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as path;

import '../services/log_service.dart';
import 'platform_utils.dart';

/// The FFmpeg that ships next to the app on Linux (see linux/CMakeLists.txt),
/// or null when there is none that starts: the caller then looks for the
/// system's. Builds for ARM processors have none, and the Flatpak has another
/// one (flatpak/).
///
/// It needs nothing from the system and is the version the other platforms
/// ship, so a video comes out the same on every distribution.
String? bundledLinuxFfmpeg() => _bundledLinuxFfmpeg;

final String? _bundledLinuxFfmpeg = findBundledLinuxFfmpeg(
  Platform.resolvedExecutable,
);

/// Whether the app uses an FFmpeg that AgeLapse does not ship, which can be any
/// version, built with anything. Only on Linux.
bool usesSystemFfmpeg() =>
    Platform.isLinux && bundledLinuxFfmpeg() == null && !isFlatpak;

/// [bundledLinuxFfmpeg] for the app at [executable]. Starts it once, because a
/// file that is there can still be damaged or not allowed to run.
@visibleForTesting
String? findBundledLinuxFfmpeg(String executable) {
  if (!Platform.isLinux) return null;
  final bundled = path.join(
    path.dirname(executable),
    'data',
    'ffmpeg',
    'ffmpeg',
  );
  if (!File(bundled).existsSync()) return null;
  String problem;
  try {
    final result = Process.runSync(bundled, ['-version']);
    if ('${result.stdout}'.startsWith('ffmpeg version')) return bundled;
    problem = 'exit code ${result.exitCode} ${result.stderr}';
  } on ProcessException catch (e) {
    problem = '$e';
  }
  LogService.instance.log(
    '[FFMPEG] $bundled does not start, using the system ffmpeg: $problem',
  );
  return null;
}
