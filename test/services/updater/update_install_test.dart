import 'dart:async';
import 'dart:io';

import 'package:agelapse/services/updater/update_download.dart';
import 'package:agelapse/services/updater/update_install.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeProcess implements Process {
  _FakeProcess(this.exit);

  final Future<int> exit;

  @override
  Future<int> get exitCode => exit;
  @override
  int get pid => 4242;
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  IOSink get stdin => throw UnimplementedError();
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;
}

class _Call {
  _Call(this.executable, this.arguments, this.mode);
  final String executable;
  final List<String> arguments;
  final ProcessStartMode mode;
}

Future<void> _waitFor(bool Function() done, {int seconds = 20}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!done()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('agelapse-install-test-');
  });

  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  group('Windows installer', () {
    test('arguments', () {
      expect(
        windowsInstallerArgs(
          appPid: 77,
          readyFile: r'C:\t\setup.agelapse-ready',
          logFile: r'C:\t\setup.log',
        ),
        [
          '/SILENT',
          '/SUPPRESSMSGBOXES',
          '/NORESTART',
          '/SP-',
          '/RELAUNCH=1',
          '/WAITPID=77',
          r'/READYFILE=C:\t\setup.agelapse-ready',
          r'/LOG=C:\t\setup.log',
        ],
      );
    });

    test('returns once Setup signals it is elevated and waiting', () async {
      final calls = <_Call>[];
      final exit = Completer<int>();
      final installer = File('${tmp.path}/setup.exe')..writeAsStringSync('x');
      await startWindowsInstaller(
        installer,
        workDir: tmp,
        appPid: 99,
        poll: const Duration(milliseconds: 20),
        start: (exe, args, {mode = ProcessStartMode.normal}) async {
          calls.add(_Call(exe, args, mode));
          Timer(const Duration(milliseconds: 100), () {
            File('${tmp.path}/setup.agelapse-ready').writeAsStringSync('');
          });
          return _FakeProcess(exit.future);
        },
      );
      expect(calls.single.executable, installer.path);
      expect(calls.single.arguments, contains('/WAITPID=99'));
      expect(exit.isCompleted, isFalse, reason: 'Setup keeps running');
    });

    test('Setup exiting first (UAC declined) is a plain failure', () async {
      final installer = File('${tmp.path}/setup.exe')..writeAsStringSync('x');
      await expectLater(
        startWindowsInstaller(
          installer,
          workDir: tmp,
          appPid: 99,
          poll: const Duration(milliseconds: 20),
          start: (exe, args, {mode = ProcessStartMode.normal}) async =>
              _FakeProcess(
                Future.delayed(const Duration(milliseconds: 50), () => 1),
              ),
        ),
        throwsA(
          isA<UpdateFailure>().having(
            (f) => f.message,
            'message',
            contains('AgeLapse was not changed'),
          ),
        ),
      );
    });

    test('a stale ready file from an earlier run is ignored', () async {
      File('${tmp.path}/setup.agelapse-ready').writeAsStringSync('');
      final installer = File('${tmp.path}/setup.exe')..writeAsStringSync('x');
      await expectLater(
        startWindowsInstaller(
          installer,
          workDir: tmp,
          appPid: 99,
          poll: const Duration(milliseconds: 20),
          start: (exe, args, {mode = ProcessStartMode.normal}) async =>
              _FakeProcess(Future.value(2)),
        ),
        throwsA(isA<UpdateFailure>()),
      );
    });

    test('a Setup that cannot start is a plain failure', () async {
      final installer = File('${tmp.path}/setup.exe')..writeAsStringSync('x');
      await expectLater(
        startWindowsInstaller(
          installer,
          workDir: tmp,
          appPid: 99,
          start: (exe, args, {mode = ProcessStartMode.normal}) async =>
              throw const ProcessException('setup.exe', [], 'denied', 5),
        ),
        throwsA(isA<UpdateFailure>()),
      );
    });

    test('waiting has a limit', () async {
      final installer = File('${tmp.path}/setup.exe')..writeAsStringSync('x');
      await expectLater(
        startWindowsInstaller(
          installer,
          workDir: tmp,
          appPid: 99,
          poll: const Duration(milliseconds: 20),
          maxWait: const Duration(milliseconds: 200),
          start: (exe, args, {mode = ProcessStartMode.normal}) async =>
              _FakeProcess(Completer<int>().future),
        ),
        throwsA(
          isA<UpdateFailure>().having(
            (f) => f.message,
            'message',
            contains('did not start in time'),
          ),
        ),
      );
    });
  });

  group('Linux .deb', () {
    final deb = File('/tmp/x/agelapse-linux-2.9.0-x64.deb');

    Future<void> install(
      int code, {
      List<_Call>? started,
      List<_Call>? ran,
      String? pkexec = '/usr/bin/pkexec',
    }) => installLinuxDeb(
      deb,
      sha256: 'e' * 64,
      relaunchExecutable: '/opt/agelapse/agelapse',
      appPid: 55,
      locatePkexec: () => pkexec,
      run: (exe, args) async {
        ran?.add(_Call(exe, args, ProcessStartMode.normal));
        return ProcessResult(1, code, '', '');
      },
      start: (exe, args, {mode = ProcessStartMode.normal}) async {
        started?.add(_Call(exe, args, mode));
        return _FakeProcess(Future.value(0));
      },
    );

    test('success installs through pkexec, then starts the relaunch', () async {
      final started = <_Call>[];
      final ran = <_Call>[];
      await install(0, started: started, ran: ran);
      expect(ran.single.executable, '/usr/bin/pkexec');
      expect(ran.single.arguments.first, '/bin/sh');
      expect(ran.single.arguments.sublist(3), [
        'agelapse-update',
        deb.path,
        'e' * 64,
      ]);
      expect(started.single.mode, ProcessStartMode.detached);
      expect(started.single.executable, '/bin/sh');
      expect(started.single.arguments.sublist(2), [
        'agelapse-relaunch',
        '55',
        '/opt/agelapse/agelapse',
      ]);
    });

    test('the password prompt cancelled changes nothing', () async {
      final started = <_Call>[];
      await expectLater(
        install(126, started: started),
        throwsA(
          isA<UpdateFailure>().having(
            (f) => f.message,
            'message',
            contains('cancelled'),
          ),
        ),
      );
      expect(started, isEmpty);
    });

    test('no polkit agent sends the user to the release page', () async {
      await expectLater(
        install(127),
        throwsA(
          isA<UpdateFailure>().having(
            (f) => f.openReleasePageNow,
            'openReleasePageNow',
            isTrue,
          ),
        ),
      );
    });

    test('no pkexec sends the user to the release page', () async {
      final ran = <_Call>[];
      await expectLater(
        install(0, ran: ran, pkexec: null),
        throwsA(
          isA<UpdateFailure>().having(
            (f) => f.openReleasePageNow,
            'openReleasePageNow',
            isTrue,
          ),
        ),
      );
      expect(ran, isEmpty);
      expect(findPkexec(exists: (_) => false), isNull);
      expect(findPkexec(exists: (p) => p == '/bin/pkexec'), '/bin/pkexec');
    });

    test('an install error is reported with its code', () async {
      await expectLater(
        install(1),
        throwsA(
          isA<UpdateFailure>().having(
            (f) => f.message,
            'message',
            contains('code 1'),
          ),
        ),
      );
    });

    test('the root script re-checks the hash and package name', () {
      expect(linuxDebRootScript, contains('sha256sum -c'));
      expect(linuxDebRootScript, contains('dpkg-deb -f'));
      expect(linuxDebRootScript, startsWith('set -eu'));
    });
  });

  group('Linux bundle', () {
    final posix = !Platform.isWindows;

    /// Makes a fake app bundle whose `agelapse` writes [marker] when run.
    Directory makeBundle(String path, String version, String marker) {
      final dir = Directory(path)..createSync(recursive: true);
      Directory('$path/data/flutter_assets').createSync(recursive: true);
      Directory('$path/lib').createSync(recursive: true);
      File('$path/lib/libapp.so').writeAsStringSync('lib $version');
      File('$path/VERSION').writeAsStringSync(version);
      final exe = File('$path/agelapse')
        ..writeAsStringSync('#!/bin/sh\necho "$version" > "$marker"\n');
      Process.runSync('chmod', ['+x', exe.path]);
      return dir;
    }

    Future<File> makeTarball(
      String version,
      String marker, {
      bool full = true,
    }) async {
      final src = Directory('${tmp.path}/src-$version');
      makeBundle('${src.path}/bundle', version, marker);
      if (!full) File('${src.path}/bundle/lib/libapp.so').deleteSync();
      final out = File('${tmp.path}/agelapse-linux-$version-x64-bundle.tar.gz');
      final r = await Process.run('tar', [
        '-czf',
        out.path,
        '-C',
        src.path,
        'bundle',
      ]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      await src.delete(recursive: true);
      return out;
    }

    List<String> parentListing() => Directory(
      '${tmp.path}/apps',
    ).listSync().map((e) => e.path.split('/').last).toList()..sort();

    test(
      'stages, then the helper swaps after the app exits and relaunches',
      () async {
        final marker = '${tmp.path}/relaunched';
        final target = makeBundle('${tmp.path}/apps/AgeLapse', '1.0.0', marker);
        File('${target.path}/data/user-note').writeAsStringSync('keep me?');
        final tarball = await makeTarball('2.0.0', marker);
        final app = await Process.start('sleep', ['1']);
        final log = '${tmp.path}/helper.log';
        await stageLinuxBundle(
          tarball,
          bundleDir: target.path,
          appPid: app.pid,
          helperLog: log,
        );
        // The helper waits for the "app" before touching anything.
        expect(File('${target.path}/VERSION').readAsStringSync(), '1.0.0');
        await app.exitCode;
        await _waitFor(() => File(marker).existsSync());
        expect(File(marker).readAsStringSync().trim(), '2.0.0');
        expect(File('${target.path}/VERSION').readAsStringSync(), '2.0.0');
        await _waitFor(() => parentListing().length == 1);
        expect(parentListing(), [
          'AgeLapse',
        ], reason: 'backup and staging removed');
        expect(
          File(log).readAsStringSync(),
          contains('updated and relaunched'),
        );
      },
      skip: posix ? false : 'the bundle updater is Linux only',
    );

    test('a failed swap restores the old version and relaunches it', () async {
      final marker = '${tmp.path}/relaunched';
      final target = makeBundle('${tmp.path}/apps/AgeLapse', '1.0.0', marker);
      final staging = Directory('${tmp.path}/apps/.agelapse-update-1-1')
        ..createSync();
      makeBundle('${staging.path}/bundle', '2.0.0', marker);
      final script = File('${staging.path}/agelapse-swap.sh')
        ..writeAsStringSync(linuxBundleSwapScript);
      // An mv that cannot move the new version in.
      final bin = Directory('${tmp.path}/bin')..createSync();
      final mv = File('${bin.path}/mv')
        ..writeAsStringSync(
          '#!/bin/sh\nfor a; do case "\$a" in */bundle) exit 1;; esac; done\n'
          'exec /bin/mv "\$@"\n',
        );
      Process.runSync('chmod', ['+x', mv.path]);
      final log = '${tmp.path}/helper.log';
      final r = await Process.run(
        '/bin/sh',
        [
          script.path,
          '999999',
          target.path,
          '${staging.path}/bundle',
          '${target.path}.agelapse-old-1',
          staging.path,
          log,
        ],
        environment: {'PATH': '${bin.path}:${Platform.environment['PATH']}'},
      );
      expect(r.exitCode, 1);
      await _waitFor(() => File(marker).existsSync());
      expect(File(marker).readAsStringSync().trim(), '1.0.0');
      expect(File('${target.path}/VERSION').readAsStringSync(), '1.0.0');
      expect(parentListing(), ['AgeLapse']);
      expect(File(log).readAsStringSync(), contains('restoring the old one'));
    }, skip: posix ? false : 'the bundle updater is Linux only');

    test(
      'an incomplete package is refused and leaves nothing behind',
      () async {
        final marker = '${tmp.path}/relaunched';
        final target = makeBundle('${tmp.path}/apps/AgeLapse', '1.0.0', marker);
        final tarball = await makeTarball('2.0.0', marker, full: false);
        final started = <_Call>[];
        await expectLater(
          stageLinuxBundle(
            tarball,
            bundleDir: target.path,
            appPid: pid,
            helperLog: '${tmp.path}/helper.log',
            start: (exe, args, {mode = ProcessStartMode.normal}) async {
              started.add(_Call(exe, args, mode));
              return _FakeProcess(Future.value(0));
            },
          ),
          throwsA(
            isA<UpdateFailure>().having(
              (f) => f.message,
              'message',
              contains('incomplete'),
            ),
          ),
        );
        expect(started, isEmpty);
        expect(parentListing(), ['AgeLapse']);
      },
      skip: posix ? false : 'the bundle updater is Linux only',
    );

    group('only ever removes what the app shipped', () {
      Future<void> expectRefused(Directory target, String what) async {
        final marker = '${tmp.path}/relaunched';
        final tarball = await makeTarball('2.0.0', marker);
        final started = <_Call>[];
        await expectLater(
          stageLinuxBundle(
            tarball,
            bundleDir: target.path,
            appPid: pid,
            helperLog: '${tmp.path}/helper.log',
            start: (exe, args, {mode = ProcessStartMode.normal}) async {
              started.add(_Call(exe, args, mode));
              return _FakeProcess(Future.value(0));
            },
          ),
          throwsA(
            isA<UpdateFailure>()
                .having((f) => f.message, 'message', contains(what))
                .having((f) => f.openReleasePageNow, 'opens the page', true),
          ),
        );
        expect(started, isEmpty, reason: 'no helper was started');
        expect(File('${target.path}/VERSION').readAsStringSync(), '1.0.0');
      }

      test('a file of the user\'s in the app folder', () async {
        final target = makeBundle(
          '${tmp.path}/apps/AgeLapse',
          '1.0.0',
          '${tmp.path}/m',
        );
        File('${target.path}/notes.txt').writeAsStringSync('mine');
        await expectRefused(target, 'notes.txt');
        expect(File('${target.path}/notes.txt').readAsStringSync(), 'mine');
        expect(parentListing(), ['AgeLapse']);
      }, skip: posix ? false : 'the bundle updater is Linux only');

      test('a folder of the user\'s in the app folder', () async {
        final target = makeBundle(
          '${tmp.path}/apps/AgeLapse',
          '1.0.0',
          '${tmp.path}/m',
        );
        File('${target.path}/My Photos/a.jpg').createSync(recursive: true);
        await expectRefused(target, 'My Photos');
        expect(File('${target.path}/My Photos/a.jpg').existsSync(), isTrue);
        expect(parentListing(), ['AgeLapse']);
      }, skip: posix ? false : 'the bundle updater is Linux only');

      test('a hidden file in the app folder', () async {
        final target = makeBundle(
          '${tmp.path}/apps/AgeLapse',
          '1.0.0',
          '${tmp.path}/m',
        );
        File('${target.path}/.settings').writeAsStringSync('mine');
        await expectRefused(target, '.settings');
        expect(File('${target.path}/.settings').readAsStringSync(), 'mine');
        expect(parentListing(), ['AgeLapse']);
      }, skip: posix ? false : 'the bundle updater is Linux only');

      test('an app folder that is a link', () async {
        final real = makeBundle(
          '${tmp.path}/real/AgeLapse',
          '1.0.0',
          '${tmp.path}/m',
        );
        Directory('${tmp.path}/apps').createSync();
        final link = Link('${tmp.path}/apps/AgeLapse')..createSync(real.path);
        await expectRefused(Directory(link.path), 'release page');
        expect(link.targetSync(), real.path);
        expect(parentListing(), ['AgeLapse']);
      }, skip: posix ? false : 'the bundle updater is Linux only');

      Future<ProcessResult> runSwap({
        required String target,
        required Directory staging,
        required String log,
      }) => Process.run('/bin/sh', [
        '${staging.path}/agelapse-swap.sh',
        '999999',
        target,
        '${staging.path}/bundle',
        '$target.agelapse-old-1',
        staging.path,
        log,
      ]);

      Directory stageByHand(String marker) {
        final staging = Directory('${tmp.path}/apps/.agelapse-update-1-1')
          ..createSync(recursive: true);
        makeBundle('${staging.path}/bundle', '2.0.0', marker);
        File(
          '${staging.path}/agelapse-swap.sh',
        ).writeAsStringSync(linuxBundleSwapScript);
        return staging;
      }

      test(
        'the helper checks again after the app exits and changes nothing',
        () async {
          final marker = '${tmp.path}/relaunched';
          final target = makeBundle(
            '${tmp.path}/apps/AgeLapse',
            '1.0.0',
            marker,
          );
          final staging = stageByHand(marker);
          // Saved into the folder after the app checked it.
          File('${target.path}/.late-note').writeAsStringSync('mine');
          final log = '${tmp.path}/helper.log';
          final r = await runSwap(
            target: target.path,
            staging: staging,
            log: log,
          );
          expect(r.exitCode, 1);
          await _waitFor(() => File(marker).existsSync());
          expect(File(marker).readAsStringSync().trim(), '1.0.0');
          expect(File('${target.path}/VERSION').readAsStringSync(), '1.0.0');
          expect(File('${target.path}/.late-note').readAsStringSync(), 'mine');
          expect(parentListing(), ['AgeLapse']);
          expect(File(log).readAsStringSync(), contains('does not ship'));
        },
        skip: posix ? false : 'the bundle updater is Linux only',
      );

      test('the helper refuses an app folder that became a link', () async {
        final marker = '${tmp.path}/relaunched';
        final real = makeBundle('${tmp.path}/real/AgeLapse', '1.0.0', marker);
        final staging = stageByHand(marker);
        final link = Link('${tmp.path}/apps/AgeLapse')..createSync(real.path);
        final log = '${tmp.path}/helper.log';
        final r = await runSwap(target: link.path, staging: staging, log: log);
        expect(r.exitCode, 1);
        expect(link.targetSync(), real.path);
        expect(File('${real.path}/VERSION').readAsStringSync(), '1.0.0');
        expect(parentListing(), ['AgeLapse']);
        expect(File(log).readAsStringSync(), contains('not a plain folder'));
      }, skip: posix ? false : 'the bundle updater is Linux only');
    });

    test('a corrupt package is refused and leaves nothing behind', () async {
      final target = makeBundle(
        '${tmp.path}/apps/AgeLapse',
        '1.0.0',
        '${tmp.path}/m',
      );
      final junk = File('${tmp.path}/junk.tar.gz')
        ..writeAsStringSync('not a tarball');
      await expectLater(
        stageLinuxBundle(
          junk,
          bundleDir: target.path,
          appPid: pid,
          helperLog: '${tmp.path}/helper.log',
        ),
        throwsA(
          isA<UpdateFailure>().having(
            (f) => f.message,
            'message',
            contains('could not be unpacked'),
          ),
        ),
      );
      expect(parentListing(), ['AgeLapse']);
    }, skip: posix ? false : 'the bundle updater is Linux only');
  });
}
