import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Resumable, per-photo migration of a project's source photos between
/// app-private storage and Pictures/AgeLapse (and between two folders there,
/// on a project rename). See docs/android-shared-photo-storage.md.
///
/// The engine is storage-agnostic: [MigrationOps] does the actual copying and
/// deleting, so the journal logic can be unit tested with plain files.

enum MigrationDirection { toShared, toInternal, move }

class MigrationItem {
  final String timestamp;
  final String extension;

  const MigrationItem(this.timestamp, this.extension);

  String get fileName => '$timestamp$extension';

  @override
  String toString() => fileName;
}

/// Journal states. A photo's state is the last line written for it.
class MigrationState {
  static const start = 'start';
  static const copied = 'copied';
  static const done = 'done';
  static const failed = 'failed';
  static const missing = 'missing';
}

class MigrationHeader {
  static const int version = 1;

  final MigrationDirection direction;

  /// Destination folder (toShared, move) or source folder (toInternal).
  final String folder;

  /// Source folder of a move.
  final String? fromFolder;
  final int startedMs;

  /// True when this migration puts back a cancelled one.
  final bool rollback;

  /// True for a retry of photos a finished move left behind (Settings,
  /// "Photos not moved"): the project is already in the target mode, so a
  /// cancel keeps what moved instead of rolling the whole project back.
  final bool retry;

  /// The install that wrote the journal (its first install time). A
  /// journal from another install (a backup restore) describes files of
  /// another device and is never run.
  final String? install;

  const MigrationHeader({
    required this.direction,
    required this.folder,
    this.fromFolder,
    required this.startedMs,
    this.rollback = false,
    this.retry = false,
    this.install,
  });

  Map<String, dynamic> toJson() => {
    'v': version,
    'direction': direction.name,
    'folder': folder,
    if (fromFolder != null) 'fromFolder': fromFolder,
    'started': startedMs,
    if (rollback) 'rollback': true,
    if (retry) 'retry': true,
    if (install != null) 'install': install,
  };

  static MigrationHeader? fromJson(Map<String, dynamic> json) {
    final dir = MigrationDirection.values.where(
      (d) => d.name == json['direction'],
    );
    if (dir.isEmpty || json['folder'] is! String) return null;
    return MigrationHeader(
      direction: dir.first,
      folder: json['folder'] as String,
      fromFolder: json['fromFolder'] as String?,
      startedMs: (json['started'] as num?)?.toInt() ?? 0,
      rollback: json['rollback'] == true,
      retry: json['retry'] == true,
      install: json['install'] as String?,
    );
  }
}

/// Append-only text journal: a JSON header line, then one
/// `<state> <timestamp> [reason]` line per event. Every line is flushed to
/// disk before the step it records is taken further, so a kill loses at most
/// the line being written; a torn last line is ignored on load.
class MigrationJournal {
  final File file;
  final MigrationHeader header;
  final Map<String, String> _states = {};
  final Map<String, String> _reasons = {};

  MigrationJournal._(this.file, this.header);

