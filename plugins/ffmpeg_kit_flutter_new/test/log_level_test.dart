import 'dart:async';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit_config.dart';
import 'package:ffmpeg_kit_flutter_new/level.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_native.dart';

// FFmpegKitConfig sets up once per isolate, and each test file runs in its
// own, so this file holds a single test that starts from no setup.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a log level set during setup is kept', () async {
    final nativeGetLogLevel = Completer<Object?>();
    int? nativeLevel;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockStreamHandler(
      const EventChannel('flutter.arthenica.com/ffmpeg_kit_event'),
      MockStreamHandler.inline(onListen: (_, __) {}),
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('flutter.arthenica.com/ffmpeg_kit'),
      (call) async {
        switch (call.method) {
          case 'getLogLevel':
            return nativeGetLogLevel.future;
          case 'setLogLevel':
            nativeLevel = (call.arguments as Map)['level'] as int;
            return null;
          case 'getArch':
          case 'getPackageName':
          case 'getPlatform':
            return 'test';
          default:
            return null;
        }
      },
    );

    final setup = FFmpegKitConfig.init();
    await settle();
    final set = FFmpegKitConfig.setLogLevel(Level.avLogError);
    nativeGetLogLevel.complete(Level.avLogInfo);
    await setup;
    await set;

    expect(FFmpegKitConfig.getLogLevel(), Level.avLogError);
    expect(nativeLevel, Level.avLogError);
  });
}
