import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../database_helper.dart';
import '../global_drop_service.dart';
import '../log_service.dart';
import '../project_folder_sync_service.dart';
import '../stabilization_service.dart';
import '../user_data_jobs.dart';
import '../video_compile_coordinator.dart';
import 'install_kind.dart';
import 'other_copies.dart' as copies;
import 'safe_folder.dart';
import 'update_check.dart';
import 'update_download.dart';
import 'update_e2e.dart';
import 'update_install.dart';
import 'update_version.dart';

/// Settings keys (global scope). Defaults live in DB.defaultValues.
const String kCheckForUpdatesKey = 'check_for_updates';
const String kUpdateFoundKey = 'update_found';
const String kUpdateDismissedKey = 'update_dismissed_version';

/// Reads and writes the updater's global settings.
abstract class UpdateSettingsStore {
  Future<String> read(String key);
  Future<void> write(String key, String value);
}

class _DbSettingsStore implements UpdateSettingsStore {
  @override
  Future<String> read(String key) =>
      DB.instance.getSettingValueByTitle(key, 'global');

  @override
  Future<void> write(String key, String value) =>
      DB.instance.setSettingByTitle(key, value, 'global');
}

enum UpdatePhase { idle, downloading, installing, failed }

/// Installs a verified file for [kind]. Returns once the app should quit.
typedef UpdateInstaller =
    Future<void> Function(
      InstallKind kind,
      File verified,
      ReleaseAsset asset,
      Directory workDir,
    );

/// Downloads and verifies an asset.
typedef AssetDownloader =
    Future<File> Function(
      ReleaseAsset asset,
      Directory workDir,
      void Function(int received, int total) onProgress,
      CancelToken cancel,
    );

/// Shown when an update is asked for while the app is writing the user's
/// data; quitting then could leave a project half imported or exported.
const String kBusyMessage =
    'Finish or stop the current import, export or stabilization first.';

/// Shown when another AgeLapse window runs from the same install: the update
/// would replace the program under it.
const String kOtherCopyMessage = 'Close the other AgeLapse windows first.';

/// The desktop updater: one background check after the first frame, a
/// banner, and an in-place update only when the user clicks for it.
class UpdateController extends ChangeNotifier {
  UpdateController({
    Future<InstallKind> Function()? detectKind,
    Future<String> Function()? currentVersion,
    UpdateSettingsStore? store,
    Future<ReleaseInfo?> Function(String userAgent)? fetch,
    bool Function()? isAppBusy,
    Future<bool> Function()? otherCopyRunning,
    Future<bool> Function(Uri url)? openUrl,
    AssetDownloader? download,
    UpdateInstaller? install,
    Future<void> Function()? quit,
    Future<int?> Function(String path)? freeBytes,
    Future<Directory> Function()? workDir,
    UpdateEndpoint? endpoint,
    void Function(String message)? log,
    bool Function()? isDesktop,
  }) : _endpoint = endpoint ?? UpdateEndpoint.current(),
       _detectKind =
           detectKind ?? (() => detectInstallKind(InstallProbes.system())),
       _currentVersion = currentVersion ?? _packageVersion,
       _store = store ?? _DbSettingsStore(),
       _isAppBusy = isAppBusy ?? appBusy,
       _otherCopyRunning = otherCopyRunning ?? copies.otherCopyRunning,
       _openUrl = openUrl ?? _launch,
       _quit = quit ?? quitApp,
       _freeBytes = freeBytes ?? freeBytesAt,
       _workDir = workDir ?? _defaultWorkDir,
       _log = log ?? LogService.instance.log,
       _isDesktop = isDesktop ?? _platformIsDesktop {
    _fetch =
        fetch ??
        (ua) =>
            fetchLatestRelease(endpoint: _endpoint, userAgent: ua, log: _log);
    _download = download ?? _defaultDownload;
    _install = install ?? _defaultInstall;
  }

  static final UpdateController instance = UpdateController();

  final UpdateEndpoint _endpoint;
  final Future<InstallKind> Function() _detectKind;
  final Future<String> Function() _currentVersion;
  final UpdateSettingsStore _store;
  late final Future<ReleaseInfo?> Function(String userAgent) _fetch;
  final bool Function() _isAppBusy;
  final Future<bool> Function() _otherCopyRunning;
  final Future<bool> Function(Uri url) _openUrl;
  late final AssetDownloader _download;
  late final UpdateInstaller _install;
  final Future<void> Function() _quit;
  final Future<int?> Function(String path) _freeBytes;
  final Future<Directory> Function() _workDir;
  final void Function(String message) _log;
  final bool Function() _isDesktop;

