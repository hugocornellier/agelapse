# Android shared photo storage

Status: design for 2.9.0 (GitHub issue #29). Android only.

## Problem

Every import or capture copies the source photo into app-private storage
(`<app docs>/<projectId>/photos_raw/<timestamp><ext>`). On Android the app grows
to many GB, the photos are invisible to the phone gallery and to backup apps,
and they are lost when the app is uninstalled or its data is cleared.

## What changes

A per-project Android setting, **Store photos in Pictures/AgeLapse**, moves the
project's source photos (the `photos_raw` files only) to
`Pictures/AgeLapse/<Project folder>/` on the primary shared volume
(`/storage/emulated/0`). There is exactly one copy of each source photo. AgeLapse
reads it from there; the gallery and backup apps see it.

Everything else stays internal: stabilized images, thumbnails, the database,
videos, watermark, exports, the transform cache, logs.

- Default for existing projects: off. They migrate only when the user turns the
  setting on.
- Default for new projects: one constant,
  `kSharedPhotoStorageDefaultForNewProjects` in
  `lib/services/shared_photo_storage.dart`. It ships as `false` in 2.9.0 (see
  "Open questions").
- iOS: out of scope, setting hidden. Desktop: unchanged, setting hidden.
- `MANAGE_EXTERNAL_STORAGE` is never requested.

## Building blocks

### One resolver

`DirUtils.getRawPhotoPathFromTimestampAndProjectId` stays the single entry point
for "where is this photo's source file". It now asks
`SharedPhotoStorage.instance.resolveRawPath(projectId, timestamp, ext)`:

- Project mode `internal`: `<project>/photos_raw/<ts><ext>` (unchanged).
- Project mode `shared`: `<Pictures>/AgeLapse/<folder>/<ts><ext>`.
- Exceptions: a per-project in-memory set of timestamps whose file lives in the
  *other* location (a photo that failed to move, or a migration that is half
  done). It is rebuilt from a directory listing of the other location when the
  project is loaded and updated as each photo moves, so the resolver never has
  to probe the disk per photo.

`DirUtils.getRawPhotoDirPath` keeps its meaning (the internal directory). It is
the write staging area for new captures and imports and the internal location.
The few callers that built a raw path by hand from it (stabilization
re-stabilize, camera capture, project thumbnail fallback, extension repair) now
go through the resolver.

Code that guessed "is this a raw path" or derived the thumbnail path from a raw
path by string replacement (`contains('photos_raw')`,
`replaceAll(photosRawDirname, thumbnailDirname)`, `contains('stabilized')`) now
uses `DirUtils.isRawPhotoPath(path)` and
`DirUtils.thumbnailPathForRaw(rawPath)`, which also understand shared paths. A
project folder named "Stabilized" can no longer confuse them because the checks
look at the path relative to the known roots, not at substrings.

On iOS, desktop and in tests `SharedPhotoStorage` is inert: every project is
`internal` and the resolver returns exactly what it returned before.

### Settings (per project, `setting` table)

| key | values | default |
| --- | --- | --- |
| `photo_storage_mode` | `internal` or `shared` | `internal` |
| `photo_storage_folder` | folder name under `Pictures/AgeLapse`, empty if never enabled | `` |

The folder name is chosen once, when the setting is first turned on, and only
changes on rename. It is kept after the setting is turned off so photos left
behind can still be found.

### Native side: one Kotlin channel

`com.hugocornellier.agelapse/shared_photos` in `MainActivity.kt`:

| method | API 28 and 29 | API 30+ |
| --- | --- | --- |
| `getInfo` | sdkInt, Pictures root path | same |
| `copyIn(src, folder, name, dateTakenMs)` | `File` copy to a hidden temp name, `renameTo`, `setLastModified`, `MediaScannerConnection.scanFile` | `MediaStore.Images` insert with `RELATIVE_PATH`, `DISPLAY_NAME`, `MIME_TYPE`, `DATE_TAKEN`, `IS_PENDING=1`; stream copy; `IS_PENDING=0` |
| `delete(paths)` | `File.delete` + scan | `ContentResolver.delete` for rows we own; `createDeleteRequest` consent for the rest |
| `moveToFolder(paths, folder)` | `File.renameTo` + scan of old and new path | update `RELATIVE_PATH` for owned rows; `createWriteRequest` consent first for the rest |
| `listFolder(folder)` | directory listing (name, size, mtime) | MediaStore query on `RELATIVE_PATH` (name, size, mtime, owner, pending) |
| `requestWriteAccess(paths)` | not needed | `createWriteRequest` |
| `freeBytes` | `StatFs` on the primary volume | same |

Why our own channel and not the existing plugins:

- `saver_gallery` copies into the gallery but does not return the destination
  path, cannot delete or move, and always creates a new file name.
- `photo_manager` (pulled in by `wechat_assets_picker`) can save and delete, but
  its delete always shows a system consent dialog on API 30+, even for files the
  app owns. It cannot change `RELATIVE_PATH` and does not handle pending rows.
- The channel is about 300 lines of Kotlin with no new dependency, and gives us
  the destination path back, silent deletion of our own files, the folder move,
  and control of `IS_PENDING` and `DATE_TAKEN`.

Reads never go through the channel: every Dart reader (stabilizer, decoders,
thumbnails, export) keeps using plain file paths. That works for files the app
owns on API 30+ (FUSE), and on API 28 and 29 with the storage permission.

## Android versions

minSdk is 28.

- **API 28 (Android 9)**: no scoped storage. Needs `WRITE_EXTERNAL_STORAGE`
  (already in the manifest). Turning the setting on requests it; if it is denied
  the setting stays off and the user is told why. Files are written with `File`
  and announced to the gallery with `MediaScannerConnection.scanFile`.
- **API 29 (Android 10)**: scoped storage exists but the manifest now sets
  `android:requestLegacyExternalStorage="true"`, which Android 10 honors for any
  target SDK. With the storage permission the app uses the same `File` path as on
  API 28. Without it, the setting is unavailable (same message as API 28).
- **API 30+ (Android 11+)**: `requestLegacyExternalStorage` is ignored. Writes go
  through MediaStore, so the app owns every file it creates and needs no
  permission to read, write or delete its own files by path (FUSE).
- **API 33+ (Android 13+)**: reading files the app does *not* own (after a
  reinstall or "clear data", or files another app added) needs
  `READ_MEDIA_IMAGES`. It is requested only in the restore flow and when the
  folder scan finds files it cannot read.
- **API 34+ (Android 14+)**: partial photo access
  (`READ_MEDIA_VISUAL_USER_SELECTED`). If the user picks "Select photos", only
  the chosen files are visible. The restore flow detects this (the permission is
  granted but `READ_MEDIA_IMAGES` is not) and asks for "Allow all" with an
  explanation; it does not import a partial project silently.

## Migration (both directions)

`SharedPhotoStorage.migrate(projectId, toShared: true|false)`.

### Preconditions

- Refused while `StabilizationService.isActive`, a video compile, an import, a
  linked-folder sync, an export, or any other `UserDataJobs` job runs. The user
  is asked to wait and try again.
- While a migration runs it is itself a `UserDataJobs` job, so the updater and
  every other writer see the app as busy; `StabilizationService.startStabilization`
  returns early while `SharedPhotoStorage.isMigrating(projectId)` is true;
  capture and import wait on the same flag.
- Free space check up front:
  - to shared: free bytes on the primary volume must be at least the largest
    photo plus a 200 MB reserve (the internal copy is deleted after each photo,
    so space need is one photo at a time; app-private storage and Pictures are
    on the same volume).
  - to internal: free bytes must be at least the sum of all source photos plus
    200 MB, because in this direction the user may not own the shared copies any
    more and deletion can be refused, so worst case both copies exist.
  If the check fails, nothing starts and the dialog shows how much is needed.
- API 28/29: storage permission granted (see above).

### Steps per photo

All photos of the project are processed, including soft-deleted ones (Recently
Deleted) so a restore still finds its file.

1. Journal `start <ts>`.
2. Copy source to destination (shared: `copyIn`; internal: `File.copy`).
   Modified time is preserved (`setLastModified`), and on the shared side
   `DATE_TAKEN` is set from the photo timestamp.
3. Verify: size equal and SHA-256 equal (read back from the destination path).
4. Journal `copied <ts>`.
5. Update the exception set (the resolver now returns the destination).
6. Delete the source.
7. Journal `done <ts>`.

A photo that fails at 2 or 3 is journaled `failed <ts> <reason>`, the bad copy
is deleted, and the source stays where it is. It is never deleted before a
verified copy exists. The resolver keeps pointing at the source.

When the last photo is processed, `photo_storage_mode` is set to the target
mode and the journal is deleted. Failed photos remain in the old location as
exceptions; the resolver still finds them; the settings page shows "N photos
could not be moved" with a Retry button that simply runs the migration again
(it is idempotent: photos already in the destination are skipped).

### Journal and resume

- File: `<app docs>/<projectId>/photo_storage_migration.log`, internal storage
  (a text file cannot live in `Pictures` on API 30+, and it must survive while
  the shared folder is changing).
- First line is a JSON header: version, direction, folder, start time. Then one
  line per event, appended and flushed (`FileMode.append`, `flush: true`), so a
  kill or power loss loses at most the last line.
- Resume: on app start (`main.dart`) and when a project is opened
  (`MainNavigation`, before stabilization starts) the journal is read. If one
  exists the migration resumes with a progress dialog before anything else
  touches the project. For each photo the last event decides:
  - none: process normally. If the destination already exists with the same
    size and hash (a copy finished but was not journaled, or the photo was
    already there), it is adopted. If it exists with different content, it is
    not ours to overwrite: the photo is marked failed with "name in use".
  - `start`: the copy may be partial; delete the destination copy and redo.
  - `copied`: verify again, then delete the source.
  - `done` / `failed`: skip (a manual Retry clears `failed`).
- Rollback: cancelling a migration (Cancel button, or the user turns the
  setting back before it finished) runs the reverse migration for every photo
  already `copied` or `done`, using the same engine with direction swapped.
  Nothing is lost either way because every step is copy, verify, delete.

### Progress and UI

A modal progress dialog (photo n of N, current file, Cancel). It cannot be
dismissed by back or tap outside. The screen is kept on (`wakelock_plus` is
already a dependency) while it runs.

## Captures and imports in shared mode

Both write the file to the internal `photos_raw` staging directory exactly as
today (rotation, mirroring, AVIF conversion and modified-time preservation are
unchanged), then `SharedPhotoStorage.placeNewPhoto` copies it into the shared
folder, verifies, and deletes the staging copy *before* the thumbnail,
fingerprint and database insert use the path. If placement fails (no space,
MediaStore refused the mime type, name in use), the photo stays internal as an
exception and is retried by the next migration Retry. The import is never
failed because of placement.

Zip import goes through the same import path, so it is covered.

## Ownership after uninstall, reinstall or "clear data"

Files in `Pictures/AgeLapse` survive uninstall. After a reinstall or "clear
data" the new install does not own them (MediaStore `OWNER_PACKAGE_NAME` is
cleared on uninstall).

