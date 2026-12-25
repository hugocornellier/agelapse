import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

/// Lets a test on a computer build the phone layout: true makes [isMobile]
/// true and [isDesktop] false.
@visibleForTesting
bool? debugIsMobileOverride;

/// Whether the current platform is a mobile platform (Android or iOS).
bool get isMobile =>
    debugIsMobileOverride ?? (Platform.isAndroid || Platform.isIOS);

/// Whether the current platform is an Apple platform (macOS or iOS).
bool get isApple => Platform.isMacOS || Platform.isIOS;

/// Whether the current platform is a desktop platform (macOS, Windows, or Linux).
bool get isDesktop =>
    !(debugIsMobileOverride ?? false) &&
    (Platform.isMacOS || Platform.isWindows || Platform.isLinux);

/// Whether the platform uses a custom Flutter-rendered title bar.
bool get hasCustomTitleBar =>
    Platform.isMacOS || Platform.isLinux || Platform.isWindows;

/// Whether the app is running inside a Flatpak sandbox.
bool get isFlatpak => Platform.isLinux && File('/.flatpak-info').existsSync();
