/// On-demand model files for the project types whose detectors are not
/// bundled with the app: pose (Muscle and Pregnancy projects), cat and dog.
///
/// The face detection and face embedding models are bundled (see
/// assets/face_detection_tflite/models/) and never go through here.
///
/// How it fits together:
/// - All files live in one folder, `<app support>/detection_models/`
///   ([ModelService.cacheFolderName]), which neither the system nor a cache
///   cleaner purges.
/// - [ModelService.missing] / [ModelService.missingBytes] say what a project
///   type still needs, without the network. A file is hashed once, after its
///   download; later checks read a small stamp next to it.
/// - [ModelService.download] fetches the missing files on the main isolate,
///   with one overall progress callback and a [ModelDownloadCancelToken].
///   Every file streams into a `.part` file, is checked against its SHA-256
///   and only then renamed into place, so nothing half-written ever has a
///   real name. A cancel drops the `.part` file; a lost connection or a
///   closed app keeps it, and the next try continues from there.
/// - Detectors never use the network: they get a `<P>Models.custom` loader
///   ([ModelService.catModels] and friends) that reads the verified cache
///   and throws [ModelsNotReadyException] when a file is missing. Callers
///   treat that as "ask the user to download", never as a failed photo.
library;

import 'dart:async';
import 'dart:io';

import 'package:cat_detection/cat_detection.dart' as cat;
import 'package:dog_detection/dog_detection.dart' as dog;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_litert/model_loading.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pose_detection/pose_detection.dart' as pose;

import '../log_service.dart';
import 'model_hosts.dart';

/// A set of model files one project type needs.
enum ModelPack {
  /// Muscle and Pregnancy projects (pose_detection).
  pose,

  /// Cat projects (cat_detection plus animal_detection files).
  cat,

  /// Dog projects (dog_detection plus animal_detection files).
  dog,
}

/// One model file of a pack: its name, size and the package it is from.
@immutable
class ModelFileInfo {
  const ModelFileInfo({
    required this.name,
    required this.sizeBytes,
    required this.package,
    required this.version,
  });

  final String name;
  final int sizeBytes;

  /// The package that publishes the file. Cat and dog projects share the
  /// files of animal_detection.
  final String package;
  final String version;

  @override
  String toString() => '$package/$version/$name ($sizeBytes bytes)';
}

/// Thrown by a detector loader when a model file of [pack] is not in the
/// verified cache. Never shown to the user: callers ask for the download.
class ModelsNotReadyException implements Exception {
  const ModelsNotReadyException(this.pack, [this.file]);

  final ModelPack pack;
  final String? file;

  @override
  String toString() =>
      'ModelsNotReadyException: ${pack.name} models are not downloaded'
      '${file == null ? '' : ' ($file)'}';
}

/// Why a download did not finish. Each one has its own message and every
/// one offers Retry.
enum ModelDownloadFailureReason {
  /// No host could be reached at all (no connection, DNS, refused).
  offline,

  /// A host accepted the connection but stopped sending.
  timeout,

  /// Every host answered with an error (404, 5xx, ...).
  unavailable,

  /// A host sent bytes whose SHA-256 is wrong; they were discarded.
  checksum,

  /// The verified file could not be stored because the disk is full.
  diskFull,

  /// The verified file could not be stored for another reason.
  storage,

  /// The user cancelled.
  cancelled,

  /// Anything else.
  unknown,
}

/// A download that did not finish.
class ModelDownloadFailure implements Exception {
  const ModelDownloadFailure(this.reason, {this.file, this.detail});

  final ModelDownloadFailureReason reason;
  final String? file;

  /// The technical detail, for the log only (never shown in the UI).
  final String? detail;

  @override
  String toString() =>
      'ModelDownloadFailure(${reason.name}${file == null ? '' : ', $file'})'
      '${detail == null ? '' : ': $detail'}';
}

/// Cancels a running [ModelService.download].
class ModelDownloadCancelToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in List.of(_listeners)) {
      listener();
    }
    _listeners.clear();
  }

  void _onCancel(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }
}

/// Progress of a pack download, in bytes over all missing files.
@immutable
class ModelPackProgress {
  const ModelPackProgress({required this.bytes, required this.totalBytes});

  final int bytes;
  final int totalBytes;

  double get fraction {
    if (totalBytes <= 0) return 1.0;
    return (bytes / totalBytes).clamp(0.0, 1.0);
  }
}

