import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// Runs the commands of ci_vtloss/probe.py with the FFmpeg of the app.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const dir = String.fromEnvironment('PROBE_DIR');
  testWidgets('probe', (tester) async {
    final jobs =
        jsonDecode(await File('$dir/jobs.json').readAsString()) as List;
    for (final job in jobs.cast<Map<String, dynamic>>()) {
      final watch = Stopwatch()..start();
      final done = Completer<Map<String, Object?>>();
      final session = await FFmpegKit.executeWithArgumentsAsync(
        (job['args'] as List).cast<String>(),
        (session) async {
          final code = await session.getReturnCode();
          final log = await session.getAllLogsAsString();
          if (done.isCompleted) return;
          done.complete({'rc': code?.getValue(), 'log': log ?? ''});
        },
      );
      final result = await done.future.timeout(
        const Duration(minutes: 5),
        onTimeout: () async {
          await FFmpegKit.cancel(session.getSessionId());
          return {'rc': 'timeout', 'log': ''};
        },
      );
      await File(
        '$dir/${job['id']}.json',
      ).writeAsString(jsonEncode({...result, 'ms': watch.elapsedMilliseconds}));
    }
  }, timeout: Timeout.none);
}
