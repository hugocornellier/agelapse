import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/photo_migration.dart';
import 'package:agelapse/services/shared_photo_flows.dart';
import 'package:agelapse/services/shared_photo_logic.dart';
import 'package:agelapse/services/shared_photo_storage.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Integration tests of [SharedPhotoStorage] itself: its real code, its real
/// state files and a real (ffi) database, with the Android side replaced by
/// [FakeNative], a MediaStore stand-in over a temporary "Pictures" folder.
///
/// Everything lives under the system temp folder (test mode): the app's
/// documents path, the database, Pictures and the no-backup state folder.

const channel = MethodChannel('com.hugocornellier.agelapse/shared_photos');

enum Consent { approve, decline, notAsked }

class FakeNative {
  final String pictures;

  /// Paths this install owns (MediaStore OWNER_PACKAGE_NAME is AgeLapse).
  final Set<String> owned = {};

  /// Android 14 "Select photos": files of other apps are invisible.
  bool partial = false;

  Consent consent = Consent.approve;

  /// While set, a consent dialog stays open until it completes.
  Completer<void>? holdConsent;

  /// Completes when a consent dialog opens.
  Completer<void> dialogOpened = Completer<void>();

  int consentDialogs = 0;
  final List<MethodCall> calls = [];

  /// Runs before each copyIn: lets a test put a file in the way.
  void Function(String folder, String name)? beforeCopyIn;

  /// Names moveToFolder refuses to move (no access to them, say).
  final Set<String> failMove = {};

  /// Gallery photos by MediaStore id (pathForId, moveMedia).
  final Map<int, String> media = {};

  /// Runs once on the file a moveMedia or rename just put in place (a file
  /// that changes during the move).
  void Function(String dest)? afterMove;

  /// Methods that answer with an error, as the native side does for any
  /// Throwable (an Error included) or a dialog that broke.
  final Set<String> errorOn = {};

  FakeNative(this.pictures);

  String dirOf(String folder) => p.join(pictures, 'AgeLapse', folder);

  bool visible(String path) => !partial || owned.contains(path);

  /// A file put in the folder by another app (camera, gallery, Files).
  File addForeign(String folder, String name, [String content = 'foreign']) {
    final f = File(p.join(dirOf(folder), name));
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
    return f;
  }

  Future<Object?> handle(MethodCall call) async {
    calls.add(call);
    if (errorOn.contains(call.method)) {
      throw PlatformException(code: 'shared_photos', message: 'boom');
    }
    final a = (call.arguments as Map?) ?? const {};
    switch (call.method) {
      case 'listFolder':
        final dir = Directory(dirOf(a['folder'] as String));
        if (!dir.existsSync()) return <Object?>[];
        return [
          for (final f in dir.listSync().whereType<File>())
            if (visible(f.path))
              {
                'name': p.basename(f.path),
                'size': f.lengthSync(),
                'owned': owned.contains(f.path),
              },
        ];
      case 'listFolders':
        final root = Directory(p.join(pictures, 'AgeLapse'));
        if (!root.existsSync()) return <String>[];
        return [
          for (final d in root.listSync().whereType<Directory>())
            p.basename(d.path),
        ];
      case 'copyIn':
        beforeCopyIn?.call(a['folder'] as String, a['name'] as String);
        final dest = File(p.join(dirOf(a['folder'] as String), a['name']));
        if (dest.existsSync()) return {'exists': true};
        dest.parent.createSync(recursive: true);
        File(a['src'] as String).copySync(dest.path);
        owned.add(dest.path);
        return {'path': dest.path};
      case 'delete':
        return _delete(
          (a['paths'] as List).cast<String>(),
          a['consent'] as bool? ?? true,
        );
      case 'readAccess':
        return partial ? 'partial' : 'full';
      case 'isPartialAccess':
        return partial;
      case 'removeEmptyFolder':
        final dir = Directory(dirOf(a['folder'] as String));
        if (dir.existsSync() && dir.listSync().isEmpty) {
          dir.deleteSync();
          return true;
        }
        return false;
      case 'requestWritePaths':
      case 'requestWrite':
        return true;
      case 'freeBytes':
        return 1 << 40;
      case 'moveToFolder':
        final moved = <String, String>{};
        final dir = dirOf(a['folder'] as String);
        for (final src in (a['paths'] as List).cast<String>()) {
          final name = p.basename(src);
          if (failMove.contains(name) || !File(src).existsSync()) continue;
          final to = p.join(dir, name);
          if (File(to).existsSync()) continue;
          Directory(dir).createSync(recursive: true);
          File(src).renameSync(to);
          if (owned.remove(src)) owned.add(to);
          moved[src] = to;
        }
        return {'moved': moved};
      case 'rename':
        final from = File(a['path'] as String);
        final to = p.join(from.parent.path, a['name'] as String);
        if (File(to).existsSync()) return null;
        from.renameSync(to);
        if (owned.remove(from.path)) owned.add(to);
        _afterMove(to);
        return to;
      case 'pathForId':
        return media[a['id'] as int];
      case 'moveMedia':
        final id = a['id'] as int;
        final from = File(media[id]!);
        final to = File(p.join(dirOf(a['folder'] as String), a['name']));
        if (to.existsSync()) return {'error': 'exists'};
        to.parent.createSync(recursive: true);
        from.renameSync(to.path);
        media[id] = to.path;
        _afterMove(to.path);
        return {'path': to.path};
    }
    return null;
  }

  void _afterMove(String dest) {
    final f = afterMove;
    afterMove = null;
    f?.call(dest);
  }

  Future<Map<String, Object?>> _delete(List<String> paths, bool ask) async {
    final deleted = <String>[];
    final failed = <String>[];
    final unseen = <String>[];
    final needConsent = <String>[];
    for (final path in paths) {
      final f = File(path);
      if (!visible(path)) {
        unseen.add(path);
      } else if (!f.existsSync()) {
        (partial ? unseen : deleted).add(path);
      } else if (owned.contains(path)) {
        f.deleteSync();
        owned.remove(path);
        deleted.add(path);
      } else {
        needConsent.add(path);
      }
    }
    var notAsked = false;
    if (needConsent.isNotEmpty && ask) {
      if (consent == Consent.notAsked) {
        notAsked = true;
      } else {
        consentDialogs++;
        if (!dialogOpened.isCompleted) dialogOpened.complete();
        final hold = holdConsent;
        if (hold != null) await hold.future;
        if (consent == Consent.approve) {
          for (final path in needConsent) {
            final f = File(path);
            if (f.existsSync()) f.deleteSync();
          }
        }
      }
    }
    for (final path in needConsent) {
      (File(path).existsSync() ? failed : deleted).add(path);
    }
    return {
      'deleted': deleted,
      'failed': failed,
      'unseen': unseen,
      if (notAsked) 'notAsked': true,
    };
  }
}

late Directory tmp;
late FakeNative native;
late String stateDir;
final storage = SharedPhotoStorage.instance;
const installId = '1765400000000';

void configure({int sdk = 34, String install = installId}) =>
    storage.debugConfigure(
      sdkInt: sdk,
      picturesRoot: native.pictures,
      installId: install,
      stateDir: stateDir,
    );

Future<int> newSharedProject(String folder) async {
  final id = await DB.instance.addProject(folder, 'face', 0);
  await storage.setUpNewProject(id, shared: true, folder: folder);
  return id;
}

/// A photo file in the project's photos_raw, with a database row unless
/// [row] is false.
Future<File> stagePhoto(
  int projectId,
  String ts, {
  bool row = true,
  String content = 'photo',
}) async {
  final staged = File(
    p.join(await DirUtils.getRawPhotoDirPath(projectId), '$ts.jpg'),
  );
  await staged.parent.create(recursive: true);
  await staged.writeAsString('$content $ts');
  if (row) {
    await DB.instance.addPhoto(
      ts,
      projectId,
      '.jpg',
      await staged.length(),
      'orig_$ts.jpg',
      'portrait',
    );
  }
  return staged;
}

