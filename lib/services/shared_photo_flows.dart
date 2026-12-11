import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../utils/dir_utils.dart';
import '../utils/gallery_photo_operations.dart';
import '../utils/gallery_utils.dart';
import '../utils/photo_fingerprint.dart';
import '../utils/project_utils.dart';
import '../widgets/info_dialog.dart';
import '../widgets/shared_photo_dialogs.dart';
import 'database_helper.dart';
import 'log_service.dart';
import 'photo_migration.dart';
import 'project_folder_sync_service.dart';
import 'shared_photo_logic.dart';
import 'shared_photo_storage.dart';
import 'stabilization_service.dart';
import 'user_data_jobs.dart';

/// What [SharedPhotoFlows.beforeGalleryImport] decided for a gallery import.
class GalleryImportPrep {
  /// Media ids whose original is moved into the project folder.
  final Set<int> moveIds;

  /// The user (or the remembered choice) asked to move.
  final bool moveRequested;

  /// Recent photos copied instead of moved (G3).
  final int recentCopies;

  /// Photos copied because they already were in Pictures/AgeLapse.
  final int albumCopies;

  /// Consent refused or failed: everything is copied.
  final bool consentDenied;

  const GalleryImportPrep({
    this.moveIds = const {},
    this.moveRequested = false,
    this.recentCopies = 0,
    this.albumCopies = 0,
    this.consentDenied = false,
  });

  static const copy = GalleryImportPrep();
}

/// What adding files of a project folder did ([SharedPhotoFlows]).
class AdoptResult {
  final int added;

  /// Files whose photo is already in the project.
  final List<String> duplicates;

  /// Files that could not be read or imported.
  final List<String> failed;
  final bool cancelled;

  const AdoptResult({
    this.added = 0,
    this.duplicates = const [],
    this.failed = const [],
    this.cancelled = false,
  });
}

/// The UI side of Android shared photo storage (issue #29): prompts,
/// migrations with a progress dialog, import decisions and outside-change
/// handling. All methods are no-ops where shared storage is not supported
/// (iOS, desktop, Android 9 and older).
class SharedPhotoFlows {
  SharedPhotoFlows._();

  static SharedPhotoStorage get _s => SharedPhotoStorage.instance;

  /// Bumped whenever photo paths of a project changed (migration, rename,
  /// outside changes); screens listen to reload their photo lists.
  static final ValueNotifier<int> pathsChanged = ValueNotifier<int>(0);

  static void _bump() => pathsChanged.value++;

  // ------------------------------------------------------------ A

  /// Why a migration cannot start now, or null.
  static String? _busyReason() {
    if (UserDataJobs.instance.isBusy) {
      return 'Wait until the current import, export or project change '
          'finishes, then try again.';
    }
    if (ProjectFolderSyncService.instance.isSyncing) {
      return 'Wait until the linked folder sync finishes, then try again.';
    }
    return null;
  }

  /// On Android 10 files are written with file APIs, which need the storage
  /// permission.
  static Future<bool> ensureWriteAccess(BuildContext context) async {
    if (_s.usesMediaStore || !_s.isSupported) return true;
    final status = await Permission.storage.request();
    if (status.isGranted) return true;
    if (context.mounted) {
      showStyledInfoDialog(
        context,
        'AgeLapse needs the storage permission to keep photos in Pictures. '
        'Allow it in Android settings, then try again.',
        title: 'Permission needed',
      );
    }
    return false;
  }

  /// Turns shared storage on or off for [projectId] with a progress dialog.
  /// Stabilization is paused for the move; [restartStabilization] runs
  /// after. Returns true when the project ended in the requested mode.
  static Future<bool> setShared(
    BuildContext context,
    int projectId,
    bool shared, {
    Future<void> Function()? restartStabilization,
    bool offerCleanupAfter = true,
    bool retry = false,
  }) async {
    if (!_s.isSupported) return false;
    final busy = _busyReason();
    if (busy != null) {
      showStyledInfoDialog(context, busy, title: 'Not now');
      return false;
    }
    if (!await ensureWriteAccess(context)) return false;
    if (!shared && !await ensureReadAccessToMove(projectId)) {
      if (context.mounted) await _showNoReadAccess(context, projectId);
      return false;
    }
    if (!context.mounted) return false;
    final outcome = await _runMigration(
      context,
      projectId,
      title: shared
          ? 'Moving photos to Pictures'
          : 'Moving photos back into AgeLapse',
      cancellingLabel: retry ? 'Stopping...' : null,
      run: (onProgress, isCancelled) => _s.migrate(
        projectId,
        shared ? MigrationDirection.toShared : MigrationDirection.toInternal,
        retry: retry,
        isCancelled: isCancelled,
        onProgress: onProgress,
      ),
    );
    await _s.setOfferState(
      projectId,
      SharedPhotoKeys.moveOffer,
      OfferState.done,
    );
    if (restartStabilization != null) unawaited(restartStabilization());
    if (!context.mounted || outcome == null) return false;
    final ok = await _reportOutcome(context, projectId, outcome, shared);
    if (ok && shared && offerCleanupAfter && context.mounted) {
      await offerCleanup(context, projectId, automatic: true);
    }
    return ok;
  }

