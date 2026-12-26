/// Pure decisions behind Android shared photo storage
/// (docs/android-shared-photo-storage.md). No I/O and no Flutter, so every
/// rule here is unit tested on its own.
library;

import 'dart:convert';

import 'package:path/path.dart' as p;

import 'async_mutex.dart';

import '../utils/photo_folder_name.dart';

/// Where a project's source photo file lives.
enum PhotoLocation { internal, shared }

/// Storage mode of a project, as stored in the `photo_storage_mode` setting.
enum PhotoStorageMode {
  internal,
  shared;

  static PhotoStorageMode parse(String? value) =>
      value == 'shared' ? PhotoStorageMode.shared : PhotoStorageMode.internal;

  String get value => name;

  PhotoLocation get location => this == PhotoStorageMode.shared
      ? PhotoLocation.shared
      : PhotoLocation.internal;
}

/// Picks the location of the file named [fileName].
///
/// The preferred location is [migrationTarget] while a migration is running
/// (its journal exists), otherwise the project [mode]. A file present there
/// wins; a file present only in the other location is used from there (a
/// photo that failed to move, a half-done migration, a photo in the trash);
/// an unknown file resolves to the preferred location.
PhotoLocation resolveLocation({
  required PhotoStorageMode mode,
  PhotoLocation? migrationTarget,
  required String fileName,
  required Set<String> internalNames,
  required Set<String> sharedNames,
}) {
  final preferred = migrationTarget ?? mode.location;
  final other = preferred == PhotoLocation.shared
      ? PhotoLocation.internal
      : PhotoLocation.shared;
  bool has(PhotoLocation l) => l == PhotoLocation.shared
      ? sharedNames.contains(fileName)
      : internalNames.contains(fileName);
  if (has(preferred)) return preferred;
  if (has(other)) return other;
  return preferred;
}

/// State of a prompt that is asked at most twice (the C move prompt and the
/// C2 duplicate cleanup offer). Stored as a string setting:
///
/// * empty: never shown, show at the next chance;
/// * `later:<ms>`: dismissed once at `<ms>`, show again at a chance at least
///   [retryAfter] later;
/// * `never`: dismissed twice, never show;
/// * `done`: accepted, decided in settings, or not applicable.
class OfferState {
  static const Duration retryAfter = Duration(hours: 24);

  final String kind; // '', 'later', 'never', 'done'
  final int? dismissedAtMs;

  const OfferState._(this.kind, [this.dismissedAtMs]);

  static const OfferState unseen = OfferState._('');
  static const OfferState never = OfferState._('never');
  static const OfferState done = OfferState._('done');
  static OfferState later(int ms) => OfferState._('later', ms);

  static OfferState parse(String? raw) {
    final v = (raw ?? '').trim();
    if (v == 'never') return never;
    if (v == 'done') return done;
    if (v.startsWith('later:')) {
      final ms = int.tryParse(v.substring(6));
      // A broken timestamp still counts as dismissed once.
      return later(ms ?? 0);
    }
    return unseen;
  }

  String serialize() => kind == 'later' ? 'later:$dismissedAtMs' : kind;

  bool get isFinal => kind == 'never' || kind == 'done';

  /// Whether the prompt may be shown at [nowMs].
  bool shouldShow(int nowMs) {
    switch (kind) {
      case '':
        return true;
      case 'later':
        return nowMs - (dismissedAtMs ?? 0) >= retryAfter.inMilliseconds;
      default:
        return false;
    }
  }

  /// The state after the user picked "Not now" (or dismissed it) at [nowMs].
  OfferState afterNotNow(int nowMs) {
    switch (kind) {
      case '':
        return later(nowMs);
      case 'later':
        return never;
      default:
        return this;
    }
  }

  /// The state after the user accepted.
  OfferState afterAccept() => done;

  @override
  bool operator ==(Object other) =>
      other is OfferState &&
      other.kind == kind &&
      other.dismissedAtMs == dismissedAtMs;

  @override
  int get hashCode => Object.hash(kind, dismissedAtMs);

  @override
  String toString() => 'OfferState(${serialize()})';
}

/// A file found in a project's shared folder.
class FolderFile {
  final String name;
  final int size;
  final bool owned;

