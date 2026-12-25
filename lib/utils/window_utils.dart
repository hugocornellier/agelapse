import 'dart:io' show Platform;
import 'dart:ui' show Size;
import 'package:window_manager/window_manager.dart';
import '../constants/window_constants.dart';
import 'platform_utils.dart' show hasCustomTitleBar;

/// Utility class for desktop window management.
/// All methods are no-ops on mobile platforms.
class WindowUtils {
  static Window? _appWindow;

  /// Returns true if running on a desktop platform with window management.
  static bool get isDesktop =>
      Platform.isWindows || Platform.isMacOS || Platform.isLinux;

  /// The app's own window, or null on mobile and in unit tests.
  ///
  /// Kept once found: later the "current" window can be a system dialog.
  static Window? get appWindow {
    if (!isDesktop) return null;
    return _appWindow ??= WindowManager.instance.getCurrent();
  }

  /// Sizes, centers and titles the app's window at launch, and shows it when
  /// [show] is true.
  static void setUpWindow({
    required Size size,
    required Size minimumSize,
    required String title,
    required bool show,
  }) {
    final window = appWindow;
    if (window == null) return;

    if (hasCustomTitleBar) {
      window.titleBarStyle = TitleBarStyle.hidden;
      // Hiding the title bar hides its buttons too. macOS shows its own
      // buttons over our title bar, and Windows needs them for the taskbar and
      // Alt+Space menus.
      window.isWindowControlButtonsVisible = true;
      // Linux would draw a shadow around the undecorated window.
      if (Platform.isLinux) window.hasShadow = false;
    }

    // The system may restore the last session's window state.
    if (window.isFullScreen) window.isFullScreen = false;
    if (window.isMaximized) window.unmaximize();
    if (window.isMinimized) window.restore();

    // Minimum first: a larger one from before would hold back the new size.
    window.minimumSize = minimumSize.toNative();
    window.setSize(size.toNative(), false);
    window.center();
    window.title = title;

    if (show) {
      window.show();
      window.focus();
    }
  }

  /// Transitions window from welcome state to default state.
  ///
  /// This should be called after the user completes onboarding
  /// (creates their first project). It:
  /// - Updates minimum size constraints
  /// - Resizes window to standard default size
  ///
  /// No-op if:
  /// - Running on mobile platform
  /// - Window is maximized or fullscreen
  static Future<void> transitionToDefaultWindowState() async {
    final window = appWindow;
    if (window == null) return;

    // Don't resize if user has maximized or fullscreened the window
    if (window.isMaximized || window.isFullScreen) return;

    // Update minimum size first (must be <= new size)
    window.minimumSize = kWindowMinSizeDefault.toNative();

    // Resize to default
    window.setSize(kWindowSizeDefault.toNative(), false);
  }
}
