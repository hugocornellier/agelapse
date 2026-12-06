import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'safe_folder.dart';
import 'update_download.dart';

/// Starts a process. Injectable so the installers can be tested without
/// running anything real.
typedef ProcessStarter =
    Future<Process> Function(
      String executable,
      List<String> arguments, {
      ProcessStartMode mode,
    });

/// Runs a process to completion.
typedef ProcessRunner =
    Future<ProcessResult> Function(String executable, List<String> arguments);

Future<Process> _defaultStart(
  String executable,
  List<String> arguments, {
  ProcessStartMode mode = ProcessStartMode.normal,
}) => Process.start(executable, arguments, mode: mode);

Future<ProcessResult> _defaultRun(String executable, List<String> arguments) =>
    Process.run(executable, arguments);

// ---------------------------------------------------------------------------
// Windows: run the verified Inno Setup installer.
// ---------------------------------------------------------------------------

/// The arguments the app passes to a newer AgeLapse installer.
///
/// /SILENT shows only Setup's progress window. /RELAUNCH=1 makes the
/// installer start the new version as the original (non-elevated) user when
/// it is done. /WAITPID makes the elevated part wait for this process to
/// exit before it replaces any file, and /READYFILE is the signal that UAC
/// was accepted and the app may now quit.
List<String> windowsInstallerArgs({
  required int appPid,
  required String readyFile,
  required String logFile,
}) => [
  '/SILENT',
  '/SUPPRESSMSGBOXES',
  '/NORESTART',
  '/SP-',
  '/RELAUNCH=1',
  '/WAITPID=$appPid',
  '/READYFILE=$readyFile',
  '/LOG=$logFile',
];

/// Starts [installer] and returns once its elevated part has signalled that
/// it is waiting for this app to exit. The caller must then quit.
///
/// If the installer ends before signalling (UAC declined, Setup refused to
/// start), throws an [UpdateFailure] and the running app is untouched.
Future<void> startWindowsInstaller(
  File installer, {
  required Directory workDir,
  required String sha256,
  required int appPid,
  ProcessStarter start = _defaultStart,
  Duration poll = const Duration(milliseconds: 250),
  Duration maxWait = const Duration(minutes: 10),
}) async {
  final ready = File(p.join(workDir.path, 'setup.agelapse-ready'));
  final log = p.join(workDir.path, 'setup.log');
  try {
    if (ready.existsSync()) ready.deleteSync();
  } catch (_) {}
  await verifyFileSha256(installer, sha256);

  final Process process;
  try {
    process = await start(
      installer.path,
      windowsInstallerArgs(appPid: appPid, readyFile: ready.path, logFile: log),
    );
  } catch (_) {
    throw const UpdateFailure('The installer could not be started.');
  }
  // Setup writes nothing to the console; keep the pipes drained anyway.
  unawaited(process.stdout.drain<void>().catchError((_) {}));
  unawaited(process.stderr.drain<void>().catchError((_) {}));

  int? exitCode;
  unawaited(process.exitCode.then((c) => exitCode = c));
  final deadline = DateTime.now().add(maxWait);
  while (true) {
    if (ready.existsSync()) return;
    if (exitCode != null) {
      // A last look: Setup may have written the file just before exiting.
      if (ready.existsSync()) return;
      throw const UpdateFailure(
        'The installer did not run (it may have been cancelled). '
        'AgeLapse was not changed.',
      );
    }
    if (DateTime.now().isAfter(deadline)) {
      throw const UpdateFailure(
        'The installer did not start in time. AgeLapse was not changed.',
      );
    }
    await Future<void>.delayed(poll);
  }
}

// ---------------------------------------------------------------------------
// Linux tar.gz bundle: stage beside the bundle, swap after exit.
// ---------------------------------------------------------------------------