/// A new photo as the camera or an import writes it: staged in photos_raw,
/// a database row, then placed.
Future<String> takePhoto(
  int projectId,
  String ts, {
  bool row = true,
  String content = 'photo',
}) async {
  final staged = await stagePhoto(projectId, ts, row: row, content: content);
  return storage.placeNewPhoto(projectId, staged.path);
}

Future<File> ownersFile(int projectId) async =>
    File(p.join(stateDir, 'project_$projectId', SharedPhotoStorage.ownersName));

/// What the owners file holds once the queued writes are done.
Future<OwnershipState> storedState(int projectId) async {
  await storage.debugFlushWrites();
  final f = await ownersFile(projectId);
  if (!f.existsSync()) return OwnershipState.empty;
  return decodeOwnershipFile(
    await f.readAsString(),
    installId: installId,
    sdkInt: storage.sdkInt,
  );
}

/// Drops every cached state, as a restart of the app does.
Future<void> restart() async {
  await storage.debugFlushWrites();
  storage.debugReset();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    test_config.isTestMode = true;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final docs = await DirUtils.getAppDocumentsDirPath();
    // Never anywhere near the user's real data.
    expect(p.isWithin(Directory.systemTemp.path, docs), isTrue);
    await DB.instance.createTablesIfNotExist();
  });

  tearDownAll(() async {
    final docs = await DirUtils.getAppDocumentsDirPath();
    if (p.isWithin(Directory.systemTemp.path, docs)) {
      try {
        await (await DB.instance.database).close();
      } catch (_) {}
      await Directory(docs).delete(recursive: true);
    }
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('shared_photos_test_');
    native = FakeNative(p.join(tmp.path, 'Pictures'));
    stateDir = p.join(tmp.path, 'no_backup', 'shared_photos');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, native.handle);
    storage.debugReset();
    configure();
  });

  tearDown(() async {
    await storage.debugFlushWrites();
    storage.debugReset();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await tmp.delete(recursive: true);
  });

  group('F1: project delete removes only the project\'s files', () {
    test('a file the user added, scanned and measured, stays', () async {
      final id = await newSharedProject('F1a');
      final photo = await takePhoto(id, '1700000000000');
      expect(p.dirname(photo), native.dirOf('F1a'));
      final foreign = native.addForeign('F1a', 'IMG_2024.jpg');

      // Opening the project scans the folder (the old code recorded a size
      // for every listed file, and a recorded size made it the project's).
      final scan = await storage.scanFolderChanges(id);
      expect(scan!.added, ['IMG_2024.jpg']);
      await restart();

      final files = await storage.sharedProjectFiles(id);
      expect(files.mine, ['1700000000000.jpg']);
      expect(files.others, 1);

      await storage.deleteSharedFolder(id);
      expect(File(photo).existsSync(), isFalse);
      expect(foreign.existsSync(), isTrue);
      expect(Directory(native.dirOf('F1a')).existsSync(), isTrue);
    });

    test('a file AgeLapse placed counts even without a photo row', () async {
      final id = await newSharedProject('F1b');
      // Placed, then the row never written (killed mid-import).
      final placed = await takePhoto(id, '1700000001000', row: false);
      await restart();
      final files = await storage.sharedProjectFiles(id);
      expect(files.mine, ['1700000001000.jpg']);
      await storage.deleteSharedFolder(id);
      expect(File(placed).existsSync(), isFalse);
      expect(Directory(native.dirOf('F1b')).existsSync(), isFalse);
    });

    test(
      'a file found in place under the photo\'s name is not placed',
      () async {
        final id = await newSharedProject('F1c');
        // Same name and bytes already in the folder: adopted as it is.
        native.addForeign('F1c', '1700000002000.jpg', 'photo 1700000002000');
        final path = await takePhoto(id, '1700000002000', row: false);
        expect(p.dirname(path), native.dirOf('F1c'));
        await restart();
        expect((await storage.sharedProjectFiles(id)).mine, isEmpty);
      },
    );

    test('project delete removes the stored state', () async {
      final id = await newSharedProject('F1d');
      await takePhoto(id, '1700000003000');
      await storage.debugFlushWrites();
      expect((await ownersFile(id)).existsSync(), isTrue);
      await storage.onProjectDeleted(id);
      expect(Directory(p.join(stateDir, 'project_$id')).existsSync(), isFalse);
    });
  });

  group('F2: ownership state from another install is not trusted', () {
    Future<(int, String)> projectWithInvisibleFile(String folder) async {
      final id = await newSharedProject(folder);
      const ts = '1700000010000';
      await DB.instance.addPhoto(ts, id, '.jpg', 5, 'o.jpg', 'portrait');
      // The file is there, but another install (or another app) owns it,
      // and with Select photos this install cannot see it.
      final f = native.addForeign(folder, '$ts.jpg');
      native.partial = true;
      return (id, f.path);
    }

    Future<void> writeOwners(int id, String install, int sdk) async {
      final f = await ownersFile(id);
      await f.parent.create(recursive: true);
      await f.writeAsString(
        encodeOwnershipFile(
          installId: install,
          sdkInt: sdk,
          owners: {'1700000010000.jpg': true},
          placed: {'1700000010000.jpg'},
        ),
      );
    }

    test('a restored file (other install) is dropped', () async {
      final (id, path) = await projectWithInvisibleFile('F2a');
      await writeOwners(id, '1111', 34);
      await restart();

      // Not known to be owned: not reported missing, and an unseen delete
      // is not taken as done.
      final scan = await storage.scanFolderChanges(id);
      expect(scan!.missing, isEmpty);
      final r = await storage.deleteShared([path], consent: false);
      expect(r.deleted, isEmpty);
      expect(r.failed, [path]);
      expect(File(path).existsSync(), isTrue);
      // Nor is it the project's file by placement.
      native.partial = false;
      await restart();
      final files = await storage.sharedProjectFiles(id);
      expect(files.mine, ['1700000010000.jpg']); // by its row only
    });

    test('this install\'s own file is trusted', () async {
      final (id, path) = await projectWithInvisibleFile('F2b');
      await writeOwners(id, installId, 34);
      await restart();
      final scan = await storage.scanFolderChanges(id);
      expect(scan!.missing, ['1700000010000.jpg']);
      final r = await storage.deleteShared([path], consent: false);
      expect(r.deleted, [path]);
    });

    test(
      'owners recorded on Android 10 are dropped after an upgrade',
      () async {
        final (id, path) = await projectWithInvisibleFile('F2c');
        await writeOwners(id, installId, 29);
        await restart();
        final r = await storage.deleteShared([path], consent: false);
        expect(r.failed, [path]);
      },
    );

    test('the old owners file in the project folder is ignored', () async {
      final (id, path) = await projectWithInvisibleFile('F2d');
      final old = File(
        p.join(
          await DirUtils.getProjectDirPath(id),
          SharedPhotoStorage.ownersName,
        ),
      );
      await old.parent.create(recursive: true);
      await old.writeAsString(encodeOwnership({'1700000010000.jpg': true}));
      await restart();
      final r = await storage.deleteShared([path], consent: false);
      expect(r.failed, [path]);
    });

    test('Android 10 records no owners', () async {
      configure(sdk: 29);
      final id = await newSharedProject('F2e');
      await takePhoto(id, '1700000011000');
      await restart();
      final st = decodeOwnershipFile(
        await (await ownersFile(id)).readAsString(),
        installId: installId,
        sdkInt: 29,
      );
      expect(st.owners, isEmpty);
      expect(st.placed, {'1700000011000.jpg'});
    });

    test('state is written stamped, in the no-backup folder', () async {
      final id = await newSharedProject('F2f');
      await takePhoto(id, '1700000012000');
      await storage.debugFlushWrites();
      final m = jsonDecode(await (await ownersFile(id)).readAsString()) as Map;
      expect(m['install'], installId);
      expect(m['sdk'], 34);
      expect(m['owners'], {'1700000012000.jpg': true});
      final legacy = File(
        p.join(
          await DirUtils.getProjectDirPath(id),
          SharedPhotoStorage.ownersName,
        ),
      );
      expect(legacy.existsSync(), isFalse);
    });
  });

  group('F6: stale entries are dropped when the folder is fully visible', () {
    test('a placed file deleted outside AgeLapse is forgotten', () async {
      final id = await newSharedProject('F6a');
      const ts = '1700000020000';
      // Placed with no row (killed mid-import), then deleted in the gallery.
      final path = await takePhoto(id, ts, row: false);
      expect((await storedState(id)).placed, {'$ts.jpg'});
      File(path).deleteSync();
      native.owned.remove(path);

      // Select photos: absent may mean invisible, so nothing is dropped.
      native.partial = true;
      await restart();
      await storage.folderOf(id);
      expect((await storedState(id)).placed, {'$ts.jpg'});
      expect((await storedState(id)).owners, {'$ts.jpg': true});

      native.partial = false;
      await restart();
      await storage.folderOf(id);
      final st = await storedState(id);
      expect(st.placed, isEmpty);
      expect(st.owners, isEmpty);

      // A later file of the same name from another app is not the project's.
      final foreign = native.addForeign('F6a', '$ts.jpg');
      await restart();
      expect((await storage.sharedProjectFiles(id)).mine, isEmpty);
      await storage.deleteSharedFolder(id);
      expect(foreign.existsSync(), isTrue);
    });

    test('a missing photo that still has a row keeps its entry', () async {
      final id = await newSharedProject('F6b');
      const ts = '1700000021000';
      final path = await takePhoto(id, ts);
      File(path).deleteSync();
      native.owned.remove(path);
      await restart();
      await storage.folderOf(id);
      final st = await storedState(id);
      expect(st.owners, {'$ts.jpg': true});
      expect(st.placed, {'$ts.jpg'});
      // Still reported missing, so the user decides.
      final scan = await storage.scanFolderChanges(id);
      expect(scan!.missing, ['$ts.jpg']);
    });
  });

  group('F7: a migration that finds a file in place does not own it', () {
    test('adopted: no owner, not placed; copied: owned and placed', () async {
      final id = await DB.instance.addProject('F7a', 'face', 0);
      await storage.setUpNewProject(id, shared: false);
      const adopted = '1700000030000';
      const copied = '1700000031000';
      await stagePhoto(id, adopted);
      await stagePhoto(id, copied);
      // The same photo is already in the folder (from before a reinstall,
      // say), owned by nobody this install knows.
      native.beforeCopyIn = (folder, name) {
        if (name == '$adopted.jpg') {
          native.addForeign(folder, name, 'photo $adopted');
        }
      };
      // Select photos: the listing after the move cannot show that file, so
      // what the move noted about it is all there is.
      native.partial = true;
      final out = await storage.migrate(id, MigrationDirection.toShared);
      expect(out.result.failed, isEmpty);
      final folder = await storage.folderOf(id);
      expect(
        File(p.join(native.dirOf(folder), '$adopted.jpg')).existsSync(),
        isTrue,
      );
      final st = await storedState(id);
      expect(st.owners, {'$copied.jpg': true});
      expect(st.placed, {'$copied.jpg'});
    });
  });

  group('F4: trash keeps a copy until the photo leaves the trash', () {
    /// A project photo in Pictures that another app owns (moved in from the
    /// gallery, or from before a reinstall): taking it out needs consent.
    Future<(int, String, String)> foreignPhoto(String folder) async {
      final id = await newSharedProject(folder);
      const ts = '1700000040000';
      await DB.instance.addPhoto(ts, id, '.jpg', 5, 'o.jpg', 'portrait');
      final shared = native.addForeign(folder, '$ts.jpg', 'photo $ts').path;
      final internal = p.join(await DirUtils.getRawPhotoDirPath(id), '$ts.jpg');
      return (id, shared, internal);
    }

    test('approved: the photo lives on in app storage', () async {
      final (id, shared, internal) = await foreignPhoto('F4a');
      await storage.onSoftDeleted(id, shared);
      expect(File(internal).existsSync(), isTrue);
      await storage.flushTrashMoves();
      expect(native.consentDialogs, 1);
      expect(File(shared).existsSync(), isFalse);
      expect(File(internal).readAsStringSync(), 'photo 1700000040000');
      final path = await storage.resolveRawPath(
        id,
        '1700000040000.jpg',
        internal,
      );
      expect(path, internal);
    });

    test('declined: both copies stay, permanent delete takes both', () async {
      final (id, shared, internal) = await foreignPhoto('F4b');
      native.consent = Consent.decline;
      await storage.onSoftDeleted(id, shared);
      await storage.flushTrashMoves();
      expect(File(shared).existsSync(), isTrue);
      expect(File(internal).existsSync(), isTrue);

      native.consent = Consent.approve;
      expect(await storage.deleteRawFile(id, shared), isTrue);
      expect(File(shared).existsSync(), isFalse);
      expect(File(internal).existsSync(), isFalse);
    });

    test('approved late, after a reported refusal: still one copy', () async {
      final (id, shared, internal) = await foreignPhoto('F4c');
      native.consent = Consent.decline;
      await storage.onSoftDeleted(id, shared);
      await storage.flushTrashMoves();
      // Android carries out an approval after AgeLapse stopped waiting.
      File(shared).deleteSync();
      expect(File(internal).readAsStringSync(), 'photo 1700000040000');
      await storage.reload(id);
      expect(
        await storage.resolveRawPath(id, '1700000040000.jpg', internal),
        internal,
      );
    });

    test('a copy gone missing is not reported kept', () async {
      final (id, shared, internal) = await foreignPhoto('F4d');
      await storage.onSoftDeleted(id, shared);
      File(internal).deleteSync();
      native.consent = Consent.decline;
      await storage.flushTrashMoves();
      // Nothing claims the photo moved into the app.
      await storage.reload(id);
      expect(
        await storage.resolveRawPath(id, '1700000040000.jpg', internal),
        shared,
      );
    });

    test(
      'restored before the dialog: no dialog, the gallery file stays',
      () async {
        final (id, shared, internal) = await foreignPhoto('F4e');
        await storage.onSoftDeleted(id, shared);
        await storage.onRestored(id, '1700000040000.jpg');
        await storage.flushTrashMoves();
        expect(native.consentDialogs, 0);
        expect(File(shared).readAsStringSync(), 'photo 1700000040000');
        expect(File(internal).existsSync(), isFalse);
      },
    );

    test(
      'restored while the dialog is open: waits, then keeps the photo',
      () async {
        final (id, shared, internal) = await foreignPhoto('F4f');
        await storage.onSoftDeleted(id, shared);
        native.holdConsent = Completer<void>();
        final flush = storage.flushTrashMoves();
        await native.dialogOpened.future;
        var restored = false;
        final restore = storage
            .onRestored(id, '1700000040000.jpg')
            .then((_) => restored = true);
        // The restore does not touch the files while the dialog is open.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(restored, isFalse);
        expect(File(internal).existsSync(), isTrue);
        // The user approves: the gallery file goes, then the restore puts the
        // internal copy back in Pictures.
        native.holdConsent!.complete();
        await flush;
        await restore;
        final back = File(p.join(native.dirOf('F4f'), '1700000040000.jpg'));
        expect(back.readAsStringSync(), 'photo 1700000040000');
        expect(native.owned, contains(back.path));
      },
    );

    test('F3: in the background no dialog, asked again on return', () async {
      final (id, shared, internal) = await foreignPhoto('F4h');
      await storage.onSoftDeleted(id, shared);
      // The user pressed Home before the dialog came up.
      native.consent = Consent.notAsked;
      await storage.flushTrashMoves();
      expect(native.consentDialogs, 0);
      expect(File(shared).existsSync(), isTrue);
      expect(File(internal).existsSync(), isTrue);
      // Back in the app: the dialog comes up now.
      native.consent = Consent.approve;
      await storage.retryTrashMoves();
      expect(native.consentDialogs, 1);
      expect(File(shared).existsSync(), isFalse);
      expect(File(internal).readAsStringSync(), 'photo 1700000040000');
      // Nothing left to ask.
      await storage.retryTrashMoves();
      expect(native.consentDialogs, 1);
    });

    test('a trashed photo kept in the app is not "left behind"', () async {
      final (id, shared, _) = await foreignPhoto('F4g');
      await storage.onSoftDeleted(id, shared);
      await storage.flushTrashMoves();
      await DB.instance.softDeletePhoto(1700000040000, id);
      expect(await storage.photosLeftBehindCount(id), 0);
    });
  });

  group('fix3 F1: an unfinished move is never overwritten', () {
    /// A shared project renamed while one photo cannot be moved: the rename
    /// keeps its journal, and that photo is only found through it.
    Future<(int, String)> renameLeavingOne(String from, String to) async {
      final id = await newSharedProject(from);
      await takePhoto(id, '1700000060000');
      await takePhoto(id, '1700000061000');
      native.failMove.add('1700000061000.jpg');
      final o = await storage.onProjectRenamed(id, to);
      expect(o!.result.failed.keys, ['1700000061000']);
      expect(await storage.hasPendingMigration(id), isTrue);
      final left = p.join(native.dirOf(from), '1700000061000.jpg');
      expect(File(left).existsSync(), isTrue);
      return (id, left);
    }

    test('pending move journal, then toInternal', () async {
      final (id, left) = await renameLeavingOne('R1a', 'R1a new');
      final journal = File(await storage.debugJournalPath(id));
      final before = journal.readAsStringSync();

      final o = await storage.migrate(id, MigrationDirection.toInternal);
      expect(o.started, isFalse);
      expect(o.blockedReason, 'pending');
      // The journal is untouched, so the photo left behind is still found.
      expect(journal.readAsStringSync(), before);
      await restart();
      final internal = p.join(
        await DirUtils.getRawPhotoDirPath(id),
        '1700000061000.jpg',
      );
      expect(
        await storage.resolveRawPath(id, '1700000061000.jpg', internal),
        left,
      );
      expect(await storage.isShared(id), isTrue);

      // Once the move can finish, it does, and the switch works again.
      native.failMove.clear();
      final r = await storage.resumePending(id);
      expect(r!.result.failed, isEmpty);
      expect(await storage.hasPendingMigration(id), isFalse);
      expect(File(left).existsSync(), isFalse);
      final out = await storage.migrate(id, MigrationDirection.toInternal);
      expect(out.result.failed, isEmpty);
      expect(File(internal).readAsStringSync(), 'photo 1700000061000');
      expect(
        File(
          p.join(await DirUtils.getRawPhotoDirPath(id), '1700000060000.jpg'),
        ).readAsStringSync(),
        'photo 1700000060000',
      );
    });

    test('a retry is refused too while a move is pending', () async {
      final (id, _) = await renameLeavingOne('R1b', 'R1b new');
      final o = await storage.migrate(
        id,
        MigrationDirection.toShared,
        retry: true,
      );
      expect(o.blockedReason, 'pending');
      final j = await MigrationJournal.load(await storage.debugJournalPath(id));
      expect(j!.header.direction, MigrationDirection.move);
    });

    test('creating a journal never replaces one', () async {
      final path = p.join(tmp.path, 'j', SharedPhotoStorage.journalName);
      const h = MigrationHeader(
        direction: MigrationDirection.move,
        folder: 'B',
        fromFolder: 'A',
        startedMs: 1,
      );
      final j = await MigrationJournal.create(path, h);
      await j.record('1', MigrationState.failed, 'move_failed');
      final before = File(path).readAsStringSync();
      await expectLater(
        MigrationJournal.create(
          path,
          const MigrationHeader(
            direction: MigrationDirection.toInternal,
            folder: 'B',
            startedMs: 2,
          ),
        ),
        throwsA(isA<MigrationJournalExists>()),
      );
      expect(File(path).readAsStringSync(), before);
    });
  });

  group('fix3 F2: photos in the trash stay out of the gallery', () {
    Future<void> trash(int id, String ts, String rawPath) async {
      await DB.instance.softDeletePhoto(int.parse(ts), id);
      await storage.onSoftDeleted(id, rawPath);
    }

    test('a retry does not copy a trashed photo back', () async {
      final id = await newSharedProject('T2a');
      final kept = await takePhoto(id, '1700000070000');
      final gone = await takePhoto(id, '1700000071000');
      await trash(id, '1700000071000', gone);
      final internal = p.join(
        await DirUtils.getRawPhotoDirPath(id),
        '1700000071000.jpg',
      );
      expect(File(gone).existsSync(), isFalse);
      expect(File(internal).existsSync(), isTrue);

      final o = await storage.migrate(
        id,
        MigrationDirection.toShared,
        retry: true,
      );
      expect(o.result.failed, isEmpty);
      expect(File(gone).existsSync(), isFalse);
      expect(File(internal).readAsStringSync(), 'photo 1700000071000');
      expect(File(kept).existsSync(), isTrue);
    });

    test('turning shared mode on leaves trashed photos in the app', () async {
      final id = await DB.instance.addProject('T2b', 'face', 0);
      await storage.setUpNewProject(id, shared: false);
      await stagePhoto(id, '1700000072000');
      final trashed = await stagePhoto(id, '1700000073000');
      await DB.instance.softDeletePhoto(1700000073000, id);
      final o = await storage.migrate(id, MigrationDirection.toShared);
      expect(o.result.failed, isEmpty);
      final dir = native.dirOf(await storage.folderOf(id));
      expect(File(p.join(dir, '1700000072000.jpg')).existsSync(), isTrue);
      expect(File(p.join(dir, '1700000073000.jpg')).existsSync(), isFalse);
      expect(trashed.readAsStringSync(), 'photo 1700000073000');
      // Restoring it puts it in Pictures, as for any restore.
      await DB.instance.restorePhotoFromTrash(1700000073000, id);
      await storage.onRestored(id, '1700000073000.jpg');
      expect(File(p.join(dir, '1700000073000.jpg')).existsSync(), isTrue);
    });

    /// A trashed photo another app owns: its gallery file waits for the
    /// consent dialog, its copy is kept in the app.
    Future<(int, String, String)> queuedTrash(String folder) async {
      final id = await newSharedProject(folder);
      const ts = '1700000074000';
      await DB.instance.addPhoto(ts, id, '.jpg', 5, 'o.jpg', 'portrait');
      final shared = native.addForeign(folder, '$ts.jpg', 'photo $ts').path;
      await trash(id, ts, shared);
      final internal = p.join(await DirUtils.getRawPhotoDirPath(id), '$ts.jpg');
      expect(File(shared).existsSync(), isTrue);
      expect(File(internal).existsSync(), isTrue);
      return (id, shared, internal);
    }

    for (final direction in [
      MigrationDirection.toShared,
      MigrationDirection.toInternal,
    ]) {
      test('a ${direction.name} run while the consent is queued', () async {
        final (id, shared, internal) = await queuedTrash(
          'T2c ${direction.name}',
        );
        final o = await storage.migrate(id, direction, retry: true);
        expect(o.started, isTrue);
        // The dialog comes after the run, and the user approves.
        await storage.flushTrashMoves();
        expect(native.consentDialogs, 1);
        expect(File(shared).existsSync(), isFalse);
        expect(File(internal).readAsStringSync(), 'photo 1700000074000');
      });
    }

    test('a rename while the consent is queued leaves that photo', () async {
      final (id, shared, internal) = await queuedTrash('T2e');
      final o = await storage.onProjectRenamed(id, 'T2e new');
      expect(o!.result.failed, isEmpty);
      await storage.flushTrashMoves();
      // Not moved into the new folder (it would be back in the gallery);
      // the dialog took it out of the old one; the app keeps its copy.
      expect(
        File(p.join(native.dirOf('T2e new'), '1700000074000.jpg')).existsSync(),
        isFalse,
      );
      expect(File(shared).existsSync(), isFalse);
      expect(File(internal).readAsStringSync(), 'photo 1700000074000');
    });

    test('a run while the consent dialog is open waits for it', () async {
      final (id, shared, internal) = await queuedTrash('T2d');
      native.holdConsent = Completer<void>();
      final flush = storage.flushTrashMoves();
      await native.dialogOpened.future;
      var done = false;
      final run = storage
          .migrate(id, MigrationDirection.toShared, retry: true)
          .then((o) => done = true);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(done, isFalse);
      expect(File(internal).existsSync(), isTrue);
      native.holdConsent!.complete();
      await flush;
      await run;
      expect(File(shared).existsSync(), isFalse);
      expect(File(internal).readAsStringSync(), 'photo 1700000074000');
    });
  });

  group('fix3 F4: journal and sizes live outside Auto Backup', () {
    String inState(int id, String name) =>
        p.join(stateDir, 'project_$id', name);
    Future<String> inProject(int id, String name) async =>
        p.join(await DirUtils.getProjectDirPath(id), name);

    test('written in the no-backup folder, stamped', () async {
      final id = await newSharedProject('J4a');
      await takePhoto(id, '1700000080000');
      native.failMove.add('1700000080000.jpg');
      await storage.onProjectRenamed(id, 'J4a new');
      await storage.debugFlushWrites();
      expect(
        await storage.debugJournalPath(id),
        inState(id, SharedPhotoStorage.journalName),
      );
      final j = await MigrationJournal.load(
        inState(id, SharedPhotoStorage.journalName),
      );
      expect(j!.header.install, installId);
      expect(
        File(inState(id, SharedPhotoStorage.sizesName)).existsSync(),
        isTrue,
      );
      expect(
        File(await inProject(id, SharedPhotoStorage.journalName)).existsSync(),
        isFalse,
      );
      expect(
        File(await inProject(id, SharedPhotoStorage.sizesName)).existsSync(),
        isFalse,
      );
      // Project delete takes them along.
      await storage.onProjectDeleted(id);
      expect(Directory(p.join(stateDir, 'project_$id')).existsSync(), isFalse);
    });

    /// A journal where earlier builds kept it, as a rename that left one
    /// photo in the old folder wrote it.
    Future<(int, String)> legacyJournal(String from, int startedMs) async {
      final id = await newSharedProject('$from new');
      await stagePhoto(id, '1700000081000', row: true);
      final left = native.addForeign(from, '1700000081000.jpg', 'photo x');
      native.owned.add(left.path);
      final path = await inProject(id, SharedPhotoStorage.journalName);
      final j = await MigrationJournal.create(
        path,
        MigrationHeader(
          direction: MigrationDirection.move,
          folder: '$from new',
          fromFolder: from,
          startedMs: startedMs,
        ),
      );
      await j.record('1700000081000', MigrationState.failed, 'move_failed');
      await restart();
      return (id, left.path);
    }

    test('an old journal of this install moves over and resumes', () async {
      final (id, left) = await legacyJournal(
        'J4b',
        int.parse(installId) + 1000,
      );
      expect(await storage.hasPendingMigration(id), isTrue);
      expect(
        File(await inProject(id, SharedPhotoStorage.journalName)).existsSync(),
        isFalse,
      );
      final o = await storage.resumePending(id);
      expect(o!.result.failed, isEmpty);
      expect(File(left).existsSync(), isFalse);
      expect(
        File(
          p.join(native.dirOf('J4b new'), '1700000081000.jpg'),
        ).readAsStringSync(),
        'photo x',
      );
      expect(await storage.hasPendingMigration(id), isFalse);
    });

    test('a journal restored from a backup never runs', () async {
      final (id, left) = await legacyJournal(
        'J4c',
        int.parse(installId) - 1000,
      );
      expect(await storage.hasPendingMigration(id), isFalse);
      expect(await storage.resumePending(id), isNull);
      expect(
        File(await inProject(id, SharedPhotoStorage.journalName)).existsSync(),
        isFalse,
      );
      expect(File(left).readAsStringSync(), 'photo x');
      expect(native.calls.where((c) => c.method == 'moveToFolder'), isEmpty);
    });

    test('a journal stamped by another install never runs', () async {
      final id = await newSharedProject('J4d');
      await takePhoto(id, '1700000082000');
      native.failMove.add('1700000082000.jpg');
      await storage.onProjectRenamed(id, 'J4d new');
      expect(await storage.hasPendingMigration(id), isTrue);
      await restart();
      configure(install: '1765400099999');
      native.failMove.clear();
      expect(await storage.hasPendingMigration(id), isFalse);
      expect(await storage.resumePending(id), isNull);
      expect(
        File(p.join(native.dirOf('J4d'), '1700000082000.jpg')).existsSync(),
        isTrue,
      );
    });

    test('an old sizes file moves over unless restored', () async {
      final a = await newSharedProject('J4e');
      final b = await newSharedProject('J4f');
      for (final id in [a, b]) {
        final f = File(await inProject(id, SharedPhotoStorage.sizesName));
        await f.parent.create(recursive: true);
        await f.writeAsString('{"1700000083000.jpg": 5}');
      }
      await File(
        await inProject(b, SharedPhotoStorage.sizesName),
      ).setLastModified(
        DateTime.fromMillisecondsSinceEpoch(int.parse(installId) - 1000),
      );
      await restart();
      // Any read of the state moves the files.
      await storage.hasPendingMigration(a);
      await storage.hasPendingMigration(b);
      expect(
        File(inState(a, SharedPhotoStorage.sizesName)).readAsStringSync(),
        '{"1700000083000.jpg": 5}',
      );
      expect(
        File(inState(b, SharedPhotoStorage.sizesName)).existsSync(),
        isFalse,
      );
      for (final id in [a, b]) {
        expect(
          File(await inProject(id, SharedPhotoStorage.sizesName)).existsSync(),
          isFalse,
        );
      }
    });
  });

  group('fix3 F6: a native error or an unanswered dialog loses nothing', () {
    test('the trash consent call fails: both copies stay', () async {
      final id = await newSharedProject('E6a');
      const ts = '1700000090000';
      await DB.instance.addPhoto(ts, id, '.jpg', 5, 'o.jpg', 'portrait');
      final shared = native.addForeign('E6a', '$ts.jpg', 'photo $ts').path;
      await DB.instance.softDeletePhoto(int.parse(ts), id);
      await storage.onSoftDeleted(id, shared);
      native.errorOn.add('delete');
      await storage.flushTrashMoves();
      final internal = p.join(await DirUtils.getRawPhotoDirPath(id), '$ts.jpg');
      expect(File(shared).existsSync(), isTrue);
      expect(File(internal).readAsStringSync(), 'photo $ts');
      // The system carries out the approval later anyway: one copy left.
      File(shared).deleteSync();
      await storage.reload(id);
      expect(await storage.resolveRawPath(id, '$ts.jpg', internal), internal);
      // A permanent delete later takes the copy kept in the app.
      native.errorOn.clear();
      expect(await storage.deleteRawFile(id, shared), isTrue);
      expect(File(internal).existsSync(), isFalse);
    });

    test('the move call fails: the photo stays where it was', () async {
      final id = await newSharedProject('E6b');
      final photo = await takePhoto(id, '1700000091000');
      native.errorOn.add('moveToFolder');
      final o = await storage.onProjectRenamed(id, 'E6b new');
      expect(o!.result.failed.keys, ['1700000091000']);
      expect(File(photo).readAsStringSync(), 'photo 1700000091000');
      expect(await storage.hasPendingMigration(id), isTrue);
      final internal = p.join(
        await DirUtils.getRawPhotoDirPath(id),
        '1700000091000.jpg',
      );
      expect(
        await storage.resolveRawPath(id, '1700000091000.jpg', internal),
        photo,
      );
    });
  });

  group('fix3 F7: project delete while a move is not finished', () {
    test(
      'a rename left half done: both folders are counted and deleted',
      () async {
        final id = await newSharedProject('D7a');
        final moved = await takePhoto(id, '1700000100000');
        await takePhoto(id, '1700000101000');
        native.addForeign('D7a', 'IMG_1.jpg');
        native.failMove.add('1700000101000.jpg');
        await storage.onProjectRenamed(id, 'D7a new');
        expect(await storage.hasPendingMigration(id), isTrue);
        await restart();
        final newCopy = p.join(native.dirOf('D7a new'), p.basename(moved));
        final left = p.join(native.dirOf('D7a'), '1700000101000.jpg');
        expect(File(newCopy).existsSync(), isTrue);
        expect(File(left).existsSync(), isTrue);

        // The photos not moved yet are in the old folder.
        expect(await storage.pendingFromFolder(id), 'D7a');
        expect(await storage.folderOf(id), 'D7a new');

        final files = await storage.sharedProjectFiles(id);
        expect(files.mine, ['1700000100000.jpg']);
        expect(files.fromFolder, 'D7a');
        expect(files.fromMine, ['1700000101000.jpg']);
        expect(files.others, 1);
        expect(files.appOnly, 0);

        await storage.deleteSharedFolder(id);
        await storage.onProjectDeleted(id);
        expect(File(newCopy).existsSync(), isFalse);
        expect(File(left).existsSync(), isFalse);
        expect(Directory(native.dirOf('D7a new')).existsSync(), isFalse);
        // The user's file stays, and so does its folder.
        expect(
          File(p.join(native.dirOf('D7a'), 'IMG_1.jpg')).existsSync(),
          isTrue,
        );
        expect(File(await storage.debugJournalPath(id)).existsSync(), isFalse);
      },
    );

    test('files AgeLapse placed with no rows stay the project\'s in the old '
        'folder after a restart', () async {
      final id = await newSharedProject('D7e');
      await takePhoto(id, '1700000108000');
      await takePhoto(id, '1700000109000');
      native.failMove.add('1700000109000.jpg');
      await storage.onProjectRenamed(id, 'D7e new');
      expect(await storage.hasPendingMigration(id), isTrue);
      // Only what AgeLapse recorded as placed names them now.
      await DB.instance.deletePhoto(1700000108000, id);
      await DB.instance.deletePhoto(1700000109000, id);
      await restart();
      // Full access: the old folder's file is not taken for gone.
      final files = await storage.sharedProjectFiles(id);
      expect(files.mine, ['1700000108000.jpg']);
      expect(files.fromFolder, 'D7e');
      expect(files.fromMine, ['1700000109000.jpg']);
      expect(files.others, 0);
    });

    test('kept: a half done rename leaves both folders as they are', () async {
      final id = await newSharedProject('D7b');
      await takePhoto(id, '1700000102000');
      await takePhoto(id, '1700000103000');
      native.failMove.add('1700000103000.jpg');
      await storage.onProjectRenamed(id, 'D7b new');
      await storage.onProjectDeleted(id);
      expect(
        File(p.join(native.dirOf('D7b new'), '1700000102000.jpg')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(native.dirOf('D7b'), '1700000103000.jpg')).existsSync(),
        isTrue,
      );
      expect(File(await storage.debugJournalPath(id)).existsSync(), isFalse);
    });

    test(
      'a move to Pictures not finished: the rest are counted as app only',
      () async {
        final id = await DB.instance.addProject('D7c', 'face', 0);
        await storage.setUpNewProject(id, shared: false);
        await stagePhoto(id, '1700000104000');
        await stagePhoto(id, '1700000105000');
        native.beforeCopyIn = (folder, name) {
          if (name == '1700000105000.jpg') {
            throw PlatformException(code: 'shared_photos', message: 'full');
          }
        };
        await storage.migrate(id, MigrationDirection.toShared);
        native.beforeCopyIn = null;
        final files = await storage.sharedProjectFiles(id);
        expect(files.mine, ['1700000104000.jpg']);
        expect(files.fromFolder, isNull);
        expect(files.appOnly, 1);
      },
    );

    test(
      'a move back to the app not finished: the moved ones are app only',
      () async {
        final id = await newSharedProject('D7d');
        final moved = await takePhoto(id, '1700000106000');
        final stays = await takePhoto(id, '1700000107000');
        // The app was closed halfway: the first photo is back in the app
        // and gone from Pictures, the second is still in Pictures.
        final j = await MigrationJournal.create(
          await storage.debugJournalPath(id),
          MigrationHeader(
            direction: MigrationDirection.toInternal,
            folder: 'D7d',
            startedMs: DateTime.now().millisecondsSinceEpoch,
            install: installId,
          ),
        );
        final internal = p.join(
          await DirUtils.getRawPhotoDirPath(id),
          p.basename(moved),
        );
        File(moved).copySync(internal);
        File(moved).deleteSync();
        await j.record('1700000106000', MigrationState.done);
        await restart();
        expect(await storage.hasPendingMigration(id), isTrue);

        final files = await storage.sharedProjectFiles(id);
        expect(files.mine, [p.basename(stays)]);
        expect(files.appOnly, 1);
        // Kept: the photo in Pictures stays, the one in the app goes with
        // the project (the dialog says so).
        await storage.onProjectDeleted(id);
        expect(File(stays).existsSync(), isTrue);
      },
    );
  });

  group('fix3 F8: an original that changes during its move is kept aside', () {
    /// A gallery photo picked for a Move import, and its staged copy.
    Future<(int, File, File)> importMove(String folder, String ts) async {
      final id = await newSharedProject(folder);
      final gallery = Directory(p.join(native.pictures, '..', 'DCIM'));
      gallery.createSync(recursive: true);
      final original = File(p.join(gallery.path, 'IMG_$ts.jpg'))
        ..writeAsStringSync('photo $ts');
      native.media[int.parse(ts)] = original.path;
      final staged = await stagePhoto(id, ts);
      storage.resetImportStats();
      storage.registerMoveSource('/import/$ts', int.parse(ts));
      return (id, original, staged);
    }

    test('moved: renamed aside, the copy placed, the user told', () async {
      final (id, original, staged) = await importMove('M8a', '1700000110000');
      native.afterMove = (dest) => File(dest).writeAsStringSync('changed');
      final placed = await storage.placeNewPhoto(
        id,
        staged.path,
        importSourcePath: '/import/1700000110000',
      );
      final dir = native.dirOf('M8a');
      expect(placed, p.join(dir, '1700000110000.jpg'));
      expect(File(placed).readAsStringSync(), 'photo 1700000110000');
      final aside = p.join(dir, 'IMG_1700000110000.jpg');
      expect(File(aside).readAsStringSync(), 'changed');
      expect(original.existsSync(), isFalse);
      expect(storage.importMovedAside, [aside]);
      expect(storage.importMoved, 0);
      expect(storage.importCopiedInsteadOfMoved, 1);
      // The folder check does not offer it as a new photo.
      expect(await storage.ignoredNames(id), contains('IMG_1700000110000.jpg'));
      await restart();
      final scan = await storage.scanFolderChanges(id);
      expect(scan?.added ?? const <String>[], isEmpty);
      expect(
        await storage.resolveRawPath(id, '1700000110000.jpg', staged.path),
        placed,
      );
    });

    test('its own name taken: a free name, nothing overwritten', () async {
      final (id, _, staged) = await importMove('M8b', '1700000111000');
      final mine = native.addForeign('M8b', 'IMG_1700000111000.jpg', 'mine');
      native.afterMove = (dest) => File(dest).writeAsStringSync('changed');
      final placed = await storage.placeNewPhoto(
        id,
        staged.path,
        importSourcePath: '/import/1700000111000',
      );
      expect(File(placed).readAsStringSync(), 'photo 1700000111000');
      expect(mine.readAsStringSync(), 'mine');
      final aside = storage.importMovedAside.single;
      expect(
        p.basename(aside),
        matches(RegExp(r'^IMG_1700000111000-original-\d+\.jpg$')),
      );
      expect(File(aside).readAsStringSync(), 'changed');
    });

    test('a file of the folder renamed in place: back to its name', () async {
      final id = await newSharedProject('M8c');
      final inFolder = native.addForeign(
        'M8c',
        'PXL_1.jpg',
        'photo 1700000112000',
      );
      final staged = await stagePhoto(id, '1700000112000');
      storage.resetImportStats();
      storage.registerInPlaceSource('/import/x', inFolder.path);
      native.afterMove = (dest) => File(dest).writeAsStringSync('changed');
      final placed = await storage.placeNewPhoto(
        id,
        staged.path,
        importSourcePath: '/import/x',
      );
      expect(File(placed).readAsStringSync(), 'photo 1700000112000');
      expect(inFolder.readAsStringSync(), 'changed');
      expect(storage.importMovedAside, [inFolder.path]);
    });

    test('the message names the file and the folder', () {
      expect(
        movedAsideMessage([
          '/x/Pictures/AgeLapse/Mia/IMG_1.jpg',
        ], 'Pictures/AgeLapse/Mia'),
        'One original changed while it was moved, so the project uses a '
        'copy. The original is kept in Pictures/AgeLapse/Mia as IMG_1.jpg.',
      );
      expect(movedAsideMessage(const [], 'x'), isNull);
    });
  });

  group('fix3 F3: project open catches up lost date rescans', () {
    Iterable<MethodCall> rescans() =>
        native.calls.where((c) => c.method == 'rescanDateTaken');

    test('asks once per project per run, bounded, for its folder', () async {
      final id = await newSharedProject('T3a');
      await storage.rescanDateTaken(id);
      await storage.rescanDateTaken(id);
      expect(rescans().length, 1);
      final a = rescans().single.arguments as Map;
      expect(a['folder'], 'T3a');
      expect(a['limit'], SharedPhotoStorage.dateRescanLimit);
      expect(SharedPhotoStorage.dateRescanLimit, lessThanOrEqualTo(100));
      // The next run of the app asks again.
      await restart();
      await storage.rescanDateTaken(id);
      expect(rescans().length, 2);
    });

    test('not for a project in the app, nor on Android 10', () async {
      final id = await DB.instance.addProject('T3b', 'face', 0);
      await storage.setUpNewProject(id, shared: false);
      await storage.rescanDateTaken(id);
      configure(sdk: 29);
      final legacy = await newSharedProject('T3c');
      await storage.rescanDateTaken(legacy);
      expect(rescans(), isEmpty);
    });

    test('a failing call is only logged', () async {
      final id = await newSharedProject('T3d');
      native.errorOn.add('rescanDateTaken');
      await storage.rescanDateTaken(id);
      expect(rescans().length, 1);
    });
  });

  group('F5: concurrent writes of the state files', () {
    test(
      'many photos and loads at once: every entry kept, no temp left',
      () async {
        final id = await newSharedProject('F5a');
        final stamps = [for (var i = 0; i < 24; i++) '${1700000050000 + i}'];
        // Photos placed, the state reloaded and dropped, all at the same time.
        await Future.wait([
          for (final ts in stamps) takePhoto(id, ts),
          for (var i = 0; i < 6; i++) storage.reload(id),
        ]);
        await storage.debugFlushWrites();

        final state = await storedState(id);
        for (final ts in stamps) {
          expect(state.owners['$ts.jpg'], isTrue, reason: ts);
          expect(state.placed, contains('$ts.jpg'));
        }
        final sizesFile = File(
          p.join(stateDir, 'project_$id', SharedPhotoStorage.sizesName),
        );
        final sizes = (jsonDecode(await sizesFile.readAsString()) as Map)
            .cast<String, int>();
        for (final ts in stamps) {
          expect(sizes['$ts.jpg'], 'photo $ts'.length, reason: ts);
        }
        final leftovers = [
          ...Directory(p.join(stateDir, 'project_$id')).listSync(),
          ...Directory(await DirUtils.getProjectDirPath(id)).listSync(),
        ].where((e) => e.path.endsWith('.tmp'));
        expect(leftovers, isEmpty);

        // A fresh start reads the same state back.
        await restart();
        configure();
        final again = await storedState(id);
        expect(again.owners.length, stamps.length);
      },
    );
  });

  group('review4 A: a cancelled rename never loses track of a photo', () {
    Future<String> rawPath(int id, String name) async =>
        p.join(await DirUtils.getRawPhotoDirPath(id), name);

    Future<String> resolve(int id, String name) async =>
        storage.resolveRawPath(id, name, await rawPath(id, name));

    List<String> namesIn(String folder) {
      final d = Directory(native.dirOf(folder));
      if (!d.existsSync()) return [];
      return [
        for (final f in d.listSync().whereType<File>()) p.basename(f.path),
      ]..sort();
    }

    test(
      'cancel while finishing a rename stops and keeps the journal',
      () async {
        final id = await newSharedProject('A1');
        const all = ['1700000100000', '1700000101000', '1700000102000'];
        for (final ts in all) {
          await takePhoto(id, ts);
        }
        // The rename moves one photo and leaves two in the old folder.
        native.failMove.addAll(['1700000101000.jpg', '1700000102000.jpg']);
        final o = await storage.onProjectRenamed(id, 'A1 new');
        expect(o!.result.failed.length, 2);
        expect(await storage.hasPendingMigration(id), isTrue);
        expect(namesIn('A1 new'), ['1700000100000.jpg']);
        await restart();

        // Next open: the moved photo could not go back now (the old code
        // rolled it back on Cancel and dropped the journal even then).
        native.failMove
          ..clear()
          ..add('1700000100000.jpg');
        var checks = 0;
        final r = await storage.resumePending(
          id,
          isCancelled: () => ++checks > 2,
        );
        expect(r!.stopped, isTrue);
        expect(r.rolledBack, isFalse);
        expect(await storage.hasPendingMigration(id), isTrue);
        final j = await MigrationJournal.load(
          await storage.debugJournalPath(id),
        );
        expect(j!.header.direction, MigrationDirection.move);
        expect(j.header.rollback, isFalse);
        // Nothing was moved back: every photo is found where it is.
        await restart();
        for (final ts in all) {
          final where = await resolve(id, '$ts.jpg');
          expect(File(where).readAsStringSync(), 'photo $ts', reason: ts);
          expect(
            p.dirname(where),
            isNot(await DirUtils.getRawPhotoDirPath(id)),
          );
        }
        expect(await storage.folderOf(id), 'A1 new');

        // The open after that finishes the move.
        native.failMove.clear();
        final done = await storage.resumePending(id);
        expect(done!.result.failed, isEmpty);
        expect(done.stopped, isFalse);
        expect(await storage.hasPendingMigration(id), isFalse);
        expect(namesIn('A1 new'), [for (final ts in all) '$ts.jpg']);
        expect(Directory(native.dirOf('A1')).existsSync(), isFalse);
        expect(await storage.folderOf(id), 'A1 new');
      },
    );

    test(
      'a rename rollback that cannot put a photo back keeps its journal',
      () async {
        final id = await newSharedProject('A2');
        const all = ['1700000110000', '1700000111000', '1700000112000'];
        for (final ts in all) {
          await takePhoto(id, ts);
        }
        String? stuck;
        var checks = 0;
        final o = await storage.migrate(
          id,
          MigrationDirection.move,
          newFolder: 'A2 new',
          isCancelled: () {
            if (++checks <= 2) return false;
            // Cancel after two photos moved; one of them cannot go back.
            stuck ??= namesIn('A2 new').first;
            native.failMove.add(stuck!);
            return true;
          },
        );
        expect(o.rolledBack, isTrue);
        expect(o.result.failed.keys, [p.basenameWithoutExtension(stuck!)]);
        // The rollback journal stays, so the photo left in the new folder is
        // still found, and the folder setting was not put back yet.
        expect(await storage.hasPendingMigration(id), isTrue);
        final j = await MigrationJournal.load(
          await storage.debugJournalPath(id),
        );
        expect(j!.header.rollback, isTrue);
        expect(j.header.direction, MigrationDirection.move);
        expect(j.header.folder, 'A2');
        expect(j.header.fromFolder, 'A2 new');
        await restart();
        expect(namesIn('A2 new'), [stuck]);
        for (final ts in all) {
          final where = await resolve(id, '$ts.jpg');
          expect(File(where).readAsStringSync(), 'photo $ts', reason: ts);
        }
        expect(
          await resolve(id, stuck!),
          p.join(native.dirOf('A2 new'), stuck),
        );

        // The next open finishes the rollback.
        native.failMove.clear();
        final r = await storage.resumePending(id);
        expect(r!.result.failed, isEmpty);
        expect(await storage.hasPendingMigration(id), isFalse);
        expect(await storage.folderOf(id), 'A2');
        expect(namesIn('A2'), [for (final ts in all) '$ts.jpg']);
        expect(Directory(native.dirOf('A2 new')).existsSync(), isFalse);
      },
    );

    test('a rename rollback that puts every photo back finishes', () async {
      final id = await newSharedProject('A3');
      for (final ts in ['1700000120000', '1700000121000']) {
        await takePhoto(id, ts);
      }
      var checks = 0;
      final o = await storage.migrate(
        id,
        MigrationDirection.move,
        newFolder: 'A3 new',
        isCancelled: () => ++checks > 1,
      );
      expect(o.rolledBack, isTrue);
      expect(o.result.failed, isEmpty);
      expect(await storage.hasPendingMigration(id), isFalse);
      expect(await storage.folderOf(id), 'A3');
      expect(namesIn('A3'), ['1700000120000.jpg', '1700000121000.jpg']);
      expect(Directory(native.dirOf('A3 new')).existsSync(), isFalse);
    });
  });

  group('review4 B: a kill while a rename rollback starts', () {
    tearDown(() => MigrationJournal.debugBeforeReplace = null);

    test(
      'the forward journal stays until the rollback one replaces it',
      () async {
        final id = await newSharedProject('B1');
        const all = ['1700000130000', '1700000131000', '1700000132000'];
        for (final ts in all) {
          await takePhoto(id, ts);
        }
        final path = await storage.debugJournalPath(id);
        var checked = false;
        MigrationJournal.debugBeforeReplace = () async {
          // Between writing the rollback journal and swapping it in: the
          // forward journal is still the record, whole.
          final j = await MigrationJournal.load(path);
          expect(j!.header.rollback, isFalse);
          expect(j.header.fromFolder, 'B1');
          checked = true;
          throw const FileSystemException('killed');
        };
        var checks = 0;
        await expectLater(
          storage.migrate(
            id,
            MigrationDirection.move,
            newFolder: 'B1 new',
            isCancelled: () => ++checks > 2,
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(checked, isTrue);
        MigrationJournal.debugBeforeReplace = null;
        await restart();

        // Photos are split between the two folders, and all are found.
        expect(await storage.hasPendingMigration(id), isTrue);
        for (final ts in all) {
          final where = await storage.resolveRawPath(
            id,
            '$ts.jpg',
            p.join(await DirUtils.getRawPhotoDirPath(id), '$ts.jpg'),
          );
          expect(File(where).readAsStringSync(), 'photo $ts', reason: ts);
        }
        // The next open finishes the rename.
        final r = await storage.resumePending(id);
        expect(r!.result.failed, isEmpty);
        expect(await storage.hasPendingMigration(id), isFalse);
        expect(await storage.folderOf(id), 'B1 new');
        for (final ts in all) {
          expect(
            File(p.join(native.dirOf('B1 new'), '$ts.jpg')).readAsStringSync(),
            'photo $ts',
          );
        }
      },
    );
  });

  group('review4 H: a rename while a migration is pending', () {
    test('a pending turn-on keeps its folder setting', () async {
      final id = await DB.instance.addProject('H1', 'face', 0);
      await storage.setUpNewProject(id, shared: false);
      await stagePhoto(id, '1700000140000');
      // Turning shared mode on was interrupted before any photo moved: the
      // folder is set, the journal is there, nothing is in Pictures yet.
      await DB.instance.setSettingByTitle(
        SharedPhotoKeys.folder,
        'H1',
        id.toString(),
      );
      final path = await storage.debugJournalPath(id);
      await MigrationJournal.create(
        path,
        MigrationHeader(
          direction: MigrationDirection.toShared,
          folder: 'H1',
          startedMs: DateTime.now().millisecondsSinceEpoch,
          install: installId,
        ),
      );
      final before = File(path).readAsStringSync();
      await restart();

      final o = await storage.onProjectRenamed(id, 'H1 new');
      expect(o!.started, isFalse);
      expect(o.blockedReason, 'pending');
      expect(
        await DB.instance.getSettingValueByTitle(
          SharedPhotoKeys.folder,
          id.toString(),
        ),
        'H1',
      );
      expect(File(path).readAsStringSync(), before);
      expect(
        SharedPhotoFlows.renameNotDoneText(o.blockedReason),
        contains('Finish that move first'),
      );
    });

    test('a pending rename is not renamed again', () async {
      final id = await newSharedProject('H2');
      await takePhoto(id, '1700000141000');
      await takePhoto(id, '1700000142000');
      native.failMove.add('1700000142000.jpg');
      await storage.onProjectRenamed(id, 'H2 new');
      expect(await storage.hasPendingMigration(id), isTrue);
      final path = await storage.debugJournalPath(id);
      final before = File(path).readAsStringSync();
      native.failMove.clear();

      final o = await storage.onProjectRenamed(id, 'H2 newer');
      expect(o!.blockedReason, 'pending');
      expect(File(path).readAsStringSync(), before);
      expect(
        await DB.instance.getSettingValueByTitle(
          SharedPhotoKeys.folder,
          id.toString(),
        ),
        'H2 new',
      );
      expect(Directory(native.dirOf('H2 newer')).existsSync(), isFalse);
      expect(
        SharedPhotoFlows.renameNotDoneText(o.blockedReason),
        isNot(contains('Some photos stay in the old folder')),
      );
    });
  });
}