  InstallKind? _kind;
  AppVersion? _current;
  ReleaseInfo? _available;
  UpdatePhase _phase = UpdatePhase.idle;
  double? _progress;
  String? _error;
  bool _errorOffersPage = false;
  CancelToken? _cancel;
  Future<void>? _started;
  Future<void>? _cleanup;
  int _checkGeneration = 0;
  final UpdateE2e? _e2e = UpdateE2e.create();

  InstallKind? get kind => _kind;

  /// Whether the "Check for updates" setting is shown.
  bool get settingVisible => _kind?.checks ?? false;

  /// The newer release the banner offers, or null.
  ReleaseInfo? get available => _available;
  UpdatePhase get phase => _phase;
  double? get progress => _progress;
  String? get error => _error;
  bool get errorOffersReleasePage => _errorOffersPage;
  bool get updatesInPlace =>
      _available != null &&
      (_kind?.updatesInPlace ?? false) &&
      _available!.assetFor(_kind!, _endpoint) != null;

  bool get bannerVisible => _available != null || _phase == UpdatePhase.failed;

  /// Starts the updater. Call after the first frame and never await it on
  /// the launch path: it returns at once and works in the background.
  Future<void> start() => _started ??= _run();

  Future<void> _run() async {
    try {
      if (!_isDesktop()) return;
      _kind = await _detectKind();
      if (!_kind!.checks) return;
      _current = AppVersion.tryParse(await _currentVersion());
      notifyListeners();
      if (_e2e == null && _kind!.updatesInPlace) _cleanupWorkDir();
      await _e2e?.started(this);
      if (!await checksEnabled()) return;
      await _loadCached();
      await _check();
    } catch (e) {
      _log('Updater: ${_short(e)}');
    }
  }

  /// The setting value. Missing or unreadable means on.
  Future<bool> checksEnabled() async {
    try {
      return (await _store.read(kCheckForUpdatesKey)) != 'false';
    } catch (_) {
      return true;
    }
  }

  Future<void> setChecksEnabled(bool on) async {
    await _store.write(kCheckForUpdatesKey, on ? 'true' : 'false');
    if (!on) {
      _checkGeneration++;
      if (_phase == UpdatePhase.idle || _phase == UpdatePhase.failed) {
        _available = null;
        _clearError();
      }
      notifyListeners();
      return;
    }
    if (_kind == null || !_kind!.checks) return;
    await _loadCached();
    await _check();
  }

  Future<void> _loadCached() async {
    final current = _current;
    if (current == null) return;
    String raw;
    try {
      raw = await _store.read(kUpdateFoundKey);
    } catch (_) {
      return;
    }
    if (raw.isEmpty || raw == 'none') return;
    ReleaseInfo? info;
    try {
      info = ReleaseInfo.fromJson(jsonDecode(raw));
    } catch (_) {}
    if (info == null || !AppVersion.isNewer(info.version, current)) {
      // Stale (this version is now current or newer) or unreadable.
      await _safeWrite(kUpdateFoundKey, 'none');
      return;
    }
    await _offer(info);
  }

  Future<void> _check() async {
    final current = _current;
    if (current == null) return;
    final generation = ++_checkGeneration;
    final info = await _fetch('AgeLapse/$current');
    if (generation != _checkGeneration) return;
    if (!await checksEnabled()) return;
    if (info == null) {
      // No answer: keep whatever is cached and stay silent.
      await _e2e?.checked(this, null);
      return;
    }
    if (AppVersion.isNewer(info.version, current)) {
      await _safeWrite(kUpdateFoundKey, jsonEncode(info.toJson()));
      await _offer(info);
    } else {
      await _safeWrite(kUpdateFoundKey, 'none');
      if (_phase == UpdatePhase.idle) {
        _available = null;
        notifyListeners();
      }
    }
    await _e2e?.checked(this, info);
  }