  static Future<MigrationOutcome?> _runMigration(
    BuildContext context,
    int projectId, {
    required String title,
    required Future<MigrationOutcome?> Function(
      void Function(int, int) onProgress,
      bool Function() isCancelled,
    )
    run,
    String? cancellingLabel,
  }) async {
    await StabilizationService.instance.cancelAndWait();
    if (!context.mounted) return null;
    try {
      await WakelockPlus.enable();
    } catch (_) {}
    try {
      return await UserDataJobs.instance.track(
        () => runWithProgressDialog<MigrationOutcome?>(
          context,
          title: title,
          job: run,
          cancellingLabel: cancellingLabel ?? 'Putting photos back...',
        ),
      );
    } catch (e) {
      LogService.instance.log('[SharedPhotos] migration failed: $e');
      return null;
    } finally {
      try {
        await WakelockPlus.disable();
      } catch (_) {}
      _bump();
    }
  }

  /// Finishes a migration that is not done yet (its journal is still
  /// there): asks for the read access it needs, then runs it. True when
  /// nothing is pending any more.
  static Future<bool> finishPendingMove(
    BuildContext context,
    int projectId,
  ) async {
    if (!_s.isSupported) return true;
    final busy = _busyReason();
    if (busy != null) {
      showStyledInfoDialog(context, busy, title: 'Not now');
      return false;
    }
    if (!await _s.hasPendingMigration(projectId)) return true;
    await ensureReadAccessToMove(projectId);
    if (!context.mounted) return false;
    final o = await _runMigration(
      context,
      projectId,
      title: 'Finishing moving photos',
      run: (onProgress, isCancelled) => _s.resumePending(
        projectId,
        isCancelled: isCancelled,
        onProgress: onProgress,
      ),
    );
    final nowShared = await _s.isShared(projectId);
    if (o != null && context.mounted) {
      await _reportOutcome(context, projectId, o, nowShared);
    }
    return !await _s.hasPendingMigration(projectId);
  }

  /// Settings "Photos not moved: Retry": runs the move to the project's
  /// current mode again. The engine skips photos already in place, so only
  /// the photos left behind move. Returns true when none is left.
  static Future<bool> retryMove(BuildContext context, int projectId) async {
    if (!_s.isSupported) return false;
    final pending = await _s.hasPendingMigration(projectId);
    if (!context.mounted) return false;
    if (pending) {
      // The unfinished move is what a retry means here.
      return finishPendingMove(context, projectId);
    }
    final shared = await _s.isShared(projectId);
    if (!context.mounted) return false;
    return setShared(
      context,
      projectId,
      shared,
      offerCleanupAfter: false,
      retry: true,
    );
  }

  /// Before moving a project's photos out of its shared folder: asks for the
  /// read access the move needs (photos of other apps are invisible
  /// without it), and on Android 14 "Select photos" for full access. True
  /// when the move can see every photo.
  static Future<bool> ensureReadAccessToMove(int projectId) async {
    if (!await _s.needsReadAccessToMove(projectId)) return true;
    await _requestReadAccess();
    if (await _s.readAccess() == ReadAccess.partial) {
      await _s.requestFullPhotoAccess();
    }
    return !await _s.needsReadAccessToMove(projectId);
  }

  static Future<void> _showNoReadAccess(
    BuildContext context,
    int projectId,
  ) async {
    // A rename that is not finished: the photos it could not see yet are
    // in the folder it moves from.
    final folder =
        await _s.pendingFromFolder(projectId) ?? await _s.folderOf(projectId);
    final where = SharedPhotoStorage.displayPath(folder);
    if (!context.mounted) return;
    await showStyledInfoDialog(
      context,
      _noReadAccessText(where),
      title: 'Photos not moved',
    );
  }

  static String _noReadAccessText(String where) =>
      'Some photos in $where belong to your gallery app, and AgeLapse can '
      'only see them with access to all your photos. Nothing was moved and '
      'no photo was removed. Allow AgeLapse to access all photos in Android '
      'settings, then try again.';

