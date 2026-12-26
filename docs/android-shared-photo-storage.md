# Android shared photo storage

Status: design for 2.9.0 (GitHub issue #29). Android 10 and later only.

## Problem

Every import or capture copies the source photo into app-private storage
(`<app docs>/<projectId>/photos_raw/<timestamp><ext>`). On Android the app grows
to many GB, the photos are invisible to the phone gallery and to backup apps,
and they are lost when the app is uninstalled or its data is cleared. Photos
imported from the gallery exist twice on the phone.

## Scope

| part | what |
| --- | --- |
| A | Per-project **shared storage mode**: the project's source photos (`photos_raw` only) live in `Pictures/AgeLapse/<Project folder>/` through MediaStore. Setting in the Projects section of the settings sheet. Turning it off migrates the photos back. |
| B | **On by default for new projects** on Android 10+. The create-project sheet shows where photos go, with a switch to turn it off. |
| C | **Existing projects are never migrated silently.** A prompt per project, asked at most twice. |
| C2 | **Gallery duplicate cleanup**: photos that also exist in the phone gallery, verified by hash, removed so exactly one copy remains. |
| D | **Import into a shared project moves by default**, with one consent per batch; "Copy instead" stays available. |
| E | **Import into a non-shared project**: one-time info that photos are copied, suggesting shared storage. |
| F | **Save to camera roll** is disabled for shared projects. |
| R | **Restore after a reinstall or clear data**: a new project whose folder already exists in `Pictures/AgeLapse` can take it over and adds its photos in place. Also from Settings. |

Platforms:

- **Android 10+ (API 29+)**: everything above.
- **Android 9 (API 28)**: unchanged. No setting, no prompt, no new UI. Every
  project stays internal and every code path returns exactly what it did in
  2.8.0.
- **iOS and desktop**: unchanged, nothing shown.
- `MANAGE_EXTERNAL_STORAGE` is never requested.

Stabilized images, thumbnails, the database, videos, watermark, exports, the
transform cache and logs stay in app-private storage in every mode.

## Building blocks

### SharedPhotoStorage and the resolver

`lib/services/shared_photo_storage.dart` holds the feature. It is inert
(`isSupported == false`) on iOS, desktop, API 28 and in unit tests.

`DirUtils.getRawPhotoPathFromTimestampAndProjectId` stays the single entry point
for "where is this photo's source file". It asks
`SharedPhotoStorage.instance.resolveRawPath(projectId, timestamp, ext)`, which
uses a per-project in-memory state:

- `mode` (`internal` or `shared`) and `folder` (from settings),
- `internalNames` and `sharedNames`: the file names present in the internal
  `photos_raw` directory and in the shared folder, built from one directory
  listing each when the project is loaded and kept up to date by every
  write, move and delete AgeLapse does.

Rule (pure function `resolveLocation`, unit tested):

1. Preferred location: the migration target while a migration journal exists,
   otherwise the project mode.
2. If the file name is in the preferred location, use it.
3. Else, if it is in the other location, use that (a photo that failed to move,
   a half-done migration, a photo in Recently Deleted).
4. Else the preferred location (a new photo, or a missing one).

For a project with no shared state (mode `internal` and no shared files) the
resolver returns today's path without looking at anything else.

`DirUtils.getRawPhotoDirPath` keeps its meaning (the internal directory, which
is also the staging area for new captures and imports). The callers that built a
raw path by hand from it now use the resolver. Code that tested "is this a raw
path" or derived the thumbnail path by string replacement
(`contains('photos_raw')`, `replaceAll(photosRawDirname, thumbnailDirname)`)
uses `DirUtils.isRawPhotoPath(path)` and `DirUtils.thumbnailPathForRaw(path)`,
which understand shared paths and look at the path relative to known roots, so
a project named "Stabilized" or "photos_raw" cannot confuse them.

### Settings (`setting` table)

Per project:

| key | values | default |
| --- | --- | --- |
| `photo_storage_mode` | `internal`, `shared` | `internal` (new projects on API 29+: see B) |
| `photo_storage_folder` | folder name under `Pictures/AgeLapse`, empty until first used | empty |
| `photo_storage_offer` | prompt state for C (see "Ask twice") | empty |
| `gallery_cleanup_offer` | prompt state for C2 | empty |
| `photo_storage_ignored` | JSON list of file names in the shared folder the user chose not to import | `[]` |
| `import_copy_info_shown` | `true` once E was shown for this project | `false` |
| `photo_storage_restore` | `pending` while the photos of a folder the project took over are still to be added (R) | empty |

Global: `import_copy_info_hidden` (`true` after "Don't show again" in E) and
`import_move_choice` (`ask`, `move`, `copy`; see G).

The folder name is chosen when shared mode is first turned on and changes only
on rename. It is kept when the mode is turned off, so leftovers can be found.

The default for new projects is one constant,
`kSharedPhotoStorageDefaultForNewProjects = true`, in
`shared_photo_storage.dart`.

### Native channel

`com.hugocornellier.agelapse/shared_photos` in `MainActivity.kt`. Calls run
on a background thread; calls that may show a system dialog (consent, photo
access) run on a second thread of their own, so the other calls go on while
the user decides. Both threads and the dialog state live in the companion
object, and a dialog starts from whatever activity is in the foreground, so
a result that arrives after the activity was recreated (rotation, a config
change) still wakes the waiting call. A dialog call waits at most 10 minutes
for the answer; leaving the app for good (the activity finishing) releases it
sooner as "not done". After a timeout the call decides from the files and
grants as they are, never from an assumed answer (`delete` and `deleteMedia`
check each file, `moveToFolder` tries the move, which throws without the
grant, `requestWrite` checks the URI grant, photo access checks the access the
app holds). Each consent dialog gets its own request code (7400 + a sequence),
so the late result of a dialog the call stopped waiting for is never taken as
the answer to a newer one.

Every call is answered exactly once: the handler catches `Throwable` (an
`Error` such as `OutOfMemoryError` included), so a Dart call never waits
forever on a native failure.

A dialog is only started while the app is in the foreground (between
`onResume` and `onPause`; a call that comes in during the second after a
return waits for `onResume`). From the background Android may block the
activity start or hold it back, and its result may never come, which would
leave the dialog thread waiting forever and every later dialog call behind
it. So a call made in the background shows nothing and returns at once as
"not asked": the files count as not done, and `delete` says so
(`notAsked: true`). The trash flush (Interactions) keeps such photos queued
and asks again when the app comes back.

| method | API 29 (legacy storage) | API 30+ |
| --- | --- | --- |
| `getInfo` | sdkInt, Pictures root, install id (`firstInstallTime`), state dir (`noBackupFilesDir/shared_photos`) | same |
| `copyIn(src, folder, name, mime, dateTakenMs, modifiedMs)` | `File` copy to a hidden temp name, `renameTo`, `setLastModified`, media scan, then `DATE_TAKEN` on the row | `MediaStore.Images` insert with `RELATIVE_PATH`, `DISPLAY_NAME`, `MIME_TYPE`, `DATE_TAKEN`, `IS_PENDING=1`; stream copy; `IS_PENDING=0` |
| `delete(paths, consent)` | `File.delete` + scan | `ContentResolver.delete` for owned rows (deleted only when it deleted a row, or neither the row nor the file is left; zero rows is a failure); the rest in one `createDeleteRequest` when `consent` is true, else reported as failed. After the dialog the result is what is left on disk, not the answer (see below). A file it cannot see is reported `unseen`, not deleted, unless read access is full. `notAsked` when a dialog was needed but the app was in the background |
| `moveToFolder(paths, folder)` | `File.renameTo` + scan of both paths | `RELATIVE_PATH` update; one `createWriteRequest` first for non-owned rows. A row counts as moved only when the update changed it and the file is at the destination; otherwise the old values are put back and it is reported failed |
| `rename(path, name, dateTakenMs)` | `File.renameTo` + scan, then `DATE_TAKEN` | `DISPLAY_NAME` update, same check as `moveToFolder`, then `ensureDateTaken` |
| `listFolder(folder)` | directory listing | MediaStore query on `RELATIVE_PATH`: name, size, modified time, owned |
| `queryGallery()` | MediaStore query of all images on the primary volume outside `Pictures/AgeLapse/`: id, path, size | same |
| `requestWrite(ids)` | no-op, granted | one `createWriteRequest` for the non-owned ids |
| `moveMedia(id, folder, name, dateTakenMs)` | `File.renameTo` + scan, then `DATE_TAKEN` | `RELATIVE_PATH` + `DISPLAY_NAME` update of that row, same check as `moveToFolder`, then `ensureDateTaken` |
| `deleteMedia(ids)` | `File.delete` + scan | one `createDeleteRequest`; reports the rows that are gone afterwards. An owned row counts as gone only when `ContentResolver.delete` deleted a row or the row is gone |
| `rescanDateTaken(folder, limit)` | nothing | on the scan thread, returns at once: up to `limit` rows of the folder with an empty `DATE_TAKEN` and an EXIF date are rescanned (project open, see Filenames and metadata) |
| `readAccess()` | `full` with the storage permission, else `none` | `full`, `partial` (API 34 "Select photos") or `none` |
| `freeBytes` | `StatFs` of the primary volume | same |
| `mediaInfo(ids)` | MediaStore query: `DATE_ADDED`, `DATE_TAKEN`, `RELATIVE_PATH`, `SIZE`, `DATA` per id (G3, and the duplicate check of D) | same |
| `removeEmptyFolder(folder)` | `rmdir` of `Pictures/AgeLapse/<folder>`, then of `Pictures/AgeLapse`, each only when empty | same (FUSE allows `rmdir` of an empty directory) |
| `viewMedia(path)` | `ACTION_VIEW` on the photo's MediaStore uri (G2) | same |

Why a channel and not the existing plugins: `saver_gallery` cannot return the
destination path, delete or move; `photo_manager` always shows a consent dialog
for deletes on API 30+ even for owned files, and cannot set `RELATIVE_PATH` or
`IS_PENDING`. The channel adds no dependency.

Consent results are decided by the files, never by the dialog answer alone.
On API 30+ an approved `createDeleteRequest` can be carried out after the app
stopped waiting, and an earlier approval leaves a URI grant until reboot, so a
later delete of the same file shows no dialog at all. `delete` and
`deleteMedia` therefore check each file after the dialog and report the ones
that are gone. The trash flush (Interactions) does the same per photo.

Reads never go through the channel. Every Dart reader (stabilizer, decoders,
thumbnails, export) keeps opening plain file paths, which works for owned files
on API 30+ (FUSE), for non-owned files with read permission, and on API 29 with
legacy storage.

## Android versions

minSdk is 28.

- **API 28 (Android 9)**: feature off (see Scope).
- **API 29 (Android 10)**: scoped storage exists but has no
  `createWriteRequest` and no FUSE path access. The manifest sets
  `android:requestLegacyExternalStorage="true"`, which Android 10 honors for any
  target SDK, so with `WRITE_EXTERNAL_STORAGE` granted the app reads and writes
  `Pictures/AgeLapse` with plain `File` calls and announces changes with
  `MediaScannerConnection.scanFile`. Shared mode on API 29 needs that grant:
  turning it on (or a new project with the default on, or the C prompt) asks for
  it. If it is refused, the project stays internal and the user is told why.
  `camera_android_camerax` declares `WRITE_EXTERNAL_STORAGE` with
  `maxSdkVersion=28`, which the merger kept, so Android 10 never granted it and
  every write failed. The app manifest overrides it to 29 with
  `tools:replace="android:maxSdkVersion"` (API 28 and 30+ unchanged).
  `RecoverableSecurityException` is not used: with legacy storage there is
  nothing to recover from, and without it Dart could not read the files by path.
  Date taken: the API 29 scanner fills `DATE_TAKEN` from EXIF only, so a copy,
  move or rename of a photo without EXIF (a screenshot, a converted file) would
  sort in the gallery by when it was copied. After the scan, `copyIn`,
  `moveMedia` and `rename` set `DATE_TAKEN` on the new row to the photo
  timestamp (`setDateTakenLegacy`); if the row cannot be updated, the file's
  modified time is set to it instead and the file is rescanned (galleries fall
  back to it). Dart passes `dateTakenMs` (the `<timestamp>` of the file name)
  on every one of those calls.
- **API 30+ (Android 11+)**: `requestLegacyExternalStorage` is ignored. Writes go
  through MediaStore; AgeLapse owns what it creates and reads, writes and deletes
  those files by path with no permission (FUSE). Changing files AgeLapse does
  not own needs a consent dialog (`createWriteRequest` /
  `createDeleteRequest`), always one per batch, never per photo.
- **API 33+ (Android 13+)**: reading files AgeLapse does not own (gallery
  originals for C2 and D, files after a reinstall) needs `READ_MEDIA_IMAGES`.
  It is asked only when the user starts something that needs it. Imports and
  every other flow ask for this permission alone: AgeLapse never reads videos
  or audio from the gallery, so `READ_MEDIA_VIDEO` and `READ_MEDIA_AUDIO` are
  neither asked for nor declared.
- **API 34+ (Android 14+)**: partial access (`READ_MEDIA_VISUAL_USER_SELECTED`).
  With "Select photos" only the chosen files are visible. The C2 scan then only
  sees those and says so ("AgeLapse can only see the photos you selected"); D
  works on whatever was picked; the folder scan of a shared project only sees
  owned files plus the selected ones, so non-owned files it cannot see are
  never reported as missing (see "Changes made outside AgeLapse"). What
  AgeLapse owns is kept in
  `<noBackupFilesDir>/shared_photos/project_<id>/photo_storage_owners.json`
  (file name to owned yes/no/unknown, plus the names AgeLapse itself placed
  there), because under partial access a listing shows only part of the
  folder: a listing updates the names it shows and keeps the last known owner
  of the others. A move keeps the owner; a file found in place (restore,
  user-added, a migration that adopted a file already at the destination) has
  unknown ownership, which counts as not owned.
  Ownership belongs to one install: the file is outside Auto Backup and
  device transfer (`noBackupFilesDir`), and it is stamped with the install id
  (`firstInstallTime`) and the SDK level. A file with another stamp (a
  reinstall, a restore, an OS upgrade from API 29, whose listings say owned
  for everything) is ignored and rebuilt from listings. On API 29 nothing is
  recorded as owned. With full read access a listing also drops the names
  that are neither in the folder nor in the database (files deleted outside
  AgeLapse), so stale entries do not stay forever. A file in the folder an
  unfinished rename is moving from counts as in the folder, so the photos it
  has not moved yet stay recorded. Under partial access nothing is dropped:
  an unseen name may only be invisible.
  The placed names (written by a capture, an import or a migration of this
  install, never names merely seen in a listing) and the database names are
  what "Delete project" removes from the folder; a foreign file that happens
  to carry such a name is never taken for one of the project's files unless
  AgeLapse put it there.
  Detecting it: `Permission.photos` asks for `READ_MEDIA_IMAGES` alone, and
  with "Select photos" Android then grants that permission in compat mode with
  its app op set to ignore. So partial access is "the permission is granted
  but its app op is not allowed" (or only `READ_MEDIA_VISUAL_USER_SELECTED` is
  granted), and asking for full access goes through the channel
  (`requestFullPhotoAccess`, which asks for both permissions), since
  permission_handler sees the permission as granted and does not ask.

