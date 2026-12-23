import 'package:video_player_media_kit/video_player_media_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:window_manager/window_manager.dart';

import 'dart:async';
import 'dart:io' show Platform;

import '../services/crash_loop_guard.dart';
import '../services/custom_font_manager.dart';
import '../services/settings_cache.dart';
import '../screens/projects_page.dart';
import '../services/database_helper.dart';
import '../services/menu_bar_service.dart';
import '../services/theme_provider.dart';
import '../services/log_service.dart';
import '../services/face_embedding_refresh.dart';
import '../services/raw_photo_extension_repair.dart';
import '../services/reminder_scheduler.dart';
import '../services/video_compile_coordinator.dart';
import '../services/updater/update_controller.dart';
import '../widgets/main_navigation.dart';
import '../widgets/update_banner.dart';
import '../theme/theme.dart';
import '../services/database_import_ffi.dart';
import '../services/shared_photo_storage.dart';
import '../utils/dir_utils.dart';
import '../utils/platform_utils.dart';
import '../utils/project_utils.dart';
import '../screens/create_project_page.dart';
import '../utils/test_mode.dart' as test_config;
import 'constants/window_constants.dart';
import 'styles/styles.dart';

/// Global navigator key for menu bar actions.
final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

/// Tracks whether window manager has been initialized (for aggregator test
/// runs where main() is called multiple times in the same process).
bool _windowManagerInitialized = false;

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!test_config.isTestMode) {
    await LogService.instance.initialize();
  }
  await _main();
}

Future<void> _main() async {
  WidgetsBinding widgetsBinding = WidgetsFlutterBinding.ensureInitialized();
  initDatabase();

  // Clean up orphaned temp files from previous sessions. Skip this in
  // integration tests: it is nonessential startup work and can touch plugin
  // filesystem paths before the first test frame on hosted desktop runners.
  if (!test_config.isTestMode) {
    await DirUtils.clearStabilizationTempFiles();
  }

  VideoPlayerMediaKit.ensureInitialized(linux: true);

  if (isDesktop) {
    await DB.instance.createTablesIfNotExist();
    // Purge expired Recently Deleted photos. Best-effort, must never block
    // startup, so failures are swallowed inside the helper.
    unawaited(ProjectUtils.purgeExpiredDeletedImages());
    // Initialize custom fonts after database is ready. Tests do not exercise
    // installed custom fonts, and skipping this avoids extra filesystem/font
    // loader work before runApp on desktop CI.
    if (!test_config.isTestMode) {
      await CustomFontManager.instance.initialize();
    }
    // Window manager setup must only run once per process. In aggregator test
    // runs, main() is called multiple times. The first macOS launch still needs
    // waitUntilReadyToShow so the hosted runner creates a usable native window
    // before widget tests start pumping frames.
    if (!_windowManagerInitialized) {
      _windowManagerInitialized = true;
      await windowManager.ensureInitialized();

      final List<Map<String, dynamic>> projects = await DB.instance
          .getAllProjects();
      final bool hasProjects = projects.isNotEmpty;

      final Size startSize = hasProjects
          ? kWindowSizeDefault
          : kWindowSizeWelcome;
      final Size minSize = hasProjects
          ? kWindowMinSizeDefault
          : kWindowMinSizeWelcome;

      String windowTitle = 'AgeLapse';
      try {
        final pkgInfo = await PackageInfo.fromPlatform();
        windowTitle = 'AgeLapse v${pkgInfo.version}';
      } catch (_) {
        // Fall back to plain "AgeLapse" if package_info isn't available
        // (e.g. in some test harness configurations).
      }

      final options = WindowOptions(
        size: startSize,
        minimumSize: minSize,
        center: true,
        title: windowTitle,
        titleBarStyle: hasCustomTitleBar ? TitleBarStyle.hidden : null,
      );

      await windowManager.waitUntilReadyToShow(options, () async {
        if (!test_config.isTestMode) {
          await windowManager.show();
          await windowManager.focus();
        }

        if (!hasProjects) {
          final currentSize = await windowManager.getSize();
          if (currentSize.height < kWindowMinSizeWelcome.height) {
            await windowManager.setSize(
              Size(currentSize.width, kWindowMinSizeWelcome.height),
            );
          }
        }
      });
    }
  } else {
    FlutterNativeSplash.preserve(widgetsBinding: widgetsBinding);

    await _initializeApp();

    FlutterNativeSplash.remove();

    debugPaintSizeEnabled = false;
  }

  // Before any stabilization or compile can start: rename raw photos older
  // versions saved with an upper-case extension (see RawPhotoExtensionRepair),
  // act on work the app died during last time (see CrashLoopGuard), remove
  // output of encodes that never finished, and once, mark existing videos for
  // a rebuild (see VideoCompileCoordinator.runStartupMaintenance).
  if (!test_config.isTestMode) {
    await RawPhotoExtensionRepair.repairAllProjects();
    await CrashLoopGuard.instance.start();
    await VideoCompileCoordinator.instance.runStartupMaintenance();
  }

  runApp(AgeLapse(homePage: await _getHomePage()));

  // Daily reminders are mobile-only and never on the launch path: after the
  // first frame, the scheduler initializes itself, then makes the OS match
  // the database (every project's reminder when enabled, none otherwise).
  widgetsBinding.addPostFrameCallback((_) {
    ReminderScheduler.instance.start();
    unawaited(ReminderScheduler.instance.reconcile());
    // Desktop only, never awaited: one background request at most, and a
    // machine with no network just never shows a banner.
    if (!test_config.isTestMode) unawaited(UpdateController.instance.start());
    // Face embeddings from an older model, replaced slowly while idle.
    if (!test_config.isTestMode) {
      unawaited(FaceEmbeddingRefresh.instance.start());
    }
  });
}

