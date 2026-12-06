import 'dart:async';
import 'dart:io';

import '../../utils/dir_utils.dart';
import 'update_check.dart';
import 'update_controller.dart';

/// Compile-time only end-to-end test driver. It is active only in a binary
/// built with both `--dart-define=AGELAPSE_UPDATE_E2E_LOG=<path>` and a valid
/// `AGELAPSE_UPDATE_TEST_BASE_URL`; release builds have neither, so this is
/// dead code there.
///
/// In such a build the app logs what it does to that file, waits for
/// `<log>.go` before pressing "Update and relaunch" itself, and exits after
/// it finds itself current or after a failure, so a CI script can drive a
/// real install, update and relaunch with no clicks.
const String kUpdateE2eLog = String.fromEnvironment('AGELAPSE_UPDATE_E2E_LOG');

class UpdateE2e {
  UpdateE2e._(this._logPath);

  final String _logPath;

  static UpdateE2e? create() {
    if (kUpdateE2eLog.isEmpty) return null;
    if (!UpdateEndpoint.current().isTestOverride) return null;
    return UpdateE2e._(kUpdateE2eLog);
  }

  void _line(String s) {
    final line = '${DateTime.now().toIso8601String()} pid=$pid $s';
    // Also on stdout: a sandboxed macOS build may not reach the log path.
    try {
      stdout.writeln('AGELAPSE_E2E $line');
    } catch (_) {}
    try {
      final file = File(_logPath);
      file.parent.createSync(recursive: true);
      file.writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
    } catch (_) {}
  }

  Future<void> started(UpdateController c) async {
    String data = '?';
    try {
      data = await DirUtils.getAppDocumentsDirPath();
    } catch (_) {}
    _line(
      'start version=${c.currentVersion} kind=${c.kind?.name} '
      'elevation=${await _elevation()} exe=${Platform.resolvedExecutable} '
      'data=$data',
    );
  }

  Future<void> checked(UpdateController c, ReleaseInfo? info) async {
    if (info == null) {
      _line('check no-answer');
      exit(2);
    }
    final offer = c.available;
    if (offer == null) {
      _line('current version=${c.currentVersion} latest=${info.version}');
      exit(0);
    }
    _line('offer version=${offer.version} inplace=${c.updatesInPlace}');
    final go = File('$_logPath.go');
    final deadline = DateTime.now().add(const Duration(minutes: 5));
    while (!go.existsSync()) {
      if (DateTime.now().isAfter(deadline)) {
        _line('no go file, exiting');
        exit(3);
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    _line('go');
    unawaited(c.startUpdate());
  }

  Future<void> installing(UpdateController c) async => _line('installing');

  Future<void> quitting(UpdateController c) async => _line('quitting');

  Future<void> failed(UpdateController c, String message) async {
    _line('failed: $message');
    exit(0);
  }

  static Future<String> _elevation() async {
    try {
      if (Platform.isWindows) {
        final r = await Process.run('whoami', ['/groups']);
        final out = r.stdout.toString();
        if (out.contains('S-1-16-16384')) return 'system';
        if (out.contains('S-1-16-12288')) return 'high';
        if (out.contains('S-1-16-8192')) return 'medium';
        return 'unknown';
      }
      final r = await Process.run('id', ['-u']);
      return 'uid${r.stdout.toString().trim()}';
    } catch (_) {
      return 'unknown';
    }
  }
}