Risk: `requestLegacyExternalStorage` also changes how the photo picker plugins
behave on Android 10. `photo_manager` supports it (it is the mode it expects on
29); this is covered by the API 29 emulator run.

## A. Shared storage mode

Settings sheet, Projects section, Android 10+ (`_buildSharedPhotoSettings`):

- **Store photos in Pictures** (info text names `Pictures/AgeLapse/<folder>`).
  Turning it on or off runs a migration with a progress dialog. Turning it off
  moves the photos back into the app.
- **N photos not moved** [Retry]: only when a move left photos behind (see
  Migration).
- **Add photos from the folder** [Check]: shared projects only; adds the
  photos in the folder that are not in the project (R).
- **Photos imported from the gallery**: Ask each time / Move / Keep a copy
  (the G1 choice, global).
- **Free space used by gallery duplicates**: Check runs C2 on demand (for a
  project kept inside AgeLapse it first offers to move it to Pictures).
- **Save to camera roll** shows "In Pictures" and is disabled for a shared
  project (F).

### Migration (both directions and folder moves)

`SharedPhotoStorage.migrate(projectId, direction)`, using the pure-Dart engine
in `lib/services/photo_migration.dart`.

Preconditions:

- Blocked while an import, export, linked-folder sync, video compile, project
  delete or other `UserDataJobs` job runs: "Wait until <job> finishes". A
  running stabilization is paused (cancelled; it resumes on its own afterwards
  because stabilization is resumable) instead of blocking, since it runs most of
  the time a project is open.
