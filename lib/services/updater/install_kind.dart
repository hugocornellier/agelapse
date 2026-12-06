import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:path/path.dart' as p;

import 'safe_folder.dart';
import 'windows_registry.dart';

/// How this copy of AgeLapse was installed, which decides what the updater
/// may do with it.
enum InstallKind {
  /// No update check and no setting: mobile, the Mac App Store build, Flathub,
  /// and anything not built for a desktop.
  unsupported,

  /// Installed by our Inno Setup installer into the folder the app runs from.
  /// Updated in place by running the newer installer.
  windowsInstaller,

  /// Installed by our .deb package. Updated in place through pkexec.
  linuxDeb,

  /// Our .tar.gz bundle unpacked into a folder the user can write.
  /// Updated in place by swapping the folder.
  linuxBundle,

  /// Checked, but the only action offered is opening the release page:
  /// macOS Developer ID builds, other flatpaks, portable copies, unknown
  /// layouts and non-x64 machines.
  releasePage,
}

extension InstallKindInfo on InstallKind {
  /// Whether the app checks for updates and shows the setting at all.
  bool get checks => this != InstallKind.unsupported;

  /// Whether "Update and relaunch" is offered instead of "Download".
  bool get updatesInPlace =>
      this == InstallKind.windowsInstaller ||
      this == InstallKind.linuxDeb ||
      this == InstallKind.linuxBundle;
}

/// The Inno Setup AppId from packaging/installer.iss.
const String kInnoAppId = '{8D6A1D50-8A21-4E3C-9BB9-3CBB0A1C2F3C}';

/// Everything [detectInstallKind] looks at, injectable so each branch can be
/// tested on any machine.
class InstallProbes {
  InstallProbes({
    required this.operatingSystem,
    required this.executablePath,
    required this.environment,
    required this.abi,
    required this.fileExists,
    required this.directoryExists,
    required this.isWritableDirectory,
    required this.isLink,
    required this.resolvePath,
    required this.listNames,
    required this.isOwnedByUser,
    required this.innoInstallLocation,
    required this.dpkgPackageOwning,
  });

  final String operatingSystem;
  final String executablePath;
  final Map<String, String> environment;
  final Abi abi;
  final bool Function(String path) fileExists;
  final bool Function(String path) directoryExists;
  final Future<bool> Function(String path) isWritableDirectory;

  /// Whether [path] itself is a symbolic link.
  final bool Function(String path) isLink;

  /// [path] with every symbolic link resolved.
  final String Function(String path) resolvePath;

  /// The names of the entries directly inside the folder [path], hidden ones
  /// included.
  final List<String> Function(String path) listNames;

  /// Whether the folder [path] is owned by this user and not writable by
  /// everyone. False when it cannot be told.
  final Future<bool> Function(String path) isOwnedByUser;

  /// The InstallLocation recorded by our Inno installer, or null.
  final Future<String?> Function() innoInstallLocation;

  /// The dpkg package that owns [path], or null.
  final Future<String?> Function(String path) dpkgPackageOwning;

  /// Probes that read the real machine.
  factory InstallProbes.system() => InstallProbes(
    operatingSystem: Platform.operatingSystem,
    executablePath: Platform.resolvedExecutable,
    environment: Platform.environment,
    abi: Abi.current(),
    fileExists: (path) => File(path).existsSync(),
    directoryExists: (path) => Directory(path).existsSync(),
    isWritableDirectory: _isWritableDirectory,
    isLink: (path) =>
        FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.link,
    resolvePath: (path) => Directory(path).resolveSymbolicLinksSync(),
    listNames: (path) => Directory(
      path,
    ).listSync(followLinks: false).map((e) => p.basename(e.path)).toList(),
    isOwnedByUser: isFolderOwnedByUser,
    innoInstallLocation: _readInnoInstallLocation,
    dpkgPackageOwning: _dpkgPackageOwning,
  );
}

/// Decides the install kind. Never throws: any probe failure falls back to
/// the safest answer for that platform.
Future<InstallKind> detectInstallKind(InstallProbes probes) async {
  try {
    switch (probes.operatingSystem) {
      case 'windows':
        return await _detectWindows(probes);
      case 'linux':
        return await _detectLinux(probes);
      case 'macos':
        return _detectMacos(probes);
      default:
        return InstallKind.unsupported;
    }
  } catch (_) {
    return probes.operatingSystem == 'windows' ||
            probes.operatingSystem == 'linux'
        ? InstallKind.releasePage
        : InstallKind.unsupported;
  }
}

Future<InstallKind> _detectWindows(InstallProbes probes) async {
  if (probes.abi != Abi.windowsX64) return InstallKind.releasePage;
  final location = await probes.innoInstallLocation();
  if (location == null || location.trim().isEmpty) {
    return InstallKind.releasePage;
  }
  final exeDir = p.windows.dirname(probes.executablePath);
  if (_sameWindowsDir(location, exeDir)) return InstallKind.windowsInstaller;
  return InstallKind.releasePage;
}

