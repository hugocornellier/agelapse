import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agelapse/services/updater/install_kind.dart';
import 'package:agelapse/services/updater/update_check.dart';
import 'package:agelapse/services/updater/update_controller.dart';
import 'package:agelapse/services/updater/update_download.dart';
import 'package:agelapse/services/updater/update_version.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemStore implements UpdateSettingsStore {
  final values = <String, String>{
    kCheckForUpdatesKey: 'true',
    kUpdateFoundKey: 'none',
    kUpdateDismissedKey: '',
  };
  bool failReads = false;

  @override
  Future<String> read(String key) async {
    if (failReads) throw StateError('db closed');
    return values[key] ?? '';
  }

  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

final _github = UpdateEndpoint.fromOverride('');

ReleaseInfo release(String version, {bool withAsset = true}) {
  final v = AppVersion.tryParse(version)!;
  return ReleaseInfo(
    version: v,
    pageUrl:
        'https://github.com/hugocornellier/agelapse/releases/tag/agelapse-v$v',
    assets: [
      if (withAsset)
        ReleaseAsset(
          name: 'agelapse-windows-$v-x64.exe',
          url:
              'https://github.com/hugocornellier/agelapse/releases/download/agelapse-v$v/agelapse-windows-$v-x64.exe',
          size: 1234,
          sha256: 'c' * 64,
        ),
    ],
  );
}

/// Builds a controller with fakes and records what it did.
class _Harness {
  _Harness({
    this.kind = InstallKind.windowsInstaller,
    this.current = '2.8.0',
    this.desktop = true,
    _MemStore? store,
    this.free,
  }) : store = store ?? _MemStore();

  InstallKind kind;
  String current;
  bool desktop;
  final _MemStore store;
  int? free;
  bool busy = false;
  bool otherCopy = false;

  int detects = 0;
  final fetches = <String>[];
  Completer<ReleaseInfo?>? fetchGate;
  ReleaseInfo? fetchResult;
  final opened = <Uri>[];
  int downloads = 0;
  Future<File> Function(
    ReleaseAsset,
    Directory,
    void Function(int, int),
    CancelToken,
  )?
  onDownload;
  final installs = <File>[];
  Object? installError;
  int quits = 0;
  int workDirCalls = 0;
  Completer<void>? firstWorkDirGate;
  final logs = <String>[];
  late final Directory work = Directory(
    '${Directory.systemTemp.path}/agelapse-ctl-test-${DateTime.now().microsecondsSinceEpoch}',
  );

  late final UpdateController controller = UpdateController(
    isDesktop: () => desktop,
    detectKind: () async {
      detects++;
      return kind;
    },
    currentVersion: () async => current,
    store: store,
    endpoint: _github,
    fetch: (ua) {
      fetches.add(ua);
      return fetchGate?.future ?? Future.value(fetchResult);
    },
    isAppBusy: () => busy,
    otherCopyRunning: () async => otherCopy,
    openUrl: (uri) async {
      opened.add(uri);
      return true;
    },
    download: (asset, dir, onProgress, cancel) async {
      downloads++;
      if (onDownload != null) {
        return onDownload!(asset, dir, onProgress, cancel);
      }
      await dir.create(recursive: true);
      onProgress(asset.size ~/ 2, asset.size);
      onProgress(asset.size, asset.size);
      return File('${dir.path}/${asset.name}')..writeAsStringSync('x');
    },
    install: (kind, file, asset, dir) async {
      if (installError != null) throw installError!;
      installs.add(file);
    },
    quit: () async => quits++,
    freeBytes: (_) async => free,
    workDir: () async {
      workDirCalls++;
      if (workDirCalls == 1) await firstWorkDirGate?.future;
      await work.create(recursive: true);
      return work;
    },
    log: logs.add,
  );
}

