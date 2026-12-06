import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:agelapse/services/updater/install_kind.dart';
import 'package:agelapse/services/updater/windows_registry.dart';
import 'package:flutter_test/flutter_test.dart';

InstallProbes probes({
  String os = 'linux',
  String exe = '/home/u/apps/agelapse/agelapse',
  Map<String, String> env = const {},
  Abi abi = Abi.linuxX64,
  Set<String> files = const {},
  Set<String> dirs = const {},
  Set<String> writable = const {},
  Set<String> links = const {},
  Map<String, String> resolved = const {},
  Map<String, List<String>> listing = _bundleListing,
  Set<String>? owned,
  String? innoLocation,
  String? dpkgOwner,
  bool throwInProbe = false,
}) {
  return InstallProbes(
    operatingSystem: os,
    executablePath: exe,
    environment: env,
    abi: abi,
    fileExists: (path) {
      if (throwInProbe) throw StateError('probe failed');
      return files.contains(path);
    },
    directoryExists: dirs.contains,
    isWritableDirectory: (path) async => writable.contains(path),
    isLink: links.contains,
    resolvePath: (path) => resolved[path] ?? path,
    listNames: (path) {
      final names = listing[path];
      if (names == null) throw FileSystemException('cannot list', path);
      return names;
    },
    isOwnedByUser: (path) async => owned == null || owned.contains(path),
    innoInstallLocation: () async => innoLocation,
    dpkgPackageOwning: (path) async => dpkgOwner,
  );
}

const _bundleFiles = {'/home/u/apps/agelapse/lib/libapp.so'};
const _bundleDirs = {'/home/u/apps/agelapse/data/flutter_assets'};
const _bundleListing = {
  '/home/u/apps/agelapse': ['agelapse', 'data', 'lib'],
};
const _bundleWritable = {'/home/u/apps/agelapse', '/home/u/apps'};