/// A project that could not stabilize because its models are missing.
@immutable
class ModelsNeededRequest {
  const ModelsNeededRequest({
    required this.projectId,
    required this.pack,
    required this.serial,
  });

  final int projectId;
  final ModelPack pack;

  /// Bumped on every request, so listeners see a repeat request too.
  final int serial;
}

/// The error a cancelled request or body throws. An [Error] on purpose: the
/// download core retries on [Exception] and lets anything else escape at
/// once, so a cancel stops the download immediately instead of retrying.
class _DownloadCancelled extends Error {}

/// The error the detector-side provider's fetcher throws on any request.
class _NetworkForbidden extends Error {}

/// A fetcher whose requests and bodies fail with [_DownloadCancelled] once
/// the token is cancelled. It continues a cut file when [_inner] can.
class _CancellableFetcher extends ModelFetcher implements ModelRangeFetcher {
  _CancellableFetcher(this._inner, this._token) {
    _token._onCancel(_cancelAll);
  }

  final ModelFetcher _inner;
  final ModelDownloadCancelToken _token;
  final Set<StreamController<List<int>>> _open = {};
  final Set<Completer<ModelFetchResponse>> _pending = {};

  void _cancelAll() {
    for (final completer in _pending) {
      completer.completeError(_DownloadCancelled());
    }
    _pending.clear();
    for (final controller in _open) {
      controller.addError(_DownloadCancelled());
      controller.close();
    }
    _open.clear();
  }

  @override
  Future<ModelFetchResponse> get(Uri uri) => _send(() => _inner.get(uri));

  @override
  Future<ModelFetchResponse> getFrom(Uri uri, int start) {
    final inner = _inner;
    return _send(
      () => inner is ModelRangeFetcher
          ? inner.getFrom(uri, start)
          // The whole file: the core then starts it again from zero.
          : inner.get(uri),
    );
  }

  Future<ModelFetchResponse> _send(
    Future<ModelFetchResponse> Function() request,
  ) {
    if (_token.isCancelled) return Future.error(_DownloadCancelled());
    final completer = Completer<ModelFetchResponse>();
    _pending.add(completer);
    request().then(
      (response) {
        if (!_pending.remove(completer)) {
          // Cancelled meanwhile: close the connection.
          response.body.listen(null, onError: (_) {}).cancel().ignore();
          return;
        }
        completer.complete(
          ModelFetchResponse(
            statusCode: response.statusCode,
            contentLength: response.contentLength,
            rangeStart: response.rangeStart,
            body: _cancellable(response.body),
          ),
        );
      },
      onError: (Object e, StackTrace st) {
        if (_pending.remove(completer)) completer.completeError(e, st);
      },
    );
    return completer.future;
  }

  Stream<List<int>> _cancellable(Stream<List<int>> body) {
    final controller = StreamController<List<int>>();
    StreamSubscription<List<int>>? sub;
    _open.add(controller);
    controller.onListen = () {
      if (controller.isClosed) return;
      sub = body.listen(
        (chunk) {
          if (!controller.isClosed) controller.add(chunk);
        },
        onError: (Object e, StackTrace st) {
          if (!controller.isClosed) controller.addError(e, st);
        },
        onDone: () {
          _open.remove(controller);
          if (!controller.isClosed) controller.close();
        },
      );
    };
    // Pass pauses on, so a slow disk never piles the file up in memory.
    controller.onPause = () => sub?.pause();
    controller.onResume = () => sub?.resume();
    controller.onCancel = () {
      _open.remove(controller);
      return sub?.cancel();
    };
    return controller.stream;
  }
}

/// A fetcher that refuses every request, for the detector-side providers.
class _OfflineFetcher extends ModelFetcher {
  const _OfflineFetcher();

  @override
  Future<ModelFetchResponse> get(Uri uri) => Future.error(_NetworkForbidden());
}

/// The model storage of one detection package, for Settings.
@immutable
class ModelStorageEntry {
  const ModelStorageEntry({required this.package, required this.bytes});

  final String package;
  final int bytes;
}

/// Downloads, checks, stores and removes the on-demand model files.
class ModelService {
  ModelService({
    ModelFetcher? fetcher,
    Future<Directory> Function()? supportDirectory,
    this.attemptsPerHost = 3,
    this.timeout = const Duration(seconds: 30),
    this.hostsOverride,
    @visibleForTesting this.debugProvider,
  }) : _fetcher = fetcher ?? ModelFetcher.platform(timeout: timeout),
       _supportDirectory = supportDirectory ?? getApplicationSupportDirectory;