  const FolderFile(this.name, this.size, {this.owned = true});
}

/// A photo the database expects, by file name (`<timestamp><ext>`).
class ExpectedPhoto {
  final String name;

  /// Size recorded at import, or null when unknown.
  final int? size;

  /// Whether the database says this photo's file is in the shared folder.
  final bool expectShared;

  const ExpectedPhoto(this.name, {this.size, this.expectShared = true});
}

class FolderScanResult {
  /// Expected in the shared folder but not there.
  final List<String> missing;

  /// There, but with a different size than recorded (edited elsewhere).
  final List<String> changed;

  /// Images in the folder that no photo of the project uses.
  final List<String> added;

  const FolderScanResult(this.missing, this.changed, this.added);

  bool get isEmpty => missing.isEmpty && changed.isEmpty && added.isEmpty;
}

const Set<String> _imageExtensions = {
  '.jpg',
  '.jpeg',
  '.png',
  '.webp',
  '.heic',
  '.heif',
  '.avif',
  '.dng',
  '.tif',
  '.tiff',
  '.bmp',
  '.gif',
};

bool looksLikeImageName(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0) return false;
  return _imageExtensions.contains(name.substring(dot).toLowerCase());
}

/// Compares the files in a shared folder with what the database expects.
///
/// [limitedAccess] is true when the app cannot see every file of other apps:
/// Android 14 "Select photos", or no photo/storage read permission at all.
/// Then a file AgeLapse does not own may simply be invisible, so only names
/// in [confirmedOwned] (files AgeLapse is known to own, see
/// [ownershipConfirmed]) count as missing; unknown ownership counts as not
/// owned. [knownElsewhere] are names whose file is known to be in internal
/// storage (failed moves, trash) and so are not missing from the folder.
FolderScanResult scanFolder({
  required List<ExpectedPhoto> expected,
  required List<FolderFile> folder,
  Set<String> ignored = const {},
  Set<String> knownElsewhere = const {},
  Set<String> confirmedOwned = const {},
  bool limitedAccess = false,
}) {
  final byName = {for (final f in folder) f.name: f};
  final expectedNames = <String>{};
  final missing = <String>[];
  final changed = <String>[];
  for (final e in expected) {
    expectedNames.add(e.name);
    if (!e.expectShared || knownElsewhere.contains(e.name)) continue;
    final f = byName[e.name];
    if (f == null) {
      // Kept on an earlier "missing" prompt: not reported again.
      if (ignored.contains(e.name)) continue;
      if (limitedAccess && !confirmedOwned.contains(e.name)) continue;
      missing.add(e.name);
    } else if (e.size != null && e.size! > 0 && f.size != e.size) {
      changed.add(e.name);
    }
  }
  final added = <String>[
    for (final f in folder)
      if (!expectedNames.contains(f.name) &&
          !ignored.contains(f.name) &&
          !f.name.startsWith('.') &&
          looksLikeImageName(f.name))
        f.name,
  ];
  missing.sort();
  changed.sort();
  added.sort();
  return FolderScanResult(missing, changed, added);
}

/// A project photo considered for duplicate cleanup.
class ProjectPhotoFile {
  final String timestamp;
  final String path;
  final int size;

  const ProjectPhotoFile(this.timestamp, this.path, this.size);
}

/// A photo in the phone gallery (outside Pictures/AgeLapse).
class GalleryFile {
  final int id;
  final String path;
  final int size;

  /// When MediaStore first saw the file (ms), null if unknown.
  final int? dateAddedMs;

  const GalleryFile(this.id, this.path, this.size, [this.dateAddedMs]);
}

/// A verified duplicate: [gallery] has exactly the bytes of [project].
class DuplicateMatch {
  final ProjectPhotoFile project;
  final GalleryFile gallery;

  const DuplicateMatch(this.project, this.gallery);
}

