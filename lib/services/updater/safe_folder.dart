import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'update_download.dart';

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

/// Thrown when the updater cannot get a folder only this user can use.
const UpdateFailure _unsafeFolder = UpdateFailure(
  'AgeLapse could not set up a private folder for the update. '
  'Download the update from the release page instead.',
);

/// Makes [path] a folder that only this user can read or write, and returns
/// it. A missing folder is created (with its missing parents). An existing
/// one owned by this user but open to others is closed (chmod 700) and
/// emptied, since anything in it may have been put there by someone else.
///
/// Throws an [UpdateFailure] that offers the release page, without touching
/// anything, when [path] is a link, is not a folder, belongs to someone
/// else, or lies inside a folder that others could change (owned by someone
/// other than this user or root, writable by everyone without the sticky
/// bit, or writable by a group but not ours), the same rules OpenSSH applies
/// to a home folder.
///
/// On Windows the folder lives in the user's own profile, whose access list
/// already keeps other users out, so only links are refused there.
Future<Directory> ensurePrivateFolder(
  String path, {
  PathInfoReader read = readPathInfo,
  int Function() uid = currentUid,
  bool? windows,
}) async {
  if (windows ?? Platform.isWindows) return _ensureWindowsFolder(path);
  final Directory dir;
  try {
    final parent = Directory(p.dirname(path));
    await parent.create(recursive: true);
    final realParent = await parent.resolveSymbolicLinks();
    final me = uid();
    for (var a = realParent; ; a = p.dirname(a)) {
      final info = await read(a);
      if (info == null || !_trustedAncestor(info, me)) throw _unsafeFolder;
      if (p.dirname(a) == a) break;
    }
    dir = Directory(p.join(realParent, p.basename(path)));
    var info = await read(dir.path);
    if (info == null) {
      await dir.create();
      await _chmod700(dir.path);
    } else if (info.isLink || !info.isDirectory || info.uid != me) {
      throw _unsafeFolder;
    } else if (info.openToOthers) {
      await _chmod700(dir.path);
      // Closed now; empty it, since others could write to it before.
      await for (final e in dir.list(followLinks: false)) {
        await deleteWithoutFollowing(e.path);
      }
    }
    info = await read(dir.path);
    if (info == null ||
        info.isLink ||
        !info.isDirectory ||
        info.uid != me ||
        info.openToOthers) {
      throw _unsafeFolder;
    }
  } on UpdateFailure {
    rethrow;
  } catch (_) {
    throw _unsafeFolder;
  }
  return dir;
}

bool _trustedAncestor(PathInfo info, int me) {
  if (info.isLink || !info.isDirectory) return false;
  if (info.uid != me && info.uid != 0) return false;
  if (info.worldWritable && !info.sticky) return false;
  if (info.groupWritable && info.uid != me && !info.sticky) return false;
  return true;
}

Future<void> _chmod700(String path) async {
  final r = await Process.run('chmod', ['700', path]);
  if (r.exitCode != 0) throw _unsafeFolder;
}

Future<Directory> _ensureWindowsFolder(String path) async {
  try {
    final dir = Directory(path);
    await dir.create(recursive: true);
    // The folder and the app's cache folder holding it: never a link
    // (or junction) that could lead somewhere else.
    for (final a in [path, p.dirname(path)]) {
      if (FileSystemEntity.typeSync(a, followLinks: false) ==
          FileSystemEntityType.link) {
        throw _unsafeFolder;
      }
    }
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw _unsafeFolder;
    }
    return dir;
  } on UpdateFailure {
    rethrow;
  } catch (_) {
    throw _unsafeFolder;
  }
}

/// Deletes [path] if it exists. A link is removed itself; what it points to
/// is never touched.
Future<void> deleteWithoutFollowing(String path) async {
  switch (FileSystemEntity.typeSync(path, followLinks: false)) {
    case FileSystemEntityType.notFound:
      return;
    case FileSystemEntityType.link:
      await Link(path).delete();
    case FileSystemEntityType.directory:
      await Directory(path).delete(recursive: true);
    default:
      await File(path).delete();
  }
}

/// The updater's own folder, inside the app's cache folder:
/// `~/.cache/<app id>/updater` on Linux (XDG_CACHE_HOME when set) and
/// `%LOCALAPPDATA%\<company>\<product>\updater` on Windows.
Future<String> updaterRootPath() async =>
    p.join((await getApplicationCacheDirectory()).path, 'updater');

/// A fresh, empty, private folder for one update attempt, `work` inside
/// [root]. Leftovers of an earlier attempt are deleted first.
Future<Directory> prepareWorkFolder(
  String root, {
  PathInfoReader read = readPathInfo,
  int Function() uid = currentUid,
  bool? windows,
}) async {
  final r = await ensurePrivateFolder(
    root,
    read: read,
    uid: uid,
    windows: windows,
  );
  final work = p.join(r.path, 'work');
  try {
    await deleteWithoutFollowing(work);
  } catch (_) {
    // Windows: Setup from an earlier attempt may still hold its file.
  }
  return ensurePrivateFolder(work, read: read, uid: uid, windows: windows);
}
