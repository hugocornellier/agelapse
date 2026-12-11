import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../utils/dir_utils.dart';
import '../utils/photo_fingerprint.dart';
import '../utils/photo_folder_name.dart';
import '../utils/test_mode.dart' as test_config;
import 'async_mutex.dart';
import 'database_helper.dart';
import 'log_service.dart';
import 'photo_migration.dart';
import 'shared_photo_logic.dart';

export 'shared_photo_logic.dart'
    show PhotoStorageMode, OfferState, FolderScanResult, DuplicateMatch;

/// Whether new projects keep their photos in Pictures/AgeLapse (Android 10+).
/// The create-project sheet starts its switch from this value.
const bool kSharedPhotoStorageDefaultForNewProjects = true;

/// Setting keys (see `DB.defaultValues`).
class SharedPhotoKeys {
  SharedPhotoKeys._();
  static const mode = 'photo_storage_mode';
  static const folder = 'photo_storage_folder';
  static const moveOffer = 'photo_storage_offer';
  static const cleanupOffer = 'gallery_cleanup_offer';
  static const ignored = 'photo_storage_ignored';
  static const importInfoShown = 'import_copy_info_shown';
  static const importInfoHidden = 'import_copy_info_hidden'; // global
  static const importMoveChoice = 'import_move_choice'; // global
  static const restore = 'photo_storage_restore';
}

/// Result of a migration, for the UI.
class MigrationOutcome {
  final MigrationResult result;
  final bool started;
  final String? blockedReason;
  final int? bytesNeeded;
  final bool rolledBack;

  /// Sources that could not be deleted (a refused consent dialog).
  final int sourcesKept;

  /// Every photo failed and none moved, so the project kept its old mode.
  final bool unchanged;

  /// A retry was cancelled: what moved stays moved, the rest stays behind.
  final bool stopped;

  const MigrationOutcome({
    required this.result,
    this.started = true,
    this.blockedReason,
    this.bytesNeeded,
    this.rolledBack = false,
    this.sourcesKept = 0,
    this.unchanged = false,
    this.stopped = false,
  });

  factory MigrationOutcome.blocked(String reason, {int? bytesNeeded}) =>
      MigrationOutcome(
        result: MigrationResult(),
        started: false,
        blockedReason: reason,
        bytesNeeded: bytesNeeded,
      );
}

/// A gallery photo picked for a Move import (D).
class _MoveSource {
  /// MediaStore id of a gallery photo (D), or null for [path].
  final int? mediaId;

  /// A file already in the project's shared folder (added outside AgeLapse):
  /// it is renamed in place instead of moved.
  final String? path;

  const _MoveSource({this.mediaId, this.path});
}

class _ProjectState {
  PhotoStorageMode mode;
  String folder;

  /// Source folder while a rename is moving the photos.
  String? fromFolder;
  PhotoLocation? migrationTarget;
  final Set<String> internalNames = {};
  final Set<String> sharedNames = {};
  final Set<String> fromFolderNames = {};

  /// Owner of each shared file (true: this install), persisted in
  /// [SharedPhotoStorage.ownersName] so it is still known for a file the app
  /// cannot see right now. A name with no entry has unknown ownership.
  final Map<String, bool> sharedOwned = {};

  /// Names AgeLapse put in the shared folder itself (persisted with the
  /// owners, see [OwnershipState.placed]).
  final Set<String> placed = {};

  _ProjectState(this.mode, this.folder);

  bool get hasShared =>
      mode == PhotoStorageMode.shared ||
      sharedNames.isNotEmpty ||
      migrationTarget != null ||
      fromFolder != null;
}

/// Keeps Android projects' source photos in `Pictures/AgeLapse/<folder>`.
/// See docs/android-shared-photo-storage.md. Inert on every other platform,
/// on Android 9 and in tests: every project is internal and every path is
/// exactly what it was before.
class SharedPhotoStorage {
  SharedPhotoStorage._();

  static final SharedPhotoStorage instance = SharedPhotoStorage._();

  static const MethodChannel _channel = MethodChannel(
    'com.hugocornellier.agelapse/shared_photos',
  );

  static const String journalName = 'photo_storage_migration.log';
  static const String sizesName = 'photo_storage_sizes.json';
  static const String ownersName = 'photo_storage_owners.json';
  static const int reserveBytes = 200 * 1024 * 1024;

  int sdkInt = 0;
  String? _picturesRoot;
  bool _ready = false;

  /// Changes with every install of the app (Android's first install time),
  /// so state written by another install (restored, moved to a new phone,
  /// left from before a reinstall) is recognised and dropped.
  String _installId = '';

  /// Per-project ownership state, in app storage that backups and phone
  /// transfers do not copy (`noBackupFilesDir`). Null: the project folder.
  String? _stateDir;

  final Map<int, _ProjectState> _states = {};
  final Map<int, Future<_ProjectState>> _loading = {};

  /// Bumped when a project's settings change, so a load that started before
  /// the change neither caches its stale result nor is handed out again.
  final Map<int, int> _generation = {};

  /// Running migrations, and the lock that keeps a new photo's placement
  /// and a migration start apart.
  final PlacementGate _gate = PlacementGate();
  final Map<String, _MoveSource> _moveSources = {};

  /// Moves and copies done by [placeNewPhoto] since [resetImportStats].
  int importMoved = 0;
  int importCopiedInsteadOfMoved = 0;

  /// The first photo moved since [resetImportStats] (for G2's View action).
  String? firstMovedPath;

  /// Originals an import moved into the folder whose bytes then did not
  /// match the photo (since [resetImportStats]): each was renamed aside and
  /// left for the user, and the project uses a copy. Their paths now.
  final List<String> importMovedAside = [];

  /// Android 10+ with the channel answering.
  bool get isSupported => _ready && sdkInt >= 29;

  /// API 30+: MediaStore writes and system consent dialogs.
  bool get usesMediaStore => sdkInt >= 30;

  String get sharedRoot => p.join(_picturesRoot ?? '', 'AgeLapse');

  String sharedDirFor(String folder) => p.join(sharedRoot, folder);

  /// `Pictures/AgeLapse/<folder>` for UI text.
  static String displayPath(String folder) => 'Pictures/AgeLapse/$folder';

  Future<void> init() async {
    if (_ready || !Platform.isAndroid || test_config.isTestMode) return;
    try {
      final info = await _channel.invokeMapMethod<String, dynamic>('getInfo');
      sdkInt = (info?['sdkInt'] as num?)?.toInt() ?? 0;
      _picturesRoot = info?['picturesRoot'] as String?;
      _installId = (info?['installId'] as String?) ?? '';
      _stateDir = info?['stateDir'] as String?;
      _ready = _picturesRoot != null;
      // Fills the documents path cache [DirUtils.thumbnailPathForRaw] uses.
      await DirUtils.getAppDocumentsDirPath();
    } catch (e) {
      LogService.instance.log('[SharedPhotos] init failed: $e');
    }
  }

  // ------------------------------------------------------------ settings

  Future<String> _get(String key, int projectId) =>
      DB.instance.getSettingValueByTitle(key, projectId.toString());

  Future<void> _set(String key, String value, int projectId) =>
      DB.instance.setSettingByTitle(key, value, projectId.toString());

  Future<OfferState> offerState(int projectId, String key) async =>
      OfferState.parse(await _get(key, projectId));

  Future<void> setOfferState(int projectId, String key, OfferState s) =>
      _set(key, s.serialize(), projectId);

  Future<bool> importInfoHidden() async =>
      (await DB.instance.getSettingValueByTitle(
        SharedPhotoKeys.importInfoHidden,
      )) ==
      'true';

  Future<void> setImportInfoHidden() =>
      DB.instance.setSettingByTitle(SharedPhotoKeys.importInfoHidden, 'true');

  Future<ImportMoveChoice> importMoveChoice() async => ImportMoveChoice.parse(
    await DB.instance.getSettingValueByTitle(SharedPhotoKeys.importMoveChoice),
  );

  Future<void> setImportMoveChoice(ImportMoveChoice c) =>
      DB.instance.setSettingByTitle(SharedPhotoKeys.importMoveChoice, c.value);

  /// `DATE_ADDED` (ms, null when unknown) and `RELATIVE_PATH` of each
  /// MediaStore id, as [PickedMedia]. Ids MediaStore does not know are left
  /// out.
  Future<Map<int, PickedMedia>> pickedMediaInfo(List<int> ids) async {
    if (!isSupported || ids.isEmpty) return const {};
    try {
      final r = await _channel.invokeMapMethod<dynamic, dynamic>('mediaInfo', {
        'ids': ids,
      });
      final out = <int, PickedMedia>{};
      r?.forEach((k, v) {
        final id = int.tryParse(k.toString());
        if (id == null || v is! Map) return;
        final added = (v['dateAdded'] as num?)?.toInt();
        out[id] = PickedMedia(
          id,
          added != null && added > 0 ? added : null,
          relativePath: v['relativePath'] as String?,
          size: (v['size'] as num?)?.toInt(),
          path: v['path'] as String?,
        );
      });
      return out;
    } catch (e) {
      LogService.instance.log('[SharedPhotos] mediaInfo failed: $e');
      return const {};
    }
  }

  /// Ids of [picked] photos whose content is already an active photo of
  /// [projectId] (same `size:sha256` fingerprint as the import's own
  /// duplicate check). Only photos whose size matches a project photo are
  /// read. A photo that cannot be read counts as new.
  Future<Set<int>> alreadyInProject(
    int projectId,
    List<PickedMedia> picked,
  ) async {
    final fps = await DB.instance.activeFingerprints(projectId);
    if (fps.isEmpty) return const {};
    final out = <int>{};
    for (final m in duplicateCandidates(picked, fps)) {
      try {
        final fp = await PhotoFingerprint.compute(m.path!);
        if (fps.contains(fp)) out.add(m.id);
      } catch (e) {
        LogService.instance.log('[SharedPhotos] fingerprint failed: $e');
      }
    }
    return out;
  }

  /// Opens [path] (a photo in Pictures) in the system photo viewer.
  Future<bool> viewInGallery(String path) async {
    if (!isSupported) return false;
    try {
      return await _channel.invokeMethod<bool>('viewMedia', {'path': path}) ??
          false;
    } catch (e) {
      LogService.instance.log('[SharedPhotos] viewMedia failed: $e');
      return false;
    }
  }

  Future<bool> importInfoShown(int projectId) async =>
      (await _get(SharedPhotoKeys.importInfoShown, projectId)) == 'true';

  Future<void> setImportInfoShown(int projectId) =>
      _set(SharedPhotoKeys.importInfoShown, 'true', projectId);

  Future<Set<String>> ignoredNames(int projectId) async {
    try {
      final raw = await _get(SharedPhotoKeys.ignored, projectId);
      return (jsonDecode(raw) as List).cast<String>().toSet();
    } catch (_) {
      return {};
    }
  }