- While a migration runs it is itself a `UserDataJobs` job; stabilization does
  not start, and capture and import are not offered (the progress dialog is
  modal).
- No migration journal pending. A journal may be the only record of where
  some photos are (a rename that left photos in the old folder), so a new
  migration never starts over it: `migrate` returns `blocked('pending')`, and
  `MigrationJournal.create` refuses to replace an existing file
  (`MigrationJournalExists`). The Settings switch is disabled while a journal
  is pending, with a "Moving photos is not finished" tile and a Finish button
  (`SharedPhotoFlows.finishPendingMove`, the same resume the project open
  runs); Retry finishes the pending move instead of starting a new one.
- Photos in Recently Deleted are left out of a migration to Pictures (and of
  a retry): their source is kept in the app on purpose while they are in the
  trash. Before listing, a migration waits for a trash flush in progress, and
  skips the photos still queued for the trash consent dialog (in either
  direction), so a photo leaving the gallery is never copied back into it.
- Free space, checked up front with `freeBytes`:
  - to shared: largest photo + 200 MB (each internal copy is deleted right after
    its shared copy is verified, both are on the same volume);
  - to internal: largest photo + 200 MB + the size of every shared photo
    AgeLapse does not own (those are deleted in one batch at the end, so they
    coexist until then).
  If it fails, nothing starts and the dialog says how much is needed.
- API 29: `WRITE_EXTERNAL_STORAGE` granted.
- Moving out of the folder (to internal, or a folder rename) needs full read
  access whenever the folder may hold a photo AgeLapse does not own
  (`needsReadAccessToMove`, unit tested): without it those photos are
  invisible and would be journaled missing and dropped from the project. The
  flows ask for access first ("Allow all photos" under "Select photos"); if
  it is still missing the preflight returns `no_read_access`, nothing is
  moved or journaled, and the dialog "Photos not moved" says why. A pending
  journal of such a move waits the same way and resumes once access is back;
  for a rename its dialog names the old folder, where the photos not moved
  yet are.

Steps per photo (every photo of the project, including those in Recently
Deleted):

1. journal `start <ts>`
2. copy (`copyIn` to shared, `File.copy` to internal; modified time preserved,
   `DATE_TAKEN` set from the photo timestamp)
3. verify: same size and same SHA-256, read back from the destination
4. journal `copied <ts>`; the resolver now points at the destination
5. delete the source
6. journal `done <ts>`

A photo that fails at 2 or 3 is journaled `failed <ts> <reason>`, its partial
copy is removed, and the source stays. Nothing is deleted before a verified copy
exists. Sources that cannot be deleted without consent (non-owned shared files
when moving back) are journaled `done ... source_kept` and deleted together at
the end with one `createDeleteRequest`. If that is declined, the extra copies
stay in Pictures and the result says so; the project still works (the resolver
prefers the target location).

Each photo that reaches the destination tells the storage how it got there
(`MoveOrigin`), and the owner it records follows from that:
- `transferred` (this run copied or moved it): a move keeps the source's
  owner, a copy made by AgeLapse is owned; it is a placed name;
- `adopted` (a file with the same content was already at the destination, a
  `name_in_use` clash that turned out identical, or a journal lost after the
  copy): unknown owner, not placed, since it may be a file of an earlier
  install;
- `resumed` (a journal step from an earlier run): the owner already known.

