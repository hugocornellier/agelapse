import 'dart:async';

import 'package:agelapse/services/shared_photo_logic.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const day = 24 * 60 * 60 * 1000;
  const now = 1765400000000; // 2025-12-10

  group('PhotoStorageMode', () {
    test('parses unknown and missing values as internal', () {
      expect(PhotoStorageMode.parse(null), PhotoStorageMode.internal);
      expect(PhotoStorageMode.parse(''), PhotoStorageMode.internal);
      expect(PhotoStorageMode.parse('junk'), PhotoStorageMode.internal);
      expect(PhotoStorageMode.parse('shared'), PhotoStorageMode.shared);
      expect(PhotoStorageMode.shared.value, 'shared');
    });
  });

  group('resolveLocation', () {
    PhotoLocation r(
      PhotoStorageMode mode, {
      PhotoLocation? target,
      Set<String> internal = const {},
      Set<String> shared = const {},
    }) => resolveLocation(
      mode: mode,
      migrationTarget: target,
      fileName: '1.jpg',
      internalNames: internal,
      sharedNames: shared,
    );

    test('a file in the mode location wins', () {
      expect(
        r(PhotoStorageMode.shared, internal: {'1.jpg'}, shared: {'1.jpg'}),
        PhotoLocation.shared,
      );
      expect(
        r(PhotoStorageMode.internal, internal: {'1.jpg'}, shared: {'1.jpg'}),
        PhotoLocation.internal,
      );
    });

    test('falls back to the other location when only there', () {
      expect(
        r(PhotoStorageMode.shared, internal: {'1.jpg'}),
        PhotoLocation.internal,
      );
      expect(
        r(PhotoStorageMode.internal, shared: {'1.jpg'}),
        PhotoLocation.shared,
      );
    });

    test('an unknown file resolves to the preferred location', () {
      expect(r(PhotoStorageMode.shared), PhotoLocation.shared);
      expect(r(PhotoStorageMode.internal), PhotoLocation.internal);
    });

    test('a running migration target overrides the mode', () {
      expect(
        r(
          PhotoStorageMode.internal,
          target: PhotoLocation.shared,
          internal: {'1.jpg'},
          shared: {'1.jpg'},
        ),
        PhotoLocation.shared,
      );
      expect(
        r(PhotoStorageMode.internal, target: PhotoLocation.shared),
        PhotoLocation.shared,
      );
      expect(
        r(
          PhotoStorageMode.shared,
          target: PhotoLocation.internal,
          shared: {'1.jpg'},
        ),
        PhotoLocation.shared,
      );
    });
  });

  group('OfferState (ask twice)', () {
    test('unseen shows now', () {
      final s = OfferState.parse(null);
      expect(s, OfferState.unseen);
      expect(s.shouldShow(now), isTrue);
    });

    test('first Not now waits 24 hours, second makes it never', () {
      var s = OfferState.unseen.afterNotNow(now);
      expect(s.serialize(), 'later:$now');
      expect(s.shouldShow(now), isFalse);
      expect(s.shouldShow(now + day - 1), isFalse);
      expect(s.shouldShow(now + day), isTrue);
      s = OfferState.parse(s.serialize()).afterNotNow(now + day);
      expect(s, OfferState.never);
      expect(s.shouldShow(now + 100 * day), isFalse);
      expect(s.isFinal, isTrue);
    });

    test('accept at any time is final', () {
      expect(OfferState.unseen.afterAccept(), OfferState.done);
      expect(OfferState.later(now).afterAccept(), OfferState.done);
      expect(OfferState.done.shouldShow(now), isFalse);
      expect(OfferState.done.afterNotNow(now), OfferState.done);
      expect(OfferState.never.afterNotNow(now), OfferState.never);
    });

    test('round-trips and tolerates junk', () {
      for (final s in [
        OfferState.unseen,
        OfferState.never,
        OfferState.done,
        OfferState.later(now),
      ]) {
        expect(OfferState.parse(s.serialize()), s);
      }
      expect(OfferState.parse('later:abc').shouldShow(now), isTrue);
      expect(OfferState.parse('weird'), OfferState.unseen);
    });

    test('a clock moved backwards does not re-show early', () {
      final s = OfferState.later(now);
      expect(s.shouldShow(now - day), isFalse);
    });
  });

  group('scanFolder', () {
    test('finds missing, changed and added files', () {
      final r = scanFolder(
        expected: const [
          ExpectedPhoto('1.jpg', size: 10),
          ExpectedPhoto('2.jpg', size: 20),
          ExpectedPhoto('3.jpg', size: 30),
          ExpectedPhoto('4.jpg', size: 40, expectShared: false),
        ],
        folder: const [
          FolderFile('1.jpg', 10),
          FolderFile('2.jpg', 21),
          FolderFile('5.jpg', 50),
          FolderFile('notes.txt', 5),
          FolderFile('.pending-6.jpg', 5),
          FolderFile('7.png', 7),
        ],
        ignored: const {'7.png'},
      );
      expect(r.missing, ['3.jpg']);
      expect(r.changed, ['2.jpg']);
      expect(r.added, ['5.jpg']);
    });

    test('a missing photo the user chose to keep is not reported again', () {
      final r = scanFolder(
        expected: const [
          ExpectedPhoto('1.jpg', size: 10),
          ExpectedPhoto('2.jpg', size: 20),
        ],
        folder: const [FolderFile('2.jpg', 20)],
        ignored: const {'1.jpg'},
      );
      expect(r.missing, isEmpty);
      expect(r.isEmpty, isTrue);
    });

    test('limited access only reports confirmed owned files as missing', () {
      final r = scanFolder(
        expected: const [ExpectedPhoto('1.jpg'), ExpectedPhoto('2.jpg')],
        folder: const [],
        limitedAccess: true,
        confirmedOwned: const {'2.jpg'},
      );
      expect(r.missing, ['2.jpg']);
    });

    test('Select photos: a not-owned photo dropped from the selection is not '
        'missing after a reload', () {
      // Owners as persisted at import: 1.jpg moved in from the gallery
      // (owned by the gallery app), 2.jpg saved by AgeLapse.
      const persisted = {'1.jpg': false, '2.jpg': true};
      // After the user changes the selection, 1.jpg is invisible: the
      // reload lists only 2.jpg.
      const visible = [FolderFile('2.jpg', 20)];
      final owners = mergeOwnership(persisted, visible);
      expect(owners, {'1.jpg': false, '2.jpg': true});
      final r = scanFolder(
        expected: const [
          ExpectedPhoto('1.jpg', size: 10),
          ExpectedPhoto('2.jpg', size: 20),
        ],
        folder: visible,
        limitedAccess: scanAccessLimited(ReadAccess.partial),
        confirmedOwned: ownershipConfirmed(owners),
      );
      expect(r.missing, isEmpty);
    });

    test('unknown ownership counts as not owned under limited access', () {
      final r = scanFolder(
        expected: const [ExpectedPhoto('1.jpg'), ExpectedPhoto('2.jpg')],
        folder: const [],
        limitedAccess: true,
        confirmedOwned: ownershipConfirmed(const {'2.jpg': true}),
      );
      expect(r.missing, ['2.jpg']);
    });

    test('an owned photo deleted elsewhere is still reported missing', () {
      final owners = mergeOwnership(const {'1.jpg': true}, const []);
      final r = scanFolder(
        expected: const [ExpectedPhoto('1.jpg')],
        folder: const [],
        limitedAccess: true,
        confirmedOwned: ownershipConfirmed(owners),
      );
      expect(r.missing, ['1.jpg']);
    });

    test('with full access every expected file that is gone is missing', () {
      final r = scanFolder(
        expected: const [ExpectedPhoto('1.jpg'), ExpectedPhoto('2.jpg')],
        folder: const [],
        limitedAccess: scanAccessLimited(ReadAccess.full),
        confirmedOwned: const {},
      );
      expect(r.missing, ['1.jpg', '2.jpg']);
    });

    test('files known elsewhere are not missing', () {
      final r = scanFolder(
        expected: const [ExpectedPhoto('1.jpg')],
        folder: const [],
        knownElsewhere: const {'1.jpg'},
      );
      expect(r.isEmpty, isTrue);
    });
  });

  group('duplicate matching', () {
    const p1 = ProjectPhotoFile('1', '/app/1.jpg', 100);
    const p2 = ProjectPhotoFile('2', '/app/2.jpg', 200);
    const g1 = GalleryFile(11, '/dcim/a.jpg', 100, now - 10 * day);
    const g2 = GalleryFile(12, '/dcim/b.jpg', 100, now - 10 * day);
    const g3 = GalleryFile(13, '/dcim/c.jpg', 300, now - 10 * day);
    const gSelf = GalleryFile(14, '/app/2.jpg', 200, now - 10 * day);

    test('size candidates use size only and skip the project files', () {
      final c = sizeCandidates([p1, p2], [g1, g2, g3, gSelf]);
      expect(c.map((m) => m.gallery.id), [11, 12]);
      expect(c.every((m) => m.project == p1), isTrue);
    });

    test('empty files never match', () {
      expect(
        sizeCandidates(
          [const ProjectPhotoFile('1', '/app/1.jpg', 0)],
          [const GalleryFile(1, '/dcim/x.jpg', 0)],
        ),
        isEmpty,
      );
    });

    test(
      'hash confirms, each file is hashed once, unreadable never matches',
      () async {
        final hashes = {
          '/app/1.jpg': 'h1',
          '/dcim/a.jpg': 'h1',
          '/dcim/b.jpg': 'other',
        };
        final calls = <String>[];
        final c = sizeCandidates([p1], [g1, g2, g3]);
        final m = await confirmDuplicates(c, (path) async {
          calls.add(path);
          return hashes[path];
        });
        expect(m.map((x) => x.gallery.id), [11]);
        expect(calls.where((p) => p == '/app/1.jpg').length, 1);

        final none = await confirmDuplicates(c, (path) async {
          if (path.startsWith('/dcim')) throw Exception('denied');
          return 'h1';
        });
        expect(none, isEmpty);
      },
    );

    test('a gallery file matches one project photo at most', () async {
      const p1b = ProjectPhotoFile('3', '/app/3.jpg', 100);
      final c = sizeCandidates([p1, p1b], [g1]);
      expect(c.length, 2);
      final m = await confirmDuplicates(c, (_) async => 'same');
      expect(m.length, 1);
      expect(bytesFreed(m), 100);
    });

    test('recent gallery copies are left for the backup app', () {
      const recent = GalleryFile(20, '/dcim/r.jpg', 100, now - day);
      const unknown = GalleryFile(21, '/dcim/u.jpg', 100);
      final m = [
        const DuplicateMatch(p1, g1),
        const DuplicateMatch(p1, recent),
        const DuplicateMatch(p1, unknown),
      ];
      expect(withoutRecentGalleryCopies(m, now).map((x) => x.gallery.id), [11]);
    });

    test('formatBytes', () {
      expect(formatBytes(500), '500 B');
      expect(formatBytes(2048), '2 KB');
      expect(formatBytes(350 * 1024 * 1024), '350 MB');
      expect(formatBytes(1503238554), '1.4 GB');
    });
  });

  group('move or copy on import', () {
    test('ImportMoveChoice parse and dialog', () {
      expect(ImportMoveChoice.parse(null), ImportMoveChoice.ask);
      expect(ImportMoveChoice.parse('move'), ImportMoveChoice.move);
      expect(ImportMoveChoice.parse('copy'), ImportMoveChoice.copy);
      expect(ImportMoveChoice.parse('x'), ImportMoveChoice.ask);
      expect(ImportMoveChoice.ask.needsDialog, isTrue);
      expect(ImportMoveChoice.move.needsDialog, isFalse);
      expect(
        ImportMoveChoice.ask.afterDialog(move: true, remember: true),
        ImportMoveChoice.move,
      );
      expect(
        ImportMoveChoice.ask.afterDialog(move: false, remember: true),
        ImportMoveChoice.copy,
      );
      expect(
        ImportMoveChoice.ask.afterDialog(move: true, remember: false),
        ImportMoveChoice.ask,
      );
    });

    test('isRecentForBackup', () {
      expect(isRecentForBackup(null, now), isTrue);
      expect(isRecentForBackup(0, now), isTrue);
      expect(isRecentForBackup(now + day, now), isTrue);
      expect(isRecentForBackup(now - 3 * day + 1, now), isTrue);
      expect(isRecentForBackup(now - 3 * day, now), isFalse);
      expect(isRecentForBackup(now - 30 * day, now), isFalse);
    });

    test('planImport copies recent photos and everything on copy', () {
      final picked = [
        const PickedMedia(1, now - 10 * day),
        const PickedMedia(2, now - day),
        const PickedMedia(3, null),
        const PickedMedia(4, now - 4 * day),
      ];
      final plan = planImport(move: true, picked: picked, nowMs: now);
      expect(plan.moveIds, [1, 4]);
      expect(plan.recentCopyIds, [2, 3]);
      final copy = planImport(move: false, picked: picked, nowMs: now);
      expect(copy.moveIds, isEmpty);
      expect(copy.recentCopyIds, isEmpty);
    });

    test('planImport never moves a photo already in the AgeLapse album', () {
      final picked = [
        const PickedMedia(1, now - 10 * day, relativePath: 'DCIM/Camera/'),
        const PickedMedia(
          2,
          now - 10 * day,
          relativePath: 'Pictures/AgeLapse/Old Leo/',
        ),
        const PickedMedia(3, now - day, relativePath: 'pictures/agelapse/X/'),
        const PickedMedia(
          4,
          now - 10 * day,
          relativePath: 'Pictures/AgeLapseX/',
        ),
        const PickedMedia(5, now - 10 * day),
      ];
      final plan = planImport(move: true, picked: picked, nowMs: now);
      expect(plan.moveIds, [1, 4, 5]);
      expect(plan.recentCopyIds, isEmpty);
      expect(plan.albumCopyIds, [2, 3]);
    });

    test('planImport leaves photos already in the project out of the move', () {
      final picked = [
        const PickedMedia(1, now - 10 * day),
        const PickedMedia(2, now - 10 * day),
        const PickedMedia(3, now - day),
        const PickedMedia(
          4,
          now - 10 * day,
          relativePath: 'Pictures/AgeLapse/L/',
        ),
      ];
      final plan = planImport(
        move: true,
        picked: picked,
        nowMs: now,
        alreadyInProject: {2, 3, 4},
      );
      expect(plan.moveIds, [1]);
      expect(plan.recentCopyIds, isEmpty);
      expect(plan.albumCopyIds, isEmpty);
      expect(plan.duplicateIds, [2, 3, 4]);
      final all = planImport(
        move: true,
        picked: picked.sublist(1, 2),
        nowMs: now,
        alreadyInProject: {2},
      );
      expect(all.moveIds, isEmpty);
    });

    test('duplicateCandidates keeps only sizes the project has', () {
      final fps = {'100:aa', '250:bb', 'garbage', ':cc'};
      expect(fingerprintSize('100:aa'), 100);
      expect(fingerprintSize('garbage'), isNull);
      expect(fingerprintSize(':cc'), isNull);
      final picked = [
        const PickedMedia(1, null, size: 100, path: '/a'),
        const PickedMedia(2, null, size: 101, path: '/b'),
        const PickedMedia(3, null, size: 250),
        const PickedMedia(4, null, path: '/d'),
        const PickedMedia(5, null, size: 250, path: '/e'),
      ];
      expect([for (final m in duplicateCandidates(picked, fps)) m.id], [1, 5]);
      expect(duplicateCandidates(picked, const {}), isEmpty);
    });

    test('isInAgeLapseAlbum matches only the album prefix', () {
      expect(isInAgeLapseAlbum('Pictures/AgeLapse/Leo/'), isTrue);
      expect(isInAgeLapseAlbum('Pictures/AgeLapse/'), isTrue);
      expect(isInAgeLapseAlbum('Pictures/AgeLapse'), isFalse);
      expect(isInAgeLapseAlbum('Pictures/AgeLapseOld/'), isFalse);
      expect(isInAgeLapseAlbum('DCIM/AgeLapse/'), isFalse);
      expect(isInAgeLapseAlbum(null), isFalse);
    });

    test('moveImportMessage', () {
      expect(moveImportMessage(moved: 0, copied: 3), isNull);
      expect(
        moveImportMessage(moved: 1, copied: 0),
        'Moved 1 photo to the AgeLapse album.',
      );
      expect(
        moveImportMessage(moved: 5, copied: 2),
        'Moved 5 photos to the AgeLapse album (2 copied).',
      );
    });

    test('timestampFromFileName', () {
      expect(timestampFromFileName('1765400000000.jpg'), 1765400000000);
      expect(timestampFromFileName('IMG_2024.jpg'), isNull);
      expect(timestampFromFileName('123.jpg'), isNull);
    });
  });
  group('photosLeftBehind', () {
    const project = ['1.jpg', '2.jpg', '3.png', '4.jpg'];
    test('shared mode counts project photos still inside the app', () {
      expect(
        photosLeftBehind(
          mode: PhotoStorageMode.shared,
          projectNames: project,
          internalNames: {'2.jpg', '3.png', 'tmp.jpg'},
          sharedNames: {'1.jpg', '4.jpg', '2.jpg'},
        ),
        2,
      );
    });
    test('internal mode counts project photos still in the folder', () {
      expect(
        photosLeftBehind(
          mode: PhotoStorageMode.internal,
          projectNames: project,
          internalNames: {'1.jpg', '2.jpg', '3.png'},
          sharedNames: {'4.jpg', 'IMG_0001.jpg', 'notes.txt'},
        ),
        1,
      );
    });
    test('a trashed photo kept inside the app is not left behind', () {
      expect(
        photosLeftBehind(
          mode: PhotoStorageMode.shared,
          projectNames: project,
          internalNames: {'2.jpg', '3.png'},
          sharedNames: {'1.jpg', '2.jpg', '4.jpg'},
          trashedNames: {'2.jpg', '3.png'},
        ),
        0,
      );
      // In internal mode a trashed photo still in the folder does count.
      expect(
        photosLeftBehind(
          mode: PhotoStorageMode.internal,
          projectNames: project,
          internalNames: {'1.jpg', '2.jpg', '3.png'},
          sharedNames: {'4.jpg'},
          trashedNames: {'4.jpg'},
        ),
        1,
      );
    });
    test('nothing left behind after a complete move', () {
      expect(
        photosLeftBehind(
          mode: PhotoStorageMode.shared,
          projectNames: project,
          internalNames: const {},
          sharedNames: project.toSet(),
        ),
        0,
      );
      expect(
        photosLeftBehind(
          mode: PhotoStorageMode.internal,
          projectNames: const [],
          internalNames: const {},
          sharedNames: {'x.jpg'},
        ),
        0,
      );
    });
  });

  group('planAdopt (restore and files added to the folder)', () {
    test('timestamp names keep their name, other images are renamed', () {
      final plan = planAdopt([
        '1700000000000.jpg',
        'IMG_20240101_120000.jpg',
        'Screenshot.png',
        '1700000001000.heic',
      ]);
      expect(plan.asIs, ['1700000000000.jpg', '1700000001000.heic']);
      expect(plan.rename, ['IMG_20240101_120000.jpg', 'Screenshot.png']);
      expect(plan.skipped, 0);
      expect(plan.isEmpty, isFalse);
      expect(plan.all, hasLength(4));
    });

    test('skips hidden files, non-images and files already in the project', () {
      final plan = planAdopt(
        [
          '.1700000000000.jpg.agelapse-tmp',
          '.nomedia',
          'notes.txt',
          'video.mp4',
          '1700000000000.jpg',
          '1700000002000.jpg',
        ],
        knownNames: {'1700000000000.jpg'},
      );
      expect(plan.asIs, ['1700000002000.jpg']);
      expect(plan.rename, isEmpty);
      expect(plan.skipped, 5);
    });

    test('a timestamp the project or an earlier file uses needs a rename', () {
      final plan = planAdopt(
        ['1700000000000.png', '1700000005000.jpg', '1700000005000.png'],
        knownNames: {'1700000000000.jpg'},
      );
      expect(plan.asIs, ['1700000005000.jpg']);
      expect(plan.rename, ['1700000000000.png', '1700000005000.png']);
    });

    test('an upper case extension needs a rename', () {
      final plan = planAdopt(['1700000000000.JPG']);
      expect(plan.asIs, isEmpty);
      expect(plan.rename, ['1700000000000.JPG']);
    });

    test('an empty or fully known folder plans nothing', () {
      expect(planAdopt(const []).isEmpty, isTrue);
      final plan = planAdopt(['1.jpg', 'a.txt'], knownNames: {'1.jpg'});
      expect(plan.isEmpty, isTrue);
      expect(plan.skipped, 2);
    });

    test('a known camera-named duplicate is skipped, not renamed', () {
      // planFolderAdopt passes the ignored names (duplicates found by an
      // earlier run) as known names.
      final plan = planAdopt(
        ['IMG_20250107_090000.jpg', 'IMG_20250102_090000.jpg'],
        knownNames: {'IMG_20250107_090000.jpg'},
      );
      expect(plan.asIs, isEmpty);
      expect(plan.rename, ['IMG_20250102_090000.jpg']);
      expect(plan.skipped, 1);
    });
  });

  group('matchRestorableFolder', () {
    test('finds the folder the project name maps to, ignoring case', () {
      expect(matchRestorableFolder('Leo', ['leo', 'Other'], const []), 'leo');
      expect(
        matchRestorableFolder('Me: daily', ['Me  daily', 'Me daily'], const []),
        'Me daily',
      );
    });

    test('never a folder another project uses', () {
      expect(matchRestorableFolder('Leo', ['Leo'], ['LEO']), isNull);
    });

    test('no folder with that name', () {
      expect(
        matchRestorableFolder('Leo', ['Leo (2)', 'Mia'], const []),
        isNull,
      );
      expect(matchRestorableFolder('Leo', const [], const []), isNull);
    });
  });

  group('ownership', () {
    test('round trips through JSON', () {
      const owners = {'1.jpg': true, '2.jpg': false};
      expect(decodeOwnership(encodeOwnership(owners)), owners);
    });

    test('broken or foreign content reads as nothing known', () {
      expect(decodeOwnership(null), isEmpty);
      expect(decodeOwnership(''), isEmpty);
      expect(decodeOwnership('not json'), isEmpty);
      expect(decodeOwnership('[1, 2]'), isEmpty);
      // A sizes file read by mistake: no bool values, nothing known.
      expect(decodeOwnership('{"1.jpg": 123}'), isEmpty);
      expect(decodeOwnership('{"1.jpg": true, "2.jpg": 5}'), {'1.jpg': true});
    });

    test('a listing wins for what it shows and keeps the rest', () {
      final merged = mergeOwnership(
        const {'1.jpg': false, '2.jpg': false, '3.jpg': true},
        const [FolderFile('2.jpg', 1, owned: true), FolderFile('4.jpg', 1)],
      );
      expect(merged, {
        '1.jpg': false,
        '2.jpg': true,
        '3.jpg': true,
        '4.jpg': true,
      });
    });

    test('only true entries are confirmed owned', () {
      expect(ownershipConfirmed(const {'1.jpg': true, '2.jpg': false}), {
        '1.jpg',
      });
    });

    test('names that need read access are the not confirmed owned ones', () {
      expect(
        notConfirmedOwned(
          const ['1.jpg', '2.jpg', '3.jpg'],
          const {'1.jpg': true, '2.jpg': false},
        ),
        ['2.jpg', '3.jpg'],
      );
    });

    test('read access parses unknown values as none', () {
      expect(ReadAccess.parse('full'), ReadAccess.full);
      expect(ReadAccess.parse('partial'), ReadAccess.partial);
      expect(ReadAccess.parse(null), ReadAccess.none);
      expect(ReadAccess.parse('x'), ReadAccess.none);
      expect(scanAccessLimited(ReadAccess.full), isFalse);
      expect(scanAccessLimited(ReadAccess.partial), isTrue);
      expect(scanAccessLimited(ReadAccess.none), isTrue);
    });
  });

  group('ownership file', () {
    String file({
      String install = 'i1',
      int sdk = 34,
      Map<String, bool> owners = const {'a.jpg': true, 'b.jpg': false},
      Set<String> placed = const {'a.jpg', 'c.jpg'},
    }) => encodeOwnershipFile(
      installId: install,
      sdkInt: sdk,
      owners: owners,
      placed: placed,
    );

    test('round trip on the install that wrote it', () {
      final st = decodeOwnershipFile(file(), installId: 'i1', sdkInt: 34);
      expect(st.owners, {'a.jpg': true, 'b.jpg': false});
      expect(st.placed, {'a.jpg', 'c.jpg'});
    });

    test('another install (restore, new phone, reinstall): nothing known', () {
      final st = decodeOwnershipFile(file(), installId: 'i2', sdkInt: 34);
      expect(st.owners, isEmpty);
      expect(st.placed, isEmpty);
    });

    test('unknown install id on this side: nothing known', () {
      final st = decodeOwnershipFile(file(), installId: '', sdkInt: 34);
      expect(st.owners, isEmpty);
      expect(st.placed, isEmpty);
    });

    test('the old unstamped format is dropped', () {
      final st = decodeOwnershipFile(
        encodeOwnership({'a.jpg': true}),
        installId: 'i1',
        sdkInt: 34,
      );
      expect(st.owners, isEmpty);
      expect(st.placed, isEmpty);
    });

    test('owners from Android 10 are dropped on 11+, placed names stay', () {
      final st = decodeOwnershipFile(
        file(sdk: 29),
        installId: 'i1',
        sdkInt: 30,
      );
      expect(st.owners, isEmpty);
      expect(st.placed, {'a.jpg', 'c.jpg'});
      final same = decodeOwnershipFile(
        file(sdk: 29),
        installId: 'i1',
        sdkInt: 29,
      );
      expect(same.owners, {'a.jpg': true, 'b.jpg': false});
    });

    test('garbage and torn files: nothing known', () {
      for (final bad in ['', '{', '[]', '{"v":2}', 'null']) {
        final st = decodeOwnershipFile(bad, installId: 'i1', sdkInt: 34);
        expect(st.owners, isEmpty, reason: bad);
        expect(st.placed, isEmpty, reason: bad);
      }
      expect(
        decodeOwnershipFile(null, installId: 'i1', sdkInt: 34).owners,
        isEmpty,
      );
    });
  });

  group('moveNeedsReadAccess', () {
    const owners = {'1.jpg': true, '2.jpg': false};

    test('full access never needs more', () {
      expect(
        moveNeedsReadAccess(
          sharedNames: const ['1.jpg', '2.jpg', '3.jpg'],
          owners: owners,
          access: ReadAccess.full,
          usesMediaStore: true,
        ),
        isFalse,
      );
    });

    test('only owned photos: no access needed', () {
      for (final access in ReadAccess.values) {
        expect(
          moveNeedsReadAccess(
            sharedNames: const ['1.jpg'],
            owners: owners,
            access: access,
            usesMediaStore: true,
          ),
          isFalse,
        );
      }
    });

    test('a not-owned or unknown photo needs full access', () {
      for (final names in [
        ['1.jpg', '2.jpg'],
        ['1.jpg', '3.jpg'],
      ]) {
        for (final access in [ReadAccess.none, ReadAccess.partial]) {
          expect(
            moveNeedsReadAccess(
              sharedNames: names,
              owners: owners,
              access: access,
              usesMediaStore: true,
            ),
            isTrue,
            reason: '$names $access',
          );
        }
      }
    });

    test('Android 10 without the storage permission sees nothing', () {
      expect(
        moveNeedsReadAccess(
          sharedNames: const ['1.jpg'],
          owners: owners,
          access: ReadAccess.none,
          usesMediaStore: false,
        ),
        isTrue,
      );
    });

    test('nothing in the folder: nothing to ask', () {
      expect(
        moveNeedsReadAccess(
          sharedNames: const [],
          owners: owners,
          access: ReadAccess.none,
          usesMediaStore: true,
        ),
        isFalse,
      );
    });
  });

  group('decideTrashFlush', () {
    test('declined: the shared file stays and so does the internal copy', () {
      expect(
        decideTrashFlush(stillThere: true, internalExists: true),
        TrashFlushDecision.keepBoth,
      );
    });

    test('approved: the internal copy is the only one and stays', () {
      expect(
        decideTrashFlush(stillThere: false, internalExists: true),
        TrashFlushDecision.keepInternal,
      );
    });

    test('a missing internal copy is never reported as kept', () {
      expect(
        decideTrashFlush(stillThere: true, internalExists: false),
        TrashFlushDecision.keepShared,
      );
      expect(
        decideTrashFlush(stillThere: false, internalExists: false),
        TrashFlushDecision.lost,
      );
    });

    test(
      'approved late, after the dialog reported a failure: the file decides, '
      'so the internal copy stays',
      () {
        // The old code dropped the internal copy on a reported failure; the
        // system then carried out the late approval and both were gone.
        const reportedDeleted = false;
        const stillThereAfterLateApproval = false;
        expect(reportedDeleted, isFalse);
        expect(
          decideTrashFlush(
            stillThere: stillThereAfterLateApproval,
            internalExists: true,
          ),
          TrashFlushDecision.keepInternal,
        );
      },
    );

    test('no outcome drops the internal copy', () {
      // Every decision leaves the internal copy where it is: a late
      // approval after "still there" can then never take both copies.
      for (final still in [true, false]) {
        final d = decideTrashFlush(stillThere: still, internalExists: true);
        expect(d, isNot(TrashFlushDecision.lost));
        expect(d, isNot(TrashFlushDecision.keepShared));
      }
    });
  });

  group('TrashQueue', () {
    test('each queued photo keeps its own project', () {
      final q = TrashQueue()
        ..add('/p/A/1.jpg', projectId: 1, internal: '/i/1/1.jpg')
        ..add('/p/B/2.jpg', projectId: 2, internal: '/i/2/2.jpg');
      final drained = q.drain();
      expect(
        [for (final e in drained) (e.path, e.projectId, e.internal)],
        [('/p/A/1.jpg', 1, '/i/1/1.jpg'), ('/p/B/2.jpg', 2, '/i/2/2.jpg')],
      );
      expect(q.isEmpty, isTrue);
      expect(q.drain(), isEmpty);
    });

    test('a restored photo is taken out, others stay', () {
      final q = TrashQueue()
        ..add('/p/A/1.jpg', projectId: 1, internal: '/i/1/1.jpg')
        ..add('/p/A/11.jpg', projectId: 1, internal: '/i/1/11.jpg')
        ..add('/p/B/1.jpg', projectId: 2, internal: '/i/2/1.jpg');
      final removed = q.removeFor(1, '1.jpg');
      expect([for (final e in removed) e.path], ['/p/A/1.jpg']);
      expect(
        [for (final e in q.drain()) e.path],
        ['/p/A/11.jpg', '/p/B/1.jpg'],
      );
    });

    test('names waiting for a dialog, per project', () {
      final q = TrashQueue()
        ..add('/p/A/1.jpg', projectId: 1, internal: '/i/1/1.jpg')
        ..add('/p/A/2.jpg', projectId: 1, internal: '/i/1/2.jpg')
        ..add('/p/B/3.jpg', projectId: 2, internal: '/i/2/3.jpg');
      expect(q.namesFor(1), {'1.jpg', '2.jpg'});
      expect(q.namesFor(2), {'3.jpg'});
      expect(q.namesFor(3), isEmpty);
    });

    test('the same path queued twice is flushed once', () {
      final q = TrashQueue()
        ..add('/p/A/1.jpg', projectId: 1, internal: '/i/1/1.jpg')
        ..add('/p/A/1.jpg', projectId: 1, internal: '/i/1/1.jpg');
      expect(q.drain(), hasLength(1));
    });
  });

  group('projectFilesToDelete', () {
    test('only names the project knows, the user\'s own files stay', () {
      expect(
        projectFilesToDelete(
          inFolder: [
            '1700000000000.jpg',
            '1700000001000.jpg',
            'IMG_2024.jpg',
            'holiday.png',
            '1700000002000.jpg',
          ],
          dbNames: {'1700000000000.jpg', '1700000009000.jpg'},
          recordedNames: {'1700000002000.jpg'},
        ),
        ['1700000000000.jpg', '1700000002000.jpg'],
      );
    });

    test(
      'a file only seen or measured in the folder is not the project\'s',
      () {
        // IMG_2024.jpg was listed and given a size by a folder scan, but
        // AgeLapse never placed it and the project has no row for it.
        expect(
          projectFilesToDelete(
            inFolder: ['1700000000000.jpg', 'IMG_2024.jpg'],
            dbNames: {'1700000000000.jpg'},
            recordedNames: const {},
          ),
          ['1700000000000.jpg'],
        );
      },
    );

    test('a project name that is no longer in the folder is skipped', () {
      expect(
        projectFilesToDelete(
          inFolder: const [],
          dbNames: {'1700000000000.jpg'},
          recordedNames: const {},
        ),
        isEmpty,
      );
    });
  });

  group('deleteSharedPhotosBody', () {
    test('no other files: no extra sentence', () {
      expect(deleteSharedPhotosBody(0), isNot(contains('stays')));
    });

    test('other files are named and said to stay', () {
      expect(
        deleteSharedPhotosBody(1),
        contains('1 other file in the folder is not part of this project'),
      );
      expect(
        deleteSharedPhotosBody(3),
        contains(
          '3 other files in the folder are not part of this project. '
          'They stay either way, and so does the folder.',
        ),
      );
    });

    test('a move that did not finish: two folders, both covered', () {
      final b = deleteSharedPhotosBody(2, twoFolders: true);
      expect(b, contains('they are in two folders'));
      expect(b, contains('Your choice applies to both'));
      expect(b, contains('2 other files in the folders'));
      expect(b, contains('so does its folder'));
      expect(deleteSharedPhotosBody(0), isNot(contains('two folders')));
    });

    test('photos only in the app are said to go either way', () {
      expect(
        deleteSharedPhotosBody(0, appOnly: 1),
        contains(
          "1 of this project's photos is only in AgeLapse, not in your "
          'gallery, and is deleted with the project either way.',
        ),
      );
      expect(
        deleteSharedPhotosBody(0, appOnly: 3),
        contains("3 of this project's photos are only in AgeLapse"),
      );
      expect(deleteSharedPhotosBody(0), isNot(contains('only in AgeLapse')));
    });
  });

  group('PlacementGate', () {
    test('a migration start waits for a placement in progress', () async {
      final gate = PlacementGate();
      final copy = Completer<void>();
      final events = <String>[];
      final placing = gate.place(1, (migrating) async {
        events.add('check migrating=$migrating');
        await copy.future; // the slow copy into Pictures
        events.add('placed');
        return 'shared';
      });
      await Future<void>.delayed(Duration.zero);
      final starting = gate.startMigration(1).then((ok) {
        events.add('migration started=$ok');
      });
      await Future<void>.delayed(Duration.zero);
      expect(gate.isMigrating(1), isFalse);
      copy.complete();
      expect(await placing, 'shared');
      await starting;
      expect(events, [
        'check migrating=false',
        'placed',
        'migration started=true',
      ]);
      expect(gate.isMigrating(1), isTrue);
    });

    test('a placement during a migration sees it and stays internal', () async {
      final gate = PlacementGate();
      expect(await gate.startMigration(1), isTrue);
      expect(await gate.place(1, (migrating) async => migrating), isTrue);
      gate.endMigration(1);
      expect(await gate.place(1, (migrating) async => migrating), isFalse);
    });

    test('a second migration start is refused while one runs', () async {
      final gate = PlacementGate();
      expect(await gate.startMigration(1), isTrue);
      expect(await gate.startMigration(1), isFalse);
      expect(await gate.startMigration(2), isTrue);
      expect(gate.anyMigrating, isTrue);
      gate
        ..endMigration(1)
        ..endMigration(2);
      expect(gate.anyMigrating, isFalse);
    });

    test('other projects are not held up by a placement', () async {
      final gate = PlacementGate();
      final copy = Completer<void>();
      final placing = gate.place(1, (_) => copy.future);
      expect(await gate.startMigration(2), isTrue);
      copy.complete();
      await placing;
    });

    test('a failing placement releases the lock', () async {
      final gate = PlacementGate();
      await expectLater(
        gate.place<void>(1, (_) async => throw StateError('copy failed')),
        throwsStateError,
      );
      expect(await gate.startMigration(1), isTrue);
    });
  });
}
