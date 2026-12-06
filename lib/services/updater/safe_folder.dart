import 'dart:ffi';
import 'dart:io';

/// The owner and mode of a path, read without following a final symbolic
/// link (like lstat).
class PathInfo {
  const PathInfo({required this.uid, required this.mode});

  final int uid;

  /// The raw st_mode: file type and permission bits.
  final int mode;

  bool get isLink => mode & 0xF000 == 0xA000;
  bool get isDirectory => mode & 0xF000 == 0x4000;

  /// Writable by everyone (o+w).
  bool get worldWritable => mode & 0x002 != 0;

  /// Writable by the group (g+w).
  bool get groupWritable => mode & 0x010 != 0;

  /// Readable, writable or enterable by anyone but the owner (g+rwx, o+rwx).
  bool get openToOthers => mode & 0x03F != 0;

  /// The sticky bit (+t), as on /tmp.
  bool get sticky => mode & 0x200 != 0;
}

/// Reads a [PathInfo], or null when the path is missing or cannot be read.
typedef PathInfoReader = Future<PathInfo?> Function(String path);

/// Reads [path]'s owner and mode with `stat`, which does not follow a final
/// symbolic link. POSIX only.
Future<PathInfo?> readPathInfo(String path) async {
  try {
    final args = Platform.isMacOS
        ? ['-f', '%u %Xp', '--', path]
        : ['-c', '%u %f', '--', path];
    final r = await Process.run(
      'stat',
      args,
    ).timeout(const Duration(seconds: 5));
    if (r.exitCode != 0) return null;
    return parseStatOutput(r.stdout.toString());
  } catch (_) {
    return null;
  }
}

/// Parses `uid mode-in-hex`, the output of `stat -c '%u %f'` (GNU) and
/// `stat -f '%u %Xp'` (BSD).
PathInfo? parseStatOutput(String output) {
  final parts = output.trim().split(RegExp(r'\s+'));
  if (parts.length != 2) return null;
  final uid = int.tryParse(parts[0]);
  final mode = int.tryParse(parts[1], radix: 16);
  if (uid == null || mode == null) return null;
  return PathInfo(uid: uid, mode: mode);
}

int? _uid;

/// This process's real user id. POSIX only.
int currentUid() => _uid ??= DynamicLibrary.process()
    .lookupFunction<Uint32 Function(), int Function()>('getuid')();

/// Whether the folder [path] is a real folder (not a link), owned by this
/// user and not writable by everyone. Group write is allowed: with the user
/// private groups most Linux systems use, a user's own folders are often
/// 775 and the group is only that user.
Future<bool> isFolderOwnedByUser(
  String path, {
  PathInfoReader read = readPathInfo,
  int Function() uid = currentUid,
}) async {
  try {
    final info = await read(path);
    if (info == null) return false;
    return !info.isLink &&
        info.isDirectory &&
        info.uid == uid() &&
        !info.worldWritable;
  } catch (_) {
    return false;
  }
}
