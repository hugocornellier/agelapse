import 'dart:async';
import 'dart:io';

import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/screens/create_page.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/video_compile_coordinator.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:chewie/chewie.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

/// Plays any file but those whose content is 'damaged'.
class _Player extends VideoPlayerPlatform {
  final List<String> opened = [];
  final Set<int> disposed = {};
  final Set<int> playing = {};
  final Map<int, Duration> positions = {};
  final Map<int, double> speeds = {};
  final Map<int, double> volumes = {};

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    final uri = Uri.parse(options.dataSource.uri!);
    opened.add(File.fromUri(uri).readAsStringSync());
    positions[opened.length] = Duration.zero;
    return opened.length;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) =>
      opened[playerId - 1] == 'damaged'
      ? Stream.error(PlatformException(code: 'VideoError', message: 'damaged'))
      : Stream.value(
          VideoEvent(
            eventType: VideoEventType.initialized,
            duration: const Duration(seconds: 20),
            size: const Size(1920, 1080),
          ),
        );

  @override
  Future<void> dispose(int playerId) async => disposed.add(playerId);

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async => playing.add(playerId);

  @override
  Future<void> pause(int playerId) async => playing.remove(playerId);

  @override
  Future<void> setVolume(int playerId, double volume) async =>
      volumes[playerId] = volume;

  @override
  Future<void> seekTo(int playerId, Duration position) async =>
      positions[playerId] = position;

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async =>
      speeds[playerId] = speed;

  @override
  Future<Duration> getPosition(int playerId) async => positions[playerId]!;

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      Text('player ${options.playerId}');
}

/// A video that VideoToolbox damaged is replaced after it was published, when
/// the user may already be watching it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database db;
  late _Player player;
  late int projectId;
  late File video;

  setUpAll(() async {
    test_config.isTestMode = true;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    final docs = await DirUtils.getAppDocumentsDirPath();
    // Never anywhere near the user's real data.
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
    player = _Player();
    VideoPlayerPlatform.instance = player;
    projectId = await DB.instance.addProject('Cat', 'cat', 1);
    for (final name in ['1000', '2000']) {
      await DB.instance.addPhoto(
        name,
        projectId,
        '.jpg',
        1,
        '$name.jpg',
        'portrait',
      );
    }
    for (final MapEntry(:key, :value) in {
      'video_codec': VideoCodec.h264.name,
      'project_orientation': 'portrait',
    }.entries) {
      await DB.instance.setSettingByTitle(key, value, '$projectId');
    }
    video = File(
      await DirUtils.getVideoOutputPath(
        projectId,
        'portrait',
        codec: VideoCodec.h264,
      ),
    );
    await video.create(recursive: true);
    await video.writeAsString('first');
  });

  /// Lets real file and database work finish, then draws.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> show(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1400, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CreatePage(
            projectId: projectId,
            projectName: 'Cat',
            stabilizingRunningInMain: false,
            videoCreationActiveInMain: false,
            unstabilizedPhotoCount: 0,
            photoIndex: 0,
            currentFrame: 0,
            cancelStabCallback: () async {},
            goToPage: (_) {},
            prevIndex: 0,
            hideNavBar: () async {},
            progressPercent: 0,
            stabCallback: () async {},
            refreshSettings: () async {},
            clearRawAndStabPhotos: () {},
            recompileVideoCallback: () async {},
            minutesRemaining: '',
          ),
        ),
      ),
    );
    await settle(tester);
  }

  Future<void> replace(
    WidgetTester tester, {
    String content = 'second',
    int? project,
  }) async {
    video.writeAsStringSync(content);
    VideoCompileCoordinator.instance.announceReplacement(project ?? projectId);
    await settle(tester);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
    expect(player.disposed, hasLength(player.opened.length));
  }

  ChewieController chewie(WidgetTester tester) =>
      tester.widget<Chewie>(find.byType(Chewie)).controller;

  // Linux has another player, and no VideoToolbox.
  final skip = Platform.isLinux;

  testWidgets('goes on from where it was', (tester) async {
    await show(tester);
    expect(find.text('player 1'), findsOneWidget);
    expect(player.playing, {1});
    final before = chewie(tester).videoPlayerController;
    await before.setPlaybackSpeed(1.5);
    await before.setVolume(0.25);
    await before.seekTo(const Duration(seconds: 7));

    await replace(tester);

    expect(player.opened, ['first', 'second']);
    expect(find.text('player 2'), findsOneWidget);
    expect(player.disposed, {1});
    expect(player.positions[2], const Duration(seconds: 7));
    expect(player.speeds[2], 1.5);
    expect(player.volumes[2], 0.25);
    expect(player.playing, contains(2));
    await close(tester);
  }, skip: skip);

  testWidgets('stays paused', (tester) async {
    await show(tester);
    await chewie(tester).pause();
    await replace(tester);
    expect(find.text('player 2'), findsOneWidget);
    expect(player.playing, isNot(contains(2)));
    expect(chewie(tester).isPlaying, isFalse);
    await close(tester);
  }, skip: skip);

  testWidgets('waits for the end of full screen', (tester) async {
    await show(tester);
    final first = chewie(tester)..enterFullScreen();
    await settle(tester);
    await replace(tester);
    expect(player.opened, ['first']);
    expect(find.text('player 1'), findsOneWidget);

    first.exitFullScreen();
    await settle(tester);
    expect(player.opened, ['first', 'second']);
    expect(find.text('player 2'), findsOneWidget);
    await close(tester);
  }, skip: skip);

  testWidgets('opens a video that could not be played before', (tester) async {
    video.writeAsStringSync('damaged');
    await show(tester);
    expect(find.byType(Chewie), findsNothing);
    await replace(tester);
    expect(find.text('player 2'), findsOneWidget);
    expect(player.playing, {2});
    await close(tester);
  }, skip: skip);

  testWidgets('keeps the player when the new one does not open', (
    tester,
  ) async {
    await show(tester);
    await replace(tester, content: 'damaged');
    expect(player.opened, hasLength(2));
    expect(find.text('player 1'), findsOneWidget);
    expect(player.playing, {1});
    await close(tester);
  }, skip: skip);

  testWidgets('leaves the video of another project alone', (tester) async {
    await show(tester);
    await replace(tester, project: projectId + 1);
    expect(player.opened, ['first']);
    await close(tester);
  }, skip: skip);

  testWidgets('opens nothing on a page without a player', (tester) async {
    await DB.instance.setSettingByTitle(
      'auto_compile_video',
      'false',
      '$projectId',
    );
    await show(tester);
    await replace(tester);
    expect(player.opened, isEmpty);
    await close(tester);
  }, skip: skip);
}
