import 'dart:io';

import 'package:path/path.dart' as p;

/// Whether another AgeLapse process of this user is running from the same
/// program file. Updating then would replace the program under it (Setup
/// closes it on Windows, in the middle of whatever it was doing), and two
/// windows could run two updates at once.
///
/// When the check itself fails it answers false: the update then behaves
/// like running the installer by hand.
Future<bool> otherCopyRunning() async {
  try {
    if (Platform.isLinux) {
      return await otherLinuxProcessRuns(
        exe: await File('/proc/self/exe').resolveSymbolicLinks(),
        myPid: pid,
      );
    }
    if (Platform.isWindows) {
      final image = p.basename(Platform.resolvedExecutable);
      final r = await Process.run('tasklist', [
        '/FO',
        'CSV',
        '/NH',
        '/FI',
        'IMAGENAME eq $image',
      ]).timeout(const Duration(seconds: 5));
      if (r.exitCode != 0) return false;
      return otherWindowsProcessListed(
        r.stdout.toString(),
        image: image,
        myPid: pid,
      );
    }
  } catch (_) {}
  return false;
}

/// Linux: looks for a process other than [myPid] whose `exe` link in
/// [procRoot] points to [exe]. Processes of other users cannot be read and
/// are skipped.
Future<bool> otherLinuxProcessRuns({
  required String exe,
  required int myPid,
  String procRoot = '/proc',
}) async {
  await for (final e in Directory(procRoot).list(followLinks: false)) {
    final id = int.tryParse(p.basename(e.path));
    if (id == null || id == myPid) continue;
    try {
      if (await Link(p.join(e.path, 'exe')).target() == exe) return true;
    } catch (_) {
      // Gone already, or not ours to read.
    }
  }
  return false;
}

/// Windows: whether `tasklist /FO CSV /NH` output lists [image] under a
/// process id other than [myPid].
bool otherWindowsProcessListed(
  String csv, {
  required String image,
  required int myPid,
}) {
  for (final line in csv.split(RegExp(r'\r?\n'))) {
    final fields = RegExp(r'"([^"]*)"').allMatches(line).toList();
    if (fields.length < 2) continue;
    final name = fields[0].group(1)!;
    final id = int.tryParse(fields[1].group(1)!);
    if (id == null || id == myPid) continue;
    if (name.toLowerCase() == image.toLowerCase()) return true;
  }
  return false;
}