  /// Starts a new journal at [path]. Never replaces one: a journal still
  /// there belongs to a migration that is not finished, and it may be the
  /// only record of where some photos are (a rename that left photos in
  /// the old folder). Throws [MigrationJournalExists] then; the caller
  /// finishes or deletes the old journal first.
  static Future<MigrationJournal> create(
    String path,
    MigrationHeader header,
  ) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    try {
      // Exclusive: fails when the file exists, without touching it.
      await file.create(exclusive: true);
    } on FileSystemException {
      if (await file.exists()) throw MigrationJournalExists(path);
      rethrow;
    }
    await file.writeAsString('${jsonEncode(header.toJson())}\n', flush: true);
    return MigrationJournal._(file, header);
  }

  /// Replaces [old] with a new journal for [header] in one step (a
  /// rollback taking over from the migration it puts back). The new journal
  /// is written next to the old one, flushed, then renamed over it, so a
  /// kill at any point leaves a whole journal at the path: the old one or
  /// the new one, never none.
  static Future<MigrationJournal> replace(
    MigrationJournal old,
    MigrationHeader header,
  ) async {
    final path = old.file.path;
    final next = File('$path$replaceSuffix');
    // A leftover of a kill before the rename is never the record: the
    // journal at [path] is.
    if (await next.exists()) await next.delete();
    await next.writeAsString('${jsonEncode(header.toJson())}\n', flush: true);
    await debugBeforeReplace?.call();
    await next.rename(path);
    return MigrationJournal._(File(path), header);
  }

  /// Suffix of the file [replace] writes before renaming it into place.
  static const replaceSuffix = '.new';

  /// Runs in [replace] after the new journal is written and before it
  /// takes the old one's place (tests: a kill at that point).
  @visibleForTesting
  static Future<void> Function()? debugBeforeReplace;

  /// Reads an existing journal, or returns null if there is none or its
  /// header is unreadable.
  static Future<MigrationJournal?> load(String path) async {
    final file = File(path);
    if (!await file.exists()) return null;
    final List<String> lines;
    try {
      lines = await file.readAsLines();
    } catch (_) {
      return null;
    }
    if (lines.isEmpty) return null;
    MigrationHeader? header;
    try {
      header = MigrationHeader.fromJson(
        jsonDecode(lines.first) as Map<String, dynamic>,
      );
    } catch (_) {
      header = null;
    }
    if (header == null) return null;
    final journal = MigrationJournal._(file, header);
    for (final line in lines.skip(1)) {
      journal._apply(line);
    }
    return journal;
  }

  void _apply(String line) {
    final parts = line.split(' ');
    if (parts.length < 2) return;
    final state = parts[0];
    final ts = parts[1];
    const known = {
      MigrationState.start,
      MigrationState.copied,
      MigrationState.done,
      MigrationState.failed,
      MigrationState.missing,
    };
    if (!known.contains(state) || ts.isEmpty) return;
    _states[ts] = state;
    if (parts.length > 2) {
      _reasons[ts] = parts.sublist(2).join(' ');
    } else {
      _reasons.remove(ts);
    }
  }

  String? stateOf(String timestamp) => _states[timestamp];
  String? reasonOf(String timestamp) => _reasons[timestamp];

  Iterable<String> timestampsIn(String state) =>
      _states.entries.where((e) => e.value == state).map((e) => e.key);

  Future<void> record(String timestamp, String state, [String? reason]) async {
    final clean = reason?.replaceAll('\n', ' ').trim();
    final line = clean == null || clean.isEmpty
        ? '$state $timestamp'
        : '$state $timestamp $clean';
    await file.writeAsString('$line\n', mode: FileMode.append, flush: true);
    _apply(line);
  }

  Future<void> delete() async {
    if (await file.exists()) await file.delete();
  }
}

/// [MigrationJournal.create] found a journal at its path and left it alone.
class MigrationJournalExists implements Exception {
  final String path;
  MigrationJournalExists(this.path);
  @override
  String toString() => 'MigrationJournalExists($path)';
}

class MigrationCopyFailure implements Exception {
  final String reason;
  MigrationCopyFailure(this.reason);
  @override
  String toString() => 'MigrationCopyFailure($reason)';
}

/// What the engine needs from the storage backend.
abstract class MigrationOps {
  /// Where [item] lives before the migration.
  String sourcePath(MigrationItem item);

  /// Where [item] lives after the migration.
  String destPath(MigrationItem item);

  Future<bool> exists(String path);

  /// Copies (or, for a move, moves) [src] to the destination. Returns the
  /// path written. Throws [MigrationCopyFailure] when it cannot.
  Future<String> transfer(MigrationItem item, String src);

  /// Whether [dest] is a complete, correct copy of [src]. For a move, [src]
  /// no longer exists and only [dest] is checked.
  Future<bool> verify(MigrationItem item, String src, String dest);

  /// Removes a bad or partial destination copy.
  Future<void> discard(String dest);

  /// Removes the source after a verified copy. Returns false if it could not
  /// be removed (the photo is still moved; the old file is left behind).
  Future<bool> removeSource(String src);

  /// Called once the destination is the copy to use, so the resolver can
  /// point at it. [origin] says where that copy came from.
  void onMoved(MigrationItem item, MoveOrigin origin);
}

/// Where the destination copy of a moved photo came from.
enum MoveOrigin {
  /// Written by [MigrationOps.transfer] in this run.
  transferred,

  /// Found already at the destination and taken as the copy (a file with
  /// that name was there before, or its journal line was lost). Who wrote it
  /// is not known: it may be a file from before a reinstall.
  adopted,

  /// Done or copied in an earlier run that was interrupted; what was learned
  /// about it then still holds.
  resumed,
}

class MigrationResult {
  int moved = 0;
  int alreadyThere = 0;
  int missing = 0;
  int sourceKept = 0;
  final Map<String, String> failed = {};
  bool cancelled = false;

  bool get complete => !cancelled && failed.isEmpty;

  @override
  String toString() =>
      'MigrationResult(moved=$moved, alreadyThere=$alreadyThere, '
      'missing=$missing, sourceKept=$sourceKept, failed=${failed.length}, '
      'cancelled=$cancelled)';
}

class PhotoMigrationEngine {
  final MigrationJournal journal;
  final MigrationOps ops;