/// Pairs that could be duplicates: same size, nothing else. Names are never
/// used. A gallery file whose path is a project file is never a candidate.
List<DuplicateMatch> sizeCandidates(
  List<ProjectPhotoFile> project,
  List<GalleryFile> gallery,
) {
  final bySize = <int, List<ProjectPhotoFile>>{};
  final projectPaths = <String>{};
  for (final p in project) {
    if (p.size <= 0) continue;
    bySize.putIfAbsent(p.size, () => []).add(p);
    projectPaths.add(p.path);
  }
  final out = <DuplicateMatch>[];
  for (final g in gallery) {
    if (g.size <= 0 || projectPaths.contains(g.path)) continue;
    final ps = bySize[g.size];
    if (ps == null) continue;
    for (final p in ps) {
      out.add(DuplicateMatch(p, g));
    }
  }
  return out;
}

/// Keeps only candidates whose two files hash the same. [hashOf] returns the
/// SHA-256 of a file, or null if it cannot be read (then it is not a match).
/// Each file is hashed at most once. A gallery file matches at most one
/// project photo.
Future<List<DuplicateMatch>> confirmDuplicates(
  List<DuplicateMatch> candidates,
  Future<String?> Function(String path) hashOf,
) async {
  final cache = <String, String?>{};
  Future<String?> h(String path) async {
    if (cache.containsKey(path)) return cache[path];
    String? v;
    try {
      v = await hashOf(path);
    } catch (_) {
      v = null;
    }
    cache[path] = v;
    return v;
  }

  final usedGallery = <int>{};
  final out = <DuplicateMatch>[];
  for (final c in candidates) {
    if (usedGallery.contains(c.gallery.id)) continue;
    final g = await h(c.gallery.path);
    if (g == null) continue;
    final p = await h(c.project.path);
    if (p == null || p != g) continue;
    usedGallery.add(c.gallery.id);
    out.add(c);
  }
  return out;
}

/// Bytes that removing the gallery side of [matches] frees.
int bytesFreed(List<DuplicateMatch> matches) {
  final seen = <int>{};
  var total = 0;
  for (final m in matches) {
    if (seen.add(m.gallery.id)) total += m.gallery.size;
  }
  return total;
}

/// "1.4 GB", "350 MB", "12 KB".
String formatBytes(int bytes) {
  const kb = 1024;
  const mb = kb * 1024;
  const gb = mb * 1024;
  if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(1)} GB';
  if (bytes >= mb) return '${(bytes / mb).round()} MB';
  if (bytes >= kb) return '${(bytes / kb).round()} KB';
  return '$bytes B';
}

/// The timestamp of a file named `<13 digit ms><ext>`, else null.
int? timestampFromFileName(String name) {
  final dot = name.lastIndexOf('.');
  final base = dot > 0 ? name.substring(0, dot) : name;
  if (!RegExp(r'^\d{10,16}$').hasMatch(base)) return null;
  return int.tryParse(base);
}

/// Photos added to the phone less than this long ago are never moved or
/// deleted by AgeLapse: a backup app may not have saved them yet (G3).
const Duration kRecentPhotoBackupWindow = Duration(days: 3);

/// Whether a photo first seen by MediaStore at [dateAddedMs] is still inside
/// [kRecentPhotoBackupWindow] at [nowMs]. An unknown or future date counts as
/// recent, so the safe path is taken.
bool isRecentForBackup(int? dateAddedMs, int nowMs) {
  if (dateAddedMs == null || dateAddedMs <= 0) return true;
  final age = nowMs - dateAddedMs;
  return age < 0 || age < kRecentPhotoBackupWindow.inMilliseconds;
}

/// The remembered answer to "move or copy" for gallery imports into shared
/// projects (`import_move_choice`).
enum ImportMoveChoice {
  ask,
  move,
  copy;

  static ImportMoveChoice parse(String? value) {
    switch ((value ?? '').trim()) {
      case 'move':
        return ImportMoveChoice.move;
      case 'copy':
        return ImportMoveChoice.copy;
      default:
        return ImportMoveChoice.ask;
    }
  }

  String get value => name;

  /// Whether the G1 dialog must be shown before an import.
  bool get needsDialog => this == ImportMoveChoice.ask;

  /// The stored choice after the dialog was answered with [move].
  ImportMoveChoice afterDialog({required bool move, required bool remember}) {
    if (!remember) return this;
    return move ? ImportMoveChoice.move : ImportMoveChoice.copy;
  }
}

/// A photo picked from the gallery for import.
class PickedMedia {
  final int id;
  final int? dateAddedMs;