Future<void> _initializeApp() async {
  await DB.instance.createTablesIfNotExist();

  // Android 10+: projects may keep their photos in Pictures/AgeLapse. Must be
  // ready before anything looks up a photo path.
  await SharedPhotoStorage.instance.init();

  // Purge expired Recently Deleted photos in the background, never block UI.
  unawaited(ProjectUtils.purgeExpiredDeletedImages());

  // Initialize custom fonts after database is ready
  await CustomFontManager.instance.initialize();
}

Future<Widget> _getHomePage() async {
  final String defaultProject = await DB.instance.getSettingValueByTitle(
    'default_project',
  );

  if (defaultProject != "none") {
    final int projectId = int.parse(defaultProject);
    final String projectName =
        await DB.instance.getProjectNameById(projectId) ?? 'Project';
    SettingsCache settingsCache = await SettingsCache.initialize(projectId);
    return MainNavigation(
      projectId: projectId,
      showFlashingCircle: false,
      projectName: projectName,
      initialSettingsCache: settingsCache,
    );
  }

  // If default is not set or not found, show projects page so the user can
  // either select or create a new project.
  return const ProjectsPage();
}

/// Loads theme mode from database with safe fallback
Future<String> _loadThemeMode() async {
  try {
    final value = await DB.instance.getSettingValueByTitle('theme', 'global');
    // Guard against invalid values
    if (value == 'light' || value == 'dark' || value == 'system') {
      return value;
    }
    return 'system'; // Default for new installs
  } catch (e) {
    return 'system';
  }
}

/// Updates system UI overlay style based on current theme
void _updateSystemUiOverlay(bool isLight) {
  if (isMobile) {
    SystemChrome.setSystemUIOverlayStyle(
      SystemUiOverlayStyle(
        systemNavigationBarColor: isLight
            ? const Color(0xFFFFFFFF)
            : const Color(0xFF000000),
        systemNavigationBarIconBrightness: isLight
            ? Brightness.dark
            : Brightness.light,
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: isLight ? Brightness.dark : Brightness.light,
      ),
    );
  }
}

class AgeLapse extends StatelessWidget {
  final Widget homePage;

