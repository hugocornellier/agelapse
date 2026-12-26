/// The tests of the Flatpak: what depends on the FFmpeg that only it has. The
/// Flatpak workflow builds this as the app of the Flatpak and runs it in the
/// sandbox.
///
/// File name deliberately omits the `_test.dart` suffix so `flutter test
/// integration_test/` won't auto-discover it.
library;

import 'package:integration_test/integration_test.dart';

import 'export_settings_test.dart' as export_settings_tests;
import 'frame_colour_test.dart' as frame_colour_tests;
import 'mixed_frames_test.dart' as mixed_frames_tests;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  export_settings_tests.main();
  frame_colour_tests.main();
  mixed_frames_tests.main();
}
