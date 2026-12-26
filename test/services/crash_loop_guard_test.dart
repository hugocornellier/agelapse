import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:agelapse/services/cancellation_token.dart';
import 'package:agelapse/services/crash_loop_guard.dart';

/// Unit tests for [CrashLoopGuard].
///
/// Work that kills the app (a native crash, or the OS killing it for memory)
/// used to restart on every launch, because it still counted as unfinished
/// (#15, #42). The guard notes work before it starts and acts on notes still
/// there at the next launch. A crash is simulated by copying the notes at the
/// moment the work is in flight ([_Storage.afterCrash]) and starting a new
/// guard from the copy, the way a new app process would: the old guard's
/// work never finishes and its notes are never cleaned up.
void main() {
  group('compiles', () {
    test('a compile that finishes leaves no note', () async {
      final storage = _Storage();
      final guard = _launch(storage);

      expect(await guard.runCompile(1, () async => 'published'), 'published');

      expect(storage.projects, isEmpty);
      expect(await _launch(storage).isAutoCompilePaused(1), isFalse);
    });

    test('after one unfinished compile, the next launch tries again', () async {
      final storage = await _compileCrash(_Storage(), projectId: 1);

      expect(await _launch(storage).isAutoCompilePaused(1), isFalse);
    });

    test(
      'after two unfinished compiles in a row, auto-compile is paused',
      () async {
        var storage = await _compileCrash(_Storage(), projectId: 1);
        storage = await _compileCrash(storage, projectId: 1);

        final guard = _launch(storage);
        expect(await guard.isAutoCompilePaused(1), isTrue);
        expect(await guard.isAutoCompilePaused(2), isFalse);
      },
    );

    test('a compile that finishes resumes auto-compile', () async {
      var storage = await _compileCrash(_Storage(), projectId: 1);
      storage = await _compileCrash(storage, projectId: 1);
      final guard = _launch(storage);
      expect(await guard.isAutoCompilePaused(1), isTrue);

      // The user taps Compile Video, and this time the app survives.
      await guard.runCompile(1, () async => 'failed');

      expect(await guard.isAutoCompilePaused(1), isFalse);
      expect(await _launch(storage).isAutoCompilePaused(1), isFalse);
    });

    test('a compile that throws still counts as finished', () async {
      final storage = _Storage();
      final guard = _launch(storage);

      await expectLater(
        guard.runCompile<String>(1, () async => throw StateError('boom')),
        throwsStateError,
      );

      expect(storage.projects, isEmpty);
    });

    test('a paused project crashing again stays paused', () async {
      var storage = await _compileCrash(_Storage(), projectId: 1);
      storage = await _compileCrash(storage, projectId: 1);
      storage = await _compileCrash(storage, projectId: 1);

      expect(await _launch(storage).isAutoCompilePaused(1), isTrue);
    });

    test('an app update gives auto-compile a fresh start', () async {
      var storage = await _compileCrash(_Storage(), projectId: 1);
      storage = await _compileCrash(storage, projectId: 1);
      expect(await _launch(storage).isAutoCompilePaused(1), isTrue);

      // Updated: not paused, and its count starts over.
      expect(
        await _launch(storage, version: '2.8.1+49').isAutoCompilePaused(1),
        isFalse,
      );
      storage = await _compileCrash(storage, projectId: 1, version: '2.8.1+49');
      expect(
        await _launch(storage, version: '2.8.1+49').isAutoCompilePaused(1),
        isFalse,
      );
    });

    test('compiles are not guarded where FFmpeg is its own process', () async {
      var storage = await _compileCrash(
        _Storage(),
        projectId: 1,
        guardCompiles: false,
      );
      storage = await _compileCrash(
        storage,
        projectId: 1,
        guardCompiles: false,
      );

      expect(storage.projects, isEmpty);
      expect(
        await _launch(storage, guardCompiles: false).isAutoCompilePaused(1),
        isFalse,
      );
    });
  });

  group('photos', () {
    test('a photo that settles leaves no note', () async {
      final storage = _Storage();
      final guard = _launch(storage);

      final result = await guard.runPhoto(
        1,
        'a',
        () async => true,
        settled: (_) => true,
      );

      expect(result, isTrue);
      expect(storage.projects, isEmpty);
    });

    test('the note is saved before the photo starts', () async {
      final storage = _Storage();
      final guard = _launch(storage);
      Object? inFlightWhenStarted;

      await guard.runPhoto(1, 'a', () async {
        inFlightWhenStarted = storage.projects['1']?['photosInFlight'];
        return true;
      }, settled: (_) => true);

      expect(inFlightWhenStarted, ['a']);
    });

    test(
      'the first death makes a photo run alone, the second marks it failed',
      () async {
        final failed = <String>[];
        var storage = await _photoCrash(
          _Storage(),
          projectId: 1,
          photos: ['a'],
        );

        final second = _launch(storage, failed: failed);
        expect(await second.mustStabilizeAlone(1, 'a'), isTrue);
        expect(await second.mustStabilizeAlone(1, 'b'), isFalse);
        expect(failed, isEmpty);

        storage = await _photoCrash(storage, projectId: 1, photos: ['a']);
        await _launch(storage, failed: failed).start();
        expect(failed, ['1:a']);
      },
    );

    test(
      'a photo marked failed is not marked again on later launches',
      () async {
        final failed = <String>[];
        var storage = await _photoCrash(
          _Storage(),
          projectId: 1,
          photos: ['a'],
        );
        storage = await _photoCrash(storage, projectId: 1, photos: ['a']);
        await _launch(storage, failed: failed).start();
        expect(failed, ['1:a']);

        // Say the user retries it later: it must not be re-marked at launch.
        await _launch(storage, failed: failed).start();
        await _launch(storage, failed: failed).start();
        expect(failed, ['1:a']);
      },
    );

    test(
      'a photo retried after being marked failed is marked again after one more death',
      () async {
        final failed = <String>[];
        var storage = await _photoCrash(
          _Storage(),
          projectId: 1,
          photos: ['a'],
        );
        storage = await _photoCrash(storage, projectId: 1, photos: ['a']);
        await _launch(storage, failed: failed).start();

        expect(await _launch(storage).mustStabilizeAlone(1, 'a'), isTrue);
        storage = await _photoCrash(storage, projectId: 1, photos: ['a']);
        await _launch(storage, failed: failed).start();
        expect(failed, ['1:a', '1:a']);
      },
    );

    test('a photo that settles after a death is cleared', () async {
      final storage = await _photoCrash(
        _Storage(),
        projectId: 1,
        photos: ['a'],
      );
      final guard = _launch(storage);

      await guard.runPhoto(1, 'a', () async => true, settled: (_) => true);

      expect(await guard.mustStabilizeAlone(1, 'a'), isFalse);
      expect(storage.projects, isEmpty);
    });

    test('a photo that does not settle keeps its death', () async {
      final failed = <String>[];
      var storage = await _photoCrash(_Storage(), projectId: 1, photos: ['a']);
      final guard = _launch(storage, failed: failed);

      // Cancelled, or left to a later step.
      await guard.runPhoto(1, 'a', () async => false, settled: (ok) => ok);
      expect(await guard.mustStabilizeAlone(1, 'a'), isTrue);

      storage = await _photoCrash(storage, projectId: 1, photos: ['a']);
      await _launch(storage, failed: failed).start();
      expect(failed, ['1:a']);
    });

    test(
      'a CancelledException keeps the death, any other exception settles',
      () async {
        final storage = await _photoCrash(
          _Storage(),
          projectId: 1,
          photos: ['a'],
        );
        final guard = _launch(storage);

        await expectLater(
          guard.runPhoto<bool>(
            1,
            'a',
            () async => throw const CancelledException(),
            settled: (_) => true,
          ),
          throwsA(isA<CancelledException>()),
        );
        expect(await guard.mustStabilizeAlone(1, 'a'), isTrue);

        await expectLater(
          guard.runPhoto<bool>(
            1,
            'a',
            () async => throw StateError('decode failed'),
            settled: (_) => true,
          ),
          throwsStateError,
        );
        expect(await guard.mustStabilizeAlone(1, 'a'), isFalse);
      },
    );

    test(
      'every photo in flight when the app died gets a death, none is failed yet',
      () async {
        final failed = <String>[];
        final storage = await _photoCrash(
          _Storage(),
          projectId: 1,
          photos: ['a', 'b', 'c'],
        );

        final guard = _launch(storage, failed: failed);
        for (final photo in ['a', 'b', 'c']) {
          expect(await guard.mustStabilizeAlone(1, photo), isTrue);
        }
        expect(failed, isEmpty);
      },
    );

    test('a photo in two runs at once stays noted until both end', () async {
      final storage = _Storage();
      final guard = _launch(storage);
      final first = Completer<bool>();
      final second = Completer<bool>();
      final firstRun = guard.runPhoto(
        1,
        'a',
        () => first.future,
        settled: (_) => true,
      );
      final secondStarted = Completer<void>();
      unawaited(
        guard.runPhoto(1, 'a', () {
          secondStarted.complete();
          return second.future;
        }, settled: (_) => true),
      );
      await secondStarted.future;

      first.complete(true);
      await firstRun;

      final next = _launch(storage.afterCrash());
      expect(await next.mustStabilizeAlone(1, 'a'), isTrue);
    });

    test('photos without a timestamp run unguarded', () async {
      final storage = _Storage();
      final guard = _launch(storage);

      final result = await guard.runPhoto(
        1,
        null,
        () async => 'done',
        settled: (_) => true,
      );

      expect(result, 'done');
      expect(storage.writes, 0);
      expect(await guard.mustStabilizeAlone(1, null), isFalse);
    });
  });

  group('checks of a published video', () {
    /// Launches the app on [storage], publishes a video of project 1, and
    /// kills the app while that video is checked.
    Future<_Storage> checkCrash(_Storage storage) async {
      final guard = _launch(storage);
      final started = Completer<void>();
      unawaited(
        guard.runCompile(1, () async {
          await guard.compileFinished(1);
          await guard.runVideoCheck(1, () {
            started.complete();
            return Completer<void>().future;
          });
        }),
      );
      await started.future;
      return storage.afterCrash();
    }

    Future<bool> checks(CrashLoopGuard guard, [int projectId = 1]) async {
      var ran = false;
      await guard.runVideoCheck(projectId, () async => ran = true);
      return ran;
    }

    test('a death during one never pauses auto-compile', () async {
      var storage = _Storage();
      for (var i = 0; i < 4; i++) {
        storage = await checkCrash(
          storage,
        ).timeout(const Duration(seconds: 1), onTimeout: () => storage);
        expect(await _launch(storage).isAutoCompilePaused(1), isFalse);
      }
    });

    test('two deaths in a row stop them until an update', () async {
      var storage = await checkCrash(_Storage());
      expect(await checks(_launch(_Storage(storage.contents))), isTrue);
      storage = await checkCrash(storage);
      final guard = _launch(storage);
      expect(await checks(guard), isFalse);
      expect(await checks(guard, 2), isTrue);
      expect(await checks(_launch(storage)), isFalse);
      expect(await checks(_launch(storage, version: '9.9.9+99')), isTrue);
    });

    test('a published video ends the note of its compile', () async {
      final storage = _Storage();
      final guard = _launch(storage);
      await guard.runCompile(1, () async {
        expect(storage.projects, isNotEmpty);
        await guard.compileFinished(1);
        expect(storage.projects, isEmpty);
      });
    });

    test('closing the app out of sight does not count', () async {
      var storage = await checkCrash(_Storage());
      for (var i = 0; i < 3; i++) {
        final guard = _launch(storage);
        final checking = Completer<void>();
        final closed = Completer<void>();
        unawaited(
          guard.runVideoCheck(1, () {
            checking.complete();
            return closed.future;
          }),
        );
        await checking.future;
        // Looking at the app switcher and coming back changes nothing.
        await guard.appInFront(false);
        await guard.appInFront(true);
        final died = storage.afterCrash();
        expect(await checks(_launch(died)), isFalse, reason: 'second death');

        await guard.appInFront(false);
        storage = storage.afterCrash();
        // The death before it is still known.
        expect(storage.projects, isNotEmpty);
      }
      expect(await checks(_launch(storage)), isTrue);
      expect(storage.projects, isEmpty);
    });

    test('one that starts out of sight has no note', () async {
      final storage = _Storage();
      final guard = _launch(storage);
      await guard.start();
      await guard.appInFront(false);
      await guard.runVideoCheck(1, () async {
        expect(storage.projects, isEmpty);
        await guard.appInFront(true);
        expect(storage.projects, isNotEmpty);
      });
      expect(storage.projects, isEmpty);
    });

    test('one that ends in any way leaves no note', () async {
      final storage = _Storage();
      final guard = _launch(storage);
      expect(await checks(guard), isTrue);
      await expectLater(
        guard.runVideoCheck(1, () async => throw StateError('decoder')),
        throwsStateError,
      );
      expect(storage.projects, isEmpty);
    });

    test('the first look away after one ended is no death', () async {
      final storage = _Storage();
      final guard = _launch(storage);
      expect(await checks(guard), isTrue);
      await guard.appInFront(false);
      await guard.appInFront(true);
      expect(storage.projects, isEmpty);
    });

    // Compiles are only guarded on mobile, videos are checked on macOS too.
    for (final guardCompiles in [true, false]) {
      group('that ask for a new video (compiles guarded: $guardCompiles)', () {
        late _Storage storage;
        setUp(() => storage = _Storage());

        CrashLoopGuard launch([String version = _version]) =>
            _launch(storage, version: version, guardCompiles: guardCompiles);

        /// Publishes a video, and leaves during its check with a fault known.
        /// Returns whether a new one is asked for.
        Future<bool> asks(CrashLoopGuard guard, [int projectId = 1]) =>
            guard.runCompile(projectId, () async {
              late bool asked;
              await guard.compileFinished(projectId);
              expect(storage.projects['$projectId'], isNull);
              await guard.runVideoCheck(projectId, () async {
                asked = await guard.mayAskForVideo(projectId);
                // Saved before the video is asked for.
                expect(
                  storage.projects['$projectId']?['videoAskedFor'],
                  asked ? isTrue : isNull,
                );
              });
              return asked;
            });

        Future<void> publishUnchecked(CrashLoopGuard guard) =>
            guard.runCompile(1, () => guard.compileFinished(1));

        test('ask for one, not for another once they have it', () async {
          expect(await asks(launch()), isTrue);
          expect(await asks(launch(), 2), isTrue);
          expect(await asks(launch()), isFalse);
          // So only something else, such as a new photo, can bring another.
          expect(await asks(launch()), isTrue);
        });

        test('the same within one launch', () async {
          final guard = launch();
          expect(await asks(guard), isTrue);
          expect(await asks(guard), isFalse);
          expect(await asks(guard), isTrue);
        });

        test('have it once it is published, checked or not', () async {
          expect(await asks(launch()), isTrue);
          await publishUnchecked(launch());
          expect(storage.projects, isEmpty);
          expect(await asks(launch()), isTrue);

          final guard = launch();
          await publishUnchecked(guard);
          expect(await asks(guard), isTrue);
          await publishUnchecked(guard);
          expect(await asks(guard), isTrue);

          await publishUnchecked(launch());
          expect(await asks(launch('9.9.9+99')), isTrue);
        });

        test('still wait for it after a compile that failed', () async {
          expect(await asks(launch()), isTrue);
          await launch().runCompile(1, () async {});
          expect(await asks(launch()), isFalse);
        });

        test('have it while checks are switched off', () async {
          expect(await asks(launch()), isTrue);
          final notes = jsonDecode(storage.contents!) as Map<String, dynamic>;
          notes['projects']['1'].addAll({
            'checksUnfinished': 2,
            'checkAppVersion': _version,
          });
          storage.contents = jsonEncode(notes);
          final guard = launch();
          await publishUnchecked(guard);
          expect(await checks(guard), isFalse);
          expect(storage.projects['1'], isNot(contains('videoAskedFor')));
          await publishUnchecked(launch('9.9.9+99'));
          expect(await asks(launch('9.9.9+99')), isTrue);
        });

        test('have it although the app died during its check', () async {
          expect(await asks(launch()), isTrue);
          storage = await checkCrash(storage);
          expect(storage.projects['1'], isNot(contains('videoAskedFor')));
        });

        test('do not ask when that cannot be noted', () async {
          storage.failWrites = true;
          for (var i = 0; i < 4; i++) {
            expect(await asks(launch()), isFalse);
          }
          final guard = launch();
          expect(await asks(guard), isFalse);
          storage.failWrites = false;
          expect(await asks(guard), isTrue);
        });
      });
    }
  });

  group('robustness', () {
    test('unreadable notes are ignored and replaced', () async {
      final storage = _Storage('{not json');
      final guard = _launch(storage);

      await guard.start();
      expect(await guard.isAutoCompilePaused(1), isFalse);
      await guard.runPhoto(1, 'a', () async => true, settled: (_) => true);
      expect(jsonDecode(storage.contents!), isA<Map<String, dynamic>>());
    });

    test('malformed entries are skipped, valid ones kept', () async {
      final storage = _Storage(
        jsonEncode({
          'version': 1,
          'projects': {
            'nope': {'compilesUnfinished': 5},
            '2': 'not a map',
            '3': {
              'compilesUnfinished': 'two',
              'photosInFlight': ['a', 7],
              'photoDeaths': {'b': 'x'},
            },
          },
        }),
      );
      final guard = _launch(storage);

      expect(await guard.isAutoCompilePaused(3), isFalse);
      expect(await guard.mustStabilizeAlone(3, 'a'), isTrue);
      expect(await guard.mustStabilizeAlone(3, 'b'), isFalse);
    });

    test('a store that fails never breaks the work', () async {
      final storage = _Storage()
        ..failReads = true
        ..failWrites = true;
      final guard = _launch(storage);

      expect(await guard.runCompile(1, () async => 'published'), 'published');
      expect(
        await guard.runPhoto(1, 'a', () async => 1, settled: (_) => true),
        1,
      );
      expect(await guard.isAutoCompilePaused(1), isFalse);
    });

    test('a failure to mark a photo does not stop the launch', () async {
      var storage = await _photoCrash(_Storage(), projectId: 1, photos: ['a']);
      storage = await _photoCrash(storage, projectId: 1, photos: ['a']);
      final guard = CrashLoopGuard.forTesting(
        store: storage,
        markPhotoFailed: (_, _) async => throw StateError('db closed'),
        appVersion: () async => _version,
        active: true,
        guardCompiles: true,
      );

      await guard.start();
      expect(
        await guard.runPhoto(1, 'b', () async => 1, settled: (_) => true),
        1,
      );
    });

    test('an inactive guard runs work without notes', () async {
      final storage = _Storage();
      final guard = CrashLoopGuard.forTesting(
        store: storage,
        markPhotoFailed: (_, _) async {},
        appVersion: () async => _version,
        active: false,
      );

      await guard.runCompile(1, () async => 1);
      await guard.runPhoto(1, 'a', () async => 1, settled: (_) => true);
      await guard.runVideoCheck(1, () => guard.mayAskForVideo(1));

      expect(storage.writes, 0);
      expect(await guard.isAutoCompilePaused(1), isFalse);
      expect(await guard.mustStabilizeAlone(1, 'a'), isFalse);
    });

    test('writes made while another is in progress are combined', () async {
      final storage = _Storage();
      final guard = _launch(storage);
      await guard.start();
      final gate = Completer<void>();
      storage.writeGate = gate.future;

      final notedAtStart = <String, Object?>{};
      final runs = [
        for (final photo in ['a', 'b', 'c'])
          guard.runPhoto(1, photo, () async {
            notedAtStart[photo] = storage.projects['1']?['photosInFlight'];
            return true;
          }, settled: (_) => true),
      ];
      await Future<void>.delayed(Duration.zero);
      gate.complete();
      await Future.wait(runs);

      // Three starts and three ends; starts made during the held write share
      // the next one.
      expect(storage.writes, lessThan(6));
      for (final photo in ['a', 'b', 'c']) {
        expect(
          notedAtStart[photo],
          contains(photo),
          reason: '$photo started before its note was saved',
        );
      }
      expect(storage.projects, isEmpty);
    });

    test('notes from other projects are kept', () async {
      var storage = await _compileCrash(_Storage(), projectId: 1);
      storage = await _compileCrash(storage, projectId: 1);
      storage = await _photoCrash(storage, projectId: 2, photos: ['a']);

      final guard = _launch(storage);
      await guard.runPhoto(2, 'a', () async => true, settled: (_) => true);

      expect(await guard.isAutoCompilePaused(1), isTrue);
      expect(await _launch(storage).isAutoCompilePaused(1), isTrue);
    });
  });
}