  /// MediaStore `RELATIVE_PATH` of the photo, when known.
  final String? relativePath;

  /// File size in bytes and absolute path, when known.
  final int? size;
  final String? path;

  const PickedMedia(
    this.id,
    this.dateAddedMs, {
    this.relativePath,
    this.size,
    this.path,
  });
}

/// The size part of a `size:sha256` photo fingerprint, or null.
int? fingerprintSize(String fingerprint) {
  final i = fingerprint.indexOf(':');
  return i <= 0 ? null : int.tryParse(fingerprint.substring(0, i));
}

/// Picked photos that may already be in the project: those whose size equals
/// the size of one of the project's [fingerprints]. Only these need hashing;
/// a photo of any other size cannot match.
List<PickedMedia> duplicateCandidates(
  List<PickedMedia> picked,
  Set<String> fingerprints,
) {
  final sizes = {for (final f in fingerprints) ?fingerprintSize(f)};
  return [
    for (final p in picked)
      if (p.size != null && p.path != null && sizes.contains(p.size)) p,
  ];
}

/// MediaStore `RELATIVE_PATH` prefix of the AgeLapse album.
const String sharedRelativeRoot = 'Pictures/AgeLapse/';

/// True when a gallery photo is already in an AgeLapse project folder, so an
/// import must not move it out of the project that holds it.
bool isInAgeLapseAlbum(String? relativePath) =>
    relativePath != null &&
    relativePath.toLowerCase().startsWith(sharedRelativeRoot.toLowerCase());

/// Which picked photos are moved and which are copied.
class ImportPlan {
  /// Photos to move (after consent).
  final List<int> moveIds;

  /// Photos copied although the user chose move, because they are recent.
  final List<int> recentCopyIds;

  /// Photos copied because they are already in Pictures/AgeLapse (another
  /// project's folder, or this one's).
  final List<int> albumCopyIds;

  /// Photos already in the project (same fingerprint): the import skips them,
  /// so they are neither moved nor part of the consent request.
  final List<int> duplicateIds;

  const ImportPlan(
    this.moveIds,
    this.recentCopyIds, [
    this.albumCopyIds = const [],
    this.duplicateIds = const [],
  ]);

  static const ImportPlan copyAll = ImportPlan([], []);
}

/// Splits [picked] for an import where the user chose [move]. Recent photos
/// (see [isRecentForBackup]) and photos already in the AgeLapse album (see
/// [isInAgeLapseAlbum]) are always copied. Photos in [alreadyInProject] are
/// duplicates the import will skip: never moved, never asked about. With
/// [move] false nothing is moved.
ImportPlan planImport({
  required bool move,
  required List<PickedMedia> picked,
  required int nowMs,
  Set<int> alreadyInProject = const {},
}) {
  if (!move) return ImportPlan.copyAll;
  final moveIds = <int>[];
  final recent = <int>[];
  final album = <int>[];
  final dupes = <int>[];
  for (final p in picked) {
    if (alreadyInProject.contains(p.id)) {
      dupes.add(p.id);
    } else if (isInAgeLapseAlbum(p.relativePath)) {
      album.add(p.id);
    } else if (isRecentForBackup(p.dateAddedMs, nowMs)) {
      recent.add(p.id);
    } else {
      moveIds.add(p.id);
    }
  }
  return ImportPlan(moveIds, recent, album, dupes);
}

/// Duplicate matches whose gallery copy may be deleted now: recent gallery
/// photos are left for the backup app.
List<DuplicateMatch> withoutRecentGalleryCopies(
  List<DuplicateMatch> matches,
  int nowMs,
) => [
  for (final m in matches)
    if (!isRecentForBackup(m.gallery.dateAddedMs, nowMs)) m,
];

/// Snackbar text after an import that moved photos (G2), or null when no
/// photo was moved.
/// After a gallery import: originals that were moved into the folder but
/// did not match the photo, now kept aside there under their own names.
/// Null when there are none.
String? movedAsideMessage(List<String> paths, String folderDisplay) {
  if (paths.isEmpty) return null;
  final names = paths.map((e) => e.split('/').last).join(', ');
  return paths.length == 1
      ? 'One original changed while it was moved, so the project uses a '
            'copy. The original is kept in $folderDisplay as $names.'
      : '${paths.length} originals changed while they were moved, so the '
            'project uses copies. The originals are kept in $folderDisplay '
            'as $names.';
}