  Future<void> addIgnoredNames(int projectId, Iterable<String> names) async {
    final set = await ignoredNames(projectId)
      ..addAll(names);
    await _set(SharedPhotoKeys.ignored, jsonEncode(set.toList()), projectId);
  }

  // ------------------------------------------------------------ state

  Future<_ProjectState> _state(int projectId) {
    final s = _states[projectId];
    if (s != null) return Future.value(s);
    final running = _loading[projectId];
    if (running != null) return running;
    // The callback must not return the removed future: whenComplete would
    // then wait for itself and never complete.
    late final Future<_ProjectState> load;
    load = _load(projectId, _generation[projectId] ?? 0).whenComplete(() {
      if (identical(_loading[projectId], load)) _loading.remove(projectId);
    });
    _loading[projectId] = load;
    return load;
  }

  /// Drops the cached state and any load still reading the old settings.
  void _invalidate(int projectId) {
    _generation[projectId] = (_generation[projectId] ?? 0) + 1;
    _states.remove(projectId);
    _loading.remove(projectId);
  }

  Future<_ProjectState> _load(int projectId, int generation) async {
    final mode = PhotoStorageMode.parse(
      await _get(SharedPhotoKeys.mode, projectId),
    );
    final folder = await _get(SharedPhotoKeys.folder, projectId);
    final s = _ProjectState(mode, folder);
    final journal = await MigrationJournal.load(await _journalPath(projectId));
    if (journal != null) {
      final h = journal.header;
      s.migrationTarget = h.direction == MigrationDirection.toInternal
          ? PhotoLocation.internal
          : PhotoLocation.shared;
      s.folder = h.folder;
      if (h.direction == MigrationDirection.move) s.fromFolder = h.fromFolder;
    }
    await _listInto(projectId, s);
    if ((_generation[projectId] ?? 0) == generation) _states[projectId] = s;
    return s;
  }

  Future<void> _listInto(int projectId, _ProjectState s) async {
    s.internalNames.clear();
    s.sharedNames.clear();
    s.fromFolderNames.clear();
    s.sharedOwned.clear();
    s.placed.clear();
    try {
      final dir = Directory(await DirUtils.getRawPhotoDirPath(projectId));
      if (await dir.exists()) {
        await for (final e in dir.list()) {
          if (e is File) s.internalNames.add(p.basename(e.path));
        }
      }
    } catch (_) {}
    // The folder an unfinished move is moving from: its files are the
    // project's too until the move finishes.
    final from = s.fromFolder;
    if (from != null && from.isNotEmpty) {
      for (final f in await listFolder(from)) {
        s.fromFolderNames.add(f.name);
      }
    }
    if (s.folder.isNotEmpty) {
      // Asked before the listing: full access then means the listing shows
      // every file in the folder.
      final full = await readAccess() == ReadAccess.full;
      final listed = await _listFolderOrNull(s.folder);
      final visible = listed ?? const <FolderFile>[];
      for (final f in visible) {
        s.sharedNames.add(f.name);
      }
      // What a listing shows is sure; what it does not show may only be
      // invisible (Select photos, no read permission), so its last known
      // owner stays. Android 10 does not tell owners (its listing says
      // owned for every file), so nothing is learned there.
      final stored = await _readOwners(projectId);
      final known = stored.owners;
      final merged = usesMediaStore
          ? mergeOwnership(known, visible)
          : Map.of(known);
      final placed = Set.of(stored.placed);
      // With full access a name the listing does not show is not in the
      // folder. Unless the project still has a row for it (a photo in the
      // middle of a move, a missing photo the user has not answered for),
      // what is recorded about it is dropped, so a later file of the same
      // name is not taken for one AgeLapse knows.
      if (full && listed != null) {
        final dbNames = await _dbNames(projectId);
        if (dbNames != null) {
          // A file still in the folder a move is moving from is there too.
          final shown = {for (final f in visible) f.name, ...s.fromFolderNames};
          bool stale(String n) => !shown.contains(n) && !dbNames.contains(n);
          merged.removeWhere((n, _) => stale(n));
          placed.removeWhere(stale);
        }
      }
      s.sharedOwned.addAll(merged);
      s.placed.addAll(placed);
      // Through the same queue as every other write: two loads, or a load
      // and a note, never write the file at the same time.
      if (!mapEquals(known, merged) || !setEquals(stored.placed, placed)) {
        _persistOwners(projectId, s);
      }
    }
  }

  /// Re-reads a project's settings and file listings (after a migration,
  /// on resume, after changes made elsewhere).
  Future<void> reload(int projectId) async {
    if (!isSupported) return;
    _invalidate(projectId);
    await _state(projectId);
  }

  void forget(int projectId) => _invalidate(projectId);

  /// After a project is deleted: drops its cached and stored state.
  Future<void> onProjectDeleted(int projectId) async {
    _invalidate(projectId);
    await (_ownerWrites[projectId] ?? Future<void>.value());
    _ownerPending.remove(projectId);
    _stateFilesReady.remove(projectId);
    final dir = _stateDir;
    if (dir == null || dir.isEmpty) return;
    try {
      final d = Directory(p.join(dir, 'project_$projectId'));
      if (await d.exists()) await d.delete(recursive: true);
    } catch (e) {
      LogService.instance.log('[SharedPhotos] state delete failed: $e');
    }
  }

  Future<PhotoStorageMode> modeOf(int projectId) async {
    if (!isSupported) return PhotoStorageMode.internal;
    return (await _state(projectId)).mode;
  }

  Future<bool> isShared(int projectId) async =>
      (await modeOf(projectId)) == PhotoStorageMode.shared;

  Future<String> folderOf(int projectId) async {
    if (!isSupported) return '';
    return (await _state(projectId)).folder;
  }

  /// The folder an unfinished move (a rename) is moving the photos from,
  /// or null when no move is pending. The photos not moved yet are there.
  Future<String?> pendingFromFolder(int projectId) async {
    if (!isSupported) return null;
    final from = (await _state(projectId)).fromFolder;
    return from == null || from.isEmpty ? null : from;
  }

  bool isMigrating(int projectId) => _gate.isMigrating(projectId);

  bool get anyMigrating => _gate.anyMigrating;

  /// Where [projectId]'s state files live: the no-backup folder, so a
  /// backup restore never brings back state that describes files of
  /// another install. The project folder only where the no-backup folder
  /// is not known.
  Future<String> _stateFilesDir(int projectId) async {
    final dir = _stateDir;
    if (dir != null && dir.isNotEmpty) {
      return p.join(dir, 'project_$projectId');
    }
    return DirUtils.getProjectDirPath(projectId);
  }

  Future<String> _journalPath(int projectId) async {
    await _ensureStateFiles(projectId);
    return p.join(await _stateFilesDir(projectId), journalName);
  }

  final Map<int, Future<void>> _stateFilesReady = {};

  /// Once per project and run: moves the journal and the sizes file from
  /// the project folder (where earlier builds kept them, inside Auto
  /// Backup) to the no-backup folder, and drops those another install
  /// wrote.
  Future<void> _ensureStateFiles(int projectId) {
    final dir = _stateDir;
    if (dir == null || dir.isEmpty) return Future<void>.value();
    return _stateFilesReady[projectId] ??= _moveLegacyStateFiles(projectId);
  }

  Future<void> _moveLegacyStateFiles(int projectId) async {
    final dir = _stateDir;
    if (dir == null || dir.isEmpty) return;
    final target = p.join(dir, 'project_$projectId');
    final projectDir = await DirUtils.getProjectDirPath(projectId);
    final installedMs = int.tryParse(_installId);
    try {
      final legacy = File(p.join(projectDir, journalName));
      final moved = File(p.join(target, journalName));
      if (await legacy.exists()) {
        final j = await MigrationJournal.load(legacy.path);
        // Started before this install: restored from a backup.
        final thisInstall =
            j != null &&
            (installedMs == null || j.header.startedMs >= installedMs);
        if (thisInstall && !await moved.exists()) {
          await moved.parent.create(recursive: true);
          await legacy.copy(moved.path);
        } else {
          LogService.instance.log(
            '[SharedPhotos] dropped a migration journal from another '
            'install (project $projectId)',
          );
        }
        await legacy.delete();
      }
      if (await moved.exists()) {
        final h = (await MigrationJournal.load(moved.path))?.header;
        if (h != null &&
            h.install != null &&
            _installId.isNotEmpty &&
            h.install != _installId) {
          await moved.delete();
          LogService.instance.log(
            '[SharedPhotos] dropped a migration journal of install '
            '${h.install} (project $projectId)',
          );
        }
      }
      final legacySizes = File(p.join(projectDir, sizesName));
      final sizes = File(p.join(target, sizesName));
      if (await legacySizes.exists()) {
        // A restored file keeps its old modification time.
        final written =
            (await legacySizes.lastModified()).millisecondsSinceEpoch;
        if ((installedMs == null || written >= installedMs) &&
            !await sizes.exists()) {
          await sizes.parent.create(recursive: true);
          await legacySizes.copy(sizes.path);
        }
        await legacySizes.delete();
      }
    } catch (e) {
      LogService.instance.log('[SharedPhotos] state file move failed: $e');
    }
  }

  /// Projects whose DATE_TAKEN rescan ran in this process.
  final Set<int> _dateRescanned = {};

  /// Most photos one project open queues for a DATE_TAKEN rescan.
  static const int dateRescanLimit = 100;

  /// On project open (API 30+, a project in Pictures), once per project
  /// per run of the app: asks the native side to rescan, in the
  /// background, up to [dateRescanLimit] photos of the folder whose
  /// DATE_TAKEN is empty but whose file has an EXIF date. A rescan queued
  /// after a move is lost when the app is closed before it runs; this
  /// catches those up. Never waits for the scan.
  Future<void> rescanDateTaken(int projectId) async {
    if (!isSupported || !usesMediaStore) return;
    if (!_dateRescanned.add(projectId)) return;
    try {
      final s = await _state(projectId);
      if (s.folder.isEmpty) return;
      await _channel.invokeMethod<bool>('rescanDateTaken', {
        'folder': s.folder,
        'limit': dateRescanLimit,
      });
    } catch (e) {
      LogService.instance.log('[SharedPhotos] date rescan failed: $e');
    }
  }

  /// Where the migration journal of [projectId] lives (tests).
  @visibleForTesting
  Future<String> debugJournalPath(int projectId) => _journalPath(projectId);

  /// How many photos a retry of the last move would move (see
  /// [photosLeftBehind]). Zero while a move is pending (it resumes on its
  /// own) and where shared storage is not supported.
  Future<int> photosLeftBehindCount(int projectId) async {
    if (!isSupported || await hasPendingMigration(projectId)) return 0;
    await reload(projectId);
    final st = await _state(projectId);
    final rows = await DB.instance.getAllPhotoFilesIncludingDeleted(projectId);
    String name(Map<String, dynamic> r) =>
        '${r['timestamp']}${r['fileExtension'] ?? ''}';
    return photosLeftBehind(
      mode: st.mode,
      projectNames: [for (final r in rows) name(r)],
      internalNames: st.internalNames,
      sharedNames: st.sharedNames,
      trashedNames: {
        for (final r in rows)
          if (r['deletedAt'] != null) name(r),
      },
    );
  }

