import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as path;

/// Replaces the file at [target] by [bytes] through a file next to it, so that
/// a full disk or the end of the app cannot leave half a file.
///
/// Returns false, and changes nothing, when [isObsolete] says so right before
/// the replacement.
Future<bool> replaceFile(
  String target,
  Uint8List bytes, {
  Future<bool> Function()? isObsolete,
}) async {
  final temp = File('$target.${DateTime.now().microsecondsSinceEpoch}.tmp');
  try {
    await temp.writeAsBytes(bytes, flush: true);
    if (await isObsolete?.call() ?? false) {
      await temp.delete();
      return false;
    }
    await temp.rename(target);
    return true;
  } catch (_) {
    if (await temp.exists()) await temp.delete();
    rethrow;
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
  final directory = Directory(dir);
  if (!await directory.exists()) return;
  await for (final entry in directory.list(followLinks: false)) {
    if (entry is! File) continue;
    final made = _unfinished.firstMatch(path.basename(entry.path))?.group(1);
    if (made == null || (int.tryParse(made) ?? time) >= time) continue;
    try {
      await entry.delete();
    } on FileSystemException {
      // The next repair tries again.
    }
  }
}