String? moveImportMessage({required int moved, required int copied}) {
  if (moved <= 0) return null;
  final noun = moved == 1 ? 'photo' : 'photos';
  final extra = copied > 0 ? ' ($copied copied)' : '';
  return 'Moved $moved $noun to the AgeLapse album$extra.';
}

/// Photos of a project that are not where its mode says they should be:
/// after a partial move (some photos failed), or a capture whose placement in
/// Pictures failed. In shared mode those are project photos still inside the
/// app ([internalNames]); in internal mode, project photos still in the
/// shared folder ([sharedNames]). [projectNames] are the `<ts><ext>` names
/// of every photo of the project (trash included), so files in the folder
/// that are not project photos never count. Settings offers "Retry moving
/// photos" when this is above zero. In shared mode a photo in the trash
/// ([trashedNames]) is kept inside the app on purpose and never counts.
int photosLeftBehind({
  required PhotoStorageMode mode,
  required Iterable<String> projectNames,
  required Set<String> internalNames,
  required Set<String> sharedNames,
  Set<String> trashedNames = const {},
}) {
  final shared = mode == PhotoStorageMode.shared;
  final where = shared ? internalNames : sharedNames;
  var n = 0;
  for (final name in projectNames) {
    if (shared && trashedNames.contains(name)) continue;
    if (where.contains(name)) n++;
  }
  return n;
}

// ------------------------------------------------------------ R: adopt files

/// How the files of a project folder found outside AgeLapse are added to
/// the project (restore after a reinstall, or files added to the folder).
class AdoptPlan {
  /// Already named `<timestamp><ext>` with a timestamp no photo uses: the
  /// file becomes the photo as it is, so no rename and, on Android 11+, no
  /// consent dialog even for a file AgeLapse does not own.
  final List<String> asIs;

  /// Other images: renamed to `<timestamp><ext>` when added, which needs
  /// one consent dialog on Android 11+ for files AgeLapse does not own.
  final List<String> rename;

  /// Hidden files, non-images and names the project already uses.
  final int skipped;

  const AdoptPlan(this.asIs, this.rename, this.skipped);

  List<String> get all => [...asIs, ...rename];

  bool get isEmpty => asIs.isEmpty && rename.isEmpty;
}

/// Sorts the files [names] of a project folder for adoption. [knownNames]
/// are the file names of the project's photos (trashed ones too): those
/// files are already in the project. The import names a photo after its
/// timestamp with the extension in lower case and moves a timestamp that is
/// taken up by one, so only the first file per free timestamp, with a lower
/// case extension, keeps its name.
AdoptPlan planAdopt(
  Iterable<String> names, {
  Set<String> knownNames = const {},
}) {
  final usedTs = <int>{for (final n in knownNames) ?timestampFromFileName(n)};
  final asIs = <String>[];
  final rename = <String>[];
  var skipped = 0;
  final sorted = names.toList()..sort();
  for (final n in sorted) {
    if (n.startsWith('.') || !looksLikeImageName(n) || knownNames.contains(n)) {
      skipped++;
      continue;
    }
    final ts = timestampFromFileName(n);
    final ext = n.substring(n.lastIndexOf('.'));
    if (ts != null && ts > 0 && ext == ext.toLowerCase() && usedTs.add(ts)) {
      asIs.add(n);
    } else {
      rename.add(n);
    }
  }
  return AdoptPlan(asIs, rename, skipped);
}

/// R: the folder under Pictures/AgeLapse that a new project named
/// [projectName] can take over: the one its name maps to, when it exists on
/// disk ([onDisk]) and no other project uses it ([usedByOthers]). Shared
/// storage ignores case, so names are compared ignoring case.
String? matchRestorableFolder(
  String projectName,
  Iterable<String> onDisk,
  Iterable<String> usedByOthers,
) {
  final want = PhotoFolderName.sanitize(projectName).toLowerCase();
  if (PhotoFolderName.takenFrom(usedByOthers)(want)) return null;
  for (final f in onDisk) {
    if (f.toLowerCase() == want) return f;
  }
  return null;
}

