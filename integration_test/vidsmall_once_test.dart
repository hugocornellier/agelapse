import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agelapse/main.dart' as app;
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

import 'vidsmall_files.dart';
import 'video_codec_test.dart' as codec;
import 'video_compilation_test.dart' as compilation;

/// The app's own player on HEVC files with both tags. Prints, never fails.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  for (final MapEntry(:key, :value) in files.entries) {
    testWidgets('app player: $key', (tester) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 2));
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/$key.mp4');
      await file.writeAsBytes(base64Decode(value));
      final c = VideoPlayerController.file(file);
      String result;
      try {
        await c.initialize().timeout(const Duration(seconds: 30));
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: Center(
              child: SizedBox(width: 320, height: 240, child: VideoPlayer(c)),
            ),
          ),
        );
        await c.play().timeout(const Duration(seconds: 10));
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        final v = c.value;
        result =
            'initialized=${v.isInitialized} size=${v.size} '
            'duration=${v.duration.inMilliseconds} '
            'position=${(await c.position)?.inMilliseconds} '
            'error=${v.errorDescription}';
      } catch (e) {
        result = 'FAILED $e'.replaceAll('\n', ' ');
      }
      // ignore: avoid_print
      print('PLAY ${Platform.operatingSystem} $key: $result');
      unawaited(c.dispose().catchError((_) {}));
    });
  }

  // Last: a crash at 8K must not cost the results above.
  codec.main();
  compilation.main();
}