  PhotoMigrationEngine(this.journal, this.ops);

  /// Runs (or resumes) the migration over [items]. Photos already `done`
  /// are skipped; `failed` and `missing` ones are skipped unless
  /// [retryFailed]. Never deletes a source before its copy is verified.
  Future<MigrationResult> run(
    List<MigrationItem> items, {
    bool retryFailed = false,
    bool Function()? isCancelled,
    void Function(int index, int total, MigrationItem item)? onProgress,
  }) async {
    final result = MigrationResult();
    for (var i = 0; i < items.length; i++) {
      if (isCancelled?.call() == true) {
        result.cancelled = true;
        break;
      }
      final item = items[i];
      onProgress?.call(i, items.length, item);
      await _runOne(item, result, retryFailed);
    }
    return result;
  }

  Future<void> _runOne(
    MigrationItem item,
    MigrationResult result,
    bool retryFailed,
  ) async {
    final ts = item.timestamp;
    var state = journal.stateOf(ts);
    if (state == MigrationState.done) {
      ops.onMoved(item, MoveOrigin.resumed);
      result.alreadyThere++;
      return;
    }
    if (state == MigrationState.failed || state == MigrationState.missing) {
      if (!retryFailed) {
        if (state == MigrationState.failed) {
          result.failed[ts] = journal.reasonOf(ts) ?? 'failed';
        } else {
          result.missing++;
        }
        return;
      }
      state = null;
    }

    final src = ops.sourcePath(item);
    final dest = ops.destPath(item);
    var srcExists = await ops.exists(src);
    var destExists = await ops.exists(dest);

    if (state == MigrationState.copied) {
      if (!srcExists && destExists) {
        await journal.record(ts, MigrationState.done);
        ops.onMoved(item, MoveOrigin.resumed);
        result.moved++;
        return;
      }
      if (srcExists && destExists && await ops.verify(item, src, dest)) {
        ops.onMoved(item, MoveOrigin.resumed);
        await _finish(item, src, result);
        return;
      }
      // The recorded copy is gone or wrong: start over.
      state = MigrationState.start;
    }

    if (state == MigrationState.start && srcExists && destExists) {
      // Both exist after an interrupted copy: the destination may be partial.
      await ops.discard(dest);
      destExists = await ops.exists(dest);
    }

    if (!srcExists) {
      if (destExists) {
        // Already moved, the journal line was lost.
        await journal.record(ts, MigrationState.done);
        ops.onMoved(item, MoveOrigin.adopted);
        result.alreadyThere++;
      } else {
        await journal.record(ts, MigrationState.missing);
        result.missing++;
      }
      return;
    }

    if (destExists) {
      // A file with this name was there before we started on this photo.
      if (await ops.verify(item, src, dest)) {
        await journal.record(ts, MigrationState.copied);
        ops.onMoved(item, MoveOrigin.adopted);
        await _finish(item, src, result);
      } else {
        await journal.record(ts, MigrationState.failed, 'name_in_use');
        result.failed[ts] = 'name_in_use';
      }
      return;
    }

    await journal.record(ts, MigrationState.start);
    String written;
    try {
      written = await ops.transfer(item, src);
    } on MigrationCopyFailure catch (e) {
      if (e.reason == 'name_in_use') {
        // The backend found a file with this name: same rules as above.
        srcExists = await ops.exists(src);
        if (srcExists && await ops.verify(item, src, dest)) {
          await journal.record(ts, MigrationState.copied);
          ops.onMoved(item, MoveOrigin.adopted);
          await _finish(item, src, result);
          return;
        }
      }
      await journal.record(ts, MigrationState.failed, e.reason);
      result.failed[ts] = e.reason;
      return;
    } catch (e) {
      await journal.record(ts, MigrationState.failed, 'copy_error');
      result.failed[ts] = 'copy_error: $e';
      return;
    }

    if (!await ops.verify(item, src, written)) {
      await ops.discard(written);
      await journal.record(ts, MigrationState.failed, 'verify_failed');
      result.failed[ts] = 'verify_failed';
      return;
    }
    await journal.record(ts, MigrationState.copied);
    ops.onMoved(item, MoveOrigin.transferred);
    await _finish(item, src, result);
  }

  Future<void> _finish(
    MigrationItem item,
    String src,
    MigrationResult result,
  ) async {
    final removed = !await ops.exists(src) || await ops.removeSource(src);
    if (removed) {
      await journal.record(item.timestamp, MigrationState.done);
    } else {
      await journal.record(item.timestamp, MigrationState.done, 'source_kept');
      result.sourceKept++;
    }
    result.moved++;
  }
}