// ------------------------------------------------------------ ownership

/// How much of Pictures the app can read right now.
enum ReadAccess {
  /// Every image (READ_MEDIA_IMAGES with its app op allowed on Android 13+,
  /// READ_EXTERNAL_STORAGE before).
  full,

  /// Android 14 "Select photos": only the chosen images of other apps.
  partial,

  /// No read permission: only the files this install owns.
  none;

  static ReadAccess parse(String? v) => switch (v) {
    'full' => ReadAccess.full,
    'partial' => ReadAccess.partial,
    _ => ReadAccess.none,
  };
}

/// Owner of each file in a project's shared folder, as last seen: true for a
/// file this install created (MediaStore OWNER_PACKAGE_NAME is AgeLapse),
/// false for one another app owns (a photo moved in from the gallery, any
/// file after a reinstall). Stored as JSON `{"<name>": true|false}` next to
/// the sizes, so ownership is still known for a file the app cannot see
/// (Android 14 "Select photos", read permission revoked). A file that is
/// missing from the map has unknown ownership. A broken or foreign file
/// reads as empty: nothing is known, which is the safe side.
Map<String, bool> decodeOwnership(String? json) {
  if (json == null || json.isEmpty) return {};
  try {
    final m = jsonDecode(json);
    if (m is! Map) return {};
    return {
      for (final e in m.entries)
        if (e.key is String && e.value is bool)
          e.key as String: e.value as bool,
    };
  } catch (_) {
    return {};
  }
}

String encodeOwnership(Map<String, bool> owners) => jsonEncode(owners);

/// Version of the stamped ownership file ([encodeOwnershipFile]).
const int ownershipFileVersion = 2;

/// What AgeLapse knows about the files in a project's shared folder: their
/// [owners] (see [decodeOwnership]) and the names it [placed] there itself
/// (a new photo copied in, a gallery photo moved in by a Move import, a
/// photo moved there by a migration). Only placed names and the project's
/// photo rows are the project's files when it is deleted with "Delete
/// photos"; a file merely seen in the folder is not.
class OwnershipState {
  final Map<String, bool> owners;
  final Set<String> placed;

  const OwnershipState(this.owners, this.placed);

  static const empty = OwnershipState({}, {});
}

/// The ownership file as stored: the owner map and the placed names with the
/// install it was written by ([installId], which changes on every install of
/// the app, on this phone or another) and the Android version it was
/// written on.
///
/// What a file says about owners is only true for the install that wrote
/// it: after a reinstall, or a backup restored or moved to a new phone,
/// "owned" files belong to an install that is gone. [decodeOwnershipFile]
/// drops such a file.
String encodeOwnershipFile({
  required String installId,
  required int sdkInt,
  required Map<String, bool> owners,
  Set<String> placed = const {},
}) => jsonEncode({
  'v': ownershipFileVersion,
  'install': installId,
  'sdk': sdkInt,
  'owners': owners,
  'placed': placed.toList()..sort(),
});

/// Reads an ownership file written by [encodeOwnershipFile]. Returns empty
/// (nothing known, the safe side) for a broken file, a file of an older
/// format (the plain map, which carries no install), a file written by
/// another install, or when [installId] is unknown (empty). Owners written
/// before Android 11 ([sdkInt] < 30) are dropped once the phone runs 11 or
/// later: Android 10 does not tell owners, so they were never sure (the
/// placed names stay: who put a file there does not depend on it).
OwnershipState decodeOwnershipFile(
  String? json, {
  required String installId,
  required int sdkInt,
}) {
  if (json == null || json.isEmpty || installId.isEmpty) {
    return OwnershipState.empty;
  }
  try {
    final m = jsonDecode(json);
    if (m is! Map || m['v'] != ownershipFileVersion) {
      return OwnershipState.empty;
    }
    if (m['install'] != installId) return OwnershipState.empty;
    final writtenOn = m['sdk'];
    if (writtenOn is! int) return OwnershipState.empty;
    final placedRaw = m['placed'];
    final placed = <String>{
      if (placedRaw is List)
        for (final n in placedRaw)
          if (n is String) n,
    };
    final owners = writtenOn < 30 && sdkInt >= 30
        ? <String, bool>{}
        : decodeOwnership(jsonEncode(m['owners']));
    return OwnershipState(owners, placed);
  } catch (_) {
    return OwnershipState.empty;
  }
}

