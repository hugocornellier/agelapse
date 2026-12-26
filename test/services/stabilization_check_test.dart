import 'dart:io';

import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/stabilization_service.dart';
import 'package:agelapse/services/stabilization_state.dart';
import 'package:agelapse/services/video_compile_coordinator.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// What a stabilization run does to the check of a video already in place.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // A video in place is only checked on macOS and iOS.
  if (Platform.isLinux) return;

  final service = StabilizationService.instance;
  final coordinator = VideoCompileCoordinator.instance;
  late Database db;
  late int projectId;

  setUpAll(() async {
    test_config.isTestMode = true;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    final docs = await DirUtils.getAppDocumentsDirPath();
    expect(p.isWithin(Directory.systemTemp.path, docs), isTrue);
    await DB.instance.createTablesIfNotExist();
    db = await DB.instance.database;
  });

  tearDownAll(() async {
    final docs = await DirUtils.getAppDocumentsDirPath();
    if (p.isWithin(Directory.systemTemp.path, docs)) {
      await db.close();
      await Directory(docs).delete(recursive: true);
    }
  });

  setUp(() async {
    projectId = await DB.instance.addProject('Me', 'face', 1);
    final original = coordinator.runJob;
    // Publishes, then checks until it is cancelled.
    coordinator.runJob = (job, _) async {
      job.announcePublished();
      await job.token.whenCancelled;
      return CompileOutcome.published;
    };
    addTearDown(() async {
      await service.cancelAndWait();
      await coordinator.cancelAll('test over');
      coordinator.runJob = original;
    });
    await coordinator.compile(projectId, reason: 'test');
    expect(coordinator.isChecking, isTrue);
  });

  test('a run that finds nothing to do leaves it alone', () async {
    expect(await service.startStabilization(projectId), isTrue);
    expect(service.isActive, isFalse);
    expect(coordinator.isChecking, isTrue);
  });

  test('a run with photos to stabilize stops it', () async {
    await DB.instance.addPhoto(
      '1000',
      projectId,
      '.jpg',
      1,
      'a.jpg',
      'portrait',
    );
    final preparing = service.progressStream.firstWhere(
      (progress) => progress.state == StabilizationState.preparing,
    );
    final run = service.startStabilization(projectId);
    await preparing;
    await coordinator.settled;
    expect(coordinator.isChecking, isFalse);
    await service.cancelAndWait();
    await run;
  });

  test('cancelling a run that has ended stops it', () async {
    await service.startStabilization(projectId);
    expect(service.isActive, isFalse);
    await service.cancel();
    await coordinator.settled;
    expect(coordinator.isChecking, isFalse);
  });
}