  /// Shows what happened. Returns true for a complete migration.
  static Future<bool> _reportOutcome(
    BuildContext context,
    int projectId,
    MigrationOutcome o,
    bool toShared,
  ) async {
    if (!o.started && o.blockedReason == 'no_read_access') {
      await _showNoReadAccess(context, projectId);
      return false;
    }
    if (!o.started) {
      final msg = switch (o.blockedReason) {
        'no_space' =>
          'Not enough free space. AgeLapse needs about '
              '${formatBytes(o.bytesNeeded ?? 0)} free to move the photos '
              'safely. Free some space and try again.',
        'running' => 'Photos of this project are already being moved.',
        'pending' =>
          'AgeLapse has not finished moving the photos of this project '
              'yet. Finish that move first (Settings, Moving photos is not '
              'finished), then try again.',
        'no_access' =>
          'Android did not allow AgeLapse to change the photos, so nothing '
              'was moved.',
        _ => 'Photos cannot be moved on this device.',
      };
      showStyledInfoDialog(context, msg, title: 'Photos not moved');
      return false;
    }
    // A move left unfinished (a stopped rename, a rollback that could not
    // put every photo back) goes on the next time the project is opened.
    final later = await _s.hasPendingMigration(projectId)
        ? ' AgeLapse goes on with it the next time you open the project.'
        : '';
    if (!context.mounted) return false;
    if (o.stopped) {
      showStyledInfoDialog(
        context,
        'Stopped. Photos moved so far stay moved; the others stay where they '
        'were and still work.$later',
        title: 'Move stopped',
      );
      return false;
    }
    if (o.rolledBack) {
      final n = o.result.failed.length;
      showStyledInfoDialog(
        context,
        n == 0
            ? 'Cancelled. All photos are back where they were.'
            : n == 1
            ? 'Cancelled. 1 photo could not be put back and stays where it '
                  'is. It still works.$later'
            : 'Cancelled. $n photos could not be put back and stay where '
                  'they are. They still work.$later',
        title: 'Move cancelled',
      );
      return false;
    }
    final r = o.result;
    if (o.unchanged) {
      showStyledInfoDialog(
        context,
        r.failed.length == 1
            ? 'The photo could not be moved, so nothing changed. It still '
                  'works. Try again later.'
            : 'None of the ${r.failed.length} photos could be moved, so '
                  'nothing changed. They still work. Try again later.',
        title: 'Photos not moved',
      );
      return false;
    }
    final parts = <String>[];
    if (r.failed.isNotEmpty) {
      parts.add(
        r.failed.length == 1
            ? '1 photo could not be moved and stays where it was. It still '
                  'works. To try again, tap Retry next to "1 photo not moved" '
                  'in Settings.'
            : '${r.failed.length} photos could not be moved and stay where '
                  'they were. They still work. To try again, tap Retry next '
                  'to "${r.failed.length} photos not moved" in Settings.',
      );
    }
    if (r.missing > 0) {
      parts.add(
        r.missing == 1
            ? '1 photo was already missing.'
            : '${r.missing} photos were already missing.',
      );
    }
    if (o.sourcesKept > 0) {
      parts.add(
        o.sourcesKept == 1
            ? '1 extra copy stays in Pictures/AgeLapse because Android did '
                  'not allow AgeLapse to delete it. You can delete it in your '
                  'gallery.'
            : '${o.sourcesKept} extra copies stay in Pictures/AgeLapse '
                  'because Android did not allow AgeLapse to delete them. You '
                  'can delete them in your gallery.',
      );
    }
    if (parts.isNotEmpty) {
      showStyledInfoDialog(context, parts.join('\n\n'), title: 'Photos moved');
    } else if (toShared) {
      final folder = await _s.folderOf(projectId);
      if (context.mounted) {
        _snack(
          context,
          'Photos moved to ${SharedPhotoStorage.displayPath(folder)}.',
        );
      }
    } else {
      _snack(context, 'Photos moved back into AgeLapse.');
    }
    return r.failed.isEmpty;
  }

  static void _snack(
    BuildContext context,
    String text, {
    SnackBarAction? action,
    Duration duration = const Duration(seconds: 4),
  }) {
    // A snackbar would sit behind a sheet or dialog (the settings sheet
    // covers the screen), so show a dialog there instead.
    if (action == null && ModalRoute.of(context) is PopupRoute) {
      unawaited(showStyledInfoDialog(context, text));
      return;
    }
    final m = ScaffoldMessenger.maybeOf(context);
    m?.showSnackBar(
      // With an action, a SnackBar stays until dismissed unless told not to.
      SnackBar(
        content: Text(text),
        action: action,
        duration: duration,
        persist: false,
      ),
    );
  }

  // ------------------------------------------------------------ project open

  /// Runs when a project is opened, after its photos load and before
  /// stabilization starts: resumes an interrupted migration, then a pending
  /// restore (R), else the move prompt (C) and the outside-change check. Returns true when photo
  /// paths changed (the caller reloads its list).
  static Future<bool> onProjectOpened(
    BuildContext context,
    int projectId,
  ) async {
    if (!_s.isSupported) return false;
    // In the background, never waited for: photos whose date rescan was
    // lost (the app closed right after a move).
    unawaited(_s.rescanDateTaken(projectId));
    var changed = false;
    try {
      if (await _s.hasPendingMigration(projectId)) {
        await ensureReadAccessToMove(projectId);
        if (!context.mounted) return changed;
        final o = await _runMigration(
          context,
          projectId,
          title: 'Finishing moving photos',
          run: (onProgress, isCancelled) => _s.resumePending(
            projectId,
            isCancelled: isCancelled,
            onProgress: onProgress,
          ),
        );
        changed = true;
        final nowShared = await _s.isShared(projectId);
        if (o != null && context.mounted) {
          await _reportOutcome(context, projectId, o, nowShared);
        }
      }
      if (!context.mounted) return changed;
      if (await _s.restorePending(projectId)) {
        // The restore handles the files in the folder; what it left (a
        // refused rename) is offered by the folder check on the next open.
        if (!context.mounted) return changed;
        if (await restoreFromFolder(context, projectId)) changed = true;
        return changed;
      }
      if (!context.mounted) return changed;
      if (await _maybeAskToMove(context, projectId)) changed = true;
      if (!context.mounted) return changed;
      if (await checkOutsideChanges(context, projectId)) changed = true;
    } catch (e) {
      LogService.instance.log('[SharedPhotos] project open flow failed: $e');
    }
    return changed;
  }