  static ModelService _instance = ModelService();

  /// The app-wide service.
  static ModelService get instance => _instance;

  /// Replaces [instance] (tests only). Pass null to restore the default.
  @visibleForTesting
  static set debugInstance(ModelService? service) {
    _instance = service ?? ModelService();
  }

  /// The folder in the app support directory that holds every model file.
  static const String cacheFolderName = 'detection_models';

  final ModelFetcher _fetcher;
  final Future<Directory> Function() _supportDirectory;

  /// Hosts per pack instead of [ModelHosts] (tests).
  final Map<ModelPack, List<String>>? hostsOverride;

  /// Makes a pack's provider instead of the detection package (tests). The
  /// pack then holds exactly the files of that provider's manifest, so a
  /// test can use small files with checksums of its own.
  final ModelProvider Function(
    ModelPack pack,
    ModelFetcher fetcher,
    String cacheDirectory,
  )?
  debugProvider;

  /// Attempts per host (the packages' default is 3, with 1 s, 2 s backoff).
  final int attemptsPerHost;

  /// Longest silence allowed while connecting or between two chunks.
  final Duration timeout;

  /// Packs known to be complete on disk in this app session.
  final Set<ModelPack> _ready = {};

  /// Downloads in progress, so two callers share one.
  final Map<ModelPack, Future<void>> _running = {};

  int _requestSerial = 0;

  /// The latest project that could not stabilize for want of models.
  /// MainNavigation listens and shows the download prompt.
  final ValueNotifier<ModelsNeededRequest?> modelsNeeded = ValueNotifier(null);

  /// Bumped whenever a pack is downloaded or removed, so Settings and
  /// banners can refresh.
  final ValueNotifier<int> changes = ValueNotifier(0);

  /// The pack a project type needs, or null when its models are bundled.
  static ModelPack? packForProjectType(String? projectType) {
    switch ((projectType ?? '').toLowerCase()) {
      case 'cat':
        return ModelPack.cat;
      case 'dog':
        return ModelPack.dog;
      case 'musc':
      case 'muscle':
      case 'pregnancy':
      case 'pose':
        return ModelPack.pose;
      default:
        return null;
    }
  }

  /// A short name for messages.
  static String packLabel(ModelPack pack) => switch (pack) {
    ModelPack.pose => 'body pose',
    ModelPack.cat => 'cat',
    ModelPack.dog => 'dog',
  };

  /// The detector configurations AgeLapse uses. Keep these in step with
  /// StabUtils (cat, dog) and FaceStabilizer (pose).
  static List<String> fileNamesFor(ModelPack pack) => switch (pack) {
    ModelPack.pose => pose.PoseDetector.modelFilesFor(
      mode: pose.PoseMode.boxesAndLandmarks,
      landmarkModel: pose.PoseLandmarkModel.heavy,
    ),
    ModelPack.cat => cat.CatDetector.modelFilesFor(
      mode: cat.CatDetectionMode.full,
      poseModel: cat.AnimalPoseModel.rtmpose,
      landmarkModel: cat.CatLandmarkModel.full,
    ),
    ModelPack.dog => dog.DogDetector.modelFilesFor(
      mode: dog.DogDetectionMode.full,
      poseModel: dog.AnimalPoseModel.rtmpose,
      landmarkModel: dog.DogLandmarkModel.full,
    ),
  };

  /// Every file of [pack], with its size and package.
  static List<ModelFileInfo> filesFor(ModelPack pack) {
    final byName = {
      for (final f in switch (pack) {
        ModelPack.pose => pose.PoseModels.files,
        ModelPack.cat => cat.CatModels.files,
        ModelPack.dog => dog.DogModels.files,
      })
        f.name: f,
    };
    return [
      for (final name in fileNamesFor(pack))
        ModelFileInfo(
          name: name,
          sizeBytes: byName[name]!.sizeBytes,
          package: byName[name]!.package,
          version: byName[name]!.version,
        ),
    ];
  }

