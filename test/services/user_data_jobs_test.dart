import 'dart:async';

import 'package:agelapse/services/global_drop_service.dart';
import 'package:agelapse/services/updater/update_controller.dart';
import 'package:agelapse/services/user_data_jobs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final jobs = UserDataJobs.instance;

  test('a tracked job is busy until it ends, even when it fails', () async {
    expect(jobs.isBusy, isFalse);
    final gate = Completer<void>();
    final job = jobs.track(() => gate.future);
    expect(jobs.isBusy, isTrue);
    final nested = jobs.track(() async => 1);
    expect(await nested, 1);
    expect(jobs.isBusy, isTrue, reason: 'the first job still runs');
    gate.complete();
    await job;
    expect(jobs.isBusy, isFalse);

    await expectLater(
      jobs.track<void>(() async => throw StateError('x')),
      throwsStateError,
    );
    expect(jobs.isBusy, isFalse);
  });

  test('a screen check counts while it is registered', () {
    var importing = false;
    bool check() => importing;
    jobs.addCheck(check);
    addTearDown(() => jobs.removeCheck(check));
    expect(jobs.isBusy, isFalse);
    importing = true;
    expect(jobs.isBusy, isTrue);
    jobs.removeCheck(check);
    expect(jobs.isBusy, isFalse);
  });

  test('a check that throws does not count', () {
    bool broken() => throw StateError('disposed');
    jobs.addCheck(broken);
    addTearDown(() => jobs.removeCheck(broken));
    expect(jobs.isBusy, isFalse);
  });

  group('the updater refuses to quit the app while', () {
    test('nothing runs: it may update', () {
      expect(UpdateController.appBusy(), isFalse);
    });

    test('an import runs on a screen', () {
      bool importing() => true;
      jobs.addCheck(importing);
      addTearDown(() => jobs.removeCheck(importing));
      expect(UpdateController.appBusy(), isTrue);
    });

    test('dropped files wait to be imported', () {
      GlobalDropService.instance.queueFiles(['/photos/a.jpg'], 1);
      addTearDown(GlobalDropService.instance.clearQueue);
      expect(UpdateController.appBusy(), isTrue);
    });

    test('an export or a project delete runs', () async {
      final gate = Completer<void>();
      final job = jobs.track(() => gate.future);
      expect(UpdateController.appBusy(), isTrue);
      gate.complete();
      await job;
      expect(UpdateController.appBusy(), isFalse);
    });

    test('the message names what to finish', () {
      expect(kBusyMessage, contains('import'));
      expect(kBusyMessage, contains('export'));
      expect(kBusyMessage, contains('stabilization'));
    });
  });
}