  /// C: ask (twice at most) to move an existing project's photos.
  static Future<bool> _maybeAskToMove(
    BuildContext context,
    int projectId,
  ) async {
    if (await _s.modeOf(projectId) == PhotoStorageMode.shared) return false;
    final state = await _s.offerState(projectId, SharedPhotoKeys.moveOffer);
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!state.shouldShow(now)) return false;
    final photos = await DB.instance.getPhotosByProjectID(projectId);
    if (photos.isEmpty) return false;
    if (UserDataJobs.instance.isBusy) return false;
    final folder = await _s.folderForEnable(projectId);
    if (!context.mounted) return false;
    final move = await showMovePrompt(
      context,
      folder: folder,
      second: state.kind == 'later',
    );
    if (!move) {
      await _s.setOfferState(
        projectId,
        SharedPhotoKeys.moveOffer,
        state.afterNotNow(now),
      );
      return false;
    }
    if (!context.mounted) return false;
    await setShared(context, projectId, true);
    return true;
  }

  // ------------------------------------------------------------ outside changes

  /// Compares the shared folder with the project and handles what changed
  /// outside AgeLapse. [throttle] limits it to once a minute (app resume).
  static Future<bool> checkOutsideChanges(
    BuildContext context,
    int projectId, {
    bool throttle = false,
  }) async {
    if (!_s.isSupported || UserDataJobs.instance.isBusy) return false;
    final scan = await _s.scanFolderChanges(projectId, throttle: throttle);
    if (scan == null || scan.isEmpty || !context.mounted) return false;
    final folder = await _s.folderOf(projectId);
    var changed = false;

    if (scan.changed.isNotEmpty) {
      // Edited in another app: rebuild the stabilized photo.
      for (final name in scan.changed) {
        try {
          await GalleryPhotoOperations.retryStabilization(
            imagePath: p.join(_s.sharedDirFor(folder), name),
            projectId: projectId,
          );
        } catch (e) {
          LogService.instance.log('[SharedPhotos] reset $name failed: $e');
        }
      }
      changed = true;
    }

    if (scan.missing.isNotEmpty && context.mounted) {
      final remove = await showMissingPhotosDialog(
        context,
        count: scan.missing.length,
        folder: folder,
      );
      if (remove) {
        await UserDataJobs.instance.track(() async {
          await StabilizationService.instance.cancelAndWait();
          for (final name in scan.missing) {
            final ext = p.extension(name);
            final ts = p.basenameWithoutExtension(name);
            final path =
                await DirUtils.getRawPhotoPathFromTimestampAndProjectId(
                  ts,
                  projectId,
                  fileExtension: ext,
                );
            // permanentlyDeleteImage only removes a photo that is in the
            // trash, so it goes there first.
            final parsed = int.tryParse(ts);
            if (parsed == null) continue;
            await DB.instance.softDeletePhoto(parsed, projectId);
            await ProjectUtils.permanentlyDeleteImage(
              File(path),
              projectId,
              interactive: false,
            );
          }
        });
      } else {
        // Keep: they stay listed, and are not reported again.
        await _s.addIgnoredNames(projectId, scan.missing);
      }
      changed = true;
    }

    if (scan.added.isNotEmpty && context.mounted) {
      final add = await showAddedPhotosDialog(
        context,
        count: scan.added.length,
        folder: folder,
      );
      if (add && context.mounted) {
        final n = await _importInPlace(context, projectId, folder, scan.added);
        if (n > 0) changed = true;
      } else {
        await _s.addIgnoredNames(projectId, scan.added);
      }
    }
    if (changed) _bump();
    return changed;
  }

  /// Adds files found in the project folder to the project, in place.
  /// Returns how many were added.
  static Future<int> _importInPlace(
    BuildContext context,
    int projectId,
    String folder,
    List<String> names,
  ) async {
    final rows = await DB.instance.getAllPhotoFilesIncludingDeleted(projectId);
    final plan = planAdopt(
      names,
      knownNames: {
        for (final r in rows) '${r['timestamp']}${r['fileExtension']}',
      },
    );
    if (!context.mounted) return 0;
    return _adoptPlan(context, projectId, folder, plan, title: 'Adding photos');
  }

  // ------------------------------------------------------------ R: restore

  /// R: adds the photos already in the project's folder (from before a
  /// reinstall or a clear of the app data) to the project, in place. Runs
  /// on project open while a restore is pending (a new project took over an
  /// existing folder), and from Settings ([fromSettings]: it then confirms
  /// first and always answers). Resumable: what was added is in the project
  /// and is not planned again. Returns true when photos were added.
  static Future<bool> restoreFromFolder(
    BuildContext context,
    int projectId, {
    bool fromSettings = false,
  }) async {
    if (!_s.isSupported || !await _s.isShared(projectId)) return false;
    final busy = _busyReason();
    if (busy != null) {
      // A pending restore waits for the next open.
      if (fromSettings && context.mounted) {
        showStyledInfoDialog(context, busy, title: 'Not now');
      }
      return false;
    }
    final folder = await _s.folderOf(projectId);
    final where = SharedPhotoStorage.displayPath(folder);
    if (!context.mounted) return false;
    // Reading photos AgeLapse did not save (all of them after a reinstall)
    // needs the photos permission; Android 10 reads with the storage one.
    final readable = _s.usesMediaStore
        ? await _requestReadAccess()
        : await ensureWriteAccess(context);
    if (!readable) {
      await _s.setRestorePending(projectId, false);
      if (_s.usesMediaStore && context.mounted) {
        showStyledInfoDialog(
          context,
          'AgeLapse needs access to your photos to add the photos in $where. '
          'You can do this later in Settings, Projects, "Add photos from '
          'the folder".',
          title: 'Permission needed',
        );
      }
      return false;
    }
    if (await _s.isPartialAccess() && context.mounted) {
      if (await showPartialAccessDialog(context, folder: folder)) {
        await _s.requestFullPhotoAccess();
      }
    }
    final plan = await _s.planFolderAdopt(projectId);
    if (plan.isEmpty) {
      await _s.setRestorePending(projectId, false);
      final partial = await _s.isPartialAccess();
      if (fromSettings && context.mounted) {
        showStyledInfoDialog(
          context,
          partial
              ? 'AgeLapse found no photos to add in $where among the photos '
                    'you allowed it to see.'
              : 'Every photo in $where is already in this project.',
          title: 'No photos to add',
        );
      }
      return false;
    }
    if (fromSettings) {
      if (!context.mounted) return false;
      final go = await showRestorePhotosDialog(
        context,
        count: plan.asIs.length + plan.rename.length,
        folder: folder,
      );
      if (!go) return false;
    }
    if (!context.mounted) return false;
    final added = await _adoptPlan(
      context,
      projectId,
      folder,
      plan,
      title: 'Adding photos from $where',
    );
    await _s.setRestorePending(projectId, false);
    return added > 0;
  }

  /// Adds the files of [plan] with a progress dialog, after one consent
  /// dialog for the files that need a rename (Android 11+, files AgeLapse
  /// does not own). When it is refused only the files that keep their name
  /// are added; the others are offered again later. Returns how many were
  /// added.
  static Future<int> _adoptPlan(
    BuildContext context,
    int projectId,
    String folder,
    AdoptPlan plan, {
    required String title,
  }) async {
    var names = plan.asIs;
    var refused = 0;
    if (plan.rename.isNotEmpty) {
      final dir = _s.sharedDirFor(folder);
      if (await _s.requestWritePaths([
        for (final n in plan.rename) p.join(dir, n),
      ])) {
        names = plan.all;
      } else {
        refused = plan.rename.length;
      }
    }
    if (!context.mounted) return 0;
    var r = const AdoptResult();
    if (names.isNotEmpty) {
      await StabilizationService.instance.cancelAndWait();
      if (!context.mounted) return 0;
      try {
        await WakelockPlus.enable();
      } catch (_) {}
      try {
        r = await UserDataJobs.instance.track(
          () => runWithProgressDialog<AdoptResult>(
            context,
            title: title,
            note: kAdoptProgressNote,
            cancellingLabel: 'Stopping...',
            job: (onProgress, isCancelled) => _adoptFiles(
              projectId,
              folder,
              names,
              onProgress: onProgress,
              isCancelled: isCancelled,
            ),
          ),
        );
      } catch (e) {
        LogService.instance.log('[SharedPhotos] adopt failed: $e');
      } finally {
        try {
          await WakelockPlus.disable();
        } catch (_) {}
      }
      // Files whose photo is already in the project are not offered again.
      // Failures are: the next folder check offers them once more.
      if (r.duplicates.isNotEmpty) {
        await _s.addIgnoredNames(projectId, r.duplicates);
      }
      await _s.reload(projectId);
      _bump();
    }
    if (context.mounted) {
      _reportAdopt(context, folder, r, refused);
    }
    return r.added;
  }

  static void _reportAdopt(
    BuildContext context,
    String folder,
    AdoptResult r,
    int refused,
  ) {
    final where = SharedPhotoStorage.displayPath(folder);
    String n(int c) => c == 1 ? '1 photo' : '$c photos';
    final lines = <String>[
      r.added == 0
          ? 'No photos were added.'
          : 'Added ${n(r.added)} from $where.',
      if (r.duplicates.isNotEmpty)
        '${n(r.duplicates.length)} ${r.duplicates.length == 1 ? 'was' : 'were'} '
            'already in this project.',
      if (refused > 0)
        '${n(refused)} ${refused == 1 ? 'was' : 'were'} not added because '
            'Android did not allow AgeLapse to rename '
            '${refused == 1 ? 'it' : 'them'}.',
      if (r.failed.isNotEmpty) '${n(r.failed.length)} could not be added.',
      if (r.cancelled) 'Stopped before the end.',
    ];
    if (lines.length == 1) {
      _snack(context, lines.first);
      return;
    }
    final again = refused > 0 || r.failed.isNotEmpty || r.cancelled;
    showStyledInfoDialog(
      context,
      [
        ...lines,
        if (again)
          'To add the rest, tap Check next to "Add photos from the folder" '
              'in Settings, Projects.',
      ].join(' '),
      title: r.added == 0 ? 'Photos not added' : 'Photos added',
    );
  }

  /// Adds the files [names] of the project folder to the project, in place:
  /// each file becomes the photo (renamed to `<timestamp><ext>` where
  /// needed), so nothing is copied. The timestamp comes from the file name,
  /// else from EXIF, else from a date in the name, else from the file date.
  static Future<AdoptResult> _adoptFiles(
    int projectId,
    String folder,
    List<String> names, {
    required void Function(int done, int total) onProgress,
    required bool Function() isCancelled,
  }) async {
    final dir = _s.sharedDirFor(folder);
    final tmpRoot = Directory(
      p.join(await DirUtils.getTemporaryDirPath(), 'shared_adopt'),
    );
    await tmpRoot.create(recursive: true);
    final fingerprints = await DB.instance.activeFingerprints(projectId);
    var added = 0;
    final duplicates = <String>[];
    final failed = <String>[];
    var cancelled = false;
    GalleryUtils.startImportBatch(names.length);
    final notifier = ValueNotifier<String>('');
    try {
      for (var i = 0; i < names.length; i++) {
        if (isCancelled()) {
          cancelled = true;
          break;
        }
        onProgress(i, names.length);
        final name = names[i];
        final src = p.join(dir, name);
        final tmp = p.join(tmpRoot.path, name);
        try {
          final fp = await PhotoFingerprint.compute(src);
          if (fingerprints.contains(fp)) {
            duplicates.add(name);
            continue;
          }
          await File(src).copy(tmp);
          try {
            await File(tmp).setLastModified(await File(src).lastModified());
          } catch (_) {}
          _s.registerInPlaceSource(tmp, src);
          var ok = false;
          await GalleryUtils.processPickedImage(
            tmp,
            projectId,
            notifier,
            onImagesLoaded: () {},
            timestamp: timestampFromFileName(name),
            increaseSuccessfulImportCount: () => ok = true,
            sourceFilename: name,
          );
          if (ok) {
            added++;
            fingerprints.add(fp);
            // Placed as a copy (the import changed the bytes, or a rename
            // failed): the original is a duplicate now.
            if (await File(src).exists() &&
                !await _isProjectFile(projectId, name)) {
              duplicates.add(name);
            }
          } else {
            failed.add(name);
          }
        } catch (e) {
          LogService.instance.log('[SharedPhotos] adopt $name failed: $e');
          failed.add(name);
        } finally {
          try {
            await File(tmp).delete();
          } catch (_) {}
        }
      }
      if (!cancelled) onProgress(names.length, names.length);
    } finally {
      notifier.dispose();
      _s.clearMoveSources();
    }
    return AdoptResult(
      added: added,
      duplicates: duplicates,
      failed: failed,
      cancelled: cancelled,
    );
  }

  static Future<bool> _isProjectFile(int projectId, String name) async {
    final ts = timestampFromFileName(name);
    if (ts == null) return false;
    final rows = await DB.instance.getPhotosByTimestamp(
      ts.toString(),
      projectId,
    );
    return rows.any((r) => '${r['timestamp']}${r['fileExtension']}' == name);
  }

  // ------------------------------------------------------------ C2

  /// C2: finds gallery photos that are also in the project and offers to
  /// delete the gallery copy. [automatic] applies the ask-twice rule and
  /// stays silent when nothing is found; from settings it always answers.
  static Future<void> offerCleanup(
    BuildContext context,
    int projectId, {
    bool automatic = false,
  }) async {
    if (!_s.isSupported) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final state = await _s.offerState(projectId, SharedPhotoKeys.cleanupOffer);
    if (automatic && !state.shouldShow(now)) return;
    if (automatic) {
      if (!await _hasReadAccess()) return;
    } else if (!await _requestReadAccess()) {
      if (context.mounted) {
        showStyledInfoDialog(
          context,
          'AgeLapse needs access to your photos to find the copies in your '
          'gallery.',
          title: 'Permission needed',
        );
      }
      return;
    }
    final shared = await _s.isShared(projectId);
    // A project kept inside AgeLapse gets the move prompt (C) instead; the
    // cleanup is offered there only from settings.
    if (automatic && !shared) return;
    final matches = await _s.findGalleryDuplicates(projectId);
    if (!context.mounted) return;
    if (matches.isEmpty) {
      if (!automatic) {
        showStyledInfoDialog(
          context,
          'No photos of this project are also in your gallery. Photos added '
          'in the last ${kRecentPhotoBackupWindow.inDays} days are not '
          'checked, so your backup app can save them first.',
          title: 'Nothing to free',
        );
      }
      return;
    }
    final folder = shared
        ? await _s.folderOf(projectId)
        : await _s.folderForEnable(projectId);
    if (!context.mounted) return;
    final go = await showCleanupDialog(
      context,
      count: matches.length,
      bytes: bytesFreed(matches),
      folder: folder,
      shared: shared,
      second: automatic && state.kind == 'later',
    );
    if (!go) {
      if (automatic) {
        await _s.setOfferState(
          projectId,
          SharedPhotoKeys.cleanupOffer,
          state.afterNotNow(now),
        );
      }
      return;
    }
    await _s.setOfferState(
      projectId,
      SharedPhotoKeys.cleanupOffer,
      OfferState.done,
    );
    var toClean = matches;
    if (!shared) {
      if (!context.mounted) return;
      final ok = await setShared(
        context,
        projectId,
        true,
        offerCleanupAfter: false,
      );
      if (!ok) return;
      // Paths changed: match again against the photos now in Pictures.
      toClean = await _s.findGalleryDuplicates(projectId);
    }
    final r = await _s.removeGalleryDuplicates(projectId, toClean);
    if (!context.mounted) return;
    _snack(
      context,
      r.count > 0
          ? 'Freed ${formatBytes(r.bytes)}: removed ${r.count} gallery copies. '
                'Each photo stays in the AgeLapse album.'
          : 'Nothing was removed. Your gallery is unchanged.',
    );
  }

  static Future<bool> _hasReadAccess() async {
    if (_s.sdkInt >= 33) return Permission.photos.isGranted;
    return Permission.storage.isGranted;
  }

  static Future<bool> _requestReadAccess() async {
    if (_s.sdkInt >= 33) {
      final st = await Permission.photos.request();
      return st.isGranted || st.isLimited;
    }
    return (await Permission.storage.request()).isGranted;
  }

  // ------------------------------------------------------------ D / E / G

  /// Before a gallery import of [mediaIds] (MediaStore ids; null for an
  /// asset without one). Shows E for a non-shared project, and G1 / the
  /// consent for a shared one. Null means the user cancelled the import.
  static Future<GalleryImportPrep?> beforeGalleryImport(
    BuildContext context,
    int projectId,
    List<int?> mediaIds,
  ) async {
    if (!_s.isSupported) return GalleryImportPrep.copy;
    if (!await _s.isShared(projectId)) {
      if (!context.mounted) return null;
      final storeNow = await _maybeShowCopyInfo(context, projectId);
      if (storeNow == null) return null;
      if (!storeNow || !context.mounted) return GalleryImportPrep.copy;
      final ok = await setShared(
        context,
        projectId,
        true,
        offerCleanupAfter: false,
      );
      if (!ok || !context.mounted) return GalleryImportPrep.copy;
    }
    final ids = [for (final id in mediaIds) ?id];
    if (ids.isEmpty) return GalleryImportPrep.copy;

    var choice = await _s.importMoveChoice();
    if (choice.needsDialog) {
      final folder = await _s.folderOf(projectId);
      if (!context.mounted) return null;
      final r = await showMoveImportDialog(context, folder: folder);
      if (r == null) return null;
      final next = choice.afterDialog(move: r.move, remember: r.remember);
      if (next != choice) await _s.setImportMoveChoice(next);
      if (!r.move) return GalleryImportPrep.copy;
      choice = ImportMoveChoice.move;
    } else if (choice == ImportMoveChoice.copy) {
      return GalleryImportPrep.copy;
    }

    final info = await _s.pickedMediaInfo(ids);
    final picked = [for (final id in ids) info[id] ?? PickedMedia(id, null)];
    final plan = planImport(
      move: true,
      picked: picked,
      nowMs: DateTime.now().millisecondsSinceEpoch,
      // Photos the import will skip as duplicates are not asked about.
      alreadyInProject: await _s.alreadyInProject(projectId, picked),
    );
    if (plan.moveIds.isEmpty) {
      return GalleryImportPrep(
        moveRequested: true,
        recentCopies: plan.recentCopyIds.length,
        albumCopies: plan.albumCopyIds.length,
      );
    }
    final ok = await _s.requestWriteAccess(plan.moveIds);
    if (!ok) {
      if (context.mounted) {
        await showStyledInfoDialog(
          context,
          'Photos were copied because AgeLapse was not allowed to move them. '
          'Your gallery still has the originals.',
          title: 'Photos copied',
        );
      }
      return const GalleryImportPrep(moveRequested: true, consentDenied: true);
    }
    return GalleryImportPrep(
      moveIds: plan.moveIds.toSet(),
      moveRequested: true,
      recentCopies: plan.recentCopyIds.length,
      albumCopies: plan.albumCopyIds.length,
    );
  }

  /// Before an import from Files, a zip or a drop: shows E for a non-shared
  /// project (imports from anywhere are copies). False means the user
  /// cancelled the import.
  static Future<bool> beforeFileImport(
    BuildContext context,
    int projectId,
  ) async {
    if (!_s.isSupported || await _s.isShared(projectId)) return true;
    if (!context.mounted) return false;
    final storeNow = await _maybeShowCopyInfo(context, projectId);
    if (storeNow == null) return false;
    if (storeNow && context.mounted) {
      await setShared(context, projectId, true, offerCleanupAfter: false);
    }
    return context.mounted;
  }

  /// E. Returns null to cancel, true to store the project in Pictures first,
  /// false to import by copy.
  static Future<bool?> _maybeShowCopyInfo(
    BuildContext context,
    int projectId,
  ) async {
    if (await _s.importInfoHidden() || await _s.importInfoShown(projectId)) {
      return false;
    }
    if (!context.mounted) return false;
    final r = await showImportCopyInfo(context);
    if (r == null) return null;
    await _s.setImportInfoShown(projectId);
    if (r.dontShowAgain) await _s.setImportInfoHidden();
    return r.storeInPictures;
  }

  /// G2: after a gallery import that asked to move.
  static void afterGalleryImport(BuildContext context, GalleryImportPrep prep) {
    if (!prep.moveRequested) return;
    final moved = _s.importMoved;
    final copied =
        _s.importCopiedInsteadOfMoved + prep.recentCopies + prep.albumCopies;
    final msg = moveImportMessage(moved: moved, copied: copied);
    final first = _s.firstMovedPath;
    final aside = List.of(_s.importMovedAside);
    if (aside.isNotEmpty) {
      // Told first and longest: a file of the user's that is not where they
      // left it.
      final folder = aside.first.split('/').reversed.skip(1).first;
      _snack(
        context,
        movedAsideMessage(aside, SharedPhotoStorage.displayPath(folder))!,
        duration: const Duration(seconds: 12),
        action: SnackBarAction(
          label: 'View',
          onPressed: () => unawaited(_s.viewInGallery(aside.first)),
        ),
      );
      return;
    }
    if (msg != null) {
      _snack(
        context,
        msg,
        duration: const Duration(seconds: 8),
        action: first == null
            ? null
            : SnackBarAction(
                label: 'View',
                onPressed: () => unawaited(_s.viewInGallery(first)),
              ),
      );
    } else if (prep.recentCopies > 0 && !prep.consentDenied) {
      _snack(
        context,
        prep.recentCopies == 1
            ? 'Copied 1 recent photo instead of moving it, so your backup '
                  'app can save it first.'
            : 'Copied ${prep.recentCopies} recent photos instead of moving '
                  'them, so your backup app can save them first.',
        duration: const Duration(seconds: 6),
      );
    }
  }

  // ------------------------------------------------------------ rename/delete

  /// After a project rename: moves the shared folder to the new name.
  static Future<void> afterRename(
    BuildContext context,
    int projectId,
    String newName,
  ) async {
    if (!_s.isSupported) return;
    if (UserDataJobs.instance.isBusy) {
      // The folder keeps its old name until the next rename; nothing breaks.
      return;
    }
    Future<MigrationOutcome?> run() => _runMigration(
      context,
      projectId,
      title: 'Renaming the photo folder',
      run: (onProgress, _) =>
          _s.onProjectRenamed(projectId, newName, onProgress: onProgress),
    );
    var o = await run();
    if (o != null &&
        !o.started &&
        o.blockedReason == 'no_read_access' &&
        await ensureReadAccessToMove(projectId) &&
        context.mounted) {
      o = await run();
    }
    if (o != null &&
        context.mounted &&
        (!o.started || o.result.failed.isNotEmpty)) {
      showStyledInfoDialog(
        context,
        renameNotDoneText(o.blockedReason),
        title: 'Folder not renamed',
      );
    }
  }

  /// What the "Folder not renamed" dialog says for a rename that was
  /// refused ([reason], the blocked reason) or left photos behind (null).
  @visibleForTesting
  static String renameNotDoneText(String? reason) => switch (reason) {
    'no_access' =>
      'Android did not allow AgeLapse to move the photos, so the '
          'folder in Pictures/AgeLapse keeps its old name. The project '
          'still works.',
    'no_read_access' =>
      'Some photos in Pictures/AgeLapse belong to your gallery app, '
          'and AgeLapse can only see them with access to all your '
          'photos, so the folder keeps its old name. The project still '
          'works.',
    'pending' =>
      'AgeLapse has not finished moving the photos of this project yet, '
          'so the folder in Pictures/AgeLapse keeps its old name. The '
          'project still works. Finish that move first (Settings, Moving '
          'photos is not finished), then rename the project again to '
          'rename the folder.',
    _ =>
      'Some photos stay in the old folder in Pictures/AgeLapse. The '
          'project still finds them, and AgeLapse tries again the next '
          'time you open it.',
  };

  /// Before a project delete: for a project with photos in Pictures, asks
  /// whether to delete them too (default keep). Returns null when there is
  /// nothing in Pictures. A move that did not finish is counted as it
  /// stands: photos in both folders, and the ones only in AgeLapse, which
  /// go with the project either way.
  static Future<bool?> askDeleteSharedPhotos(
    BuildContext context,
    int projectId,
  ) async {
    if (!_s.isSupported) return null;
    final files = await _s.sharedProjectFiles(projectId);
    final folder = await _s.folderOf(projectId);
    final count = files.mine.length + files.fromMine.length;
    if (count == 0 || !context.mounted) return null;
    return showDeleteSharedPhotosDialog(
      context,
      count: count,
      others: files.others,
      folder: folder,
      fromFolder: files.fromFolder,
      appOnly: files.appOnly,
    );
  }
}
