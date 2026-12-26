import 'dart:async';
import 'dart:convert';
import 'dart:ui' show AppExitResponse, AppLifecycleState;

import 'package:flutter_test/flutter_test.dart';
import 'package:agelapse/services/crash_loop_guard.dart';
import 'package:agelapse/services/updater/update_controller.dart';
import 'package:agelapse/services/video_compile_coordinator.dart';
import 'package:agelapse/utils/video_utils.dart';

/// Unit tests for [VideoCompileCoordinator].
///
/// The coordinator exists because 2.7.0 let a new encode start while a
/// "cancelled" one was still writing the same file. These tests pin down its
/// guarantees with a fake job runner: one job at a time, a newer request
/// cancels the running one and only starts after it has stopped, superseded
/// waiting requests are dropped, and cancelAll waits for the stop.
void main() {
  late _FakeRunner runner;
  final coordinator = VideoCompileCoordinator.instance;

  setUp(() {
    runner = _FakeRunner();
    coordinator.runJob = runner.call;
  });

  tearDown(() {
    coordinator.runJob = VideoUtils.compileForJob;
  });

  test(
    'a newer request cancels the running job and starts after it stops',
    () async {
      runner.stopDelay = const Duration(milliseconds: 50);
      final first = coordinator.compile(1, reason: 'first');
      await _until(() => runner.started.contains(1));

      final second = coordinator.compile(2, reason: 'second');
      // The first job must stop completely before the second starts.
      await _until(() => runner.started.contains(2));
      expect(runner.events, ['start 1', 'stop 1', 'start 2']);

      runner.finish(2, CompileOutcome.published);
      expect(await first, CompileOutcome.cancelled);
      expect(await second, CompileOutcome.published);
      expect(coordinator.isBusy, isFalse);
    },
  );

  test(
    'a request superseded while waiting is dropped without running',
    () async {
      final first = coordinator.compile(1, reason: 'first');
      await _until(() => runner.started.contains(1));
      final second = coordinator.compile(2, reason: 'second');
      final third = coordinator.compile(3, reason: 'third');

      await _until(() => runner.started.contains(3));
      runner.finish(3, CompileOutcome.published);

      expect(await first, CompileOutcome.cancelled);
      expect(await second, CompileOutcome.cancelled);
      expect(await third, CompileOutcome.published);
      expect(runner.started, isNot(contains(2)));
    },
  );

  test('cancelAll returns only after the running job has stopped', () async {
    runner.stopDelay = const Duration(milliseconds: 100);
    final job = coordinator.compile(1, reason: 'job');
    await _until(() => runner.started.contains(1));

    await coordinator.cancelAll('test');

    expect(runner.events.last, 'stop 1');
    expect(coordinator.isBusy, isFalse);
    expect(await job, CompileOutcome.cancelled);
  });

  test('cancelAll with nothing running returns immediately', () async {
    await coordinator.cancelAll('test');
    expect(coordinator.isBusy, isFalse);
  });

  test(
    'a job that throws counts as failed and does not block the next',
    () async {
      runner.throwFor.add(1);
      expect(
        await coordinator.compile(1, reason: 'throws'),
        CompileOutcome.failed,
      );

      final next = coordinator.compile(2, reason: 'next');
      await _until(() => runner.started.contains(2));
      runner.finish(2, CompileOutcome.published);
      expect(await next, CompileOutcome.published);
    },
  );

  test('isBusy and activeProjectId track the running job', () async {
    final job = coordinator.compile(7, reason: 'job');
    await _until(() => runner.started.contains(7));
    expect(coordinator.isBusy, isTrue);
    expect(coordinator.activeProjectId, 7);

    runner.finish(7, CompileOutcome.published);
    await job;
    expect(coordinator.isBusy, isFalse);
    expect(coordinator.activeProjectId, isNull);
  });

  group('once the video is in place', () {
    Future<(CompileOutcome, List<int>)> publishOne() async {
      final frames = <int>[];
      final compile = coordinator.compile(
        1,
        reason: 'job',
        onProgress: frames.add,
      );
      await _until(() => runner.started.contains(1));
      runner.progress[1]!(5);
      runner.jobs[1]!.announcePublished();
      return (await compile, frames);
    }

    test('the compile is over while its video is checked', () async {
      final (outcome, frames) = await publishOne();
      expect(outcome, CompileOutcome.published);
      expect(coordinator.isBusy, isFalse);
      expect(coordinator.isChecking, isTrue);
      expect(UpdateController.appBusy(), isFalse);

      runner.progress[1]!(6);
      expect(frames, [5], reason: 'nobody waits for it any more');

      runner.finish(1, CompileOutcome.published);
      await coordinator.settled;
      expect(coordinator.isChecking, isFalse);
    });

    test('a check that throws changes nothing', () async {
      await publishOne();
      runner.fail(1);
      await coordinator.settled;
      expect(coordinator.isChecking, isFalse);
    });

    test('a new compile stops the check, then runs', () async {
      runner.stopDelay = const Duration(milliseconds: 50);
      await publishOne();
      final next = coordinator.compile(2, reason: 'next');
      expect(runner.jobs[1]!.isCancelled, isTrue);
      expect(coordinator.isBusy, isTrue);
      await _until(() => runner.started.contains(2));
      expect(runner.events, ['start 1', 'stop 1', 'start 2']);
      runner.finish(2, CompileOutcome.published);
      expect(await next, CompileOutcome.published);
    });

    test('cancelAll waits for the check to stop', () async {
      runner.stopDelay = const Duration(milliseconds: 50);
      await publishOne();
      await coordinator.cancelAll('photos are moved');
      expect(runner.events.last, 'stop 1');
      expect(coordinator.isChecking, isFalse);
    });

    test('stopCheck stops only a check', () async {
      final compile = coordinator.compile(1, reason: 'job');
      await _until(() => runner.started.contains(1));
      coordinator.stopCheck('test');
      expect(runner.jobs[1]!.isCancelled, isFalse);

      runner.jobs[1]!.announcePublished();
      await compile;
      runner.stopDelay = const Duration(milliseconds: 50);
      final waiting = coordinator.compile(2, reason: 'asked by the user');
      coordinator.stopCheck('test');
      await _until(() => runner.started.contains(2));
      runner.finish(2, CompileOutcome.published);
      expect(await waiting, CompileOutcome.published);
    });

    test('quitting stops the check but not a compile', () async {
      final compile = coordinator.compile(1, reason: 'job');
      await _until(() => runner.started.contains(1));
      await coordinator.stopCheckForExit();
      expect(runner.jobs[1]!.isCancelled, isFalse);

      runner.jobs[1]!.announcePublished();
      await compile;
      await coordinator.stopCheckForExit();
      expect(runner.events.last, 'stop 1');
    });

    test('an update stops the check before the app quits', () async {
      await publishOne();
      final events = <String>[];
      await UpdateController.quitApp((code) {
        events.addAll([...runner.events, 'exit $code']);
      });
      expect(events, ['start 1', 'stop 1', 'exit 0']);
    });

    test('a check that does not stop does not keep the app open', () async {
      runner.stopDelay = const Duration(seconds: 30);
      await publishOne();
      final watch = Stopwatch()..start();
      await coordinator.stopCheckForExit();
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
      expect(coordinator.isChecking, isTrue);
      runner.finish(1, CompileOutcome.published);
      await coordinator.settled;
    });
  });

  group('crash guard', () {
    final original = CrashLoopGuard.instance;
    late _MemoryStore store;

    setUp(() {
      store = _MemoryStore();
      CrashLoopGuard.instance = CrashLoopGuard.forTesting(
        store: store,
        markPhotoFailed: (_, _) async {},
        appVersion: () async => '2.8.0+48',
        active: true,
        guardCompiles: true,
      );
    });

    tearDown(() {
      CrashLoopGuard.instance = original;
    });

    test('a running job is noted, and the note goes when it ends', () async {
      final job = coordinator.compile(7, reason: 'job');
      await _until(() => runner.started.contains(7));
      expect(store.unfinishedCompiles(7), 1);

      runner.finish(7, CompileOutcome.failed);
      expect(await job, CompileOutcome.failed);
      expect(store.unfinishedCompiles(7), 0);
    });

    test('a check is noted until it ends or the app quits', () async {
      final compile = coordinator.compile(7, reason: 'job');
      await _until(() => runner.started.contains(7));
      runner.jobs[7]!.announcePublished();
      await compile;
      expect(store.unfinishedCompiles(7), 1, reason: 'a decoder can crash');

      await coordinator.stopCheckForExit();
      expect(store.unfinishedCompiles(7), 0);
    });

    /// Publishes a video of project 7 and starts its check, which runs until
    /// the job is cancelled.
    Future<void> startCheck() async {
      final checking = Completer<void>();
      final original = coordinator.runJob;
      coordinator.runJob = (job, _) async {
        await CrashLoopGuard.instance.compileFinished(job.projectId);
        job.announcePublished();
        await CrashLoopGuard.instance.runVideoCheck(job.projectId, () {
          checking.complete();
          return job.token.whenCancelled;
        });
        return CompileOutcome.published;
      };
      addTearDown(() async {
        await coordinator.cancelAll('test over');
        coordinator.runJob = original;
      });
      await coordinator.compile(7, reason: 'job');
      await checking.future;
      expect(store.unfinishedChecks(7), 1);
    }

    final binding = TestWidgetsFlutterBinding.ensureInitialized();

    test('macOS asks before it quits, which ends the check', () async {
      coordinator.followAppLifecycle(isIOS: false);
      await startCheck();
      // Another app in front is no reason to stop, nor to stop counting.
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await pumpEventQueue();
      expect(store.unfinishedChecks(7), 1);
      expect(coordinator.isChecking, isTrue);

      expect(await binding.handleRequestAppExit(), AppExitResponse.exit);
      expect(store.unfinishedChecks(7), 0);
      expect(coordinator.isChecking, isFalse);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });

    test('iOS closes it from the app switcher, out of sight', () async {
      coordinator.followAppLifecycle(isIOS: true);
      await startCheck();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await pumpEventQueue();
      expect(store.unfinishedChecks(7), 0);
      expect(coordinator.isChecking, isTrue, reason: 'it may be a dialog');

      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect(store.unfinishedChecks(7), 1);
    });

    test('a job dropped before it starts is never noted', () async {
      final first = coordinator.compile(1, reason: 'first');
      await _until(() => runner.started.contains(1));
      final dropped = coordinator.compile(2, reason: 'dropped');
      final last = coordinator.compile(3, reason: 'last');
      await _until(() => runner.started.contains(3));

      expect(store.unfinishedCompiles(2), 0);
      runner.finish(3, CompileOutcome.published);
      expect(await first, CompileOutcome.cancelled);
      expect(await dropped, CompileOutcome.cancelled);
      expect(await last, CompileOutcome.published);
      expect(store.unfinishedCompiles(2), 0);
    });
  });

  test('keeps the reason of a failed job until the next one ends', () async {
    Future<void> run(int projectId, CompileOutcome outcome) async {
      runner.started.clear();
      final result = coordinator.compile(projectId, reason: 'test');
      await _until(() => runner.started.contains(projectId));
      runner.finish(projectId, outcome);
      expect(await result, outcome);
    }

    runner.failureMessages[1] = 'FFmpeg is not installed';
    await run(1, CompileOutcome.failed);
    expect(coordinator.failureMessage(1), 'FFmpeg is not installed');
    expect(coordinator.failureMessage(2), isNull);

    runner.failureMessages.clear();
    await run(1, CompileOutcome.failed);
    expect(coordinator.failureMessage(1), isNull);

    runner.failureMessages[1] = 'FFmpeg is not installed';
    await run(1, CompileOutcome.failed);
    await run(2, CompileOutcome.published);
    expect(coordinator.failureMessage(1), 'FFmpeg is not installed');
    await run(1, CompileOutcome.published);
    expect(coordinator.failureMessage(1), isNull);
  });
}