  /// [filesFor], or the files of [debugProvider]'s manifest.
  List<ModelFileInfo> _packFiles(ModelPack pack) {
    final debug = debugProvider;
    if (debug == null) return filesFor(pack);
    return [
      for (final f in debug(pack, const _OfflineFetcher(), '').manifest.files)
        ModelFileInfo(
          name: f.name,
          sizeBytes: f.sizeBytes,
          package: f.package,
          version: f.version,
        ),
    ];
  }

  /// Every package the on-demand models come from.
  static List<String> get storagePackages {
    final result = <String>[];
    for (final pack in ModelPack.values) {
      for (final f in filesFor(pack)) {
        if (!result.contains(f.package)) result.add(f.package);
      }
    }
    return result;
  }

  /// The hosts for [pack], in the order they are tried.
  List<String> hostsFor(ModelPack pack) =>
      hostsOverride?[pack] ??
      switch (pack) {
        ModelPack.pose => ModelHosts.forPose,
        ModelPack.cat => ModelHosts.forCat,
        ModelPack.dog => ModelHosts.forDog,
      };

  Future<Directory> _cacheDirectory() async => Directory(
    '${(await _supportDirectory()).path}${Platform.pathSeparator}'
    '$cacheFolderName',
  );

  /// A provider of [pack]'s files over the cache folder.
  Future<ModelProvider> _provider(ModelPack pack, ModelFetcher fetcher) async {
    final directory = (await _cacheDirectory()).path;
    final debug = debugProvider;
    if (debug != null) return debug(pack, fetcher, directory);
    final hosts = hostsFor(pack);
    return switch (pack) {
      ModelPack.pose => pose.PoseModels.download(
        hosts: hosts,
        cacheDirectory: directory,
        fetcher: fetcher,
        attemptsPerHost: attemptsPerHost,
        timeout: timeout,
      ),
      ModelPack.cat => cat.CatModels.download(
        hosts: hosts,
        cacheDirectory: directory,
        fetcher: fetcher,
        attemptsPerHost: attemptsPerHost,
        timeout: timeout,
      ),
      ModelPack.dog => dog.DogModels.download(
        hosts: hosts,
        cacheDirectory: directory,
        fetcher: fetcher,
        attemptsPerHost: attemptsPerHost,
        timeout: timeout,
      ),
    };
  }

  final Map<ModelPack, Future<ModelProvider>> _offlineProviders = {};

  /// The provider that reads [pack]'s verified cache and never downloads.
  /// A provider that could not be made (its folder was not readable, say) is
  /// not kept, so the next call tries again.
  Future<ModelProvider> _offline(ModelPack pack) async {
    final provider = _offlineProviders[pack] ??= _provider(
      pack,
      const _OfflineFetcher(),
    );
    try {
      return await provider;
    } catch (_) {
      if (identical(_offlineProviders[pack], provider)) {
        _offlineProviders.remove(pack);
      }
      rethrow;
    }
  }

  /// The files of [pack] that are not on disk, or are damaged there. Never
  /// uses the network.
  Future<List<ModelFileInfo>> missing(ModelPack pack) async {
    final files = _packFiles(pack);
    final names = (await (await _offline(
      pack,
    )).missing([for (final f in files) f.name])).toSet();
    if (names.isEmpty) {
      _ready.add(pack);
    } else {
      _ready.remove(pack);
    }
    return [
      for (final f in files)
        if (names.contains(f.name)) f,
    ];
  }

  /// The bytes [download] would fetch for [pack] now.
  Future<int> missingBytes(ModelPack pack) async =>
      (await missing(pack)).fold<int>(0, (sum, f) => sum + f.sizeBytes);

  /// Whether every file of [pack] is on disk. Cached for the session after
  /// the first positive answer; [loadCached] and [removePackage] reset it.
  Future<bool> isReady(ModelPack pack) async {
    if (_ready.contains(pack)) return true;
    return (await missing(pack)).isEmpty;
  }

  /// Whether a project of [projectType] can stabilize without a download.
  Future<bool> isReadyForProjectType(String? projectType) async {
    final pack = packForProjectType(projectType);
    return pack == null || await isReady(pack);
  }

  /// Records that [projectId] could not stabilize for want of [pack], for
  /// the prompt in MainNavigation.
  void requestModels(int projectId, ModelPack pack) {
    LogService.instance.log(
      'ModelService: project $projectId needs the ${pack.name} models',
    );
    modelsNeeded.value = ModelsNeededRequest(
      projectId: projectId,
      pack: pack,
      serial: ++_requestSerial,
    );
  }