bool _sameWindowsDir(String a, String b) {
  String norm(String s) {
    var v = p.windows.normalize(s.trim()).toLowerCase();
    while (v.length > 3 && (v.endsWith(r'\') || v.endsWith('/'))) {
      v = v.substring(0, v.length - 1);
    }
    return v;
  }

  return norm(a) == norm(b);
}

Future<InstallKind> _detectLinux(InstallProbes probes) async {
  final env = probes.environment;
  final isFlatpak =
      (env['FLATPAK_ID'] ?? '').isNotEmpty ||
      probes.fileExists('/.flatpak-info');
  if (isFlatpak) {
    // The Flathub manifest sets this marker; Flathub updates its own apps.
    if (env['AGELAPSE_DISTRIBUTION'] == 'flathub') {
      return InstallKind.unsupported;
    }
    return InstallKind.releasePage;
  }
  // Snap and AppImage are not formats we ship; their own tooling updates them.
  if ((env['SNAP'] ?? '').isNotEmpty || (env['APPIMAGE'] ?? '').isNotEmpty) {
    return InstallKind.releasePage;
  }
  if (probes.abi != Abi.linuxX64) return InstallKind.releasePage;

  final exe = probes.executablePath;
  final owner = await probes.dpkgPackageOwning(exe);
  if (owner != null) {
    return owner == 'agelapse' ? InstallKind.linuxDeb : InstallKind.releasePage;
  }

  final dir = p.posix.dirname(exe);
  final looksLikeBundle =
      p.posix.basename(exe) == 'agelapse' &&
      probes.directoryExists(p.posix.join(dir, 'data', 'flutter_assets')) &&
      probes.fileExists(p.posix.join(dir, 'lib', 'libapp.so'));
  if (!looksLikeBundle) return InstallKind.releasePage;
  // The swap renames the bundle folder, so both it and its parent must be
  // writable by this user. System folders never are.
  final parent = p.posix.dirname(dir);
  if (dir == '/' || parent == '/') return InstallKind.releasePage;
  // Never the home folder itself, or a folder that holds it.
  final home = env['HOME'] ?? '';
  if (home.isNotEmpty) {
    final h = p.posix.normalize(home);
    if (h == dir || p.posix.isWithin(dir, h)) return InstallKind.releasePage;
  }
  // A folder reached through a link may not be the one the swap renames.
  if (probes.isLink(dir) || probes.resolvePath(dir) != dir) {
    return InstallKind.releasePage;
  }
  // The swap replaces the whole folder, so it may only hold what our bundle
  // ships. Anything else (the user's own files, other apps) means the
  // release page instead, so an update can never remove it.
  final names = probes.listNames(dir);
  if (names.any((n) => !kLinuxBundleEntries.contains(n))) {
    return InstallKind.releasePage;
  }
  if (!await probes.isOwnedByUser(dir) || !await probes.isOwnedByUser(parent)) {
    return InstallKind.releasePage;
  }
  if (await probes.isWritableDirectory(dir) &&
      await probes.isWritableDirectory(parent)) {
    return InstallKind.linuxBundle;
  }
  return InstallKind.releasePage;
}

/// The top-level entries of our Linux .tar.gz bundle. An unpacked bundle is
/// updated in place only when its folder holds nothing else.
const Set<String> kLinuxBundleEntries = {'agelapse', 'data', 'lib'};

InstallKind _detectMacos(InstallProbes probes) {
  // .../AgeLapse.app/Contents/MacOS/AgeLapse
  final contents = p.posix.dirname(p.posix.dirname(probes.executablePath));
  if (probes.fileExists(p.posix.join(contents, '_MASReceipt', 'receipt'))) {
    return InstallKind.unsupported;
  }
  return InstallKind.releasePage;
}

Future<bool> _isWritableDirectory(String path) async {
  try {
    final dir = Directory(path);
    if (!dir.existsSync()) return false;
    // A new folder with a name nobody can guess, so the probe can never
    // follow a link someone left in its place.
    final probe = await dir.createTemp('.agelapse-write-test-');
    await probe.delete();
    return true;
  } catch (_) {
    return false;
  }
}

/// The Uninstall keys our Inno installer may write (64-bit view).
///
/// installer.iss says `AppId={{GUID}}`. Inno turns `{{` into `{` but keeps
/// `}}` as it is, so every installer shipped so far (2.6.0 on) registers
/// `{GUID}}_is1`, with two closing braces. The .iss must keep that AppId or
/// an update would no longer find the existing install. The single-brace
/// form is read second, in case the AppId is ever written as `{{GUID}`.
const List<String> kInnoUninstallKeys = [
  r'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\'
      '$kInnoAppId}_is1',
  r'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\'
      '${kInnoAppId}_is1',
];

Future<String?> _readInnoInstallLocation() async {
  for (final key in kInnoUninstallKeys) {
    final value = readRegistryString(kHkeyLocalMachine, key, 'InstallLocation');
    if (value != null && value.trim().isNotEmpty) return value;
  }
  return null;
}

Future<String?> _dpkgPackageOwning(String path) async {
  try {
    final result = await Process.run('dpkg-query', [
      '-S',
      path,
    ]).timeout(const Duration(seconds: 5));
    if (result.exitCode != 0) return null;
    return parseDpkgOwner(result.stdout.toString());
  } catch (_) {
    return null;
  }
}

/// Parses `dpkg-query -S` output ("agelapse: /opt/agelapse/agelapse").
String? parseDpkgOwner(String output) {
  final line = output
      .split('\n')
      .firstWhere((l) => l.contains(':'), orElse: () => '');
  if (line.isEmpty) return null;
  final pkg = line.substring(0, line.indexOf(':')).trim();
  // "pkg1, pkg2: path" means several packages; treat as not ours.
  if (pkg.isEmpty || pkg.contains(',')) return null;
  return pkg;
}