- **Restore a project**: the create-project sheet on Android shows "Restore from
  Pictures/AgeLapse" when that folder has subfolders not used by any project. The
  user picks a folder; AgeLapse requests read access (see API 33/34 above),
  creates a project in shared mode bound to that folder, and adopts the files in
  place: files named `<timestamp><ext>` keep their timestamp, other images get
  their timestamp from EXIF like a normal import. No copy is made. Thumbnails and
  stabilization are rebuilt as for an import.
- **Writing or deleting non-owned files**: delete and move go through
  `createDeleteRequest` / `createWriteRequest`, which shows one system consent
  dialog per batch. If the user declines, the operation is reported as not done
  and the files are left as they are.
- **Enabling the setting when the folder already has files**: AgeLapse never
  merges into an existing folder. The folder name gets a suffix (" (2)", " (3)")
  until it is unused on disk and by every other project. Adopting an existing
  folder is what the restore flow is for.

## Project names and folders

- Sanitize: remove `/ \ : * ? " < > |`, control characters and leading or
  trailing dots and spaces; collapse runs of spaces; an empty result becomes
  "Project". Unicode letters, emoji and spaces are kept (FAT-style restrictions
  do not apply to the emulated primary volume, which is ext4/f2fs behind FUSE).
- Length: at most 100 UTF-8 bytes for the folder name, cut on a character
  boundary (path components are limited to 255 bytes; this leaves room for the
  " (n)" suffix and keeps paths readable).