  /// Downloads the missing files of [pack].
  ///
  /// Runs on the calling (main) isolate. [onProgress] gets the bytes over
  /// all missing files, never going backwards. Throws a
  /// [ModelDownloadFailure]; on any failure, including a cancel, the files
  /// already verified stay cached (they are complete).
  Future<void> download(
    ModelPack pack, {
    void Function(ModelPackProgress progress)? onProgress,
    ModelDownloadCancelToken? cancelToken,
  }) async {
    final token = cancelToken ?? ModelDownloadCancelToken();
    // A second caller waits for the running download instead of starting
    // another one, then checks again. Its own cancel ends only its waiting.
    final cancelled = Completer<void>();
    token._onCancel(cancelled.complete);
    for (var running = _running[pack]; running != null;) {
      try {
        await Future.any([running, cancelled.future]);
      } catch (_) {
        // Fall through and try again with this caller's token.
      }
      if (token.isCancelled) {
        throw const ModelDownloadFailure(ModelDownloadFailureReason.cancelled);
      }
      if (await isReady(pack)) {
        onProgress?.call(const ModelPackProgress(bytes: 0, totalBytes: 0));
        return;
      }
      running = _running[pack]; // Another waiter may have started one
    }
    final future = _download(pack, onProgress, token);
    _running[pack] = future;
    try {
      await future;
    } finally {
      if (identical(_running[pack], future)) _running.remove(pack);
    }
  }

  Future<void> _download(
    ModelPack pack,
    void Function(ModelPackProgress progress)? onProgress,
    ModelDownloadCancelToken token,
  ) async {
    if (token.isCancelled) {
      throw const ModelDownloadFailure(ModelDownloadFailureReason.cancelled);
    }
    // Every file of the pack: the package hashes what is already cached and
    // fetches only what is missing or damaged, so the totals it reports
    // cover exactly the bytes that go over the network.
    final names = [for (final f in _packFiles(pack)) f.name];
    var best = 0;
    void progress(int bytes, int total) {
      if (bytes > best) best = bytes;
      onProgress?.call(ModelPackProgress(bytes: best, totalBytes: total));
    }

    try {
      final provider = await _provider(
        pack,
        _CancellableFetcher(_fetcher, token),
      );
      await provider.download(
        names,
        onProgress: (p) => progress(p.bytes, p.totalBytes),
      );
    } on _DownloadCancelled {
      _log(pack, 'cancelled');
      throw const ModelDownloadFailure(ModelDownloadFailureReason.cancelled);
    } on ModelException catch (e) {
      throw _failure(pack, e);
    } catch (e) {
      if (token.isCancelled) {
        throw const ModelDownloadFailure(ModelDownloadFailureReason.cancelled);
      }
      final reason = isDiskFull('$e')
          ? ModelDownloadFailureReason.diskFull
          : ModelDownloadFailureReason.unknown;
      _log(pack, 'failed: $e');
      throw ModelDownloadFailure(reason, detail: '$e');
    }
    if (token.isCancelled) {
      throw const ModelDownloadFailure(ModelDownloadFailureReason.cancelled);
    }
    _ready.add(pack);
    _log(pack, 'all ${names.length} file(s) ready');
    await _excludeFromBackup();
    changes.value++;
  }

  ModelDownloadFailure _failure(ModelPack pack, ModelException e) {
    final detail = e.attempts.join(' | ');
    _log(
      pack,
      'failed (${e.reason.name}) on ${e.file}: ${e.message} | $detail',
    );
    final reason = switch (e.reason) {
      ModelErrorReason.offline => ModelDownloadFailureReason.offline,
      ModelErrorReason.timeout => ModelDownloadFailureReason.timeout,
      ModelErrorReason.notFound ||
      ModelErrorReason.httpError => ModelDownloadFailureReason.unavailable,
      ModelErrorReason.checksumMismatch => ModelDownloadFailureReason.checksum,
      ModelErrorReason.cacheWriteFailed =>
        isDiskFull('${e.message} $detail')
            ? ModelDownloadFailureReason.diskFull
            : ModelDownloadFailureReason.storage,
      _ => ModelDownloadFailureReason.unknown,
    };
    return ModelDownloadFailure(reason, file: e.file, detail: detail);
  }