/// Ownership after a listing: [visible] files tell their owner for sure and
/// win; [known] entries for files not visible now stay as they were (an
/// invisible file may still be there).
Map<String, bool> mergeOwnership(
  Map<String, bool> known,
  Iterable<FolderFile> visible,
) => {...known, for (final f in visible) f.name: f.owned};

/// Names known for sure to be files this install owns. Unknown ownership is
/// not owned: an owned file is always visible to the app, so only for these
/// does "not in the listing" mean "gone".
Set<String> ownershipConfirmed(Map<String, bool> owners) => {
  for (final e in owners.entries)
    if (e.value) e.key,
};

/// Whether a missing-file check can trust that an invisible file is gone.
/// With [ReadAccess.full] every file is visible; otherwise only owned ones.
bool scanAccessLimited(ReadAccess access) => access != ReadAccess.full;

/// Names among [names] whose ownership is not confirmed (false or unknown):
/// the files that only read access lets the app see and move.
List<String> notConfirmedOwned(
  Iterable<String> names,
  Map<String, bool> owners,
) => [
  for (final n in names)
    if (owners[n] != true) n,
];

/// Whether moving [sharedNames] out of a shared folder (to app storage, or
/// to the folder of a new name) needs more read access than [access]. A
/// photo another app owns is invisible without full access and would be
/// taken for missing and dropped. Photos confirmed owned are always visible
/// through MediaStore; Android 10 (no MediaStore writes) sees nothing
/// without the storage permission.
bool moveNeedsReadAccess({
  required List<String> sharedNames,
  required Map<String, bool> owners,
  required ReadAccess access,
  required bool usesMediaStore,
}) {
  if (sharedNames.isEmpty || access == ReadAccess.full) return false;
  if (!usesMediaStore) return true;
  return notConfirmedOwned(sharedNames, owners).isNotEmpty;
}
// ------------------------------------------------------------ trash consent

/// After the trash consent dialog for not-owned gallery files, whatever the
/// dialog reported: the files on disk decide. [stillThere] is true when the
/// shared file still exists, [internalExists] when the copy in app storage
/// does.
///
/// The internal copy is never dropped here: it stays until the photo leaves
/// the trash (permanent delete removes both copies, a restore keeps one), so
/// an approval that lands late (after the result was lost, or one Android
/// carries out after AgeLapse stopped waiting) can never take the only copy.
enum TrashFlushDecision {
  /// Declined: the photo stays in Pictures; the internal copy is kept too.
  keepBoth,

  /// Declined, and the internal copy is gone: the shared file is the only
  /// one, and stays.
  keepShared,

  /// Approved: the internal copy is now the photo's file.
  keepInternal,

  /// Both gone: nothing left to keep (logged).
  lost,
}

TrashFlushDecision decideTrashFlush({
  required bool stillThere,
  required bool internalExists,
}) {
  if (stillThere) {
    return internalExists
        ? TrashFlushDecision.keepBoth
        : TrashFlushDecision.keepShared;
  }
  return internalExists
      ? TrashFlushDecision.keepInternal
      : TrashFlushDecision.lost;
}

/// A trashed photo whose gallery file waits for the consent dialog.
class PendingTrash {
  final String path;
  final int projectId;

  /// Its copy in app storage.
  final String internal;

  const PendingTrash(this.path, this.projectId, this.internal);
}

/// Trashed photos collected for one consent dialog. Each entry keeps the
/// project it came from, so a dialog that covers deletes in two projects
/// updates each one's own state.
class TrashQueue {
  final Map<String, PendingTrash> _byPath = {};

  void add(String path, {required int projectId, required String internal}) =>
      _byPath[path] = PendingTrash(path, projectId, internal);

  bool get isEmpty => _byPath.isEmpty;

  /// File names of [projectId]'s photos waiting for their dialog.
  Set<String> namesFor(int projectId) => {
    for (final e in _byPath.values)
      if (e.projectId == projectId) p.basename(e.path),
  };

