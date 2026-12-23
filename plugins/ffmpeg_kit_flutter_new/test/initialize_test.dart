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

  test(
    'a call during setup waits for it, and a failed setup runs again, once',
    () async {
      final getLogLevelReplies = <Completer<Object?>>[];
      var enableRedirectionCalls = 0;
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
              final reply = Completer<Object?>();
              getLogLevelReplies.add(reply);
              return reply.future;
            case 'enableRedirection':
              enableRedirectionCalls++;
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

      final first = FFmpegKitConfig.init();
      var secondDone = false;
      final second = FFmpegKitConfig.init().whenComplete(
        () => secondDone = true,
      );
      await settle();
      expect(secondDone, isFalse);
      expect(getLogLevelReplies, hasLength(1));

      // The first caller retries as soon as it gets the error, before the
      // second caller has seen it.
      Future<void>? retry;
      final firstFails = first.then<void>(
        (_) => fail('the first setup succeeded'),
        onError: (Object error) {
          expect(error, '_getLogLevel failed.');
          retry = FFmpegKitConfig.init();
        },
      );
      final secondFails = expectLater(second, throwsA('_getLogLevel failed.'));
      getLogLevelReplies[0].completeError(PlatformException(code: 'TEST'));
      await firstFails;
      await secondFails;
      expect(enableRedirectionCalls, 0);

      final fourth = FFmpegKitConfig.init();
      await settle();
      expect(getLogLevelReplies, hasLength(2));
      getLogLevelReplies[1].complete(Level.avLogInfo);
      await retry;
      await fourth;
      expect(getLogLevelReplies, hasLength(2));
      expect(enableRedirectionCalls, 1);
      expect(FFmpegKitConfig.getLogLevel(), Level.avLogInfo);
    },
  );
}