/// The helper that swaps the bundle once the app has exited. Arguments:
/// pid, target bundle dir, staged new bundle, backup path, staging dir,
/// log file.
const String linuxBundleSwapScript = r'''#!/bin/sh
# AgeLapse update helper: swaps the app folder after the app has exited,
# then starts the new version. On any failure the old folder is restored.
pid="$1"; target="$2"; staged="$3"; backup="$4"; staging="$5"; log="$6"
say() { printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$*" >>"$log" 2>/dev/null; }
launch() {
  cd "$HOME" 2>/dev/null || cd /
  nohup "$1/agelapse" >/dev/null 2>&1 </dev/null &
}
n=0
while kill -0 "$pid" 2>/dev/null; do
  n=$((n + 1))
  if [ "$n" -gt 600 ]; then
    say "app did not exit, update abandoned"
    rm -rf "$staging"
    exit 1
  fi
  sleep 0.1
done
# Checked again now that the app has exited: the swap may only ever remove
# what the app shipped. Anything else in the folder stops the update.
if [ -L "$target" ] || [ ! -d "$target" ]; then
  say "the app folder is not a plain folder, update abandoned"
  rm -rf "$staging"
  exit 1
fi
for f in "$target"/* "$target"/.[!.]* "$target"/..?*; do
  if [ -e "$f" ] || [ -L "$f" ]; then
    name=${f##*/}
    if [ ! -e "$staged/$name" ] && [ ! -L "$staged/$name" ]; then
      say "the app folder holds $name, which the update does not ship; update abandoned, nothing changed"
      rm -rf "$staging"
      launch "$target"
      exit 1
    fi
  fi
done
if ! mv "$target" "$backup"; then
  say "could not move the old version aside, update abandoned"
  rm -rf "$staging"
  launch "$target"
  exit 1
fi
if ! mv "$staged" "$target"; then
  say "could not move the new version in, restoring the old one"
  rm -rf "$target" 2>/dev/null
  if mv "$backup" "$target"; then
    rm -rf "$staging"
    launch "$target"
  else
    say "could not restore the old version; it is kept in $backup"
  fi
  exit 1
fi
launch "$target"
rm -rf "$staging"
say "updated and relaunched"
exit 0
''';