  /// Everything queued, in order, and an empty queue.
  List<PendingTrash> drain() {
    final out = _byPath.values.toList();
    _byPath.clear();
    return out;
  }

  /// Takes out the entries of photo [name] of [projectId] (it was restored
  /// before its dialog came up). Returns them.
  List<PendingTrash> removeFor(int projectId, String name) {
    final out = [
      for (final e in _byPath.values)
        if (e.projectId == projectId && p.basename(e.path) == name) e,
    ];
    for (final e in out) {
      _byPath.remove(e.path);
    }
    return out;
  }
}

// ------------------------------------------------------------ project delete

/// Files to delete from a project's shared folder when the project is
/// deleted with "Delete photos": only names the project knows ([dbNames]:
/// its photo rows, trash included; [recordedNames]: files AgeLapse placed
/// in the folder itself, see [OwnershipState.placed]), and only those still
/// in the folder. Anything else in the folder (a file the user or another
/// app put there, even one AgeLapse listed or measured) stays.
List<String> projectFilesToDelete({
  required Iterable<String> inFolder,
  required Set<String> dbNames,
  required Set<String> recordedNames,
}) => [
  for (final n in inFolder)
    if (dbNames.contains(n) || recordedNames.contains(n)) n,
]..sort();

/// Delete-photos dialog body for a project delete. [others] is the number
/// of files in the folder that are not the project's; they stay, and so
/// does the folder.
String deleteSharedPhotosBody(
  int others, {
  bool twoFolders = false,
  int appOnly = 0,
}) {
  const base =
      "This project's photos are in your gallery, in the AgeLapse album. "
      'Keep them to have them in your gallery, and to use them again if '
      'you make a project with the same name.';
  final parts = [base];
  if (twoFolders) {
    parts.add(
      'Moving them to a new folder did not finish, so they are in two '
      'folders. Your choice applies to both.',
    );
  }
  if (appOnly > 0) {
    final what = appOnly == 1
        ? "1 of this project's photos is"
        : "$appOnly of this project's photos are";
    parts.add(
      '$what only in AgeLapse, not in your gallery, and '
      '${appOnly == 1 ? 'is' : 'are'} deleted with the project either way.',
    );
  }
  if (others > 0) {
    final where = twoFolders ? 'the folders' : 'the folder';
    final what = others == 1
        ? '1 other file in $where is not part of this project'
        : '$others other files in $where are not part of this project';
    final stays = others == 1 ? 'It stays' : 'They stay';
    parts.add(
      '$what. $stays either way, and so does '
      '${twoFolders ? 'its folder' : 'the folder'}.',
    );
  }
  return parts.join('\n\n');
}

// ------------------------------------------------------------ placement

/// Keeps a new photo's placement and a migration start of the same project
/// apart. A placement checks the storage mode and then copies the file,
/// which takes a while; a migration that started in between would list the
/// folder without the new file and leave it behind. So the mode check and
/// the placement run under a per-project lock, and a migration takes the
/// same lock to mark itself running: it waits for a placement in progress,
/// and every placement after that sees it running and keeps the photo
/// internal (the migration's own listing picks it up).
class PlacementGate {
  final Map<int, AsyncMutex> _locks = {};
  final Set<int> _running = {};

  AsyncMutex _lock(int projectId) =>
      _locks.putIfAbsent(projectId, AsyncMutex.new);

  bool isMigrating(int projectId) => _running.contains(projectId);

  bool get anyMigrating => _running.isNotEmpty;

  /// Marks a migration of [projectId] running, after any placement in
  /// progress. False when one is already running.
  Future<bool> startMigration(int projectId) =>
      _lock(projectId).protect(() async => _running.add(projectId));

  void endMigration(int projectId) => _running.remove(projectId);

  /// Runs [place] with the mode check and the placement as one step: no
  /// migration of [projectId] starts until it is done. [migrating] tells
  /// [place] whether one is running (then it keeps the photo internal).
  Future<T> place<T>(int projectId, Future<T> Function(bool migrating) place) =>
      _lock(projectId).protect(() => place(_running.contains(projectId)));

  void clear() {
    _running.clear();
    _locks.clear();
  }
}
