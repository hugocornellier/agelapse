import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as path;

/// Replaces the file at [target] by [bytes] through a file next to it, so that
/// a full disk or the end of the app cannot leave half a file.
///
/// Returns false, and changes nothing, when [isObsolete] says so right before
/// the replacement.
///
/// Windows cannot replace a file while something reads it. This then waits for
/// up to 1.5 seconds. A file that cannot be replaced is left and this throws,
/// or it is written into directly when [mayOverwrite], which may still work.
Future<bool> replaceFile(
  String target,
  Uint8List bytes, {
  Future<bool> Function()? isObsolete,
  bool mayOverwrite = false,
}) async {
  for (var isLastTry = false; ; isLastTry = true) {
    final temp = File('$target.${DateTime.now().microsecondsSinceEpoch}.tmp');
    try {
      await temp.writeAsBytes(bytes, flush: true);
      for (var wait = 50; wait <= 1600; wait *= 2) {
        if (await isObsolete?.call() ?? false) {
          await _deleteQuietly(temp);
          return false;
        }
        try {
          await temp.rename(target);
          return true;
        } on FileSystemException catch (e) {
          if (e is PathNotFoundException) rethrow;
          if (wait == 1600 || !_isInUse(e)) {
            if (!mayOverwrite) rethrow;
            break;
          }
          await Future<void>.delayed(Duration(milliseconds: wait));
        }
      }
      await _deleteQuietly(temp);
      await File(target).writeAsBytes(bytes, flush: true);
      return true;
    } on FileSystemException catch (e) {
      // [deleteUnfinishedFrames] took it for an old one: the clock was set.
      if (e is PathNotFoundException && !isLastTry) continue;
      await _deleteQuietly(temp);
      rethrow;
    }
  }
}

@visibleForTesting
bool hasWindowsLocks = Platform.isWindows;

/// Whether Windows says that a file is open: access denied, sharing violation,
/// lock violation or mapped into memory.
bool _isInUse(FileSystemException e) =>
    hasWindowsLocks && const {5, 32, 33, 1224}.contains(e.osError?.errorCode);

Future<void> _deleteQuietly(File file) async {
  try {
    await file.delete();
  } on FileSystemException {
    // [deleteUnfinishedFrames] does it later.
  }
}

/// What [replaceFile] and the stabilizer call an unfinished frame or thumbnail.
final _unfinished = RegExp(r'^-?\d+\.(?:png|jpg)\.(\d+)\.tmp$');

/// Whether [file] is a frame or a thumbnail that is still being written, or
/// was left behind half written.
bool isUnfinishedFrame(String file) =>
    _unfinished.hasMatch(path.basename(file));

/// Deletes the unfinished frames and thumbnails in [dir] that are from before
/// [time], in microseconds since the epoch.
Future<void> deleteUnfinishedFrames(String dir, int time) async {
  try {
    await for (final entry in Directory(dir).list(followLinks: false)) {
      if (entry is! File) continue;
      final made = _unfinished.firstMatch(path.basename(entry.path))?.group(1);
      if (made == null || (int.tryParse(made) ?? time) >= time) continue;
      await _deleteQuietly(entry);
    }
  } on FileSystemException {
    // Not there, or not readable: they are in nobody's way.
  }
}