  Future<bool> hasPendingMigration(int projectId) async {
    if (!isSupported) return false;
    return File(await _journalPath(projectId)).exists();
  }

  // ------------------------------------------------------------ resolver

  /// Where the source file of photo [fileName] (`<ts><ext>`) lives.
  /// [internalPath] is the app-private path, returned unchanged for
  /// projects that have nothing in shared storage.
  Future<String> resolveRawPath(
    int projectId,
    String fileName,
    String internalPath,
  ) async {
    if (!isSupported) return internalPath;
    final s = await _state(projectId);
    if (!s.hasShared) return internalPath;
    if (s.fromFolder != null &&
        !s.sharedNames.contains(fileName) &&
        s.fromFolderNames.contains(fileName)) {
      return p.join(sharedDirFor(s.fromFolder!), fileName);
    }
    var internalNames = s.internalNames;
    if (!internalNames.contains(fileName) &&
        !s.sharedNames.contains(fileName) &&
        File(internalPath).existsSync()) {
      // Written by code that does not report to us (staging, repair).
      s.internalNames.add(fileName);
      internalNames = s.internalNames;
    }
    final loc = resolveLocation(
      mode: s.mode,
      migrationTarget: s.migrationTarget,
      fileName: fileName,
      internalNames: internalNames,
      sharedNames: s.sharedNames,
    );
    if (loc == PhotoLocation.internal || s.folder.isEmpty) {
      return internalPath;
    }
    return p.join(sharedDirFor(s.folder), fileName);
  }

  /// Whether [path] is a file in Pictures/AgeLapse.
  bool isSharedPath(String path) =>
      isSupported && _picturesRoot != null && p.isWithin(sharedRoot, path);

  /// The project whose loaded shared folder holds [path], if any.
  int? projectIdForSharedPath(String path) {
    if (!isSharedPath(path)) return null;
    final dir = p.dirname(path);
    for (final e in _states.entries) {
      final s = e.value;
      if (s.folder.isNotEmpty && p.equals(dir, sharedDirFor(s.folder))) {
        return e.key;
      }
      final from = s.fromFolder;
      if (from != null && p.equals(dir, sharedDirFor(from))) return e.key;
    }
    return null;
  }

  /// [owned] null means unknown (a file found in place, owner not listed,
  /// anything on Android 10, which does not tell owners). [placed] true when
  /// AgeLapse put the file there itself, false when it found it there, null
  /// to keep what is known.
  void _noteShared(
    int projectId,
    String name, {
    required bool? owned,
    bool? placed,
  }) {
    final s = _states[projectId];
    if (s == null) return;
    s.sharedNames.add(name);
    if (owned == null) {
      s.sharedOwned.remove(name);
    } else {
      s.sharedOwned[name] = owned;
    }
    if (placed == true) s.placed.add(name);
    if (placed == false) s.placed.remove(name);
    s.internalNames.remove(name);
    _persistOwners(projectId, s);
  }

  void _noteInternal(int projectId, String name) {
    final s = _states[projectId];
    if (s == null) return;
    s.internalNames.add(name);
    s.sharedNames.remove(name);
    final changed =
        (s.sharedOwned.remove(name) != null) | s.placed.remove(name);
    if (changed) _persistOwners(projectId, s);
  }

  void _noteGone(int projectId, String name) {
    final s = _states[projectId];
    if (s == null) return;
    s.sharedNames.remove(name);
    s.internalNames.remove(name);
    final changed =
        (s.sharedOwned.remove(name) != null) | s.placed.remove(name);
    if (changed) _persistOwners(projectId, s);
  }

  // ------------------------------------------------------------ channel

  Future<List<FolderFile>> listFolder(String folder) async =>
      await _listFolderOrNull(folder) ?? const [];

  /// The folder listing, or null when it could not be read (so an empty
  /// folder and a failed listing are told apart).
  Future<List<FolderFile>?> _listFolderOrNull(String folder) async {
    if (!isSupported || folder.isEmpty) return const [];
    try {
      final list = await _channel.invokeListMethod<dynamic>('listFolder', {
        'folder': folder,
      });
      return [
        for (final m in (list ?? const []).cast<Map>())
          FolderFile(
            m['name'] as String,
            (m['size'] as num?)?.toInt() ?? 0,
            owned: m['owned'] == true,
          ),
      ];
    } catch (e) {
      LogService.instance.log('[SharedPhotos] listFolder failed: $e');
      return null;
    }
  }

  /// File names of every row of the project (trash included), or null when
  /// the database cannot be read.
  Future<Set<String>?> _dbNames(int projectId) async {
    try {
      final rows = await DB.instance.getAllPhotoFilesIncludingDeleted(
        projectId,
      );
      return {for (final r in rows) '${r['timestamp']}${r['fileExtension']}'};
    } catch (_) {
      return null;
    }
  }

  Future<List<String>> listFoldersOnDisk() async {
    if (!isSupported) return const [];
    try {
      return (await _channel.invokeListMethod<String>('listFolders')) ??
          const [];
    } catch (_) {
      return const [];
    }
  }

  Future<int?> freeBytes() async {
    try {
      return (await _channel.invokeMethod<num>('freeBytes'))?.toInt();
    } catch (_) {
      return null;
    }
  }

  /// Deletes shared files. Without [consent] no system dialog is shown and
  /// files this install does not own are returned as failed. `notAsked` is
  /// true when a dialog was needed but not shown because the app was not in
  /// the foreground (those files are in `failed`).
  Future<({List<String> deleted, List<String> failed, bool notAsked})>
  deleteShared(List<String> paths, {bool consent = true}) async {
    if (paths.isEmpty) {
      return (deleted: <String>[], failed: <String>[], notAsked: false);
    }
    try {
      final r = await _channel.invokeMapMethod<String, dynamic>('delete', {
        'paths': paths,
        'consent': consent,
      });
      final deleted = [...?(r?['deleted'] as List?)?.cast<String>()];
      final failed = [...?(r?['failed'] as List?)?.cast<String>()];
      // Not visible to the app: gone for sure only if AgeLapse owns it (an
      // owned file is always visible). Otherwise it may still be there.
      for (final path in ((r?['unseen'] as List?) ?? const []).cast<String>()) {
        if (_knownOwned(path)) {
          deleted.add(path);
        } else {
          failed.add(path);
        }
      }
      return (
        deleted: deleted,
        failed: failed,
        notAsked: r?['notAsked'] == true,
      );
    } catch (e) {
      LogService.instance.log('[SharedPhotos] delete failed: $e');
      return (deleted: <String>[], failed: paths, notAsked: false);
    }
  }

  /// Whether [path] is a file this install is known to own. Only MediaStore
  /// knows owners; Android 10 without the storage permission sees nothing.
  bool _knownOwned(String path) {
    if (!usesMediaStore) return false;
    final id = projectIdForSharedPath(path);
    if (id == null) return false;
    return _states[id]?.sharedOwned[p.basename(path)] == true;
  }

  /// Removes `Pictures/AgeLapse/<folder>` and then `Pictures/AgeLapse`, each
  /// only if it holds no file at all (files of other apps included: the
  /// directory removal itself fails otherwise). Returns true when the
  /// project folder was removed.
  Future<bool> removeFolderIfEmpty(String folder) async {
    if (!isSupported || folder.isEmpty) return false;
    try {
      return await _channel.invokeMethod<bool>('removeEmptyFolder', {
            'folder': folder,
          }) ??
          false;
    } catch (e) {
      LogService.instance.log('[SharedPhotos] removeEmptyFolder failed: $e');
      return false;
    }
  }

  static String mimeFor(String name) {
    switch (p.extension(name).toLowerCase()) {
      case '.jpg':
      case '.jpeg':
        return 'image/jpeg';
      case '.png':
        return 'image/png';
      case '.webp':
        return 'image/webp';
      case '.heic':
        return 'image/heic';
      case '.heif':
        return 'image/heif';
      case '.avif':
        return 'image/avif';
      case '.dng':
        return 'image/x-adobe-dng';
      case '.tif':
      case '.tiff':
        return 'image/tiff';
      case '.gif':
        return 'image/gif';
      case '.bmp':
        return 'image/bmp';
      default:
        return '';
    }
  }

  /// Copies [src] into Pictures/AgeLapse/[folder] under its own name.
  /// Returns the new path, throws [MigrationCopyFailure] otherwise
  /// (`name_in_use` when a different or same file already has the name).
  Future<String> copyIn(String src, String folder, {int? dateTakenMs}) async {
    final name = p.basename(src);
    int? modified;
    try {
      modified = (await File(src).lastModified()).millisecondsSinceEpoch;
    } catch (_) {}
    final r = await _channel.invokeMapMethod<String, dynamic>('copyIn', {
      'src': src,
      'folder': folder,
      'name': name,
      'mime': mimeFor(name),
      'dateTakenMs': dateTakenMs,
      'modifiedMs': modified,
    });
    final path = r?['path'] as String?;
    if (path != null) return path;
    if (r?['exists'] != null) throw MigrationCopyFailure('name_in_use');
    throw MigrationCopyFailure((r?['error'] as String?) ?? 'copy_failed');
  }

  static Future<String?> sha256Of(String path) async {
    try {
      final f = File(path);
      if (!await f.exists()) return null;
      return (await sha256.bind(f.openRead()).first).toString();
    } catch (_) {
      return null;
    }
  }

  static Future<bool> sameContent(String a, String b) async {
    try {
      final la = await File(a).length();
      final lb = await File(b).length();
      if (la != lb) return false;
    } catch (_) {
      return false;
    }
    final ha = await sha256Of(a);
    return ha != null && ha == await sha256Of(b);
  }

  // ------------------------------------------------------------ folders

  /// Folder names used by other projects (settings), lower-cased.
  Future<Set<String>> _foldersOfOtherProjects(int? exceptProjectId) async {
    final out = <String>{};
    for (final proj in await DB.instance.getAllProjects()) {
      final id = proj['id'] as int;
      if (id == exceptProjectId) continue;
      final f = await _get(SharedPhotoKeys.folder, id);
      if (f.isNotEmpty) out.add(f);
    }
    return out;
  }

  /// The folder [projectName] would get: sanitized, with a suffix if another
  /// project or an existing folder on the phone already has the name.
  Future<String> proposeFolderName(String projectName, {int? projectId}) async {
    final base = PhotoFolderName.sanitize(projectName);
    final taken = <String>{
      ...await _foldersOfOtherProjects(projectId),
      ...await listFoldersOnDisk(),
    };
    return PhotoFolderName.unique(base, PhotoFolderName.takenFrom(taken));
  }