When every photo is processed the mode is set to the target and the journal is
deleted. After a move back into the app (and after a rename, for the old
folder) `removeFolderIfEmpty` deletes `Pictures/AgeLapse/<folder>` when it holds
no file at all, then `Pictures/AgeLapse` itself on the same condition, so no
empty album is left in the gallery. The check is the directory removal itself
(`File.delete` is `rmdir`, which fails on a directory with any entry, including
files of other apps that AgeLapse cannot see on Android 11+ and hidden files),
so a folder with anything left in it (a declined deletion, a user's own file)
stays. The folder name stays in the settings, so turning shared mode on again
reuses it. A project delete with "Delete photos" does the same after deleting
the files.

Project delete with a journal pending: the photos are split, between the old
and new folder of a rename, or between Pictures and the app for a move in
either direction. The delete dialog counts the project's photos in both
folders and names both ("in Pictures/AgeLapse/New and Pictures/AgeLapse/Old",
"Your choice applies to both"), and says how many photos are only in AgeLapse
(not yet moved to Pictures, or already moved back), which go with the project
either way. "Delete photos" deletes the project's files from both folders and
removes each one left empty; "Keep photos" leaves both folders as they are.
The question is asked from Settings and from the project list (long press a
project, then Delete Project) alike.
The journal goes with the project's state. Photos that failed stay where they were and are still found; the
result dialog says how many and points to Settings.

Retry ("N photos not moved" in Settings, `SharedPhotoFlows.retryMove`): the
settings sheet counts the photos a finished move left behind
(`photosLeftBehind`, pure, unit tested: in shared mode the project photos still
inside the app, in internal mode the project photos still in the folder; files
in the folder that are not project photos never count; zero while a journal is
pending, since that resumes on its own). When the count is above zero a tile
"N photos not moved" with a Retry button is shown. Retry runs the same move
again to the current mode with `retry: true` in the journal header. The engine
skips photos already in place (destination there, source gone), so only the
photos left behind move. Placement failures of captures and imports (below)
show up in the same count. Cancelling a retry does not roll back: the project
is already in the target mode, so what moved stays moved, the journal is
deleted and the dialog "Move stopped" says so.
If every photo failed and none was moved (counting photos an earlier, resumed
run already moved), the mode is NOT changed: the journal is deleted and the
dialog "Photos not moved" says nothing changed and the photos still work.

Journal:

- `<noBackupFilesDir>/shared_photos/project_<id>/photo_storage_migration.log`,
  next to the owners file, so Auto Backup never restores it (the same for the
  sizes file `photo_storage_sizes.json`). Where the state dir is not known
  (no channel) it stays in the project folder. A journal from before this
  change, in the project folder, moves over once when the project's state is
  first read: only if its start time is not older than this install (a journal
  older than the install came back with a backup restore and describes files
  of another device), otherwise it is dropped and logged. The same for the old
  sizes file, judged by its modified time.
- First line: JSON header (version, direction, folder, from-folder, start time,
  `install`: the install id that wrote it). A journal stamped by another
  install is deleted unread and never runs.
  Then one line per event, appended and flushed, so a kill or power loss loses
  at most the line being written; a torn last line is ignored.
- Resume: when a project is opened (`MainNavigation`, before stabilization
  starts) a journal means a migration was interrupted. It resumes at once in the
  progress dialog. Per photo the last event decides:
  - none: normal; a destination that already exists is adopted if size and hash
    match, otherwise the photo fails with `name_in_use` (never overwritten);
  - `start`: the copy may be partial; remove it and redo;
  - `copied`: verify again, then delete the source;
  - `done`, `failed`, `missing`: skip (Retry clears `failed`).
- Cancel (not a retry): the user can cancel; the photo in progress is finished, then the
  photos already moved are moved back with the same engine in the other
  direction (rollback), so the project ends in the mode it started in. The
  rollback has its own journal and is resumable the same way. It takes the
  place of the forward journal in one step (`MigrationJournal.replace`:
  written to `<journal>.new`, flushed, then renamed over the old one), so a
  kill at any point leaves one whole journal and the photos are listed in
  every folder they are in.
  - A rollback of a rename (a "move") that cannot put every photo back keeps
    its journal and leaves the folder setting alone: the photos left in the
    new folder are only listed through that journal. The next project open
    finishes the rollback. The dialog "Move cancelled" says how many photos
    could not be put back yet. (A rollback between the app and Pictures
    finishes as before: the resolver finds a photo left behind in the other
    place.)
  - Cancel while finishing an unfinished rename (the resume on project open or
    from Settings) stops instead of rolling back: the project already has its
    new name. What moved stays moved, the journal stays, the next project open
    goes on with the move, and the dialog "Move stopped" says so.

Progress dialog (`runWithProgressDialog`): photo n of N, Cancel, not
dismissable, screen kept on (`wakelock_plus`). It stays up at least 2 seconds:
a job that ends sooner (typically a resume after a kill with a few photos
left) shows a full bar and "Done" for the rest of that time instead of
flashing past unreadably, then the result (snackbar or dialog) follows. Its
note and cancelling label are parameters, so restore and retry word them for
what they do.

### Captures and imports in shared mode

Both write to the internal staging directory exactly as today (rotation,
mirroring, conversion and modified-time handling unchanged). Then
`SharedPhotoStorage.placeNewPhoto` copies the file into the shared folder,
verifies it and deletes the staging copy, before the thumbnail, fingerprint and
database insert run. Placement and the start of a migration take the same
per-project lock (`PlacementGate`), so a capture that read the mode as shared
cannot place its photo while a move back into the app is starting, and a
migration that starts waits for a placement in progress to end. If placement fails (no space, name in use, mime refused)
the photo stays internal and is still found by the resolver; it is counted in
"N photos not moved" in Settings, whose Retry moves it. An import never fails because of placement.

## B. Default on for new projects

On Android 10+, the create-project sheet shows under the name field:
"Photos are saved to Pictures/AgeLapse/<name>, so they also show in your
gallery." with a switch (on by default, from
`kSharedPhotoStorageDefaultForNewProjects`). The folder shown follows the name
as it is typed (sanitized; a " (2)" suffix for a taken name is only added at
create, so the line can be one suffix short). On create:

- switch on: mode `shared`, folder fixed; on API 29 the storage permission is
  asked first and if refused the project is created internal with a
  "Permission needed" note (it can be turned on later in settings);
- switch off: mode `internal`;
- the move prompt (C) is marked `done` for the new project. The C2 cleanup
  offer stays open, because a gallery import with "Keep a copy" can still
  create duplicates.

## C. Prompt for existing projects

Shown for a project that is `internal` with at least one photo, on Android 10+,
when its prompt state allows it (below). Moment: when the project is opened
(app launch or switching project), after its photos load and before
stabilization starts, so the migration does not race the stabilizer.

Copy:

> **Move photos to Pictures/AgeLapse/<Project>?**
> Your photos will show up as an album in your gallery, and they stay on your
> phone even if AgeLapse is uninstalled. Moving does not free space by itself:
> AgeLapse can remove copies that are also in your gallery afterwards.
>
> [Not now] [Move]

Move runs the migration (A). Not now, back and tapping outside all count as
Not now.

### Ask twice (prompt state machine)

Pure Dart (`OfferState`, unit tested), stored per project:

| state | meaning | shown when |
| --- | --- | --- |
| empty | never shown | next project open |
| `later:<ms>` | dismissed once at `<ms>` | next project open at least 24 hours later |
| `never` | dismissed twice | never |
| `done` | accepted, or decided in settings, or a new project | never |