  Future<void> _offer(ReleaseInfo info) async {
    String dismissed = '';
    try {
      dismissed = await _store.read(kUpdateDismissedKey);
    } catch (_) {}
    if (dismissed == info.version.toString()) return;
    if (_phase != UpdatePhase.idle && _phase != UpdatePhase.failed) return;
    _available = info;
    notifyListeners();
  }

  /// Hides the banner for this version. A newer one shows again.
  Future<void> dismiss() async {
    final info = _available;
    if (_phase == UpdatePhase.downloading || _phase == UpdatePhase.installing) {
      return;
    }
    _available = null;
    _clearError();
    notifyListeners();
    if (info != null) {
      await _safeWrite(kUpdateDismissedKey, info.version.toString());
    }
  }

  /// Opens the GitHub release page in the browser.
  Future<void> openReleasePage() async {
    final url = _available?.pageUrl ?? kReleasesPageUrl;
    try {
      final ok = await _openUrl(Uri.parse(_endpoint.safeReleasePage(url)));
      if (!ok) _log('Updater: could not open the release page');
    } catch (e) {
      _log('Updater: could not open the release page: ${_short(e)}');
    }
  }

  /// The banner's primary button: "Update and relaunch" or "Download".
  Future<void> startUpdate() async {
    if (_phase == UpdatePhase.downloading || _phase == UpdatePhase.installing) {
      return;
    }
    final info = _available;
    final kind = _kind;
    if (info == null || kind == null) return;
    final asset = kind.updatesInPlace ? info.assetFor(kind, _endpoint) : null;
    if (asset == null) {
      await openReleasePage();
      return;
    }
    if (_isAppBusy()) {
      _fail(kBusyMessage, offerPage: false);
      return;
    }

    final cancel = CancelToken();
    _cancel = cancel;
    _clearError();
    _phase = UpdatePhase.downloading;
    _progress = 0;
    notifyListeners();
    Directory? dir;
    File? file;
    try {
      // A private folder in the app's cache, never a shared temp folder.
      await _cleanup;
      // The other window may be using the work folder or the program.
      if (await _otherCopyRunning()) throw _otherCopy;
      dir = await _workDir();
      await _requireSpace(dir.path, asset.size + 64 * 1024 * 1024);
      if (kind == InstallKind.linuxBundle) {
        // Unpacked beside the current folder, then swapped.
        final parent = p.dirname(p.dirname(Platform.resolvedExecutable));
        await _requireSpace(parent, asset.size * 4);
      }
      file = await _download(asset, dir, (received, total) {
        final value = total <= 0 ? null : received / total;
        if (value != null &&
            (_progress == null || value - _progress! >= 0.005 || value >= 1)) {
          _progress = value;
          notifyListeners();
        }
      }, cancel);
      cancel.throwIfCancelled();
      if (_isAppBusy()) {
        throw const UpdateFailure(kBusyMessage, offerReleasePage: false);
      }
      if (await _otherCopyRunning()) throw _otherCopy;
      _phase = UpdatePhase.installing;
      _progress = null;
      _cancel = null;
      notifyListeners();
      await _e2e?.installing(this);
      await _install(kind, file, asset, dir);
      await _e2e?.quitting(this);
      await _quit();
    } on UpdateCancelled {
      _cancel = null;
      _phase = UpdatePhase.idle;
      _progress = null;
      notifyListeners();
      if (dir != null) await _deleteQuietly(dir);
      await _e2e?.failed(this, 'cancelled');
    } on UpdateFailure catch (e) {
      _cancel = null;
      if (dir != null) await _deleteQuietly(dir);
      _fail(e.message, offerPage: e.offerReleasePage);
      if (e.openReleasePageNow) await openReleasePage();
      await _e2e?.failed(this, e.message);
    } catch (e) {
      _cancel = null;
      if (dir != null) await _deleteQuietly(dir);
      _log('Updater: update failed: ${_short(e)}');
      _fail('The update failed. AgeLapse was not changed.', offerPage: true);
      await _e2e?.failed(this, _short(e));
    }
  }

  static const UpdateFailure _otherCopy = UpdateFailure(
    kOtherCopyMessage,
    offerReleasePage: false,
  );

  /// Cancels a running download. Installing cannot be cancelled from here.
  void cancel() => _cancel?.cancel();

  /// Closes the error and goes back to offering the update.
  void clearError() {
    if (_phase != UpdatePhase.failed) return;
    _clearError();
    notifyListeners();
  }