  /// Whether [text] (an exception's text) means the disk is full: ENOSPC
  /// (errno 28) on Android, iOS, macOS and Linux, ERROR_DISK_FULL (112) or
  /// ERROR_HANDLE_DISK_FULL (39) on Windows.
  static bool isDiskFull(String text) {
    final t = text.toLowerCase();
    return t.contains('no space left') ||
        t.contains('disk full') ||
        t.contains('not enough space') ||
        // Not 391 to 398: those are about cloud folders.
        t.contains(RegExp(r'errno = (?:28|39|112)\b')) ||
        t.contains('error_disk_full');
  }

  void _log(ModelPack pack, String message) =>
      LogService.instance.log('ModelService[${pack.name}]: $message');

  // The detector-side loaders: verified cache only, never the network.

  /// Reads [file] of [pack] from the verified cache. Throws
  /// [ModelsNotReadyException] when it is not there or is damaged (a
  /// damaged copy is deleted). Never uses the network.
  Future<Uint8List> loadCached(ModelPack pack, String file) async {
    final provider = await _offline(pack);
    try {
      // Checked first: load() on a missing file would start a download and
      // drop the bytes an interrupted one left behind.
      if (await provider.isAvailable(file)) return await provider.load(file);
    } on _NetworkForbidden {
      // Removed between the two calls.
    }
    _ready.remove(pack);
    throw ModelsNotReadyException(pack, file);
  }

  /// The loader for CatDetector.initialize(models: ...).
  cat.CatModels catModels() =>
      cat.CatModels.custom((f) => loadCached(ModelPack.cat, f));

  /// The loader for DogDetector.initialize(models: ...).
  dog.DogModels dogModels() =>
      dog.DogModels.custom((f) => loadCached(ModelPack.dog, f));

  /// The loader for PoseDetector.initialize(models: ...).
  pose.PoseModels poseModels() =>
      pose.PoseModels.custom((f) => loadCached(ModelPack.pose, f));

  // Settings: storage per package.

  /// The cached files of [package]: its models, their stamps and what an
  /// interrupted download left.
  Future<List<File>> _filesOf(String package) async {
    final names = {
      for (final pack in ModelPack.values)
        for (final f in _packFiles(pack))
          if (f.package == package) f.name,
    };
    final directory = await _cacheDirectory();
    if (!await directory.exists()) return const [];
    return [
      await for (final entity in directory.list(followLinks: false))
        if (entity is File &&
            names.any((n) {
              final name = entity.uri.pathSegments.last;
              return name == n || name.startsWith('$n.');
            }))
          entity,
    ];
  }

  /// The bytes each package's files use, in [storagePackages] order (zero
  /// when nothing is cached).
  Future<List<ModelStorageEntry>> storage() async {
    final result = <ModelStorageEntry>[];
    for (final package in storagePackages) {
      var bytes = 0;
      for (final file in await _filesOf(package)) {
        final stat = await file.stat();
        // -1 when it was removed since it was listed.
        if (stat.size > 0) bytes += stat.size;
      }
      result.add(ModelStorageEntry(package: package, bytes: bytes));
    }
    return result;
  }

  /// The packs that use files of [package].
  static Set<ModelPack> packsUsing(String package) => {
    for (final pack in ModelPack.values)
      if (filesFor(pack).any((f) => f.package == package)) pack,
  };

  /// Deletes the files of [package]. Callers stop the detectors and any
  /// stabilization that uses them first (see ModelStorageSetting).
  Future<void> removePackage(String package) async {
    if (!storagePackages.contains(package)) {
      throw ArgumentError.value(package, 'package', 'not a model package');
    }
    for (final file in await _filesOf(package)) {
      try {
        await file.delete();
      } on PathNotFoundException {
        // Already gone.
      }
    }
    for (final pack in packsUsing(package)) {
      _ready.remove(pack);
    }
    LogService.instance.log('ModelService: removed $package models');
    changes.value++;
  }

  // iOS: model files are re-downloadable, so keep them out of iCloud
  // backups (Apple's storage guidelines). Application Support is backed up
  // by default.

  static const MethodChannel _backupChannel = MethodChannel(
    'com.agelapse/backup_exclusion',
  );

  Future<void> _excludeFromBackup() async {
    if (!Platform.isIOS) return;
    try {
      await _backupChannel.invokeMethod<void>('exclude', {
        'path': (await _cacheDirectory()).path,
      });
    } catch (e) {
      LogService.instance.log('ModelService: backup exclusion failed: $e');
    }
  }
}