- Duplicates: two projects named "Baby" get `Baby` and `Baby (2)`.
- Rename: when a shared project is renamed, its photos are moved to the folder
  for the new name with `moveToFolder` (a `RELATIVE_PATH` update on API 30+,
  `File.renameTo` on 28/29). It is a migration with direction "move", journaled
  and resumable the same way; the resolver reads both folders until it
  finishes. If the new folder name is taken, it gets a suffix. If moving is
  refused (non-owned files and the user declines consent), the project keeps
  its old folder name and the rename of the project itself still happens.
- Delete project: for a shared project the delete dialog asks whether to keep
  the photos in `Pictures/AgeLapse/<folder>` (default: keep) or delete them too.
  Keeping them leaves a folder the restore flow can adopt later.

## Changes made outside AgeLapse

On project open and on app resume, a shared project's folder is listed once
(`listFolder`) and compared with the database (`SharedPhotoStorage.scanFolder`,
pure Dart, unit tested):

- **Photo deleted in the gallery**: listed as missing. Nothing crashes: the
  gallery shows the internal thumbnail; opening the full photo shows the
  existing "could not load" state; stabilization marks it failed. A dialog offers
  "Remove N missing photos from the project" (removes rows, thumbnails and
  stabilized output) or "Keep" (asked again next time something changes).