void main() {
  tearDown(() async {
    final leftovers = Directory.systemTemp.listSync().where(
      (e) => e.path.contains('agelapse-ctl-test-'),
    );
    for (final e in leftovers) {
      try {
        await e.delete(recursive: true);
      } catch (_) {}
    }
  });

  group('when nothing may be checked, nothing is requested', () {
    test('mobile', () async {
      final h = _Harness(desktop: false);
      await h.controller.start();
      expect(h.detects, 0);
      expect(h.fetches, isEmpty);
      expect(h.controller.settingVisible, isFalse);
    });

    test('Mac App Store and Flathub copies', () async {
      final h = _Harness(kind: InstallKind.unsupported);
      await h.controller.start();
      expect(h.fetches, isEmpty);
      expect(h.controller.settingVisible, isFalse);
      expect(h.controller.bannerVisible, isFalse);
    });

    test('the setting is off', () async {
      final h = _Harness();
      h.store.values[kCheckForUpdatesKey] = 'false';
      h.fetchResult = release('2.9.0');
      await h.controller.start();
      expect(h.fetches, isEmpty);
      expect(h.controller.settingVisible, isTrue);
      expect(h.controller.bannerVisible, isFalse);
    });
  });

  test('a newer release shows the banner and is cached', () async {
    final h = _Harness()..fetchResult = release('2.9.0');
    await h.controller.start();
    expect(h.fetches, ['AgeLapse/2.8.0']);
    expect(h.controller.bannerVisible, isTrue);
    expect(h.controller.available?.version.toString(), '2.9.0');
    expect(h.controller.updatesInPlace, isTrue);
    final cached = ReleaseInfo.fromJson(
      jsonDecode(h.store.values[kUpdateFoundKey]!),
    );
    expect(cached?.version.toString(), '2.9.0');
  });

  test('start runs once however often it is called', () async {
    final h = _Harness()..fetchResult = release('2.9.0');
    await Future.wait([h.controller.start(), h.controller.start()]);
    await h.controller.start();
    expect(h.detects, 1);
    expect(h.fetches.length, 1);
  });

  test(
    'the same or an older release shows nothing and clears the cache',
    () async {
      for (final v in ['2.8.0', '2.7.9']) {
        final h = _Harness()..fetchResult = release(v);
        h.store.values[kUpdateFoundKey] = jsonEncode(release('2.8.5').toJson());
        h.current = '2.8.5';
        await h.controller.start();
        expect(h.controller.bannerVisible, isFalse, reason: v);
        expect(h.store.values[kUpdateFoundKey], 'none', reason: v);
      }
    },
  );

  test('offline: the cached newer release still shows', () async {
    final h = _Harness()..fetchResult = null;
    h.store.values[kUpdateFoundKey] = jsonEncode(release('2.9.0').toJson());
    await h.controller.start();
    expect(h.fetches.length, 1);
    expect(h.controller.available?.version.toString(), '2.9.0');
    expect(h.store.values[kUpdateFoundKey], isNot('none'));
  });

  test('the cache shows before the check answers', () async {
    final h = _Harness()..fetchGate = Completer();
    h.store.values[kUpdateFoundKey] = jsonEncode(release('2.9.0').toJson());
    final started = h.controller.start();
    await pumpEventQueue();
    expect(h.controller.available?.version.toString(), '2.9.0');
    h.fetchGate!.complete(null);
    await started;
  });

  test('a stale cache is cleared once this version caught up', () async {
    final h = _Harness(current: '2.9.0')..fetchResult = null;
    h.store.values[kUpdateFoundKey] = jsonEncode(release('2.9.0').toJson());
    await h.controller.start();
    expect(h.controller.bannerVisible, isFalse);
    expect(h.store.values[kUpdateFoundKey], 'none');
  });

  test('an unreadable cache is cleared', () async {
    final h = _Harness()..fetchResult = null;
    h.store.values[kUpdateFoundKey] = '{not json';
    await h.controller.start();
    expect(h.controller.bannerVisible, isFalse);
    expect(h.store.values[kUpdateFoundKey], 'none');
  });

  test('an unreadable settings store means checks stay on, silently', () async {
    final h = _Harness()..fetchResult = release('2.9.0');
    h.store.failReads = true;
    await h.controller.start();
    expect(await h.controller.checksEnabled(), isTrue);
    expect(h.fetches.length, 1);
  });

  test('a failing install-kind probe never escapes start()', () async {
    final c = UpdateController(
      isDesktop: () => true,
      detectKind: () async => throw StateError('boom'),
      store: _MemStore(),
      endpoint: _github,
      fetch: (_) async => fail('must not fetch'),
      log: (_) {},
    );
    await c.start();
    expect(c.bannerVisible, isFalse);
  });

  test('dismiss hides this version only', () async {
    final store = _MemStore();
    final h1 = _Harness(store: store)..fetchResult = release('2.9.0');
    await h1.controller.start();
    await h1.controller.dismiss();
    expect(h1.controller.bannerVisible, isFalse);
    expect(store.values[kUpdateDismissedKey], '2.9.0');

    final h2 = _Harness(store: store)..fetchResult = release('2.9.0');
    await h2.controller.start();
    expect(h2.controller.bannerVisible, isFalse);

    final h3 = _Harness(store: store)..fetchResult = release('2.9.1');
    await h3.controller.start();
    expect(h3.controller.available?.version.toString(), '2.9.1');
  });

  test(
    'turning the setting off hides the banner and drops a late answer',
    () async {
      final h = _Harness()..fetchGate = Completer();
      final started = h.controller.start();
      await pumpEventQueue();
      await h.controller.setChecksEnabled(false);
      h.fetchGate!.complete(release('2.9.0'));
      await started;
      expect(h.controller.bannerVisible, isFalse);
      expect(h.store.values[kCheckForUpdatesKey], 'false');
    },
  );

  test('turning the setting back on checks again', () async {
    final h = _Harness();
    h.store.values[kCheckForUpdatesKey] = 'false';
    await h.controller.start();
    expect(h.fetches, isEmpty);
    h.fetchResult = release('2.9.0');
    await h.controller.setChecksEnabled(true);
    expect(h.fetches.length, 1);
    expect(h.controller.bannerVisible, isTrue);
  });

  group('leftovers of an earlier update', () {
    test('are removed at start, and an update waits for that', () async {
      final h = _Harness()..fetchResult = release('2.9.0');
      await h.work.create(recursive: true);
      File('${h.work.path}/old.part').writeAsStringSync('x');
      final gate = Completer<void>();
      h.firstWorkDirGate = gate;
      await h.controller.start();
      final update = h.controller.startUpdate();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(h.downloads, 0, reason: 'the update waits for the cleanup');
      gate.complete();
      await update;
      expect(h.workDirCalls, 2);
      expect(h.installs, hasLength(1));
      expect(h.installs.single.existsSync(), isTrue);
      expect(File('${h.work.path}/old.part').existsSync(), isFalse);
    });

    test('are kept while another AgeLapse window runs', () async {
      final h = _Harness()
        ..fetchResult = release('2.9.0')
        ..otherCopy = true;
      await h.work.create(recursive: true);
      File('${h.work.path}/theirs.part').writeAsStringSync('x');
      await h.controller.start();
      await h.controller.startUpdate();
      expect(h.workDirCalls, 0);
      expect(File('${h.work.path}/theirs.part').existsSync(), isTrue);
    });

    test('a copy that cannot update itself never touches the disk', () async {
      final h = _Harness(kind: InstallKind.releasePage)
        ..fetchResult = release('2.9.0');
      await h.controller.start();
      expect(h.workDirCalls, 0);
    });

    test('a work folder that cannot be made safe is a plain failure', () async {
      final h = _Harness()..fetchResult = release('2.9.0');
      final c = UpdateController(
        isDesktop: () => true,
        detectKind: () async => InstallKind.windowsInstaller,
        currentVersion: () async => '2.8.0',
        store: h.store,
        endpoint: _github,
        fetch: (_) async => release('2.9.0'),
        isAppBusy: () => false,
        otherCopyRunning: () async => false,
        openUrl: (_) async => true,
        download: (a, d, p, c) async => throw StateError('not reached'),
        install: (k, f, a, d) async => throw StateError('not reached'),
        quit: () async => fail('must not quit'),
        freeBytes: (_) async => null,
        workDir: () async => throw const UpdateFailure(
          'AgeLapse could not set up a private folder for the update.',
        ),
        log: (_) {},
      );
      await c.start();
      await c.startUpdate();
      expect(c.phase, UpdatePhase.failed);
      expect(c.error, contains('private folder'));
      expect(c.errorOffersReleasePage, isTrue);
    });
  });

  group('Update and relaunch', () {
    test('downloads, installs, then quits', () async {
      final h = _Harness()..fetchResult = release('2.9.0');
      await h.controller.start();
      final phases = <UpdatePhase>[];
      h.controller.addListener(() => phases.add(h.controller.phase));
      await h.controller.startUpdate();
      expect(h.downloads, 1);
      expect(
        h.installs.single.path,
        endsWith('agelapse-windows-2.9.0-x64.exe'),
      );
      expect(h.quits, 1);
      expect(
        phases,
        containsAllInOrder([UpdatePhase.downloading, UpdatePhase.installing]),
      );
    });

    test('a release-page copy only opens the page', () async {
      final h = _Harness(kind: InstallKind.releasePage)
        ..fetchResult = release('2.9.0');
      await h.controller.start();
      expect(h.controller.updatesInPlace, isFalse);
      await h.controller.startUpdate();
      expect(h.downloads, 0);
      expect(h.quits, 0);
      expect(
        h.opened.single.toString(),
        contains('/releases/tag/agelapse-v2.9.0'),
      );
    });

    test('a release without a usable asset only opens the page', () async {
      final h = _Harness()..fetchResult = release('2.9.0', withAsset: false);
      await h.controller.start();
      expect(h.controller.updatesInPlace, isFalse);
      await h.controller.startUpdate();
      expect(h.downloads, 0);
      expect(h.opened.length, 1);
    });

    test('refuses while stabilization or an export runs', () async {
      final h = _Harness()..fetchResult = release('2.9.0');
      await h.controller.start();
      h.busy = true;
      await h.controller.startUpdate();
      expect(h.downloads, 0);
      expect(h.controller.phase, UpdatePhase.failed);
      expect(h.controller.error, kBusyMessage);
      expect(h.controller.errorOffersReleasePage, isFalse);
      h.controller.clearError();
      expect(h.controller.phase, UpdatePhase.idle);
      expect(h.controller.bannerVisible, isTrue);
    });

    test('refuses if a job starts while the update downloads', () async {
      final h = _Harness()..fetchResult = release('2.9.0');
      h.onDownload = (asset, dir, onProgress, cancel) async {
        h.busy = true; // say, an import was started meanwhile
        return File('${dir.path}/${asset.name}')..writeAsStringSync('x');
      };
      await h.controller.start();
      await h.controller.startUpdate();
      expect(h.installs, isEmpty);
      expect(h.quits, 0);
      expect(h.controller.error, kBusyMessage);
      expect(h.controller.errorOffersReleasePage, isFalse);
      expect(h.work.existsSync(), isFalse, reason: 'the download is removed');
    });

    test('refuses while another AgeLapse window runs', () async {
      final h = _Harness()
        ..fetchResult = release('2.9.0')
        ..otherCopy = true;
      await h.controller.start();
      await h.controller.startUpdate();
      expect(h.downloads, 0);
      expect(h.installs, isEmpty);
      expect(h.quits, 0);
      expect(h.controller.phase, UpdatePhase.failed);
      expect(h.controller.error, kOtherCopyMessage);
      expect(h.controller.errorOffersReleasePage, isFalse);
    });

    test(
      'refuses if another window opens while the update downloads',
      () async {
        final h = _Harness()..fetchResult = release('2.9.0');
        h.onDownload = (asset, dir, onProgress, cancel) async {
          h.otherCopy = true;
          return File('${dir.path}/${asset.name}')..writeAsStringSync('x');
        };
        await h.controller.start();
        await h.controller.startUpdate();
        expect(h.installs, isEmpty);
        expect(h.quits, 0);
        expect(h.controller.error, kOtherCopyMessage);
        expect(h.work.existsSync(), isFalse, reason: 'the download is removed');
      },
    );

    test('refuses when the disk is too full', () async {
      final h = _Harness(free: 1024)..fetchResult = release('2.9.0');
      await h.controller.start();
      await h.controller.startUpdate();
      expect(h.downloads, 0);
      expect(h.controller.error, contains('Not enough free disk space'));
    });

    test('a failed download reports plainly and offers the page', () async {
      final h = _Harness()..fetchResult = release('2.9.0');
      h.onDownload = (a, d, p, c) async {
        await d.create(recursive: true);
        File('${d.path}/partial').writeAsStringSync('x');
        throw const UpdateFailure(
          'The downloaded update failed its integrity check and was deleted.',
        );
      };
      await h.controller.start();
      await h.controller.startUpdate();
      expect(h.controller.phase, UpdatePhase.failed);
      expect(h.controller.error, contains('integrity check'));
      expect(h.controller.errorOffersReleasePage, isTrue);
      expect(h.installs, isEmpty);
      expect(h.quits, 0);
      expect(h.work.existsSync(), isFalse);
      await h.controller.openReleasePage();
      expect(h.opened.length, 1);
    });

    test('an installer failure keeps the app running', () async {
      final h = _Harness()..fetchResult = release('2.9.0');
      h.installError = const UpdateFailure(
        'The installer did not run (it may have been cancelled). '
        'AgeLapse was not changed.',
      );
      await h.controller.start();
      await h.controller.startUpdate();
      expect(h.quits, 0);
      expect(h.controller.error, contains('did not run'));
    });

    test('an unexpected error gives a plain message', () async {
      final h = _Harness()..fetchResult = release('2.9.0');
      h.installError = StateError('weird');
      await h.controller.start();
      await h.controller.startUpdate();
      expect(h.quits, 0);
      expect(
        h.controller.error,
        'The update failed. AgeLapse was not changed.',
      );
    });

    test('a failure that says so opens the release page at once', () async {
      final h = _Harness(kind: InstallKind.linuxDeb);
      h.fetchResult = ReleaseInfo(
        version: const AppVersion(2, 9, 0),
        pageUrl: kReleasesPageUrl,
        assets: [
          ReleaseAsset(
            name: 'agelapse-linux-2.9.0-x64.deb',
            url:
                'https://github.com/hugocornellier/agelapse/releases/download/x/agelapse-linux-2.9.0-x64.deb',
            size: 10,
            sha256: 'd' * 64,
          ),
        ],
      );
      h.installError = const UpdateFailure(
        'No administrator prompt.',
        openReleasePageNow: true,
      );
      await h.controller.start();
      await h.controller.startUpdate();
      expect(h.opened.length, 1);
      expect(h.quits, 0);
    });

    test('cancel goes back to the offer and deletes the download', () async {
      final h = _Harness()..fetchResult = release('2.9.0');
      final reached = Completer<void>();
      h.onDownload = (a, d, p, c) async {
        await d.create(recursive: true);
        p(10, a.size);
        reached.complete();
        final done = Completer<File>();
        c.onCancel(() => done.completeError(const UpdateCancelled()));
        return done.future;
      };
      await h.controller.start();
      final running = h.controller.startUpdate();
      await reached.future;
      expect(h.controller.phase, UpdatePhase.downloading);
      expect(h.controller.progress, greaterThan(0));
      await h.controller.dismiss();
      expect(
        h.controller.bannerVisible,
        isTrue,
        reason: 'no dismiss mid-update',
      );
      h.controller.cancel();
      await running;
      expect(h.controller.phase, UpdatePhase.idle);
      expect(h.controller.bannerVisible, isTrue);
      expect(h.work.existsSync(), isFalse);
      expect(h.quits, 0);
    });

    test('a second click while downloading does nothing', () async {
      final h = _Harness()..fetchResult = release('2.9.0');
      final gate = Completer<File>();
      final reached = Completer<void>();
      h.onDownload = (a, d, p, c) {
        reached.complete();
        return gate.future;
      };
      await h.controller.start();
      final first = h.controller.startUpdate();
      // The work folder is created on the real file system first, which can
      // take longer than a few event-loop turns (slow Windows runners).
      await reached.future;
      await h.controller.startUpdate();
      expect(h.downloads, 1);
      gate.completeError(const UpdateCancelled());
      await first;
    });
  });
}