  const AgeLapse({super.key, required this.homePage});

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<String>(
      future: _loadThemeMode(),
      builder: (context, themeSnapshot) {
        if (themeSnapshot.connectionState == ConnectionState.done) {
          return _buildApp(context, homePage, themeSnapshot.data!);
        } else {
          return const MaterialApp(
            home: Scaffold(body: Center(child: CircularProgressIndicator())),
            debugShowCheckedModeBanner: false,
          );
        }
      },
    );
  }

  Widget _buildApp(BuildContext context, Widget homePage, String theme) {
    MaterialTheme materialTheme = const MaterialTheme(TextTheme());
    final materialApp = ChangeNotifierProvider(
      create: (_) => ThemeProvider(theme, materialTheme),
      child: Consumer<ThemeProvider>(
        builder: (context, themeProvider, _) => MaterialApp(
          navigatorKey: navigatorKey,
          title: 'AgeLapse',
          theme: themeProvider.lightTheme,
          darkTheme: themeProvider.darkTheme,
          themeMode: themeProvider.flutterThemeMode,
          builder: (context, child) {
            // Sync static AppColors shim with current theme
            AppColors.syncFromContext(context);

            // Update system UI overlay based on current theme
            _updateSystemUiOverlay(themeProvider.isLightMode);

            // Chewie, the assets picker, the window frame and others still
            // read the theme and localizations of package:flutter/material.dart.
            // ignore: deprecated_member_use
            final bridged = MaterialUiCompatibilityBridge(
              child: UpdateBannerLayout(
                enabled: isDesktop && !test_config.isTestMode,
                child: child!,
              ),
            );

            if ((Platform.isLinux || Platform.isWindows) &&
                !test_config.isTestMode) {
              return VirtualWindowFrameInit()(context, bridged);
            }
            return bridged;
          },
          home: homePage,
          debugShowCheckedModeBanner: false,
        ),
      ),
    );

    if (!isDesktop || test_config.isTestMode) return materialApp;

    const editMenuChannel = MethodChannel('agelapse.macos.edit_menu');

    final menuBarService = MenuBarService.instance;

    return ListenableBuilder(
      listenable: menuBarService,
      builder: (context, _) {
        return PlatformMenuBar(
          menus: [
            PlatformMenu(
              label: 'AgeLapse',
              menus: [
                PlatformMenuItemGroup(
                  members: [
                    PlatformMenuItem(label: 'About AgeLapse', onSelected: null),
                  ],
                ),
                PlatformMenuItemGroup(
                  members: [
                    PlatformMenuItem(
                      label: 'Hide AgeLapse',
                      shortcut: const SingleActivator(
                        LogicalKeyboardKey.keyH,
                        meta: true,
                      ),
                      onSelected: () => SystemNavigator.pop(),
                    ),
                    PlatformMenuItem(
                      label: 'Quit AgeLapse',
                      shortcut: const SingleActivator(
                        LogicalKeyboardKey.keyQ,
                        meta: true,
                      ),
                      onSelected: () => SystemNavigator.pop(),
                    ),
                  ],
                ),
              ],
            ),
            PlatformMenu(
              label: 'File',
              menus: [
                PlatformMenuItemGroup(
                  members: [
                    PlatformMenuItem(
                      label: 'Create New Project',
                      shortcut: const SingleActivator(
                        LogicalKeyboardKey.keyN,
                        meta: true,
                      ),
                      onSelected: () {
                        final context = navigatorKey.currentContext;
                        if (context == null) return;
                        CreateProjectPage.showAsDialog(context);
                      },
                    ),
                  ],
                ),
              ],
            ),
            PlatformMenu(
              label: 'Edit',
              menus: [
                PlatformMenuItemGroup(
                  members: [
                    PlatformMenuItem(
                      label: 'Cut',
                      shortcut: const SingleActivator(
                        LogicalKeyboardKey.keyX,
                        meta: true,
                      ),
                      onSelected: () => editMenuChannel.invokeMethod('cut'),
                    ),
                    PlatformMenuItem(
                      label: 'Copy',
                      shortcut: const SingleActivator(
                        LogicalKeyboardKey.keyC,
                        meta: true,
                      ),
                      onSelected: () => editMenuChannel.invokeMethod('copy'),
                    ),
                    PlatformMenuItem(
                      label: 'Paste',
                      shortcut: const SingleActivator(
                        LogicalKeyboardKey.keyV,
                        meta: true,
                      ),
                      onSelected: () => editMenuChannel.invokeMethod('paste'),
                    ),
                    PlatformMenuItem(
                      label: 'Select All',
                      shortcut: const SingleActivator(
                        LogicalKeyboardKey.keyA,
                        meta: true,
                      ),
                      onSelected: () =>
                          editMenuChannel.invokeMethod('selectAll'),
                    ),
                  ],
                ),
              ],
            ),
            if (menuBarService.hasToolsMenu)
              PlatformMenu(
                label: 'Tools',
                menus: [
                  PlatformMenuItemGroup(
                    members: [
                      if (menuBarService.onZoomIn != null)
                        PlatformMenuItem(
                          label: 'Zoom In',
                          shortcut: const SingleActivator(
                            LogicalKeyboardKey.equal,
                            meta: true,
                          ),
                          onSelected: menuBarService.onZoomIn,
                        ),
                      if (menuBarService.onZoomOut != null)
                        PlatformMenuItem(
                          label: 'Zoom Out',
                          shortcut: const SingleActivator(
                            LogicalKeyboardKey.minus,
                            meta: true,
                          ),
                          onSelected: menuBarService.onZoomOut,
                        ),
                      if (menuBarService.onResetZoom != null)
                        PlatformMenuItem(
                          label: 'Actual Size',
                          shortcut: const SingleActivator(
                            LogicalKeyboardKey.digit1,
                            meta: true,
                          ),
                          onSelected: menuBarService.onResetZoom,
                        ),
                    ],
                  ),
                ],
              ),
            PlatformMenu(
              label: 'Help',
              menus: [
                PlatformMenuItem(
                  label: 'Documentation',
                  onSelected: () async {
                    final uri = Uri.parse('https://agelapse.com/docs');
                    await launchUrl(uri, mode: LaunchMode.externalApplication);
                  },
                ),
              ],
            ),
          ],
          child: materialApp,
        );
      },
    );
  }
}