  /// The folder a project uses when shared mode is turned on: its old folder
  /// if it had one, else a new unique one.
  Future<String> folderForEnable(int projectId) async {
    final existing = await _get(SharedPhotoKeys.folder, projectId);
    if (existing.isNotEmpty) {
      final others = PhotoFolderName.takenFrom(
        await _foldersOfOtherProjects(projectId),
      );
      if (!others(existing)) return existing;
    }
    final name = await DB.instance.getProjectNameById(projectId) ?? 'Project';
    return proposeFolderName(name, projectId: projectId);
  }

  // ------------------------------------------------------------ R: restore

  /// R: the folder under Pictures/AgeLapse a new project named
  /// [projectName] can take over (see [matchRestorableFolder]), or null.
  /// Without read access Android 11+ still lists the folders themselves.
  Future<String?> restorableFolder(int projectId, String projectName) async {
    if (!isSupported) return null;
    return matchRestorableFolder(
      projectName,
      await listFoldersOnDisk(),
      await _foldersOfOtherProjects(projectId),
    );
  }

  /// Whether the photos already in the folder are still to be added (set
  /// when a new project takes over a folder; cleared once they were).
  Future<bool> restorePending(int projectId) async =>
      isSupported &&
      (await _get(SharedPhotoKeys.restore, projectId)) == 'pending';

  Future<void> setRestorePending(int projectId, bool pending) =>
      _set(SharedPhotoKeys.restore, pending ? 'pending' : '', projectId);

  /// The image files of the project folder that are not in the project.
  Future<AdoptPlan> planFolderAdopt(int projectId) async {
    final folder = await folderOf(projectId);
    if (folder.isEmpty) return const AdoptPlan([], [], 0);
    final files = await listFolder(folder);
    final rows = await DB.instance.getAllPhotoFilesIncludingDeleted(projectId);
    // Ignored names (duplicates found by an earlier run) are not offered
    // again. They stay in the folder, so their timestamps stay taken.
    return planAdopt(
      [for (final f in files) f.name],
      knownNames: {
        for (final r in rows) '${r['timestamp']}${r['fileExtension']}',
        ...await ignoredNames(projectId),
      },
    );
  }

  /// Android 14 "Select photos": only the photos the user picked are
  /// visible to AgeLapse.
  Future<bool> isPartialAccess() => _isPartialAccess();