/// Unpacks the verified [tarball] next to [bundleDir], checks it, and starts
/// the swap helper. Returns once the helper is running; the caller must then
/// quit. On failure nothing outside the staging folder has changed and the
/// staging folder is removed.
Future<void> stageLinuxBundle(
  File tarball, {
  required String bundleDir,
  required String sha256,
  required int appPid,
  required String helperLog,
  ProcessStarter start = _defaultStart,
  ProcessRunner run = _defaultRun,
}) async {
  await verifyFileSha256(tarball, sha256);
  // A new folder with a name nobody can guess, only this user can open,
  // beside the bundle (the swap is a rename, so it must be on the same disk).
  final Directory staging;
  try {
    staging = await Directory(
      p.dirname(bundleDir),
    ).createTemp('.agelapse-update-');
  } catch (_) {
    throw const UpdateFailure('The update could not be prepared.');
  }
  // createTemp gives a random name, but on Linux the usual mode (0755),
  // so close it before anything goes in.
  try {
    final r = await Process.run('chmod', ['700', staging.path]);
    if (r.exitCode != 0) throw StateError('chmod ${r.exitCode}');
  } catch (_) {
    await deleteWithoutFollowing(staging.path).catchError((_) {});
    throw const UpdateFailure('The update could not be prepared.');
  }
  try {
    final tar = await run('tar', [
      '-xzf',
      tarball.path,
      '-C',
      staging.path,
      '--no-same-owner',
    ]);
    if (tar.exitCode != 0) {
      throw const UpdateFailure('The update could not be unpacked.');
    }
    final staged = p.join(staging.path, 'bundle');
    final exe = File(p.join(staged, 'agelapse'));
    final assets = Directory(p.join(staged, 'data', 'flutter_assets'));
    final appLib = File(p.join(staged, 'lib', 'libapp.so'));
    if (!exe.existsSync() || !assets.existsSync() || !appLib.existsSync()) {
      throw const UpdateFailure('The update package is incomplete.');
    }
    // The swap replaces the whole folder. Refuse if it holds anything the
    // new version does not ship (the user's own files, other apps), so an
    // update can only ever remove what AgeLapse put there.
    if (FileSystemEntity.typeSync(bundleDir, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const UpdateFailure(
        'AgeLapse could not update its folder here. '
        'Download the update from the release page instead.',
        openReleasePageNow: true,
      );
    }
    final foreign = await bundleEntriesNotIn(bundleDir, staged);
    if (foreign.isNotEmpty) {
      throw UpdateFailure(
        'The AgeLapse folder also holds ${foreign.first}, which is not part '
        'of AgeLapse. To keep it safe, AgeLapse did not update itself. '
        'Download the update from the release page instead.',
        openReleasePageNow: true,
      );
    }
    final script = File(p.join(staging.path, 'agelapse-swap.sh'));
    await script.writeAsString(linuxBundleSwapScript, flush: true);
    // The old version is kept inside the staging folder until the swap is
    // done, so no other name beside the bundle is ever used.
    final backup = p.join(staging.path, 'old');
    await start('/bin/sh', [
      script.path,
      '$appPid',
      bundleDir,
      staged,
      backup,
      staging.path,
      helperLog,
    ], mode: ProcessStartMode.detached);
  } catch (e) {
    try {
      if (staging.existsSync()) await staging.delete(recursive: true);
    } catch (_) {}
    if (e is UpdateFailure) rethrow;
    throw const UpdateFailure('The update could not be prepared.');
  }
}

/// The names of the entries directly inside [current] that [staged] does
/// not have. Hidden entries count; links are not followed.
Future<List<String>> bundleEntriesNotIn(String current, String staged) async {
  final names = <String>[];
  await for (final e in Directory(current).list(followLinks: false)) {
    final name = p.basename(e.path);
    final there = FileSystemEntity.typeSync(
      p.join(staged, name),
      followLinks: false,
    );
    if (there == FileSystemEntityType.notFound) names.add(name);
  }
  names.sort();
  return names;
}

// ---------------------------------------------------------------------------
// Linux .deb: install through pkexec, relaunch after exit.
// ---------------------------------------------------------------------------

/// Runs as root under pkexec. It copies the package to a root-owned folder,
/// verifies that copy's SHA-256 and package name again (so the file cannot be
/// swapped after the app checked it), then installs it.
const String linuxDebRootScript = r'''set -eu
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
cp -- "$1" "$d/agelapse.deb"
printf '%s  %s\n' "$2" "$d/agelapse.deb" | sha256sum -c --status
[ "$(dpkg-deb -f "$d/agelapse.deb" Package)" = agelapse ]
if command -v apt-get >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get install -y "$d/agelapse.deb"
else
  dpkg -i "$d/agelapse.deb"
fi
''';

/// Waits for the app to exit, then starts the given executable.
const String linuxRelaunchScript = r'''n=0
while kill -0 "$1" 2>/dev/null; do
  n=$((n + 1)); [ "$n" -gt 600 ] && exit 1
  sleep 0.1
done
cd "$HOME" 2>/dev/null || cd /
nohup "$2" >/dev/null 2>&1 </dev/null &
''';

String? _locatePkexec() => findPkexec();

/// Where pkexec lives, or null when this system has none.
String? findPkexec({bool Function(String path)? exists}) {
  final check = exists ?? (String path) => File(path).existsSync();
  for (final c in const ['/usr/bin/pkexec', '/bin/pkexec']) {
    if (check(c)) return c;
  }
  return null;
}

/// Installs the verified [deb] as root via pkexec, then starts the relaunch
/// helper. Returns once the helper is running; the caller must then quit.
///
/// pkexec missing or the authentication cancelled throw an [UpdateFailure]
/// that points to the release page; the installed version is untouched.
Future<void> installLinuxDeb(
  File deb, {
  required String sha256,
  required String relaunchExecutable,
  required int appPid,
  String? Function() locatePkexec = _locatePkexec,
  ProcessStarter start = _defaultStart,
  ProcessRunner run = _defaultRun,
}) async {
  final pkexec = locatePkexec();
  if (pkexec == null) {
    throw const UpdateFailure(
      'This system has no way to ask for an administrator password here. '
      'Download the update from the release page instead.',
      openReleasePageNow: true,
    );
  }
  final ProcessResult result;
  try {
    result = await run(pkexec, [
      '/bin/sh',
      '-c',
      linuxDebRootScript,
      'agelapse-update',
      deb.path,
      sha256,
    ]);
  } catch (_) {
    throw const UpdateFailure(
      'The administrator prompt could not be shown. '
      'Download the update from the release page instead.',
    );
  }
  if (result.exitCode == 126) {
    throw const UpdateFailure('The update was cancelled. Nothing was changed.');
  }
  if (result.exitCode == 127) {
    throw const UpdateFailure(
      'The administrator prompt could not be shown. '
      'Download the update from the release page instead.',
      openReleasePageNow: true,
    );
  }
  if (result.exitCode != 0) {
    throw UpdateFailure(
      'The package could not be installed (code ${result.exitCode}).',
    );
  }
  await start('/bin/sh', [
    '-c',
    linuxRelaunchScript,
    'agelapse-relaunch',
    '$appPid',
    relaunchExecutable,
  ], mode: ProcessStartMode.detached);
}