- First Not now: `later:<now>`. Second Not now: `never`.
- Accepting, or changing the setting by hand, sets `done`.
- The second ask is at a project open at least 24 hours after the first, so it
  is never two prompts in one session and the user has used the app in between.
- C2 uses the same machine with its own key.

## C2. Gallery duplicate cleanup

Many photos were imported from the gallery, so the gallery original and the
AgeLapse copy both exist.

Finding duplicates (pure Dart matcher plus native query, unit tested):

1. `queryGallery` lists images outside `Pictures/AgeLapse/` (all AgeLapse
   project folders are excluded, so a photo shared by two projects is never
   touched). The "AgeLapse Exports" album from save to camera roll is included;
   its raw copies are exactly the duplicates to remove.
2. Candidates: gallery files whose size equals the size of a project photo.
   Names are never used.
3. For each candidate, SHA-256 of the gallery file is compared with the
   project photo's fingerprint (`<size>:<sha256>`, computed from the file if the
   row has none).
4. Before anything is deleted, the project copy is hashed again from disk and
   must equal the gallery file. A photo whose AgeLapse copy differs (rotated,
   converted on import) is not a duplicate.

Offer: "N photos are also in your gallery. Free X GB", where X is the summed
size of the gallery copies that would go.

Which copy stays:

- **Shared projects: AgeLapse keeps its copy in Pictures/AgeLapse/<Project> and
  the gallery original is deleted** (one `createDeleteRequest` for the batch on
  API 30+; `File.delete` on API 29 after the in-app confirmation). This is the
  safer path: it is one system operation that only removes files proven
  identical to a copy that is not touched; the remaining copy is owned by
  AgeLapse, so later moves, renames and deletes need no consent; nothing is
  half-moved if it is interrupted. The alternative (moving the original into
  the project folder and deleting AgeLapse's copy) changes the file AgeLapse
  depends on and leaves a non-owned file in its place.
- **Non-shared projects**: the AgeLapse copy is inside the app, invisible to the
  gallery and lost on uninstall, so AgeLapse never deletes the gallery copy in
  its favour. The offer explains: "To free space, AgeLapse first moves this
  project's photos to Pictures/AgeLapse/<Project>, then removes the gallery
  copies. One copy of each photo remains, visible in your gallery." The button
  runs the migration and then the cleanup. It is not shown automatically for
  non-shared projects (the C prompt comes first); it is in settings.

Google Photos cloud copies are not affected (deleting a local file that is
backed up keeps the cloud copy; Google Photos may ask about it).

When: for shared projects, the scan runs in the background after a project
opens if `gallery_cleanup_offer` allows it, read permission is already granted,
and the C prompt is resolved. It also runs right after a successful C or A
migration. If it finds nothing, the offer state is not used up. A
"Free space used by gallery duplicates" entry in settings runs it on demand,
asking for read permission if needed. Same ask-twice rule.

## D. Importing from the gallery into a shared project

Picked photos have a MediaStore id. Whether they are moved or copied is decided
by G (the first time with a dialog, later by the remembered choice). Then:

- **Move, API 30+**: one `createWriteRequest` for the batch ("Allow AgeLapse to
  modify these photos?"), shown after the AgeLapse dialog of G. Then the normal
  import runs. At placement, if the staged bytes are identical (SHA-256) to the
  original, the original row is moved (`RELATIVE_PATH` to the project folder,
  `DISPLAY_NAME` to `<timestamp><ext>`), verified at its new path, and the
  staging copy is deleted. If the bytes differ (the import rotated or converted
  it) the photo is copied instead and the original is left alone. If the
  moved file no longer matches (it changed during the move; should not
  happen), it is the user's original under the photo's name: it is renamed
  aside in the folder (back to its own name, or `<name>-original-<ms><ext>`
  when that is taken; never deleted), its name is added to the ones the folder
  check ignores, the staged copy is placed as usual, and the import snackbar
  says where the original is ("One original changed while it was moved, so
  the project uses a copy. The original is kept in Pictures/AgeLapse/<folder>
  as <name>.", with View). The same for a file of the folder imported in
  place. Moved files
  stay owned by the app that made them; later changes to them need consent.
- **Move, API 29**: there is no `createWriteRequest`. The AgeLapse dialog of G
  is the consent. The original is moved with `File.renameTo` under legacy
  storage and both paths are rescanned. `RecoverableSecurityException` is not
  used (it would mean one system dialog per photo); any failure falls back to
  copy for that photo.
- **Consent denied** (or the dialog fails): the whole batch is imported by copy
  and a message says "Photos were copied because AgeLapse was not allowed to
  move them. Your gallery still has the originals."
- **Keep a copy**: today's import plus `placeNewPhoto`.
- **Picked from Pictures/AgeLapse** (`RELATIVE_PATH` under
  `Pictures/AgeLapse/`, for example another project's folder): always copied,
  never moved, so an import cannot take a photo out of the project that holds
  it (`planImport`, unit tested). Such photos are counted in the G2 "copied"
  number and need no write consent.
- **Already in the project**: before the consent request, each picked photo
  whose size equals the size of an active photo of the project is hashed; a
  `size:sha256` match with an active row (the same check the import's own
  duplicate skip uses) leaves it out of the move (`planImport`
  `alreadyInProject`, `duplicateIds`, unit tested). The import skips it as a
  duplicate anyway, so asking to modify it would be a consent for nothing.
  Only photos of a matching size are read, so the check costs nothing on a
  normal import.
- A kill after a move but before the database insert leaves a file in the
  project folder that the database does not know. The folder scan finds it and
  offers to import it.

Other import sources (files app, zip, share sheet, drag and drop) are copies
(there is no MediaStore id); in a shared project they are placed in Pictures
like a capture.

## E. Importing into a non-shared project

Android 10+ only. On the first import into a project that is not shared (per
project, unless hidden globally), from any source: the gallery picker, Files,
a zip, or a drop. Every import goes through `_showImportPreview` in
`gallery_page.dart`; the gallery picker shows E in `beforeGalleryImport`
(before it reads the photos), the others in `beforeFileImport` (before the
preview). The "shown" flag is per project, so E appears once per project
whatever the source:

> **Imported photos are copied**
> AgeLapse keeps its own copy of each photo, which uses extra space. Store this
> project's photos in Pictures/AgeLapse instead, so they also show in your
> gallery?
>
> [ ] Don't show again
> [Store in Pictures] [Continue]

Store in Pictures runs the migration (A) and the import then continues into the
shared project (so D applies to gallery picks; files and zip entries are
copied into the folder like a capture). "Don't show again" sets the global
flag. Back or tapping outside cancels the import.

## F. Save to camera roll

For a shared project the capture never calls `CameraRoll.copyNewPhoto` (it would
be a second copy in the gallery). The switch in settings is disabled with
"Not needed: this project's photos are already in Pictures/AgeLapse". The
global setting itself is unchanged, so other projects keep it.

## G. Telling the user what a move does

### G1. First move-import dialog

Before the first gallery import into a shared project on this install, and
every later one until a choice is remembered, AgeLapse shows its own dialog
before any Android consent dialog:

> **Move photos to the AgeLapse album?**
> AgeLapse moves these photos, it does not delete them. They leave Camera (or
> the album they are in now) and go to the "AgeLapse" album
> (Pictures/AgeLapse/<Project>). They stay in your gallery, only in that album,
> and they stay on your phone if you uninstall AgeLapse.
>
> Backup: Google Photos and other backup apps back up the Camera folder. Turn
> on backup for the AgeLapse folder in your backup app to keep backing these
> photos up. Photos added in the last 3 days are copied, not moved, so your
> backup app can still save them.
>
> [ ] Remember my choice
> [Keep a copy instead] [Move (saves space)]

- The choice is stored globally as `import_move_choice` (`ask`, `move`,
  `copy`; default `ask`). "Remember my choice" is not ticked by default: the
  dialog comes back on every gallery import until the user ticks it (or picks
  a fixed answer in Settings), so nobody signs up for moving every future
  import without choosing to.
- Settings, Projects section (Android 10+): "Photos imported from the gallery:
  Ask each time / Move to the AgeLapse album / Keep a copy". It is global and
  shown in every project's settings, with a note that it only matters for
  projects stored in Pictures.
- After Move, Android 11+ shows its own "Allow AgeLapse to modify N photos?"
  dialog (D). The AgeLapse dialog comes first so the user knows what that
  system dialog is for.
- Back or tap outside cancels the import (nothing happens).

### G2. Snackbar after every move-import

After every import in which at least one photo was moved:

> Moved N photos to the AgeLapse album. [View]

If photos were copied instead (recent photos, bytes changed, consent denied),
the text adds "M copied". View opens the first moved photo in the system
photo viewer (`ACTION_VIEW` on its MediaStore uri), where the album is one tap
away. Android has no public intent that opens a given album in an arbitrary
gallery app, so a photo is the closest reliable target.

### G3. Backup risk

Google Photos (and most backup apps) back up `DCIM/Camera` by default; other
device folders, including `Pictures/AgeLapse/<Project>`, are backed up only
when the user turns them on. A photo moved out of Camera before the backup app
uploaded it is never backed up.

What Android lets an app see (investigated):

- There is no MediaStore column, intent or public API that says whether a
  photo has been backed up. Google Photos keeps that state in its own private
  database. `IS_FAVORITE`, `IS_TRASHED`, `GENERATION_ADDED` and
  `GENERATION_MODIFIED` say nothing about backup.
- Usable signals: `DATE_ADDED` (when MediaStore first saw the file, seconds),
  `DATE_TAKEN`, `RELATIVE_PATH` (Camera, Screenshots, Download, app folders)
  and `OWNER_PACKAGE_NAME`. Backup apps usually upload within minutes on Wi-Fi,
  but can wait for Wi-Fi or charging, or be paused, for a day or more.

Rule (pure function, unit tested): a picked photo whose `DATE_ADDED` is less
than 3 days (`kRecentPhotoBackupWindow`) before now is **copied, never moved**,
whatever folder it is in (backup can be on for any device folder). Older
photos follow the user's choice. If `DATE_ADDED` cannot be read, the photo is
treated as recent (copied). The copy is not wasted space forever: once the
original is older than the window, C2 can remove the gallery original.

The same window applies to C2: a gallery duplicate added in the last 3 days is
not offered for deletion.

### G4. Duplicate cleanup wording

C2 uses the same plain words:

> **Free X GB?**
> N photos in this project are also in your gallery, so they are stored twice.
> AgeLapse keeps its copy in the "AgeLapse" album (Pictures/AgeLapse/<Project>)
> and deletes the other copy (in Camera or another album). Each photo stays in
> your gallery once, and stays on your phone if you uninstall AgeLapse.
> Android will ask you to allow the deletion. Photos added in the last 3 days
> are skipped so your backup app can save them. If you use a backup app, turn
> on backup for the AgeLapse folder.
>
> [Not now] [Free X GB]

## Uninstall, reinstall, clear data

Files in `Pictures/AgeLapse` survive uninstall and clear data; the database does
not. After a reinstall AgeLapse no longer owns them.

- **Restore**: see R below. A new project gets a suffixed folder (" (2)") only
  when the user chooses "Start a new folder", so the old photos never mix
  with new ones without asking.
- **Enabling shared mode when the folder already has files**: the folder of a
  project that used it before is reused, and files there that match by size
  and hash are adopted. A folder that belongs to no project is never merged
  into silently: the name gets a suffix.
- Changing non-owned files always goes through one consent per batch; if it is
  declined the operation is reported as not done and nothing is lost.

### R. Restore from Pictures/AgeLapse

Two ways in, both for shared projects on Android 10+:

1. **Creating a project** (create sheet, shared on): when
   `Pictures/AgeLapse/<sanitized name>` exists on disk (case-insensitive) and
   no other project uses it (`matchRestorableFolder`, unit tested), a dialog
   asks before the project is set up. Android 11+ lists the folders
   themselves without any permission, so this needs none yet.

   > **Use the photos in Pictures/AgeLapse/Leo?**
   >
   > This folder already exists, for example from before AgeLapse was
   > reinstalled. AgeLapse can add the photos in it to this project. They stay
   > in the folder, so nothing is copied. Android may ask you to allow access
   > to your photos.
   >
   > [Start a new folder] [Use these photos]

   "Use these photos" sets the project's folder to that folder and
   `photo_storage_restore` to `pending`. "Start a new folder" (and Back) gives
   the usual unique name (" (2)").
2. **Settings, Projects, "Add photos from the folder"** [Check]: shown for a
   shared project. It confirms with the count first ("Add N photos from
   Pictures/AgeLapse/Leo?" [Not now] [Add to project]) and always answers
   ("No photos to add" when every photo is already in the project). It is
   also how the user adds what an earlier restore left (a refused consent, a
   failure, a cancel).

The restore itself (`SharedPhotoFlows.restoreFromFolder`) runs from the
project open flow while `pending` (after a pending migration, before the move
prompt; the outside-change check is skipped on that open), or from Settings:

1. Access. Android 10: the storage permission (`ensureWriteAccess`). Android
   11+: the photos permission (`READ_MEDIA_IMAGES` on 13+,
   `READ_EXTERNAL_STORAGE` on 11 and 12), since after a reinstall AgeLapse owns
   none of the files and cannot even list them without it. If it is refused,
   `pending` is cleared and the user is told to use the Settings entry later.
2. Android 14 "Select photos": a dialog says AgeLapse can only see the
   selected photos, with [Continue] and [Allow all photos] (asks the system
   again through `requestFullPhotoAccess`).
   Restore then adds what it can see; the rest can be added later.
3. Plan (`planAdopt`, unit tested): the folder listing minus hidden files,
   non-images (`.txt`, videos, `.nomedia`), names the project already has
   (trashed photos too) and names in `photo_storage_ignored` (duplicates an
   earlier run found, so they are not offered again). Images named `<timestamp><ext>` (lower-case
   extension) whose timestamp is free are adopted **as is**: no rename, so no
   consent even for files AgeLapse does not own. Every other image (camera
   names, an upper-case extension, a second file with the same timestamp) is
   **renamed** to `<timestamp><ext>`.
4. One write consent (`createWriteRequest`) for the files to rename that
   AgeLapse does not own (Android 11+). Refused: only the as-is files are
   added; the others are not ignored and can be added later.
5. Add (`_adoptFiles`, shared with "Added to the folder by the user" below),
   inside a progress dialog with Cancel ("Stopping..."), the wake lock, and
   stabilization paused. Per file: its fingerprint (size and SHA-256) is
   checked against the project first, so a photo already in the project is a
   duplicate and skipped; otherwise the normal import runs on a temporary
   copy (whose modified time is set to the original's) and the original in
   the folder becomes the photo (`registerInPlaceSource`), renamed if needed.
   The timestamp comes from a `<timestamp><ext>` name, else EXIF, else a date
   in the name, else the file's modified time, as for any import. If the
   import changed the bytes or a rename failed, the import keeps a copy and
   the original is treated as a duplicate.
6. Report: "Added N photos from Pictures/AgeLapse/Leo." as a snackbar, or a
   dialog when some were duplicates, refused, failed or the user cancelled,
   ending with how to add the rest. Duplicates go into
   `photo_storage_ignored`; failures do not, so they are offered again.
   `pending` is cleared once the run ends (also when cancelled; the Settings
   entry continues).

Large folders and interruptions: progress is per file, and each added photo
is in the database at once. If AgeLapse is closed or killed mid-way,
`pending` is still set, and the next open plans again: what was added is
known and skipped, so the restore continues where it stopped. Only photos are
restored: settings, stabilization and manual edits of the old install are
gone with its database.

## Project names and folders

- Sanitize (`PhotoFolderName.sanitize`, unit tested): remove
  `/ \ : * ? " < > |` and control characters, collapse whitespace, trim spaces
  and dots, at most 100 UTF-8 bytes cut on a character boundary; an empty
  result becomes "Project". Unicode and emoji are kept.
- Duplicates: case-insensitive against every other project's folder and the
  folders on disk; " (2)", " (3)" and so on.
- Rename: the shared folder is moved to the folder for the new name
  (`moveToFolder`, a journaled "move" migration, resumable). If the new name is
  taken it gets a suffix. If non-owned files are refused consent, the project
  is still renamed but keeps its old folder. While a migration journal is
  pending, the folder is not renamed and its setting is not touched (checked
  before anything else): the project is still renamed, and the dialog "Folder
  not renamed" says to finish that move first (Settings, Moving photos is not
  finished) and rename again.
- Delete project: a shared project's delete dialog asks "Also delete N photos
  in Pictures/AgeLapse/<folder>?" with **Keep photos** as the default. Keeping
  them leaves a folder the restore flow (R) can adopt. "Delete photos" deletes
  only the project's own files (`projectFilesToDelete`, unit tested: names of
  the project's photos, trashed ones included); any other file in the folder
  (a user's own photo, an ignored name) stays, and so does the folder then. The
  dialog says so when there are such files ("1 other file in the folder is
  not part of this project. It stays either way, and so does the folder.";
  checked on API 34).

## Changes made outside AgeLapse

When a shared project is opened and when the app resumes (at most once a
minute), the shared folder is listed once and compared with the database
(`scanFolder`, pure Dart, unit tested). Nothing here can crash: every reader
already handles a missing or unreadable file.

- **Deleted in the gallery, or by Google Photos "Free up space"**: listed as
  missing. "Remove" puts each row in the trash and then deletes it for good
  (`permanentlyDeleteImage` only removes trashed rows). The gallery keeps showing the internal thumbnail; the full photo
  shows the existing "could not load" state; stabilization skips it. A dialog
  offers "Remove N missing photos from the project" or "Keep". The text names
  Google Photos Free up space as a likely cause. Unless read access is full
  (`readAccess`: API 30 to 33 with the permission denied, API 34 with
  "Select photos" or nothing granted), only files AgeLapse is known to own
  (`photo_storage_owners.json`) can be missing: the others may just be
  invisible. On Android 10 without the storage permission the scan is
  skipped.
- **Edited in another app**: detected by a size change against the size
  recorded at import; the stabilized output and thumbnail are reset so they
  are rebuilt. A same-size edit is not detected (known limit).
- **Added to the folder by the user**: images whose name is not a known photo
  are offered for import ("Add to project" / "Ignore"). Add uses the same
  plan and adopt steps as R (3 to 6): files named `<timestamp><ext>` are
  adopted as they are, the others renamed after one write consent for files
  AgeLapse does not own, each through the normal import on a temporary copy,
  so no second copy is written. "Ignore" puts the names into
  `photo_storage_ignored`. After an Add only duplicates go there: a refused
  consent or a failed file is offered again by the next check (or added from
  Settings, "Add photos from the folder").
- **Renamed in another app**: seen as one missing and one added photo. Remove
  then Add brings it back under a `<timestamp><ext>` name (checked on API 34).
  If the user keeps the missing entry, the new name is a fingerprint duplicate
  of it and is skipped, then ignored.
- "Keep" in the missing-photos dialog also adds the names to
  `photo_storage_ignored`, so the same photos are not reported again (the
  scan skips a missing name that is in that list; checked on API 29).
- The scan is skipped while an import or other `UserDataJobs` job runs (the
  consent screen of an import resumes the app mid-import).

## Filenames and metadata

- The file name stays `<timestamp><ext>`, lower-case extension. Much of the app
  derives the timestamp from the basename.
- Name clash: MediaStore silently renames ("x (1).jpg"). `copyIn` detects it,
  deletes the new row and reports `name_in_use`, unless the existing file has
  identical content, which is adopted.
- `DATE_TAKEN` from the photo timestamp, so the gallery sorts by capture time.
  On API 30+ MediaProvider does not keep an app's value: it ignores updates of
  `DATE_TAKEN` (seen on API 34, also on the `copyIn` insert, whose row ends
  up with the EXIF date or none) and clears it on a move or rename; only its
  scanner sets it, from EXIF. So after `moveMedia`,
  `rename` and `moveToFolder` the native side checks the row
  (`ensureDateTaken`): when `DATE_TAKEN` is empty and the file has an EXIF
  date, it queues the file for a rescan, which restores it (checked on API 33
  and 34). The queue is scanned in one batch on its own thread once no move
  came for 1.5 s, so a move does not wait for its scan and a folder of photos
  costs one scan, not one per photo. Each queued path is checked again just
  before the scan (a file moved on meanwhile is queued under its new path). A
  rescan still queued when the process dies is lost, so when a project in
  Pictures is opened (once per project per run of the app,
  `SharedPhotoStorage.rescanDateTaken`, not waited for) the native side looks
  for up to 100 photos of its folder with an empty `DATE_TAKEN` and an EXIF
  date and rescans them on the scan thread. The call returns at once and no
  other channel call waits for it. A file without an EXIF date
  keeps an empty `DATE_TAKEN`; galleries then sort it by its modified time,
  which every move preserves.
  `IS_PENDING` hides a file while it is written; a stale pending row from a
  killed copy is removed by the next `copyIn` of that name and expires on its
  own after 7 days.
- EXIF untouched (verbatim bytes, verified by hash). Modified time preserved.
- Mime from extension: jpeg, png, webp, heic/heif, avif, dng, tiff, other RAW
  via `MimeTypeMap`. If MediaStore refuses the type the photo stays internal.

## Interactions

- **Zip export**: reads raw files through the resolver.
- **Zip import**: normal import path (copy, then placement).
- **`raw_photo_extension_repair`**: only renames inside the internal
  `photos_raw`; shared files are always written with a lower-case extension.
- **In-app delete (Recently Deleted)**: the photo's source file is moved back to
  internal storage (copy, verify, delete; for a non-owned file one consent for
  the selection), so it leaves the gallery while in the trash. Restore places it
  in Pictures again. Consents of several deletes in a row are collected for
  800 ms into one dialog (`TrashQueue`); each queued photo keeps its own
  project and internal copy, so one dialog can cover photos of two projects.
  The internal copy is never deleted while the photo is in the trash: after
  the dialog each photo is checked (`decideTrashFlush`):
  - shared file gone, internal copy there: the internal copy is the photo's
    file (checked on API 34 with the dialog left open 11 minutes before
    Allow);
  - both there (refused, or not done yet): both are kept. An approval that
    Android carries out later (after AgeLapse stopped waiting) then still
    leaves one copy, and the resolver finds it;
  - shared file there, internal copy gone: the shared file stays the photo's
    file;
  - both gone: logged, the photo is missing.
  Restore first takes the photo out of the queue (no dialog for it any more),
  waits for a flush that is already running, then: if the shared file is
  still there with the same content, the internal copy is dropped and the
  photo stays where it is; otherwise the internal copy is placed in Pictures
  again. A dialog that could not come up because the app was in the
  background (the user pressed Home right after the delete) leaves the photos
  queued, and the dialog comes up when the app is back
  (`retryTrashMoves`). A photo in the trash is not counted among the photos
  "left behind" in app storage. Permanent delete and the 30-day purge remove
  both copies: the internal file as today, and a shared file still in
  Pictures through the channel (consent if needed; the background purge never
  shows a dialog, it removes the row and adds the name to
  `photo_storage_ignored`).
- **Change photo date**: renames the source file; shared files use the channel
  `rename`.
- **Desktop linked-folder sync**: desktop only; no interaction.
- **Android Auto Backup**: the manifest sets no backup rules, so Auto Backup
  and device-to-device transfer are on, as before. With the photos in
  Pictures, a shared project's app data (database, thumbnails, settings) can
  now fit under the 25 MB quota, so a backup is more likely to be taken and
  restored onto a new install or phone than before, when the photos kept app
  data far over the quota. The photos in Pictures are not part of it; they
  are backed up by the user's photo backup app. The ownership state is
  therefore kept outside the backup (`noBackupFilesDir`) and stamped with the
  install (see API 34+ above): a restored install starts with no ownership
  knowledge instead of a wrong one. The sizes file
  (`<app docs>/<projectId>/photo_storage_sizes.json`) is still backed up
  with the database it belongs to; a stale size only makes the outside-changes
  scan rebuild that photo's stabilized output and thumbnail.
- **`.nomedia`**: never written; the photos are meant to be visible.
- **Volumes**: primary only (`VOLUME_EXTERNAL_PRIMARY`); no SD card.

## Performance

On API 30+ reads of shared files go through FUSE. Android 12+ has FUSE
passthrough; Android 11 does not, but reading a 3 to 10 MB photo is still a few
milliseconds, small next to face detection and warping. The gallery grid uses
internal thumbnails and never reads shared files.

A move or rename never waits for a media scan: the `DATE_TAKEN` rescans run in
one batch after the moves (see Filenames and metadata). Before, each moved
photo without `DATE_TAKEN` got its own scan, waited for in the call (up to
30 s each), which made a migration of camera photos slow.

Measured on an API 33 emulator (Dec 10), moving 50 photos whose `DATE_TAKEN`
was empty but whose EXIF had a date:

| Code | Move call | All 50 dates back |
|---|---|---|
| One scan per photo, in the call | 2.8, 5.6, 4.1, 3.9 s | inside the call |
| One batched scan, after the call | 4.0, 3.9, 3.7, 4.1 s | 5.4 to 5.8 s after the call started |

The files were small (500 bytes) and the host was heavily loaded, so the scans
were too fast to show a gain there and the times are noisy. What the batch buys
is the worst case: one scan, off the move call, instead of up to 30 s per photo.

## Known limits

- A project delete during a pending journal deletes the project's photos that
  are only in the app (the dialog says how many); it does not finish the move
  first.
- When a rename skips a photo still queued for the trash consent dialog, that
  photo stays in the old folder until the flush deletes it, and the old
  folder is removed only by a later rename or move back (an empty folder may
  stay in the gallery until then).
- A journal from before the no-backup move without an `install` stamp is
  judged by its start time against the install time, and the old sizes file
  by its modified time; a restore made within the same millisecond window is
  not told apart (not seen in practice).
- A dialog left open more than 10 minutes counts as not answered. If the user
  approves it later the system may still carry the change out; every caller
  decides from the files, and the trash copy is kept until the photo leaves
  the trash, so nothing is lost, but the result shown may be "not done" for a
  change that then happened.

- A same-size edit made by another app is not detected.
- After a reinstall, changing old files needs a consent dialog per batch.
- Restoring from a folder (R) restores the photos only, not settings or manual
  stabilization edits. Only a folder named like the new project is offered at
  creation; any other folder can be brought back with a gallery import.
- Photos moved in by D stay owned by the app that created them. On API 30+
  AgeLapse reads them through the read permission (READ_MEDIA_IMAGES /
  READ_EXTERNAL_STORAGE). If the user revokes it, or on Android 14 grants
  only "Select photos", those moved photos can become unreadable for AgeLapse
  until access is granted again (the resolver and every reader treat them as
  unreadable files, nothing crashes; the outside-changes scan does not report
  them as missing under partial access). Photos AgeLapse wrote itself (captures,
  migrations, copies) are owned and always readable.
- Ownership is known from AgeLapse's own listings. If a file is replaced
  outside AgeLapse by another app's copy under the same name, the stored
  owner is stale until a listing with full read access shows it, and under
  limited access such a file can be reported missing once. Entries of files
  deleted outside AgeLapse are dropped only by a listing with full read
  access.
- On API 30+ a photo without an EXIF date has an empty `DATE_TAKEN` in
  Pictures (after a copy, a move or a rename); galleries sort it by its
  modified time, which AgeLapse preserves. This was so before these changes
  for copies too.