  /// Android 14 "Select photos": asks the system again so the user can pick
  /// "Allow all". True when AgeLapse can now see all photos.
  Future<bool> requestFullPhotoAccess() async {
    if (sdkInt < 34) return true;
    try {
      return await _channel.invokeMethod<bool>('requestFullPhotoAccess') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Sets up a new project (no photos yet) in shared or internal mode.
  Future<void> setUpNewProject(
    int projectId, {
    required bool shared,
    String? folder,
    bool restore = false,
  }) async {
    // The move prompt (C) is for projects made before 2.9.0. The cleanup
    // offer (C2) stays open: copies made on import can create duplicates.
    await _set(
      SharedPhotoKeys.moveOffer,
      OfferState.done.serialize(),
      projectId,
    );
    if (shared && isSupported) {
      final name = folder ?? await folderForEnable(projectId);
      await _set(SharedPhotoKeys.folder, name, projectId);
      await _set(
        SharedPhotoKeys.mode,
        PhotoStorageMode.shared.value,
        projectId,
      );
      if (restore) await setRestorePending(projectId, true);
    } else {
      await _set(
        SharedPhotoKeys.mode,
        PhotoStorageMode.internal.value,
        projectId,
      );
    }
    _invalidate(projectId);
  }

  // ------------------------------------------------------------ new photos

  /// Registers a gallery photo picked for a Move import, by the path of the
  /// temporary copy the import reads.
  void registerMoveSource(String importPath, int mediaId) =>
      _moveSources[importPath] = _MoveSource(mediaId: mediaId);

  /// Registers a file found in the project's shared folder for import: the
  /// file itself becomes the photo (renamed to `<timestamp><ext>`), so no
  /// second copy is made.
  void registerInPlaceSource(String importPath, String folderFilePath) =>
      _moveSources[importPath] = _MoveSource(path: folderFilePath);

  void clearMoveSources() => _moveSources.clear();

  void resetImportStats() {
    importMoved = 0;
    importCopiedInsteadOfMoved = 0;
    firstMovedPath = null;
    importMovedAside.clear();
  }

  /// One system dialog for permission to change the given gallery photos
  /// (API 30+). Always true on API 29.
  Future<bool> requestWriteAccess(List<int> mediaIds) async {
    if (!isSupported || mediaIds.isEmpty) return true;
    try {
      return await _channel.invokeMethod<bool>('requestWrite', {
            'ids': mediaIds,
          }) ??
          false;
    } catch (e) {
      LogService.instance.log('[SharedPhotos] requestWrite failed: $e');
      return false;
    }
  }

  /// Like [requestWriteAccess], by file path.
  Future<bool> requestWritePaths(List<String> paths) async {
    if (!usesMediaStore || paths.isEmpty) return true;
    try {
      return await _channel.invokeMethod<bool>('requestWritePaths', {
            'paths': paths,
          }) ??
          false;
    } catch (e) {
      LogService.instance.log('[SharedPhotos] requestWritePaths failed: $e');
      return false;
    }
  }

  /// Puts a just-written photo ([stagedPath], in the internal photos_raw)
  /// where the project keeps its photos. Returns the final path. For a Move
  /// import ([importSourcePath] registered with [registerMoveSource]) the
  /// gallery original is moved into the folder instead, when its bytes are
  /// identical to the staged copy. Never fails the caller: on any problem
  /// the staged file stays where it is and is still found by the resolver.
  ///
  /// The mode check and the placement are one step under [_gate]: a
  /// migration of the project does not start halfway through.
  Future<String> placeNewPhoto(
    int projectId,
    String stagedPath, {
    int? dateTakenMs,
    String? importSourcePath,
  }) async {
    if (!isSupported) return stagedPath;
    return _gate.place(
      projectId,
      (migrating) => _placeNewPhoto(
        projectId,
        stagedPath,
        migrating: migrating,
        dateTakenMs: dateTakenMs,
        importSourcePath: importSourcePath,
      ),
    );
  }

  Future<String> _placeNewPhoto(
    int projectId,
    String stagedPath, {
    required bool migrating,
    int? dateTakenMs,
    String? importSourcePath,
  }) async {
    final name = p.basename(stagedPath);
    final s = await _state(projectId);
    final moveSource = importSourcePath == null
        ? null
        : _moveSources.remove(importSourcePath);
    if (s.mode != PhotoStorageMode.shared || s.folder.isEmpty || migrating) {
      _noteInternal(projectId, name);
      return stagedPath;
    }
    final stagedHash = await sha256Of(stagedPath);
    if (stagedHash == null) return stagedPath;

    if (moveSource != null) {
      final moved = await _moveOriginal(
        projectId,
        s,
        moveSource,
        stagedPath,
        stagedHash,
      );
      if (moved != null) return moved;
      importCopiedInsteadOfMoved++;
    }

    try {
      final dest = await copyIn(stagedPath, s.folder, dateTakenMs: dateTakenMs);
      if (await sha256Of(dest) != stagedHash) {
        await deleteShared([dest], consent: false);
        _noteInternal(projectId, name);
        return stagedPath;
      }
      await File(stagedPath).delete();
      // Written through MediaStore, so this install owns it (API 30+).
      _noteShared(
        projectId,
        name,
        owned: usesMediaStore ? true : null,
        placed: true,
      );
      await _recordSize(projectId, name, await File(dest).length());
      return dest;
    } on MigrationCopyFailure catch (e) {
      if (e.reason == 'name_in_use') {
        final existing = p.join(sharedDirFor(s.folder), name);
        if (await sha256Of(existing) == stagedHash) {
          await File(stagedPath).delete();
          // Found in place: its owner is learned at the next listing.
          _noteShared(projectId, name, owned: null, placed: false);
          return existing;
        }
      }
      LogService.instance.log('[SharedPhotos] placement kept internal: $e');
    } catch (e) {
      LogService.instance.log('[SharedPhotos] placement kept internal: $e');
    }
    _noteInternal(projectId, name);
    return stagedPath;
  }

  Future<String?> _moveOriginal(
    int projectId,
    _ProjectState s,
    _MoveSource src,
    String stagedPath,
    String stagedHash,
  ) async {
    final name = p.basename(stagedPath);
    try {
      final original =
          src.path ??
          await _channel.invokeMethod<String>('pathForId', {'id': src.mediaId});
      if (original == null) return null;
      if (await sha256Of(original) != stagedHash) {
        // The import changed the bytes (rotation, conversion): copy, and
        // leave the original alone.
        return null;
      }
      Map<String, dynamic>? r;
      if (src.path != null) {
        if (p.dirname(original) != sharedDirFor(s.folder)) return null;
        if (p.basename(original) == name) {
          // Already named as the photo: adopt it as it is.
          await File(stagedPath).delete();
          _noteShared(
            projectId,
            name,
            owned: usesMediaStore ? false : null,
            placed: false,
          );
          await _recordSize(projectId, name, await File(original).length());
          return original;
        }
        final renamed = await _channel.invokeMethod<String>('rename', {
          'path': original,
          'name': name,
          'dateTakenMs': timestampFromFileName(name),
        });
        r = {'path': renamed};
      } else {
        r = await _channel.invokeMapMethod<String, dynamic>('moveMedia', {
          'id': src.mediaId,
          'folder': s.folder,
          'name': name,
          'dateTakenMs': timestampFromFileName(name),
        });
      }
      final dest = r?['path'] as String?;
      if (dest == null) {
        LogService.instance.log('[SharedPhotos] move failed: ${r?['error']}');
        return null;
      }
      if (await sha256Of(dest) != stagedHash) {
        // Should not happen (the file changed during the move). It is the
        // user's original, now under the photo's name: it goes aside, under
        // its own name, so the folder never holds a wrong file as the
        // photo, and the staged copy is placed instead.
        LogService.instance.log('[SharedPhotos] moved file differs: $dest');
        await _setAside(projectId, dest, p.basename(original));
        return null;
      }
      await File(stagedPath).delete();
      // Moved or renamed into place by the import: the project's own file.
      _noteShared(
        projectId,
        name,
        owned: usesMediaStore ? false : null,
        placed: true,
      );
      await _recordSize(projectId, name, await File(dest).length());
      if (src.mediaId != null) {
        importMoved++;
        firstMovedPath ??= dest;
      }
      return dest;
    } catch (e) {
      LogService.instance.log('[SharedPhotos] move failed: $e');
      return null;
    }
  }

  /// Renames [path], an original that did not turn out to be the photo,
  /// to [originalName] (or a free name made from it) in the same folder,
  /// adds that name to the ones the folder check leaves alone, and lists it
  /// in [importMovedAside] for the user. Never deletes it.
  Future<void> _setAside(
    int projectId,
    String path,
    String originalName,
  ) async {
    final ext = p.extension(originalName);
    final stem = p.basenameWithoutExtension(originalName);
    final stamp = DateTime.now().millisecondsSinceEpoch;
    String? aside;
    for (final candidate in [
      if (originalName != p.basename(path)) originalName,
      '$stem-original-$stamp$ext',
    ]) {
      try {
        aside = await _channel.invokeMethod<String>('rename', {
          'path': path,
          'name': candidate,
        });
      } catch (e) {
        LogService.instance.log('[SharedPhotos] set aside failed: $e');
      }
      if (aside != null) break;
    }
    if (aside == null) {
      // Still under the photo's name: the copy cannot take that name and
      // stays in the app, and the file is reported as it is.
      importMovedAside.add(path);
      return;
    }
    _noteGone(projectId, p.basename(path));
    await addIgnoredNames(projectId, [p.basename(aside)]);
    importMovedAside.add(aside);
  }

  // ------------------------------------------------------------ delete

  /// Trashed photos waiting for the consent dialog, by shared path. Each
  /// keeps its own project: deletes in two projects can share one dialog.
  final TrashQueue _trashQueue = TrashQueue();

  /// Called when a photo goes to Recently Deleted: its source leaves the
  /// gallery and is kept in app storage while in the trash. Files AgeLapse
  /// does not own are collected and removed by [flushTrashMoves] with one
  /// consent dialog.
  Future<void> onSoftDeleted(int projectId, String rawPath) async {
    if (!isSharedPath(rawPath)) return;
    final name = p.basename(rawPath);
    final internal = p.join(await DirUtils.getRawPhotoDirPath(projectId), name);
    try {
      await Directory(p.dirname(internal)).create(recursive: true);
      if (!await File(internal).exists()) {
        await File(rawPath).copy(internal);
        final m = await File(rawPath).lastModified();
        await File(internal).setLastModified(m);
      }
      if (!await sameContent(rawPath, internal)) {
        await File(internal).delete();
        return;
      }
    } catch (e) {
      LogService.instance.log('[SharedPhotos] trash copy failed: $e');
      return;
    }
    final r = await deleteShared([rawPath], consent: false);
    if (r.deleted.contains(rawPath)) {
      _noteInternal(projectId, name);
    } else {
      _trashQueue.add(rawPath, projectId: projectId, internal: internal);
      // Several deletes in a row share one consent dialog.
      _trashFlushTimer?.cancel();
      _trashFlushTimer = Timer(
        const Duration(milliseconds: 800),
        flushTrashMoves,
      );
    }
  }

  Timer? _trashFlushTimer;

  /// The flush running now, if any: flushes run one after the other, and a
  /// restore waits for the one that may hold its photo.
  Future<void> _trashFlushChain = Future<void>.value();

  /// Removes, with one consent dialog, the gallery files of photos just put
  /// in the trash that AgeLapse does not own.
  ///
  /// What the dialog reported is not trusted: an approval can land after
  /// the result was lost (activity recreated, app in the background), and
  /// then the system deletes the file anyway. So the files on disk decide
  /// (see [decideTrashFlush]), and the internal copy is kept in every case:
  /// it goes only when the photo leaves the trash.
  Future<void> flushTrashMoves() {
    _trashFlushTimer?.cancel();
    final next = _trashFlushChain.then((_) => _flushTrashOnce());
    _trashFlushChain = next.catchError((Object e) {
      LogService.instance.log('[SharedPhotos] trash flush failed: $e');
    });
    return _trashFlushChain;
  }

  Future<void> _flushTrashOnce() async {
    final pending = _trashQueue.drain();
    if (pending.isEmpty) return;
    final r = await deleteShared([
      for (final e in pending) e.path,
    ], consent: true);
    for (final e in pending) {
      final path = e.path;
      final name = p.basename(path);
      final stillThere = await File(path).exists();
      final internalExists = await File(e.internal).exists();
      if (r.notAsked && stillThere) {
        // The app was in the background: no dialog came up. Asked again
        // when the app comes back ([retryTrashMoves]).
        _trashQueue.add(path, projectId: e.projectId, internal: e.internal);
        continue;
      }
      if (!stillThere != r.deleted.contains(path)) {
        LogService.instance.log(
          '[SharedPhotos] trash consent reported '
          '${r.deleted.contains(path) ? 'deleted' : 'failed'} but the file '
          'is ${stillThere ? 'still there' : 'gone'}: $path',
        );
      }
      switch (decideTrashFlush(
        stillThere: stillThere,
        internalExists: internalExists,
      )) {
        case TrashFlushDecision.keepBoth:
          _states[e.projectId]?.internalNames.add(name);
        case TrashFlushDecision.keepShared:
          LogService.instance.log(
            '[SharedPhotos] trash: internal copy missing, the photo stays '
            'in Pictures: $path',
          );
        case TrashFlushDecision.keepInternal:
          _noteInternal(e.projectId, name);
        case TrashFlushDecision.lost:
          _noteGone(e.projectId, name);
          LogService.instance.log(
            '[SharedPhotos] trash: both copies are gone: $path',
          );
      }
    }
  }

  /// Shows the trash consent dialog that could not come up while the app
  /// was in the background (called when the app comes back).
  Future<void> retryTrashMoves() async {
    if (_trashQueue.isEmpty) return;
    await flushTrashMoves();
  }

  /// Called after a photo is restored from the trash: puts it back in
  /// Pictures if the project is shared.
  ///
  /// A photo whose gallery file still waits for its consent dialog is taken
  /// out of the queue first; one whose dialog is open is waited for. Only
  /// then are the files looked at, so a late approval cannot delete the
  /// gallery file after the restore has already settled on it.
  Future<void> onRestored(int projectId, String timestampedName) async {
    _trashQueue.removeFor(projectId, timestampedName);
    await _trashFlushChain;
    if (!await isShared(projectId)) return;
    final internal = p.join(
      await DirUtils.getRawPhotoDirPath(projectId),
      timestampedName,
    );
    if (!await File(internal).exists()) return;
    final folder = await folderOf(projectId);
    if (folder.isNotEmpty) {
      final shared = p.join(sharedDirFor(folder), timestampedName);
      try {
        if (await File(shared).exists() &&
            await sameContent(shared, internal)) {
          // The gallery file never left (declined, or restored before the
          // dialog): it is the photo again, and the trash copy goes.
          await File(internal).delete();
          _states[projectId]?.internalNames.remove(timestampedName);
          _states[projectId]?.sharedNames.add(timestampedName);
          return;
        }
      } catch (e) {
        LogService.instance.log('[SharedPhotos] restore check failed: $e');
      }
    }
    final ts = timestampFromFileName(timestampedName);
    await placeNewPhoto(projectId, internal, dateTakenMs: ts);
  }

  /// Deletes one source file for good, wherever it is. [interactive] allows
  /// a consent dialog for a file AgeLapse does not own. For a shared file the
  /// copy kept in app storage while it was in the trash goes too.
  Future<bool> deleteRawFile(
    int projectId,
    String path, {
    bool interactive = true,
  }) async {
    if (!isSharedPath(path)) {
      try {
        final f = File(path);
        if (await f.exists()) await f.delete();
        _noteGone(projectId, p.basename(path));
        return true;
      } catch (_) {
        return false;
      }
    }
    final name = p.basename(path);
    try {
      final internal = File(
        p.join(await DirUtils.getRawPhotoDirPath(projectId), name),
      );
      if (await internal.exists()) await internal.delete();
      _states[projectId]?.internalNames.remove(name);
    } catch (e) {
      LogService.instance.log('[SharedPhotos] trash copy delete failed: $e');
    }
    final r = await deleteShared([path], consent: interactive);
    if (r.deleted.contains(path)) {
      _noteGone(projectId, name);
      return true;
    }
    if (!interactive) {
      await addIgnoredNames(projectId, [name]);
    }
    return false;
  }

  /// Renames a source file (photo date change). Shared files go through
  /// MediaStore, with a consent dialog for a file AgeLapse does not own.
  Future<void> renameRawFile(int projectId, String from, String to) async {
    if (!isSharedPath(from)) {
      await File(from).rename(to);
      return;
    }
    final newPath = await _channel.invokeMethod<String>('rename', {
      'path': from,
      'name': p.basename(to),
      'dateTakenMs': timestampFromFileName(p.basename(to)),
    });
    if (newPath == null) {
      throw FileSystemException('Could not rename shared photo', from);
    }
    final st = _states[projectId];
    final owned = st?.sharedOwned[p.basename(from)];
    final placed = st?.placed.contains(p.basename(from)) ?? false;
    _noteGone(projectId, p.basename(from));
    _noteShared(projectId, p.basename(to), owned: owned, placed: placed);
    await _updateSizes(projectId, (sizes) {
      final size = sizes.remove(p.basename(from));
      if (size != null) sizes[p.basename(to)] = size;
    });
  }

  /// What a project delete finds: the project's own files in its shared
  /// folder (what "Delete photos" removes) and the number of other files
  /// there, which stay. While a move to another folder is not finished
  /// ([fromFolder] set) the project's files in the old folder count too
  /// ([fromMine], removed with the rest), and [others] counts both
  /// folders. [appOnly] is the number of photos (not in the trash) whose
  /// only copy is in AgeLapse's own storage, for example the ones an
  /// unfinished move has not reached yet: they go with the project, whatever
  /// the choice.
  Future<
    ({
      List<String> mine,
      int others,
      String? fromFolder,
      List<String> fromMine,
      int appOnly,
    })
  >
  sharedProjectFiles(int projectId) async {
    const none = (
      mine: <String>[],
      others: 0,
      fromFolder: null,
      fromMine: <String>[],
      appOnly: 0,
    );
    if (!isSupported) return none;
    // Fresh state: the journal (an unfinished move) and the listings as
    // they are now.
    await reload(projectId);
    final s = await _state(projectId);
    final folder = s.folder;
    if (folder.isEmpty) return none;
    final rows = await DB.instance.getAllPhotoFilesIncludingDeleted(projectId);
    final dbNames = {
      for (final r in rows) '${r['timestamp']}${r['fileExtension']}',
    };
    // Only names the project has rows for or AgeLapse placed itself: a
    // file merely listed or measured in the folder (a size is recorded for
    // edit detection) may be one the user put there.
    final files = await listFolder(folder);
    final mine = projectFilesToDelete(
      inFolder: [for (final f in files) f.name],
      dbNames: dbNames,
      recordedNames: s.placed,
    );
    var others = files.length - mine.length;
    final from = s.fromFolder;
    var fromMine = <String>[];
    if (from != null && from.isNotEmpty && from != folder) {
      final old = await listFolder(from);
      fromMine = projectFilesToDelete(
        inFolder: [for (final f in old) f.name],
        dbNames: dbNames,
        recordedNames: s.placed,
      );
      others += old.length - fromMine.length;
    }
    final inPictures = {...mine, ...fromMine};
    var appOnly = 0;
    for (final r in rows) {
      if (r['deletedAt'] != null) continue;
      final n = '${r['timestamp']}${r['fileExtension']}';
      if (!inPictures.contains(n) && s.internalNames.contains(n)) appOnly++;
    }
    return (
      mine: mine,
      others: others,
      fromFolder: fromMine.isEmpty ? null : from,
      fromMine: fromMine,
      appOnly: appOnly,
    );
  }

  /// Number of the project's own files in its shared folder.
  Future<int> sharedFileCount(int projectId) async =>
      (await sharedProjectFiles(projectId)).mine.length;

  /// Deletes the project's own files from its shared folder (project delete
  /// with "Delete photos" chosen): the names it has photo rows for, trash
  /// included, or placed there itself, and the same in the folder an
  /// unfinished move was moving from. Any other file (one the user put
  /// there) stays, and then so does its folder. One consent dialog for
  /// non-owned files.
  Future<void> deleteSharedFolder(int projectId) async {
    final folder = await folderOf(projectId);
    if (folder.isEmpty) return;
    final files = await sharedProjectFiles(projectId);
    if (files.others > 0) {
      LogService.instance.log(
        '[SharedPhotos] project delete keeps ${files.others} other file(s) '
        'in $folder${files.fromFolder != null ? ' and ${files.fromFolder}' : ''}',
      );
    }
    final from = files.fromFolder;
    await deleteShared([
      for (final n in files.mine) p.join(sharedDirFor(folder), n),
      if (from != null)
        for (final n in files.fromMine) p.join(sharedDirFor(from), n),
    ]);
    await removeFolderIfEmpty(folder);
    if (from != null) await removeFolderIfEmpty(from);
    forget(projectId);
  }

  // ------------------------------------------------------------ sizes

  Future<File> _sizesFile(int projectId) async {
    await _ensureStateFiles(projectId);
    return File(p.join(await _stateFilesDir(projectId), sizesName));
  }

  Future<Map<String, int>> _readSizes(int projectId) async {
    try {
      final f = await _sizesFile(projectId);
      if (!await f.exists()) return {};
      return (jsonDecode(await f.readAsString()) as Map).map(
        (k, v) => MapEntry(k as String, (v as num).toInt()),
      );
    } catch (_) {
      return {};
    }
  }

  /// Read, change and write of the sizes file, one at a time per project, so
  /// two updates never lose each other's entries.
  final Map<int, AsyncMutex> _sizeLocks = {};

  Future<void> _updateSizes(
    int projectId,
    void Function(Map<String, int> sizes) change,
  ) => _sizeLocks.putIfAbsent(projectId, AsyncMutex.new).protect(() async {
    final sizes = await _readSizes(projectId);
    final before = Map.of(sizes);
    change(sizes);
    if (!mapEquals(before, sizes)) {
      await _writeAtomic(await _sizesFile(projectId), jsonEncode(sizes));
    }
  });

  int _tmpCounter = 0;

  /// Writes [f] through a temporary file of its own (a name no other write
  /// uses), then renames it over [f]: a reader sees the old or the new
  /// content, never a mix.
  Future<void> _writeAtomic(File f, String content) async {
    final tmp = File('${f.path}.$pid.${_tmpCounter++}.tmp');
    try {
      await f.parent.create(recursive: true);
      await tmp.writeAsString(content, flush: true);
      await tmp.rename(f.path);
    } catch (e) {
      LogService.instance.log('[SharedPhotos] write ${f.path} failed: $e');
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  Future<File> _ownersFile(int projectId) async {
    final dir = _stateDir;
    if (dir != null && dir.isNotEmpty) {
      return File(p.join(dir, 'project_$projectId', ownersName));
    }
    return File(
      p.join(await DirUtils.getProjectDirPath(projectId), ownersName),
    );
  }

  /// Writes of the owners file, one after the other per project. Each write
  /// saves the latest state queued for it, so a burst of notes (a migration
  /// notes every photo) shares one write and the last state always wins.
  final Map<int, Future<void>> _ownerWrites = {};
  final Map<int, _ProjectState> _ownerPending = {};

  Future<OwnershipState> _readOwners(int projectId) async {
    await (_ownerWrites[projectId] ?? Future<void>.value());
    try {
      final f = await _ownersFile(projectId);
      if (!await f.exists()) return OwnershipState.empty;
      return decodeOwnershipFile(
        await f.readAsString(),
        installId: _installId,
        sdkInt: sdkInt,
      );
    } catch (_) {
      return OwnershipState.empty;
    }
  }

  /// Saves [s]'s ownership map soon, after any write already running.
  void _persistOwners(int projectId, _ProjectState s) {
    final queued = _ownerPending.containsKey(projectId);
    _ownerPending[projectId] = s;
    if (queued) return;
    final prev = _ownerWrites[projectId] ?? Future<void>.value();
    late final Future<void> next;
    next = prev
        .then((_) async {
          final latest = _ownerPending.remove(projectId);
          if (latest == null) return;
          await _writeAtomic(
            await _ownersFile(projectId),
            encodeOwnershipFile(
              installId: _installId,
              sdkInt: sdkInt,
              owners: Map.of(latest.sharedOwned),
              placed: Set.of(latest.placed),
            ),
          );
        })
        .whenComplete(() {
          if (identical(_ownerWrites[projectId], next)) {
            _ownerWrites.remove(projectId);
          }
        });
    _ownerWrites[projectId] = next;
  }

  /// Waits for the owners writes queued so far (tests, project delete).
  @visibleForTesting
  Future<void> debugFlushWrites() async {
    while (_ownerWrites.isNotEmpty) {
      await Future.wait(_ownerWrites.values.toList());
    }
  }

  Future<void> _recordSize(int projectId, String name, int size) =>
      _updateSizes(projectId, (sizes) => sizes[name] = size);

  // ------------------------------------------------------------ migration

  /// Whether moving this project's photos out of its shared folder (to app
  /// storage, or to the folder of a new name) needs read access AgeLapse
  /// does not have. Without full read access a photo another app owns (moved
  /// in from the gallery, any photo after a reinstall) is invisible, and the
  /// move would take it for missing and drop it. Photos confirmed owned by
  /// AgeLapse are always visible. Android 10 sees nothing without the
  /// storage permission.
  Future<bool> needsReadAccessToMove(int projectId) async {
    if (!isSupported) return false;
    final s = await _state(projectId);
    if (s.folder.isEmpty) return false;
    final files = await DB.instance.getAllPhotoFilesIncludingDeleted(projectId);
    final names = [
      for (final f in files)
        if (!s.internalNames.contains('${f['timestamp']}${f['fileExtension']}'))
          '${f['timestamp']}${f['fileExtension']}',
    ];
    if (names.isEmpty) return false;
    return moveNeedsReadAccess(
      sharedNames: names,
      owners: s.sharedOwned,
      access: await readAccess(),
      usesMediaStore: usesMediaStore,
    );
  }

  /// Why a migration cannot start now, or null. [busy] is the caller's view
  /// of other jobs (import, export, sync, compile).
  Future<MigrationOutcome?> _preflight(
    int projectId,
    MigrationDirection direction,
    String folder,
  ) async {
    if (direction != MigrationDirection.toShared &&
        await needsReadAccessToMove(projectId)) {
      return MigrationOutcome.blocked('no_read_access');
    }
    final files = await DB.instance.getAllPhotoFilesIncludingDeleted(projectId);
    var largest = 0;
    var nonOwned = 0;
    final s = await _state(projectId);
    for (final f in files) {
      final name = '${f['timestamp']}${f['fileExtension']}';
      final internal = p.join(
        await DirUtils.getRawPhotoDirPath(projectId),
        name,
      );
      final src = direction == MigrationDirection.toShared
          ? internal
          : p.join(sharedDirFor(folder), name);
      int size = 0;
      try {
        size = await File(src).length();
      } catch (_) {}
      if (size > largest) largest = size;
      if (direction == MigrationDirection.toInternal &&
          s.sharedOwned[name] == false) {
        nonOwned += size;
      }
    }
    if (direction == MigrationDirection.move) return null;
    final need = largest + reserveBytes + nonOwned;
    final free = await freeBytes();
    if (free != null && free < need) {
      return MigrationOutcome.blocked('no_space', bytesNeeded: need);
    }
    return null;
  }

  /// The project's photos, trash included. [skipTrashed] leaves out the
  /// photos in Recently Deleted: a move into Pictures must not put them back
  /// in the gallery (their copy stays in the app until they leave the
  /// trash, see [onSoftDeleted]).
  Future<List<MigrationItem>> _items(
    int projectId, {
    bool skipTrashed = false,
  }) async {
    final files = await DB.instance.getAllPhotoFilesIncludingDeleted(projectId);
    return [
      for (final f in files)
        if (!skipTrashed || f['deletedAt'] == null)
          MigrationItem(
            f['timestamp'].toString(),
            (f['fileExtension'] as String?) ?? '',
          ),
    ];
  }

  /// The photos a migration run of [projectId] in [direction] works on.
  ///
  /// A trash flush that is running (its consent dialog may be open) is
  /// waited for first, and photos whose gallery file still waits for its
  /// consent dialog are left out: the dialog may still delete that file,
  /// so a run must not adopt it and delete the trash copy kept in the app.
  Future<List<MigrationItem>> _migrationItems(
    int projectId,
    MigrationDirection direction,
  ) async {
    await _trashFlushChain;
    final queued = _trashQueue.namesFor(projectId);
    return [
      for (final it in await _items(
        projectId,
        skipTrashed: direction == MigrationDirection.toShared,
      ))
        if (!queued.contains(it.fileName)) it,
    ];
  }

  /// Turns shared mode on ([MigrationDirection.toShared]) or off
  /// ([MigrationDirection.toInternal]) for [projectId], moving its photos,
  /// or resumes an interrupted migration when [resume] is true.
  Future<MigrationOutcome> migrate(
    int projectId,
    MigrationDirection direction, {
    String? newFolder,
    bool retryFailed = false,
    bool retry = false,
    bool Function()? isCancelled,
    void Function(int done, int total)? onProgress,
  }) async {
    if (!isSupported) return MigrationOutcome.blocked('unsupported');
    if (!await _gate.startMigration(projectId)) {
      return MigrationOutcome.blocked('running');
    }
    try {
      if (await hasPendingMigration(projectId)) {
        // An earlier migration is not finished. Its journal may be the only
        // record of where some photos are (a rename that left photos in the
        // old folder), so nothing new starts until it is finished
        // ([resumePending]).
        return MigrationOutcome.blocked('pending');
      }
      final s = await _state(projectId);
      String folder;
      String? fromFolder;
      switch (direction) {
        case MigrationDirection.toShared:
          folder = s.folder.isNotEmpty
              ? s.folder
              : await folderForEnable(projectId);
          break;
        case MigrationDirection.toInternal:
          folder = s.folder;
          if (folder.isEmpty) {
            await _set(
              SharedPhotoKeys.mode,
              PhotoStorageMode.internal.value,
              projectId,
            );
            await reload(projectId);
            return MigrationOutcome(result: MigrationResult());
          }
          break;
        case MigrationDirection.move:
          folder = newFolder!;
          fromFolder = s.folder;
          break;
      }
      final blocked = await _preflight(projectId, direction, folder);
      if (blocked != null) return blocked;

      if (direction != MigrationDirection.toInternal) {
        // The folder is part of the project from now on, so the resolver and
        // a resume both know it even if the app dies right away.
        await _set(SharedPhotoKeys.folder, folder, projectId);
      }
      final journal = await MigrationJournal.create(
        await _journalPath(projectId),
        MigrationHeader(
          direction: direction,
          folder: folder,
          fromFolder: fromFolder,
          startedMs: DateTime.now().millisecondsSinceEpoch,
          retry: retry,
          install: _installId.isEmpty ? null : _installId,
        ),
      );
      await reload(projectId);
      return await _run(
        projectId,
        journal,
        retryFailed: retryFailed,
        isCancelled: isCancelled,
        onProgress: onProgress,
      );
    } finally {
      _gate.endMigration(projectId);
    }
  }

  /// Finishes a migration the app was killed during. Returns null if there
  /// was none.
  Future<MigrationOutcome?> resumePending(
    int projectId, {
    bool Function()? isCancelled,
    void Function(int done, int total)? onProgress,
  }) async {
    if (!isSupported || _gate.isMigrating(projectId)) return null;
    final journal = await MigrationJournal.load(await _journalPath(projectId));
    if (journal == null) {
      // An unreadable journal (no header): nothing was moved under it.
      final f = File(await _journalPath(projectId));
      if (await f.exists()) await f.delete();
      return null;
    }
    if (!await _gate.startMigration(projectId)) return null;
    try {
      await reload(projectId);
      if (journal.header.direction != MigrationDirection.toShared &&
          await needsReadAccessToMove(projectId)) {
        // Invisible sources would be journaled missing and dropped. The
        // journal stays, so the move goes on once access is back.
        return MigrationOutcome.blocked('no_read_access');
      }
      return await _run(
        projectId,
        journal,
        retryFailed: journal.header.direction == MigrationDirection.move,
        isCancelled: isCancelled,
        onProgress: onProgress,
        resumed: true,
      );
    } finally {
      _gate.endMigration(projectId);
    }
  }

  Future<MigrationOutcome> _run(
    int projectId,
    MigrationJournal journal, {
    bool retryFailed = false,
    bool Function()? isCancelled,
    void Function(int done, int total)? onProgress,
    bool isRollback = false,
    bool resumed = false,
  }) async {
    final h = journal.header;
    final ops = _SharedMigrationOps(
      this,
      projectId,
      h,
      await DirUtils.getRawPhotoDirPath(projectId),
    );
    final items = await _migrationItems(projectId, h.direction);
    final engine = PhotoMigrationEngine(journal, ops);
    final result = await engine.run(
      items,
      retryFailed: retryFailed,
      isCancelled: isCancelled,
      onProgress: (i, total, _) => onProgress?.call(i, total),
    );
    onProgress?.call(items.length, items.length);
    if (result.failed.isNotEmpty) {
      final sample = result.failed.entries
          .take(3)
          .map((e) => '${e.key}: ${e.value}')
          .join('; ');
      LogService.instance.log(
        '[SharedPhotos] ${h.direction.name}: ${result.failed.length} '
        'photos not moved ($sample)',
      );
    }

    var kept = result.sourceKept;
    if (ops.deferredDeletes.isNotEmpty) {
      final r = await deleteShared(ops.deferredDeletes, consent: true);
      kept -= r.deleted.length;
    }

    if (result.cancelled && h.retry) {
      // A retry: the project is already in the target mode and the photos
      // moved now are where they belong. Stop without a rollback.
      await journal.delete();
      await reload(projectId);
      return MigrationOutcome(
        result: result,
        stopped: true,
        sourcesKept: kept < 0 ? 0 : kept,
      );
    }

    if (result.cancelled && resumed && h.direction == MigrationDirection.move) {
      // A rename the app could not finish earlier: the project already has
      // its new name, so a cancel stops instead of moving photos back. The
      // journal stays: it is the only record of the photos still in the old
      // folder, and the next project open goes on with the move.
      await reload(projectId);
      return MigrationOutcome(
        result: result,
        stopped: true,
        sourcesKept: kept < 0 ? 0 : kept,
      );
    }

    if (result.cancelled && !isRollback) {
      // Put back what was already moved, so the project ends as it started.
      final moved = [
        for (final it in items)
          if (journal.stateOf(it.timestamp) == MigrationState.done ||
              journal.stateOf(it.timestamp) == MigrationState.copied)
            it,
      ];
      final reverse = switch (h.direction) {
        MigrationDirection.toShared => MigrationDirection.toInternal,
        MigrationDirection.toInternal => MigrationDirection.toShared,
        MigrationDirection.move => MigrationDirection.move,
      };
      // Takes the place of the journal in one step: a kill leaves one of the
      // two, so the photos are always listed in every folder they are in.
      final rj = await MigrationJournal.replace(
        journal,
        MigrationHeader(
          direction: reverse,
          folder: h.direction == MigrationDirection.move
              ? h.fromFolder!
              : h.folder,
          fromFolder: h.direction == MigrationDirection.move ? h.folder : null,
          startedMs: DateTime.now().millisecondsSinceEpoch,
          rollback: true,
          install: _installId.isEmpty ? null : _installId,
        ),
      );
      await reload(projectId);
      final rr = await _runItems(projectId, rj, moved, onProgress);
      if (reverse == MigrationDirection.move && rr.failed.isNotEmpty) {
        // Photos that could not go back are still in the new folder, which
        // only the rollback journal lists now. Keep it, and leave the
        // folder setting alone: the next project open finishes the
        // rollback. (Moves between the app and Pictures need no such care:
        // the resolver finds a photo left behind in the other place.)
        await reload(projectId);
        return MigrationOutcome(result: rr, rolledBack: true);
      }
      await _complete(projectId, rj.header);
      await rj.delete();
      await reload(projectId);
      return MigrationOutcome(result: rr, rolledBack: true);
    }

    // Nothing moved at all (no write access, a broken storage): the project
    // keeps its old mode instead of claiming a move that did not happen.
    final unchanged =
        !result.cancelled &&
        h.direction != MigrationDirection.move &&
        result.failed.isNotEmpty &&
        result.moved == 0 &&
        result.alreadyThere == 0 &&
        !items.any((it) {
          // A resumed run skips photos an earlier run already moved.
          final st = journal.stateOf(it.timestamp);
          return st == MigrationState.done || st == MigrationState.copied;
        });
    if (unchanged) {
      await journal.delete();
      await reload(projectId);
      return MigrationOutcome(result: result, unchanged: true);
    }

    if (!result.cancelled) {
      await _complete(projectId, h);
      // A rename that could not move every photo keeps its journal, so the
      // photos left in the old folder are still found, and the next project
      // open tries them again.
      if (h.direction != MigrationDirection.move || result.failed.isEmpty) {
        await journal.delete();
      }
    }
    await reload(projectId);
    return MigrationOutcome(result: result, sourcesKept: kept < 0 ? 0 : kept);
  }

  Future<MigrationResult> _runItems(
    int projectId,
    MigrationJournal journal,
    List<MigrationItem> items,
    void Function(int done, int total)? onProgress,
  ) async {
    final ops = _SharedMigrationOps(
      this,
      projectId,
      journal.header,
      await DirUtils.getRawPhotoDirPath(projectId),
    );
    final result = await PhotoMigrationEngine(
      journal,
      ops,
    ).run(items, onProgress: (i, total, _) => onProgress?.call(i, total));
    if (ops.deferredDeletes.isNotEmpty) {
      await deleteShared(ops.deferredDeletes, consent: true);
    }
    return result;
  }

  /// Records the end state of a finished migration in the settings.
  Future<void> _complete(int projectId, MigrationHeader h) async {
    switch (h.direction) {
      case MigrationDirection.toShared:
        await _set(SharedPhotoKeys.folder, h.folder, projectId);
        await _set(
          SharedPhotoKeys.mode,
          PhotoStorageMode.shared.value,
          projectId,
        );
        break;
      case MigrationDirection.toInternal:
        await _set(
          SharedPhotoKeys.mode,
          PhotoStorageMode.internal.value,
          projectId,
        );
        // An empty album left in the gallery serves no one. The folder name
        // stays in the settings, so turning shared mode on again reuses it.
        await removeFolderIfEmpty(h.folder);
        break;
      case MigrationDirection.move:
        await _set(SharedPhotoKeys.folder, h.folder, projectId);
        final from = h.fromFolder;
        if (from != null) await removeFolderIfEmpty(from);
        break;
    }
    // Sizes of the project's photos now in the folder, for edit detection.
    // Other files there are not the project's and get no entry.
    if (h.direction != MigrationDirection.toInternal) {
      final listed = await listFolder(h.folder);
      final names = {for (final it in await _items(projectId)) it.fileName};
      await _updateSizes(projectId, (sizes) {
        for (final f in listed) {
          if (names.contains(f.name)) sizes[f.name] = f.size;
        }
      });
    }
  }

  /// After a project rename: moves a shared project's photos to the folder
  /// for the new name. Returns null when there is nothing to move.
  Future<MigrationOutcome?> onProjectRenamed(
    int projectId,
    String newName, {
    void Function(int done, int total)? onProgress,
  }) async {
    if (!isSupported) return null;
    final s = await _state(projectId);
    if (s.folder.isEmpty) return null;
    final target = PhotoFolderName.sanitize(newName);
    if (target.toLowerCase() == s.folder.toLowerCase()) return null;
    if (await hasPendingMigration(projectId)) {
      // An unfinished migration owns the folder setting; it is finished
      // first, and the folder keeps its name until the next rename.
      return MigrationOutcome.blocked('pending');
    }
    final newFolder = await proposeFolderName(newName, projectId: projectId);
    if (s.mode != PhotoStorageMode.shared && s.sharedNames.isEmpty) {
      // Nothing in Pictures: the next enable picks a folder for the new name.
      await _set(SharedPhotoKeys.folder, '', projectId);
      await reload(projectId);
      return null;
    }
    if (usesMediaStore && s.sharedOwned.containsValue(false)) {
      // Photos moved in from the gallery belong to the gallery app: one
      // dialog for all of them, or the folder keeps its old name.
      final dir = sharedDirFor(s.folder);
      final ok = await requestWritePaths([
        for (final e in s.sharedOwned.entries)
          if (!e.value) p.join(dir, e.key),
      ]);
      if (!ok) return MigrationOutcome.blocked('no_access');
    }
    return migrate(
      projectId,
      MigrationDirection.move,
      newFolder: newFolder,
      onProgress: onProgress,
    );
  }

  // ------------------------------------------------------------ outside changes

  int _lastScanMs = 0;

  /// Compares the shared folder with the database. Missing files are kept in
  /// the result for the UI to offer removal; edited ones have their
  /// stabilization reset here; added ones are offered for import.
  Future<FolderScanResult?> scanFolderChanges(
    int projectId, {
    bool throttle = false,
  }) async {
    if (!isSupported) return null;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (throttle && now - _lastScanMs < 60000) return null;
    _lastScanMs = now;
    if (_gate.isMigrating(projectId)) return null;
    await reload(projectId);
    final s = await _state(projectId);
    if (s.folder.isEmpty || s.mode != PhotoStorageMode.shared) return null;
    if (await hasPendingMigration(projectId)) return null;

    final folder = await listFolder(s.folder);
    final sizes = await _readSizes(projectId);
    final photos = await DB.instance.getAllPhotoFilesIncludingDeleted(
      projectId,
    );
    final expected = <ExpectedPhoto>[];
    for (final ph in photos) {
      final name = '${ph['timestamp']}${ph['fileExtension']}';
      expected.add(
        ExpectedPhoto(
          name,
          size: sizes[name],
          expectShared: ph['deletedAt'] == null,
        ),
      );
    }
    // Without full read access a file of another app is invisible, not
    // gone: only files AgeLapse is known to own can be reported missing.
    final access = await readAccess();
    if (access == ReadAccess.none && !usesMediaStore) {
      // Android 10 without the storage permission lists nothing at all.
      return null;
    }
    final result = scanFolder(
      expected: expected,
      folder: folder,
      ignored: await ignoredNames(projectId),
      knownElsewhere: s.internalNames,
      limitedAccess: scanAccessLimited(access),
      confirmedOwned: ownershipConfirmed(s.sharedOwned),
    );
    // Sizes only for the project's own photos: a file the user added stays
    // unknown to the project until it is imported.
    final expectedNames = {for (final e in expected) e.name};
    await _updateSizes(projectId, (sizes) {
      for (final f in folder) {
        if (!expectedNames.contains(f.name)) continue;
        if (!sizes.containsKey(f.name) || result.changed.contains(f.name)) {
          sizes[f.name] = f.size;
        }
      }
    });
    return result;
  }

  /// How much of Pictures AgeLapse can read now. API 29 has no partial mode.
  Future<ReadAccess> readAccess() async {
    if (!isSupported) return ReadAccess.full;
    try {
      return ReadAccess.parse(
        await _channel.invokeMethod<String>('readAccess'),
      );
    } catch (_) {
      return ReadAccess.none;
    }
  }

  Future<bool> _isPartialAccess() async {
    if (sdkInt < 34) return false;
    try {
      return await _channel.invokeMethod<bool>('isPartialAccess') ?? false;
    } catch (_) {
      return false;
    }
  }

  // ------------------------------------------------------------ duplicates

  /// Gallery photos (outside Pictures/AgeLapse) with exactly the bytes of a
  /// photo of [projectId]. Sizes pick candidates; SHA-256 of both files
  /// decides.
  Future<List<DuplicateMatch>> findGalleryDuplicates(int projectId) async {
    if (!isSupported) return const [];
    final rows = await DB.instance.getPhotosByProjectID(projectId);
    final project = <ProjectPhotoFile>[];
    for (final r in rows) {
      final ts = r['timestamp'].toString();
      final path = await DirUtils.getRawPhotoPathFromTimestampAndProjectId(
        ts,
        projectId,
        fileExtension: r['fileExtension'] as String?,
      );
      int size = 0;
      try {
        size = await File(path).length();
      } catch (_) {}
      if (size > 0) project.add(ProjectPhotoFile(ts, path, size));
    }
    List<GalleryFile> gallery;
    try {
      final list =
          await _channel.invokeListMethod<dynamic>('queryGallery') ?? const [];
      gallery = [
        for (final m in list.cast<Map>())
          GalleryFile(
            (m['id'] as num).toInt(),
            m['path'] as String,
            (m['size'] as num?)?.toInt() ?? 0,
            (m['dateAdded'] as num?)?.toInt(),
          ),
      ];
    } catch (e) {
      LogService.instance.log('[SharedPhotos] queryGallery failed: $e');
      return const [];
    }
    // Recent gallery photos are left for the backup app (G3).
    final now = DateTime.now().millisecondsSinceEpoch;
    gallery = [
      for (final g in gallery)
        if (!isRecentForBackup(g.dateAddedMs, now)) g,
    ];
    final candidates = sizeCandidates(project, gallery);
    if (candidates.isEmpty) return const [];
    return confirmDuplicates(candidates, sha256Of);
  }

  /// Deletes the gallery side of [matches] after checking each pair again,
  /// with one consent dialog on API 30+. Only for photos whose project copy
  /// is in Pictures/AgeLapse. Returns (count, bytes) actually freed.
  Future<({int count, int bytes})> removeGalleryDuplicates(
    int projectId,
    List<DuplicateMatch> matches,
  ) async {
    final ids = <int>[];
    final sizeById = <int, int>{};
    for (final m in matches) {
      if (!isSharedPath(m.project.path)) continue;
      if (!await sameContent(m.project.path, m.gallery.path)) continue;
      ids.add(m.gallery.id);
      sizeById[m.gallery.id] = m.gallery.size;
    }
    if (ids.isEmpty) return (count: 0, bytes: 0);
    List<int> gone;
    try {
      gone =
          (await _channel.invokeListMethod<num>('deleteMedia', {'ids': ids}) ??
                  const [])
              .map((e) => e.toInt())
              .toList();
    } catch (e) {
      LogService.instance.log('[SharedPhotos] deleteMedia failed: $e');
      gone = const [];
    }
    var bytes = 0;
    for (final id in gone) {
      bytes += sizeById[id] ?? 0;
    }
    return (count: gone.length, bytes: bytes);
  }

  /// Sets up the storage as `getInfo` would on a phone, for tests that drive
  /// it through a fake channel.
  @visibleForTesting
  void debugConfigure({
    required int sdkInt,
    required String picturesRoot,
    required String installId,
    String? stateDir,
  }) {
    this.sdkInt = sdkInt;
    _picturesRoot = picturesRoot;
    _installId = installId;
    _stateDir = stateDir;
    _ready = true;
  }

  @visibleForTesting
  void debugReset() {
    _states.clear();
    _loading.clear();
    _generation.clear();
    _gate.clear();
    _moveSources.clear();
    _stateFilesReady.clear();
    _dateRescanned.clear();
  }
}

/// Storage backend for [PhotoMigrationEngine] on Android.
class _SharedMigrationOps implements MigrationOps {
  final SharedPhotoStorage s;
  final int projectId;
  final MigrationHeader header;
  final String internalDir;
  final List<String> deferredDeletes = [];
  final Map<String, int> _sizeBeforeMove = {};

  _SharedMigrationOps(this.s, this.projectId, this.header, this.internalDir);

  MigrationDirection get dir => header.direction;

  String _shared(String folder, MigrationItem item) =>
      p.join(s.sharedDirFor(folder), item.fileName);

  @override
  String sourcePath(MigrationItem item) => switch (dir) {
    MigrationDirection.toShared => p.join(internalDir, item.fileName),
    MigrationDirection.toInternal => _shared(header.folder, item),
    MigrationDirection.move => _shared(header.fromFolder!, item),
  };

  @override
  String destPath(MigrationItem item) => switch (dir) {
    MigrationDirection.toShared => _shared(header.folder, item),
    MigrationDirection.toInternal => p.join(internalDir, item.fileName),
    MigrationDirection.move => _shared(header.folder, item),
  };

  @override
  Future<bool> exists(String path) => File(path).exists();

  @override
  Future<String> transfer(MigrationItem item, String src) async {
    switch (dir) {
      case MigrationDirection.toShared:
        return s.copyIn(
          src,
          header.folder,
          dateTakenMs: int.tryParse(item.timestamp),
        );
      case MigrationDirection.toInternal:
        final dest = destPath(item);
        await Directory(internalDir).create(recursive: true);
        final tmp = '$dest.agelapse-tmp';
        try {
          await File(src).copy(tmp);
          final m = await File(src).lastModified();
          await File(tmp).setLastModified(m);
          await File(tmp).rename(dest);
        } catch (e) {
          try {
            await File(tmp).delete();
          } catch (_) {}
          throw MigrationCopyFailure('copy_failed');
        }
        return dest;
      case MigrationDirection.move:
        _sizeBeforeMove[item.fileName] = await File(src).length();
        final r = await SharedPhotoStorage._channel
            .invokeMapMethod<String, dynamic>('moveToFolder', {
              'paths': [src],
              'folder': header.folder,
              'consent': false,
            });
        final moved = (r?['moved'] as Map?)?[src] as String?;
        if (moved == null) throw MigrationCopyFailure('move_failed');
        return moved;
    }
  }

  @override
  Future<bool> verify(MigrationItem item, String src, String dest) async {
    if (dir == MigrationDirection.move && !await File(src).exists()) {
      final want = _sizeBeforeMove[item.fileName];
      if (!await File(dest).exists()) return false;
      return want == null || await File(dest).length() == want;
    }
    return SharedPhotoStorage.sameContent(src, dest);
  }

  @override
  Future<void> discard(String dest) async {
    switch (dir) {
      case MigrationDirection.toShared:
        await s.deleteShared([dest], consent: false);
        break;
      case MigrationDirection.toInternal:
        try {
          await File(dest).delete();
        } catch (_) {}
        break;
      case MigrationDirection.move:
        // A moved file is the only copy: never remove it.
        break;
    }
  }

  @override
  Future<bool> removeSource(String src) async {
    switch (dir) {
      case MigrationDirection.toShared:
        try {
          await File(src).delete();
          return true;
        } catch (_) {
          return false;
        }
      case MigrationDirection.toInternal:
      case MigrationDirection.move:
        final r = await s.deleteShared([src], consent: false);
        if (r.deleted.contains(src)) return true;
        deferredDeletes.add(src);
        return false;
    }
  }

  @override
  void onMoved(MigrationItem item, MoveOrigin origin) {
    final name = item.fileName;
    if (dir == MigrationDirection.toInternal) {
      s._noteInternal(projectId, name);
      return;
    }
    final known = s._states[projectId]?.sharedOwned[name];
    switch (origin) {
      case MoveOrigin.transferred:
        // A copy AgeLapse wrote is its own; a move keeps the file's owner.
        s._noteShared(
          projectId,
          name,
          owned: dir == MigrationDirection.move
              ? known
              : (s.usesMediaStore ? true : null),
          placed: dir == MigrationDirection.move ? null : true,
        );
      case MoveOrigin.adopted:
        // A file that was there already: who owns it is not known (it may
        // be from before a reinstall), and AgeLapse did not put it there.
        s._noteShared(projectId, name, owned: null, placed: false);
      case MoveOrigin.resumed:
        // Noted when it was copied in the interrupted run.
        s._noteShared(projectId, name, owned: known);
    }
  }
}