  void _fail(String message, {required bool offerPage}) {
    _phase = UpdatePhase.failed;
    _progress = null;
    _error = message;
    _errorOffersPage = offerPage;
    notifyListeners();
  }

  void _clearError() {
    if (_phase == UpdatePhase.failed) _phase = UpdatePhase.idle;
    _error = null;
    _errorOffersPage = false;
  }

  Future<void> _requireSpace(String path, int needed) async {
    final free = await _freeBytes(path);
    if (free != null && free < needed) {
      final mb = (needed / (1024 * 1024)).ceil();
      throw UpdateFailure(
        'Not enough free disk space. The update needs $mb MB.',
        offerReleasePage: false,
      );
    }
  }

  Future<File> _defaultDownload(
    ReleaseAsset asset,
    Directory dir,
    void Function(int, int) onProgress,
    CancelToken cancel,
  ) => downloadVerifiedAsset(
    asset: asset,
    endpoint: _endpoint,
    dir: dir,
    userAgent: 'AgeLapse/${_current ?? '0.0.0'}',
    onProgress: onProgress,
    cancel: cancel,
  );

  Future<void> _defaultInstall(
    InstallKind kind,
    File verified,
    ReleaseAsset asset,
    Directory workDir,
  ) async {
    switch (kind) {
      case InstallKind.windowsInstaller:
        await startWindowsInstaller(
          verified,
          workDir: workDir,
          sha256: asset.sha256,
          appPid: pid,
        );
      case InstallKind.linuxBundle:
        await stageLinuxBundle(
          verified,
          bundleDir: p.dirname(Platform.resolvedExecutable),
          sha256: asset.sha256,
          appPid: pid,
          // Beside the work folder, in the updater's private folder.
          helperLog: p.join(workDir.parent.path, 'helper.log'),
        );
        await _deleteQuietly(workDir);
      case InstallKind.linuxDeb:
        try {
          await installLinuxDeb(
            verified,
            sha256: asset.sha256,
            relaunchExecutable: Platform.resolvedExecutable,
            appPid: pid,
          );
        } finally {
          await _deleteQuietly(workDir);
        }
      case InstallKind.releasePage:
      case InstallKind.unsupported:
        throw const UpdateFailure(
          'This copy of AgeLapse cannot update itself.',
        );
    }
  }

  void _cleanupWorkDir() {
    // Leftovers of an earlier update (Setup may still hold its own file).
    // An update started meanwhile waits for this first.
    _cleanup = () async {
      try {
        // Another window may be in the middle of its own update.
        if (await _otherCopyRunning()) return;
        await _deleteQuietly(await _workDir());
      } catch (e) {
        _log('Updater: ${_short(e)}');
      }
    }();
  }

  Future<void> _safeWrite(String key, String value) async {
    try {
      await _store.write(key, value);
    } catch (_) {}
  }

  static Future<void> _deleteQuietly(Directory dir) async {
    try {
      if (dir.existsSync()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  static Future<Directory> _defaultWorkDir() async =>
      prepareWorkFolder(await updaterRootPath());

  static Future<String> _packageVersion() async =>
      (await PackageInfo.fromPlatform()).version;

  /// Whether a long job the app must not be quit in the middle of is
  /// running: stabilization, a video export, a linked-folder scan, an
  /// import (running or queued), a photo export or a project delete.
  static bool appBusy() =>
      StabilizationService.instance.isActive ||
      VideoCompileCoordinator.instance.isBusy ||
      ProjectFolderSyncService.instance.isSyncing ||
      GlobalDropService.instance.hasQueuedFiles ||
      UserDataJobs.instance.isBusy;

  static Future<bool> _launch(Uri url) =>
      launchUrl(url, mode: LaunchMode.externalApplication);

  static bool _platformIsDesktop() =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  @visibleForTesting
  static Future<void> quitApp([void Function(int code) end = exit]) async {
    await VideoCompileCoordinator.instance.stopCheckForExit();
    try {
      await LogService.instance.flush();
    } catch (_) {}
    end(0);
  }

  static String _short(Object e) {
    final s = e.toString().split('\n').first;
    return s.length > 120 ? '${s.substring(0, 120)}...' : s;
  }

  /// The running version, once known.
  AppVersion? get currentVersion => _current;
}
