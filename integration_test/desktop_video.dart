/// Desktop "video" aggregator: runs all video-related integration tests in a
/// single app build + launch.
///
/// File name deliberately omits the `_test.dart` suffix so `flutter test
/// integration_test/` won't auto-discover it.
///
/// Run with: `flutter test integration_test/desktop_video.dart -d macos`
library;

import 'package:integration_test/integration_test.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;

import 'video_compilation_test.dart' as video_compilation_tests;
import 'video_codec_test.dart' as video_codec_tests;
import 'video_playback_test.dart' as video_playback_tests;
import 'settings_pipeline_test.dart' as settings_pipeline_tests;
import 'ffmpeg_binary_test.dart' as ffmpeg_binary_tests;
import 'e2e_pipeline_test.dart' as e2e_pipeline_tests;
import 'video_encoder_failure_test.dart' as video_encoder_failure_tests;
import 'video_frame_timing_test.dart' as video_frame_timing_tests;
import 'crash_loop_guard_test.dart' as crash_loop_guard_tests;
import 'frame_colour_test.dart' as frame_colour_tests;
import 'mixed_frames_test.dart' as mixed_frames_tests;
import 'overlay_precision_test.dart' as overlay_precision_tests;
import 'date_stamp_large_library_test.dart' as date_stamp_large_library_tests;
import 'linux_libmpv_test.dart' as linux_libmpv_tests;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  ffmpeg_binary_tests.main();
  video_compilation_tests.main();
  video_codec_tests.main();
  video_playback_tests.main();
  settings_pipeline_tests.main();
  e2e_pipeline_tests.main();
  video_encoder_failure_tests.main();
  video_frame_timing_tests.main();
  crash_loop_guard_tests.main();
  frame_colour_tests.main();
  mixed_frames_tests.main();
  overlay_precision_tests.main();
  date_stamp_large_library_tests.main();
  linux_libmpv_tests.main();
}