void main() {
  group('Windows', () {
    const exe = r'C:\Program Files\AgeLapse\agelapse.exe';

    test(
      'Inno install location equal to the exe folder updates in place',
      () async {
        for (final loc in [
          r'C:\Program Files\AgeLapse\',
          r'C:\Program Files\AgeLapse',
          r'c:\program files\agelapse\',
        ]) {
          final kind = await detectInstallKind(
            probes(
              os: 'windows',
              exe: exe,
              abi: Abi.windowsX64,
              innoLocation: loc,
            ),
          );
          expect(kind, InstallKind.windowsInstaller, reason: loc);
        }
      },
    );

    test('a copy outside the installed folder gets the release page', () async {
      final kind = await detectInstallKind(
        probes(
          os: 'windows',
          exe: r'D:\portable\AgeLapse\agelapse.exe',
          abi: Abi.windowsX64,
          innoLocation: r'C:\Program Files\AgeLapse\',
        ),
      );
      expect(kind, InstallKind.releasePage);
    });

    test('no registry key gets the release page', () async {
      final kind = await detectInstallKind(
        probes(os: 'windows', exe: exe, abi: Abi.windowsX64),
      );
      expect(kind, InstallKind.releasePage);
    });

    test(
      'Windows on Arm gets the release page (only x64 is published)',
      () async {
        final kind = await detectInstallKind(
          probes(
            os: 'windows',
            exe: exe,
            abi: Abi.windowsArm64,
            innoLocation: r'C:\Program Files\AgeLapse\',
          ),
        );
        expect(kind, InstallKind.releasePage);
      },
    );
  });

  group('Linux', () {
    test('flatpak without the Flathub marker gets the release page', () async {
      expect(
        await detectInstallKind(
          probes(env: {'FLATPAK_ID': 'com.hugocornellier.agelapse'}),
        ),
        InstallKind.releasePage,
      );
      expect(
        await detectInstallKind(probes(files: {'/.flatpak-info'})),
        InstallKind.releasePage,
      );
    });

    test('Flathub never checks', () async {
      final kind = await detectInstallKind(
        probes(
          env: {
            'FLATPAK_ID': 'com.hugocornellier.agelapse',
            'AGELAPSE_DISTRIBUTION': 'flathub',
          },
          files: {'/.flatpak-info'},
        ),
      );
      expect(kind, InstallKind.unsupported);
      expect(kind.checks, isFalse);
    });

    test('a binary owned by the agelapse package is a deb install', () async {
      final kind = await detectInstallKind(
        probes(exe: '/opt/agelapse/agelapse', dpkgOwner: 'agelapse'),
      );
      expect(kind, InstallKind.linuxDeb);
      expect(kind.updatesInPlace, isTrue);
    });

    test('a binary owned by another package gets the release page', () async {
      final kind = await detectInstallKind(
        probes(exe: '/usr/lib/x/agelapse', dpkgOwner: 'something-else'),
      );
      expect(kind, InstallKind.releasePage);
    });

    test('a writable unpacked bundle updates in place', () async {
      final kind = await detectInstallKind(
        probes(
          files: _bundleFiles,
          dirs: _bundleDirs,
          writable: {'/home/u/apps/agelapse', '/home/u/apps'},
        ),
      );
      expect(kind, InstallKind.linuxBundle);
    });

    test(
      'a bundle whose folder or parent is read-only gets the release page',
      () async {
        for (final writable in [
          {'/home/u/apps/agelapse'},
          {'/home/u/apps'},
          <String>{},
        ]) {
          final kind = await detectInstallKind(
            probes(files: _bundleFiles, dirs: _bundleDirs, writable: writable),
          );
          expect(kind, InstallKind.releasePage, reason: '$writable');
        }
      },
    );

    group('an in-place update only ever removes what the app shipped', () {
      Future<InstallKind> bundleWith(List<String> names) => detectInstallKind(
        probes(
          files: _bundleFiles,
          dirs: _bundleDirs,
          writable: _bundleWritable,
          listing: {'/home/u/apps/agelapse': names},
        ),
      );

      test(
        'a file of the user\'s beside the app gets the release page',
        () async {
          expect(
            await bundleWith(['agelapse', 'data', 'lib', 'notes.txt']),
            InstallKind.releasePage,
          );
        },
      );

      test(
        'a folder of the user\'s beside the app gets the release page',
        () async {
          expect(
            await bundleWith(['My Photos', 'agelapse', 'data', 'lib']),
            InstallKind.releasePage,
          );
        },
      );

      test('a hidden file beside the app gets the release page', () async {
        expect(
          await bundleWith(['.config', 'agelapse', 'data', 'lib']),
          InstallKind.releasePage,
        );
      });

      test('a folder that cannot be listed gets the release page', () async {
        final kind = await detectInstallKind(
          probes(
            files: _bundleFiles,
            dirs: _bundleDirs,
            writable: _bundleWritable,
            listing: const {},
          ),
        );
        expect(kind, InstallKind.releasePage);
      });

      test(
        'the bundle unpacked into the home folder gets the release page',
        () async {
          for (final home in ['/home/u', '/home/u/']) {
            final kind = await detectInstallKind(
              probes(
                exe: '/home/u/agelapse',
                env: {'HOME': home},
                files: {'/home/u/lib/libapp.so'},
                dirs: {'/home/u/data/flutter_assets'},
                writable: {'/home/u', '/home'},
                listing: {
                  '/home/u': ['agelapse', 'data', 'lib'],
                },
              ),
            );
            expect(kind, InstallKind.releasePage, reason: home);
          }
        },
      );

      test(
        'a folder that holds the home folder gets the release page',
        () async {
          final kind = await detectInstallKind(
            probes(
              env: {'HOME': '/home/u/apps/agelapse/data/home'},
              files: _bundleFiles,
              dirs: _bundleDirs,
              writable: _bundleWritable,
            ),
          );
          expect(kind, InstallKind.releasePage);
        },
      );

      test('a folder reached through a link gets the release page', () async {
        for (final p in [
          probes(
            files: _bundleFiles,
            dirs: _bundleDirs,
            writable: _bundleWritable,
            links: {'/home/u/apps/agelapse'},
          ),
          probes(
            files: _bundleFiles,
            dirs: _bundleDirs,
            writable: _bundleWritable,
            resolved: {'/home/u/apps/agelapse': '/mnt/disk/agelapse'},
          ),
        ]) {
          expect(await detectInstallKind(p), InstallKind.releasePage);
        }
      });

      test(
        'a folder or parent owned by someone else gets the release page',
        () async {
          for (final owned in [
            {'/home/u/apps/agelapse'},
            {'/home/u/apps'},
          ]) {
            final kind = await detectInstallKind(
              probes(
                files: _bundleFiles,
                dirs: _bundleDirs,
                writable: _bundleWritable,
                owned: owned,
              ),
            );
            expect(kind, InstallKind.releasePage, reason: '$owned');
          }
        },
      );

      test(
        'the plain bundle, with HOME elsewhere, still updates in place',
        () async {
          final kind = await detectInstallKind(
            probes(
              env: {'HOME': '/home/u'},
              files: _bundleFiles,
              dirs: _bundleDirs,
              writable: _bundleWritable,
              owned: _bundleWritable,
            ),
          );
          expect(kind, InstallKind.linuxBundle);
        },
      );
    });

    test('an unknown layout gets the release page', () async {
      final kind = await detectInstallKind(
        probes(writable: {'/home/u/apps/agelapse', '/home/u/apps'}),
      );
      expect(kind, InstallKind.releasePage);
    });

    test('snap, AppImage and arm64 get the release page', () async {
      for (final p in [
        probes(
          env: {'SNAP': '/snap/agelapse/1'},
          files: _bundleFiles,
          dirs: _bundleDirs,
        ),
        probes(
          env: {'APPIMAGE': '/x.AppImage'},
          files: _bundleFiles,
          dirs: _bundleDirs,
        ),
        probes(
          abi: Abi.linuxArm64,
          files: _bundleFiles,
          dirs: _bundleDirs,
          writable: {'/home/u/apps/agelapse', '/home/u/apps'},
        ),
      ]) {
        expect(await detectInstallKind(p), InstallKind.releasePage);
      }
    });

    test('a failing probe falls back to the release page', () async {
      final kind = await detectInstallKind(probes(throwInProbe: true));
      expect(kind, InstallKind.releasePage);
    });
  });

  group('macOS', () {
    const exe = '/Applications/AgeLapse.app/Contents/MacOS/AgeLapse';

    test('a Mac App Store build never checks', () async {
      final kind = await detectInstallKind(
        probes(
          os: 'macos',
          exe: exe,
          abi: Abi.macosArm64,
          files: {'/Applications/AgeLapse.app/Contents/_MASReceipt/receipt'},
        ),
      );
      expect(kind, InstallKind.unsupported);
    });

    test('a Developer ID build checks and offers the download page', () async {
      final kind = await detectInstallKind(
        probes(os: 'macos', exe: exe, abi: Abi.macosArm64),
      );
      expect(kind, InstallKind.releasePage);
      expect(kind.checks, isTrue);
      expect(kind.updatesInPlace, isFalse);
    });
  });

  test('mobile never checks', () async {
    for (final os in ['android', 'ios', 'fuchsia']) {
      expect(await detectInstallKind(probes(os: os)), InstallKind.unsupported);
    }
  });

  group('parsers', () {
    test('dpkg-query -S output', () {
      expect(parseDpkgOwner('agelapse: /opt/agelapse/agelapse\n'), 'agelapse');
      expect(
        parseDpkgOwner('agelapse:amd64: /opt/agelapse/agelapse\n'),
        'agelapse',
      );
      expect(parseDpkgOwner('a, b: /usr/bin/x\n'), isNull);
      expect(parseDpkgOwner(''), isNull);
    });
  });

  group('Windows registry', () {
    test('the keys are the ones Inno writes for our AppId', () {
      // Inno keeps the "}}" of AppId={{GUID}} as written: the shipped
      // installers register the double-brace key, which must come first.
      expect(kInnoUninstallKeys, [
        r'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\'
            '{8D6A1D50-8A21-4E3C-9BB9-3CBB0A1C2F3C}}_is1',
        r'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\'
            '{8D6A1D50-8A21-4E3C-9BB9-3CBB0A1C2F3C}_is1',
      ]);
      final iss = File('packaging/installer.iss').readAsStringSync();
      expect(
        iss,
        matches(
          RegExp(
            r'^AppId=\{\{8D6A1D50-8A21-4E3C-9BB9-3CBB0A1C2F3C\}\}\r?$',
            multiLine: true,
          ),
        ),
        reason: 'changing the AppId orphans every existing install',
      );
    });

    test('reads nothing off Windows', () {
      if (Platform.isWindows) return;
      expect(readRegistryString(kHkeyCurrentUser, r'Software\X', 'Y'), isNull);
    });

    test(
      'reads a REG_SZ value and gives null for a missing key or value',
      () async {
        final key =
            'Software\\AgeLapseUpdaterTest-$pid-'
            '${DateTime.now().microsecondsSinceEpoch}';
        const path = r'C:\Program Files\AgeLapse';
        final add = await Process.run('reg', [
          'add',
          'HKCU\\$key',
          '/v',
          'InstallLocation',
          '/t',
          'REG_SZ',
          '/d',
          path,
          '/f',
        ]);
        expect(add.exitCode, 0, reason: '${add.stdout}${add.stderr}');
        addTearDown(() => Process.run('reg', ['delete', 'HKCU\\$key', '/f']));
        expect(
          readRegistryString(kHkeyCurrentUser, key, 'InstallLocation'),
          path,
        );
        expect(readRegistryString(kHkeyCurrentUser, key, 'Missing'), isNull);
        expect(
          readRegistryString(kHkeyCurrentUser, '$key\\Nope', 'InstallLocation'),
          isNull,
        );
        expect(
          readRegistryString(
            kHkeyLocalMachine,
            kInnoUninstallKeys.first,
            'Nope',
          ),
          isNull,
        );
      },
      skip: Platform.isWindows ? false : 'Windows only',
    );
  });
}