/// Stands in for the crash guard's notes file.
class _MemoryStore implements CrashGuardStore {
  String? contents;

  int unfinishedCompiles(int projectId) => _note(projectId, 'compiles');

  int unfinishedChecks(int projectId) => _note(projectId, 'checks');

  int _note(int projectId, String kind) {
    if (contents == null) return 0;
    final projects = (jsonDecode(contents!) as Map)['projects'] as Map;
    return (projects['$projectId']?['${kind}Unfinished'] as int?) ?? 0;
  }

  @override
  Future<String?> read() async => contents;

  @override
  Future<void> write(String value) async {
    contents = value;
  }
}

/// Stands in for VideoUtils.compileForJob. A job runs until the test
/// finishes it, or until its token is cancelled, after [stopDelay] (FFmpeg
/// takes a moment to stop and finalize).
class _FakeRunner {
  final List<int> started = [];
  final List<String> events = [];
  final Set<int> throwFor = {};
  final Map<int, CompileJob> jobs = {};
  final Map<int, void Function(int frame)> progress = {};

  final Map<int, String> failureMessages = {};
  final Map<int, Completer<CompileOutcome>> _running = {};
  Duration stopDelay = Duration.zero;

  Future<CompileOutcome> call(
    CompileJob job,
    void Function(int frame)? onProgress,
  ) async {
    final id = job.projectId;
    jobs[id] = job;
    if (onProgress != null) progress[id] = onProgress;
    started.add(id);
    events.add('start $id');
    if (throwFor.contains(id)) throw StateError('encode blew up');
    final completer = Completer<CompileOutcome>();
    _running[id] = completer;
    job.token.addListener(() async {
      await Future<void>.delayed(stopDelay);
      if (!completer.isCompleted) completer.complete(CompileOutcome.cancelled);
    });
    final outcome = await completer.future;
    job.failureMessage = failureMessages[id];
    if (outcome == CompileOutcome.cancelled) events.add('stop $id');
    return outcome;
  }

  void finish(int projectId, CompileOutcome outcome) =>
      _running[projectId]!.complete(outcome);

  void fail(int projectId) =>
      _running[projectId]!.completeError(StateError('check blew up'));
}

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 500 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(condition(), isTrue, reason: 'condition never became true');
}