- **Google Photos "Free up space"**: removes the local file, so it looks exactly
  like a gallery delete and is handled the same way. The dialog text mentions it.
  AgeLapse cannot read photos that exist only in the cloud.
- **Photo edited or rotated in another app**: detected by a size change against
  `imageLength` recorded at import. The stabilized output and thumbnail of those
  photos are reset so they are rebuilt from the edited file on the next
  stabilization pass. (A same-size edit is not detected; this is noted as a
  limit.)
- **Photos added to the folder by the user**: images in the folder whose name is
  not a known photo are offered for import ("Import N new photos found in
  Pictures/AgeLapse/<folder>"). Import adopts them in place as in the restore
  flow, keeping the file where it is. Declined files are remembered so the user
  is not asked again.

## Filenames and metadata

- The file name stays `<timestamp><ext>` with a lower-case extension. Much of the
  app derives the timestamp from the basename, so this is not negotiable.
- Collisions: MediaStore silently renames on a name clash ("x (1).jpg"). After
  `copyIn` the channel checks the final display name; if it differs, the new row
  is deleted and the photo is reported as "name in use" (kept internal), unless
  the existing file has the same content, in which case it is adopted.
- `DATE_TAKEN` is set from the photo timestamp so the gallery sorts it by when
  it was taken, not when it was moved. `IS_PENDING` hides the file while it is
  being written (API 30+); a stale pending row from a killed copy is removed by
  the next `copyIn` of the same name and expires on its own after 7 days.
- EXIF is untouched (bytes are copied verbatim, verified by hash). Modified time
  is preserved with `setLastModified`.
- Mime type from the extension: jpg/jpeg `image/jpeg`, png `image/png`, webp
  `image/webp`, heic/heif `image/heic`/`image/heif`, avif `image/avif`, dng
  `image/x-adobe-dng`, tif/tiff `image/tiff`, other RAW formats their
  `image/x-...` type from `MimeTypeMap`, unknown `image/*`. If MediaStore still
  refuses the type, the photo stays internal (exception) and is counted.

## Interactions with other features

- **Save to camera roll**: the copy it makes would be a duplicate. For shared
  projects it is skipped, and the switch shows "Not needed: this project's photos
  are already in Pictures/AgeLapse".
- **Zip export**: reads raw files by the resolved path, so it works unchanged.
- **Zip import**: goes through the normal import path, covered above.
- **Desktop linked-source sync**: desktop only; no interaction.
- **`raw_photo_extension_repair`**: only touches the internal `photos_raw`
  directory. In shared mode new files are always written with a lower-case
  extension, so there is nothing to repair there.
- **In-app delete (to Recently Deleted)**: the source file is moved back to
  internal storage so it disappears from the gallery while in the trash; Restore
  places it in the shared folder again. If the move is not possible (non-owned
  file), it stays where it is. Permanent delete removes the shared file through
  the channel (consent dialog only for non-owned files).
- **`.nomedia`**: not used. The point is for the photos to be visible.
- **SD card**: only the primary volume (`MediaStore.VOLUME_EXTERNAL_PRIMARY`).
- **Android Auto Backup**: unchanged. It covers app-private files up to its 25 MB
  quota, which AgeLapse exceeds with photos anyway. Photos in Pictures are
  backed up by the user's photo backup app instead, which is the point of the
  feature.
- **Change photo date**: renames the raw file. In shared mode the rename goes
  through the same move helper (own files rename via FUSE on API 30+).

## Performance

FUSE reads of owned files on API 30+ go through the MediaProvider daemon;
Android 12+ has FUSE passthrough for most reads, Android 11 does not. Reading a
3 to 10 MB photo is still a few milliseconds, small next to face detection and
warping (hundreds of milliseconds per photo), so stabilization is not visibly
affected. The gallery shows internal thumbnails, so it does not read shared
files at all. Measured numbers are in the 2.9.0 test notes.

## Known limits

- A same-size edit made by another app is not detected.
- After a reinstall every write or delete of old files needs a consent dialog.
- Restoring a project from a folder restores the photos only, not settings,
  manual stabilization edits or face choices (those lived in the database).

## Open questions

- Default for new projects (`kSharedPhotoStorageDefaultForNewProjects`):
  recommended `true` for 2.10 once 2.9.0 has been in users' hands, `false` in
  2.9.0 so the first release is opt-in.