const String _version = '2.8.0+48';

CrashLoopGuard _launch(
  _Storage storage, {
  String version = _version,
  List<String>? failed,
  bool guardCompiles = true,
}) => CrashLoopGuard.forTesting(
  store: storage,
  markPhotoFailed: (projectId, timestamp) async {
    failed?.add('$projectId:$timestamp');
  },
  appVersion: () async => version,
  active: true,
  guardCompiles: guardCompiles,
);

/// Launches the app on [storage], starts a compile of [projectId], and kills
/// the app while it runs. Returns what the next launch finds.
Future<_Storage> _compileCrash(
  _Storage storage, {
  required int projectId,
  String version = _version,
  bool guardCompiles = true,
}) async {
  final guard = _launch(
    storage,
    version: version,
    guardCompiles: guardCompiles,
  );
  final started = Completer<void>();
  unawaited(
    guard.runCompile(projectId, () {
      started.complete();
      return Completer<void>().future;
    }),
  );
  await started.future;
  return storage.afterCrash();
}

/// Launches the app on [storage], starts stabilizing [photos] at once, and
/// kills the app while they run. Returns what the next launch finds.
Future<_Storage> _photoCrash(
  _Storage storage, {
  required int projectId,
  required List<String> photos,
}) async {
  final guard = _launch(storage);
  for (final photo in photos) {
    final started = Completer<void>();
    unawaited(
      guard.runPhoto(projectId, photo, () {
        started.complete();
        return Completer<bool>().future;
      }, settled: (_) => true),
    );
    await started.future;
  }
  return storage.afterCrash();
}

/// Stands in for the notes file.
class _Storage implements CrashGuardStore {
  _Storage([this.contents]);

  String? contents;
  int writes = 0;
  bool failReads = false;
  bool failWrites = false;

  /// When set, writes wait for it.
  Future<void>? writeGate;

  /// The saved notes per project id.
  Map<String, dynamic> get projects => contents == null
      ? const {}
      : (jsonDecode(contents!) as Map<String, dynamic>)['projects']
            as Map<String, dynamic>;

  @override
  Future<String?> read() async {
    if (failReads) throw const FileSystemException('read failed');
    return contents;
  }

  @override
  Future<void> write(String value) async {
    if (failWrites) throw const FileSystemException('write failed');
    await writeGate;
    writes++;
    contents = value;
  }

  /// What a new app process finds if this one dies right now.
  _Storage afterCrash() => _Storage(contents);
}
