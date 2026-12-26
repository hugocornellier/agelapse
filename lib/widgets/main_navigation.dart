import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:animated_bottom_navigation_bar/animated_bottom_navigation_bar.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../screens/create_page.dart';
import '../services/global_drop_service.dart';
import '../screens/gallery_page/gallery_page.dart';
import '../screens/project_page.dart';
import '../screens/info_page.dart';
import '../screens/camera_page/camera_page.dart';
import '../services/database_helper.dart';
import '../services/log_service.dart';
import '../services/model_loading/model_service.dart';
import '../services/project_folder_sync_service.dart';
import '../services/reminder_scheduler.dart';
import '../services/settings_cache.dart';
import '../services/shared_photo_flows.dart';
import '../services/shared_photo_storage.dart';
import '../services/stabilization_service.dart';
import '../services/stabilization_progress.dart';
import '../utils/project_utils.dart';
import '../services/stabilization_state.dart';
import '../services/stab_update_event.dart';
import '../services/user_data_jobs.dart';
import '../services/theme_provider.dart';
import '../services/video_compile_coordinator.dart';
import '../utils/gallery_utils.dart';
import 'package:path/path.dart' as path;
import '../styles/styles.dart';
import '../utils/platform_utils.dart';
import '../utils/stabilizer_utils/stabilizer_utils.dart';
import '../utils/utils.dart';
import '../widgets/custom_app_bar.dart';
import '../widgets/global_drop_overlay.dart';
import '../widgets/model_download_dialog.dart';
import '../widgets/desktop_page_scaffold.dart';

class MainNavigation extends StatefulWidget {
  final int projectId;
  final int? index;
  final bool showFlashingCircle;
  final String projectName;
  final bool? takingGuidePhoto;
  final SettingsCache? initialSettingsCache;
  final bool newProject;

  const MainNavigation({
    super.key,
    required this.projectId,
    this.index,
    required this.showFlashingCircle,
    required this.projectName,
    this.takingGuidePhoto,
    this.initialSettingsCache,
    this.newProject = false,
  });

  @override
  MainNavigationState createState() => MainNavigationState();
}

class MainNavigationState extends State<MainNavigation>
    with WidgetsBindingObserver {
  late int _selectedIndex;
  int _prevIndex = 0;
  bool _isImporting = false;

  // Key to access CreatePage state for fullscreen trigger
  final GlobalKey<CreatePageState> _createPageKey =
      GlobalKey<CreatePageState>();
  // Nested navigator for macOS; keeps CustomAppBar fixed during page transitions
  final GlobalKey<NavigatorState> _nestedNavKey = GlobalKey<NavigatorState>();
  final ValueNotifier<int> _selectedIndexNotifier = ValueNotifier<int>(0);
  int photoCount = 0;
  late bool _showFlashingCircle;
  late String projectIdStr;
  bool _hideNavBar = false;
  int _importMaxProgress = 0;
  bool userOnImportTutorial = false;
  List<String> _imageFiles = [];
  List<String> _stabilizedImageFiles = [];
  SettingsCache? _settingsCache;
  bool _photoTakenToday = false;
  bool _userRanOutOfSpace = false;
  bool _isSyncingProjectFolder = false;
  bool _compileStoppedForBackground = false;
  bool _wasInBackground = false;
  bool _hasUnseenVideo = false;

  /// The model download prompt is on screen.
  bool _modelPromptShowing = false;

  /// The user said no to the model download prompt. Automatic starts (tab
  /// switches, resume, folder sync) do not ask again until the user does
  /// something that needs the models (import, the stabilize button) or the
  /// project is opened again.
  bool _modelPromptDeclined = false;
  String? _lastCompileError;
  DateTime? _lastCompileErrorAt;

  // Global drag-and-drop state (UI only; GlobalDropService is source of truth)
  bool _globalDragActive = false;
  List<String>? _pendingDropFiles;

  /// Current stabilization progress from the service stream.
  StabilizationProgress _stabProgress = StabilizationProgress.idle();

  /// Subscription to the stabilization service progress stream.
  StreamSubscription<StabilizationProgress>? _stabSubscription;
  StreamSubscription<SyncState>? _syncSubscription;

  /// Stream controller to notify UI components of stabilization updates.
  /// Emits typed events for progress updates, completion, cancellation, etc.
  final StreamController<StabUpdateEvent> _stabUpdateController =
      StreamController<StabUpdateEvent>.broadcast();

  /// Monotonic de-dupe key for photo-reveal events forwarded to the gallery.
  /// The service releases reveals in timestamp order, which differs from
  /// completion order, so [StabilizationProgress.currentPhoto] could repeat or
  /// move backward and must not be used as the key.
  int _stabRevealSequence = 0;

  /// Separate progress tracking for imports (not part of stabilization).
  int _importProgressPercent = 0;

  // Derived getters for compatibility with child widgets
  bool get _stabilizingActive =>
      _stabProgress.state == StabilizationState.stabilizing ||
      _stabProgress.state == StabilizationState.preparing ||
      _stabProgress.state == StabilizationState.cancelling;
  bool get _videoCreationActive =>
      _stabProgress.state == StabilizationState.compilingVideo ||
      _stabProgress.state == StabilizationState.cancellingVideo;
  double get progressPercent => _isImporting
      ? _importProgressPercent.toDouble()
      : _stabProgress.progressPercent;
  String get minutesRemaining => _stabProgress.eta ?? "";
  int get _photoIndex => _stabProgress.currentPhoto;
  int get _unstabilizedPhotoCount => _stabProgress.totalPhotos;
  int get _currentFrame => _stabProgress.currentFrame ?? 0;

  /// An import or a linked-folder scan is writing this project's data.
  bool _isWritingUserData() => _isImporting || _isSyncingProjectFolder;

  @override
  void initState() {
    super.initState();
    ModelService.instance.modelsNeeded.addListener(_onModelsNeeded);
    WidgetsBinding.instance.addObserver(this);
    UserDataJobs.instance.addCheck(_isWritingUserData);
    SharedPhotoFlows.pathsChanged.addListener(_onSharedPathsChanged);
    projectIdStr = widget.projectId.toString();
    _selectedIndex = widget.index ?? 0;
    _selectedIndexNotifier.value = _selectedIndex;
    _showFlashingCircle = widget.showFlashingCircle;

    // Subscribe to stabilization progress stream for reactive UI updates
    _stabSubscription = StabilizationService.instance.progressStream.listen((
      progress,
    ) {
      if (!mounted) return;

      // Ignore progress events from other projects to prevent stale UI
      // (e.g. blue bar flashing when switching projects).
      // null projectId means idle/global; always accept those.
      if (progress.projectId != null &&
          progress.projectId != widget.projectId) {
        return;
      }

      final prevState = _stabProgress.state;
      setState(() => _stabProgress = progress);

      // Emit typed events for UI components (gallery, app bar, project page)
      switch (progress.state) {
        case StabilizationState.stabilizing:
          // Only forward genuine reveal events (those carrying a timestamp).
          // Work-progress ticks update the bar/ETA via the setState above but
          // carry no timestamp; forwarding them would hit the gallery's
          // null-timestamp branch and trigger an out-of-order full reload.
          // Reveals arrive from the service already in timestamp order; use a
          // monotonic sequence as the de-dupe key since completion order is not
          // the same as reveal order.
          if (progress.lastStabilizedTimestamp != null) {
            _stabUpdateController.add(
              StabUpdateEvent.photoStabilized(
                ++_stabRevealSequence,
                timestamp: progress.lastStabilizedTimestamp,
              ),
            );
          }
          break;
        case StabilizationState.completed:
          _stabUpdateController.add(StabUpdateEvent.stabilizationComplete());
          // Show badge on video button if a video was just compiled
          // and user is not already on CreatePage
          if (prevState == StabilizationState.compilingVideo &&
              _selectedIndex != 3) {
            _hasUnseenVideo = true; // already inside setState
          }
          // Refresh master photo lists so data is fresh when gallery mounts
          loadPhotos();
          break;
        case StabilizationState.compilingVideo:
          // Emit completion when video starts (stabilization done)
          // Only emit once when transitioning to video phase
          if (prevState != StabilizationState.compilingVideo) {
            _stabUpdateController.add(StabUpdateEvent.stabilizationComplete());
            // Refresh master photo lists so data is fresh when gallery mounts
            loadPhotos();
          }
          break;
        case StabilizationState.cancelled:
          _stabUpdateController.add(StabUpdateEvent.cancelled());
          break;
        case StabilizationState.error:
          _stabUpdateController.add(StabUpdateEvent.error());
          _showVideoCompileError(progress.errorMessage);
          break;
        default:
          break;
      }
    });

    _syncSubscription = ProjectFolderSyncService.instance.stateStream.listen((
      state,
    ) {
      if (!mounted) return;

      final bool syncing =
          state == SyncState.scanning || state == SyncState.importing;
      if (_isSyncingProjectFolder != syncing) {
        setState(() => _isSyncingProjectFolder = syncing);
      }

      if (state == SyncState.complete) {
        unawaited(_handleLinkedSyncCompletion());
      }

      if (state == SyncState.error) {
        if (_isSyncingProjectFolder) {
          setState(() => _isSyncingProjectFolder = false);
        }
      }
    });

    // When an initial settings cache was provided (the default project loaded
    // at startup), reuse it instead of loading project data again.
    if (widget.initialSettingsCache != null) {
      _settingsCache = widget.initialSettingsCache;
      _initPhotosThenStabilize();
    } else {
      _refreshSettingsCache().then((_) {
        _initPhotosThenStabilize();
      });
    }

    initPhotoCount();
  }

  @override
  void dispose() {
    ModelService.instance.modelsNeeded.removeListener(_onModelsNeeded);
    UserDataJobs.instance.removeCheck(_isWritingUserData);
    SharedPhotoFlows.pathsChanged.removeListener(_onSharedPathsChanged);
    WidgetsBinding.instance.removeObserver(this);
    _stabSubscription?.cancel();
    _syncSubscription?.cancel();
    _stabUpdateController.close();
    ProjectFolderSyncService.instance.stopWatching();
    _selectedIndexNotifier.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Clear overlay if app loses focus
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      _clearDragState();
    }
    if (state == AppLifecycleState.paused) {
      _wasInBackground = true;
      _stopCompileForBackground();
    } else if (state == AppLifecycleState.resumed) {
      // A suspended app can come back on a new day: decide again whether
      // today's reminder is skipped, and top up the days ahead. Not after a
      // dialog or a permission prompt, which only make the app inactive.
      if (_wasInBackground) {
        _wasInBackground = false;
        unawaited(ReminderScheduler.instance.reconcile());
        // A trash consent dialog that could not come up in the background.
        unawaited(SharedPhotoStorage.instance.retryTrashMoves());
        // Photos in Pictures/AgeLapse may have changed meanwhile.
        unawaited(
          SharedPhotoFlows.checkOutsideChanges(
            context,
            widget.projectId,
            throttle: true,
          ),
        );
      }
      if (_settingsCache?.linkedSourceEnabled == true) {
        ProjectFolderSyncService.instance.scheduleDebouncedRescan();
      }
      if (_compileStoppedForBackground) {
        _compileStoppedForBackground = false;
        _startStabilization();
      }
    }
  }

  /// iOS invalidates VideoToolbox encoder sessions when the app goes to the
  /// background, and an encode that carries on across that can come out
  /// broken. Stop it (the current video is untouched) and rebuild on return.
  /// Only on real backgrounding: photo pickers and dialogs make the app
  /// inactive, not paused.
  void _stopCompileForBackground() {
    if (!Platform.isIOS) return;
    if (!VideoCompileCoordinator.instance.isBusy) {
      // At most the check of a video already in place: nothing to rebuild.
      VideoCompileCoordinator.instance.stopCheck('app backgrounded');
      return;
    }
    LogService.instance.log(
      'MainNavigation: App backgrounded during a video compile; stopping it',
    );
    _compileStoppedForBackground = true;
    unawaited(StabilizationService.instance.cancel());
    // Also covers a manual compile, which runs outside the service.
    unawaited(VideoCompileCoordinator.instance.cancelAll('app backgrounded'));
  }

  void _clearDragState() {
    GlobalDropService.instance.onDragExit();
    if (mounted) setState(() => _globalDragActive = false);
  }

  Future<void> _initPhotosThenStabilize() async {
    await loadPhotos();
    if (!mounted) return;

    await _runStartupSyncIfNeeded();
    if (!mounted) return;

    await _checkPhotoTakenToday();
    if (!mounted) return;

    // Android shared photo storage: finish an interrupted move, ask about
    // moving to Pictures, and check the folder for outside changes.
    if (await SharedPhotoFlows.onProjectOpened(context, widget.projectId)) {
      if (!mounted) return;
      await loadPhotos();
      await _refreshSettingsCache();
    }
    if (!mounted) return;
    _startStabilization();
    unawaited(_offerGalleryCleanupLater());
  }

  void _onSharedPathsChanged() {
    if (!mounted) return;
    loadPhotos();
    // Photos added or removed by a shared folder flow change the dashboard
    // counts (Photos, Timespan, Streak), which come from the settings cache.
    _refreshSettingsCache();
  }

  /// Offers to free the space used by gallery duplicates (C2), a little
  /// after the project opened so it does not stack on other prompts.
  Future<void> _offerGalleryCleanupLater() async {
    await Future.delayed(const Duration(seconds: 5));
    if (!mounted || UserDataJobs.instance.isBusy) return;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    await SharedPhotoFlows.offerCleanup(
      context,
      widget.projectId,
      automatic: true,
    );
  }

  Future<void> loadPhotos() async {
    final List<Object> results = await Future.wait([
      GalleryUtils.getAllRawImagePaths(widget.projectId),
      GalleryUtils.getAllStabAndFailedImagePaths(widget.projectId),
    ]);

    if (!mounted) return;
    setRawAndStabPhotoStates(
      results[0] as List<String>,
      results[1] as List<String>,
    );
  }

  Future<void> _checkPhotoTakenToday() async {
    final result = await ProjectUtils.photoWasTakenToday(widget.projectId);
    setStateIfMounted(() {
      _photoTakenToday = result;
    });
  }

  void setRawAndStabPhotoStates(
    List<String> imageFiles,
    List<String> stabilizedImageFiles,
  ) {
    setStateIfMounted(() {
      _imageFiles = imageFiles;
      _stabilizedImageFiles = stabilizedImageFiles;
    });
  }

  void addStabilizedImagePath(String stabilizedImagePath) {
    if (!mounted) return;
    final newTimestamp = path.basenameWithoutExtension(stabilizedImagePath);
    final alreadyInList = _stabilizedImageFiles.any(
      (p) => path.basenameWithoutExtension(p) == newTimestamp,
    );
    if (alreadyInList) return;

    setState(() {
      final newList = List<String>.from(_stabilizedImageFiles);
      final timestampInt = int.tryParse(newTimestamp) ?? 0;
      int low = 0;
      int high = newList.length;
      while (low < high) {
        final mid = (low + high) ~/ 2;
        final midTimestamp = path.basenameWithoutExtension(newList[mid]);
        final midInt = int.tryParse(midTimestamp) ?? 0;
        // List is sorted ascending (oldest first), so insert after items with smaller timestamps
        if (midInt < timestampInt) {
          low = mid + 1;
        } else {
          high = mid;
        }
      }
      newList.insert(low, stabilizedImagePath);
      _stabilizedImageFiles = newList;
    });
  }

  void clearRawAndStabPhotos() {
    setStateIfMounted(() {
      // Use list replacement instead of in-place mutation to avoid
      // race conditions if GalleryPage holds a reference during build
      _imageFiles = [];
      _stabilizedImageFiles = [];
    });
  }

  void userRanOutOfSpaceCallback() {
    if (mounted) {
      setState(() {
        _userRanOutOfSpace = true;
      });
    }
  }

  Future<void> _refreshSettingsCache() async {
    SettingsCache settingsCache = await SettingsCache.initialize(
      widget.projectId,
    );
    if (!mounted) return;
    setState(() => _settingsCache = settingsCache);
  }

  Future<void> refreshSettings() async {
    await _refreshSettingsCache();
    await _runStartupSyncIfNeeded();
  }

  Future<void> initPhotoCount() async {
    final List<Map<String, dynamic>> rawPhotos = await DB.instance
        .getPhotosByProjectID(widget.projectId);
    photoCount = rawPhotos.length;
  }

  Future<void> setUserOnImportTutorialTrue() async {
    setStateIfMounted(() {
      userOnImportTutorial = true;
    });
  }

  void setUserOnImportTutorialFalse() {
    setStateIfMounted(() {
      userOnImportTutorial = false;
    });
  }

  Future<void> hideNavBar() async {
    await initPhotoCount();
    setStateIfMounted(() {
      _hideNavBar = true;
    });
  }

  Future<void> processPickedFiles(
    List<PlatformFile>? pickedFiles,
    Future<void> Function(dynamic file) processFileCallback,
  ) async {
    if (pickedFiles == null || pickedFiles.isEmpty) return;
    // Ask about missing models before the import, not after it: the photos
    // are imported either way, and stabilize once the models are there.
    await _ensureProjectModels(userAction: true);
    setStateIfMounted(() {
      _isImporting = true;
    });

    _importMaxProgress = 0;

    final List<String> allPhotosBefore = await DB.instance
        .getAllPhotoPathsByProjectID(widget.projectId);
    final int photoCountBeforeImport = allPhotosBefore.length;

    final List<File> files = pickedFiles
        .where((f) => f.path != null)
        .map((f) => File(f.path!))
        .toList();
    for (File file in files) {
      await processFileCallback(file);
    }

    if (photoCountBeforeImport == 0) {
      String? importedPhotosOrientation = await DB.instance
          .checkPhotoOrientationThreshold(widget.projectId);
      if (importedPhotosOrientation == 'landscape') {
        DB.instance.setSettingByTitle(
          "project_orientation",
          'landscape',
          projectIdStr,
        );
      }
    }

    setStateIfMounted(() {
      _isImporting = false;
      _importProgressPercent = 0;
    });

    _importMaxProgress = 0;
  }

  void setProgressInMain(int progressIn) {
    if (!mounted) return;
    int next = progressIn;
    if (_isImporting && progressIn < _importMaxProgress && progressIn != 100) {
      next = _importMaxProgress;
    } else {
      if (progressIn > _importMaxProgress) {
        _importMaxProgress = progressIn;
      }
      if (progressIn == 100) {
        _importMaxProgress = 100;
      }
    }
    setState(() {
      _importProgressPercent = next;
    });
  }

  /// Sets the importing state from child widgets (e.g., drag-drop imports).
  /// This ensures the progress bar displays correctly for all import paths.
  void setImportingInMain(bool value) {
    setStateIfMounted(() {
      _isImporting = value;
      if (!value) {
        _importProgressPercent = 0;
        _importMaxProgress = 0;
      }
    });
  }

  /// Start stabilization using the centralized service.
  ///
  /// This method delegates to [StabilizationService] which handles:
  /// - Isolate management and instant cancellation
  /// - Progress streaming via reactive updates
  /// - Video compilation with FFmpeg process tracking
  Future<void> _startStabilization({bool userAction = false}) async {
    // Wait for import to finish before starting stabilization
    while (_isImporting || _isSyncingProjectFolder) {
      await Future.delayed(const Duration(milliseconds: 100));
    }
    if (!mounted) return;

    // Pose, cat and dog models are downloaded on demand: ask first. Without
    // them nothing is stabilized and no photo is marked failed; the service
    // checks again itself, for the callers that do not come through here.
    // With no photo waiting, the run only compiles the video: no models.
    final waiting = await StabUtils.getUnstabilizedPhotos(widget.projectId);
    if (!mounted) return;
    if (waiting.isNotEmpty &&
        !await _ensureProjectModels(userAction: userAction)) {
      return;
    }
    if (!mounted) return;

    // There may be room again.
    if (_userRanOutOfSpace) setState(() => _userRanOutOfSpace = false);

    // Delegate to service; progress comes via stream subscription
    await StabilizationService.instance.startStabilization(
      widget.projectId,
      onUserRanOutOfSpace: userRanOutOfSpaceCallback,
    );
  }

  /// Shows the model download prompt when this project's models are
  /// missing. True when the project can stabilize now.
  Future<bool> _ensureProjectModels({bool userAction = false}) async {
    final projectType = await DB.instance.getProjectTypeByProjectId(
      widget.projectId,
    );
    final pack = ModelService.packForProjectType(projectType);
    if (pack == null) return true;
    if (await ModelService.instance.isReady(pack)) return true;
    if (!mounted || _modelPromptShowing) return false;
    if (_modelPromptDeclined && !userAction) return false;
    _modelPromptShowing = true;
    try {
      final ok = await ensureModels(context, pack);
      _modelPromptDeclined = !ok;
      return ok;
    } finally {
      _modelPromptShowing = false;
    }
  }

  /// A stabilization run (from any caller) stopped because this project's
  /// models are missing: ask, and start again once they are there.
  void _onModelsNeeded() {
    final request = ModelService.instance.modelsNeeded.value;
    if (request == null || request.projectId != widget.projectId) return;
    if (!mounted || _modelPromptShowing || _modelPromptDeclined) return;
    unawaited(_startStabilization());
  }

  Future<void> _runStartupSyncIfNeeded() async {
    final cache = _settingsCache;
    if (cache == null) return;

    if (!cache.linkedSourceEnabled) {
      await ProjectFolderSyncService.instance.stopWatching();
      return;
    }

    final result = await ProjectFolderSyncService.instance.runStartupSync(
      widget.projectId,
      cache,
    );
    if (!mounted) return;

    if (result.filesImported > 0) {
      await loadPhotos();
      if (!mounted) return;
      await _checkPhotoTakenToday();
    }
  }

  Future<void> _handleLinkedSyncCompletion() async {
    await loadPhotos();
    if (!mounted) return;
    await _checkPhotoTakenToday();
    await _refreshSettingsCache();
    if (!mounted) return;
    await _startStabilization();
  }

  void _hideFlashingCircle() {
    if (!mounted) return;
    setState(() => _showFlashingCircle = false);
  }

  /// Cancel stabilization and wait for the run to fully stop.
  ///
  /// Uses [StabilizationService.cancelAndWait] so the returned Future only
  /// resolves once state has reached a terminal value (or the 2s safety
  /// timeout elapses). Settings flows rely on this being a real barrier
  /// before they reset DB/files and start a new run.
  Future<void> _cancelStabilizationProcess() async {
    await StabilizationService.instance.cancelAndWait();
  }

  /// Trigger video recompilation immediately.
  ///
  /// Called when date stamp settings change. Sets the newVideoNeeded flag
  /// and immediately triggers the stabilization service which will compile
  /// the video (skipping stabilization if no photos need it).
  Future<void> _recompileVideo() async {
    await DB.instance.setNewVideoNeeded(widget.projectId);
    // Trigger the stabilization service to immediately start video compilation
    // (it will skip stabilization if no photos need it)
    await _startStabilization(userAction: true);
  }

  List<Widget> get _widgetOptions => [
    ProjectPage(
      projectId: widget.projectId,
      projectName: widget.projectName,
      stabilizingRunningInMain: _stabilizingActive,
      stabCallback: () => _startStabilization(userAction: true),
      cancelStabCallback: _cancelStabilizationProcess,
      goToPage: _onItemTapped,
      setUserOnImportTutorialTrue: setUserOnImportTutorialTrue,
      settingsCache: _settingsCache,
      refreshSettings: refreshSettings,
      clearRawAndStabPhotos: clearRawAndStabPhotos,
      recompileVideoCallback: _recompileVideo,
      photoTakenToday: _photoTakenToday,
      stabUpdateStream: _stabUpdateController.stream,
    ),
    GalleryPage(
      projectId: widget.projectId,
      projectName: widget.projectName,
      stabCallback: () => _startStabilization(userAction: true),
      userRanOutOfSpaceCallback: userRanOutOfSpaceCallback,
      cancelStabCallback: _cancelStabilizationProcess,
      processPickedFiles: processPickedFiles,
      stabilizingRunningInMain: _stabilizingActive,
      videoCreationActiveInMain: _videoCreationActive,
      showFlashingCircle: _showFlashingCircle,
      hideFlashingCircle: _hideFlashingCircle,
      goToPage: _onItemTapped,
      progressPercent: progressPercent,
      minutesRemaining: minutesRemaining,
      userOnImportTutorial: userOnImportTutorial,
      setUserOnImportTutorialFalse: setUserOnImportTutorialFalse,
      importRunningInMain: _isImporting,
      setProgressInMain: setProgressInMain,
      setImportingInMain: setImportingInMain,
      imageFilesStr: _imageFiles,
      stabilizedImageFilesStr: _stabilizedImageFiles,
      setRawAndStabPhotoStates: setRawAndStabPhotoStates,
      addStabilizedImagePath: addStabilizedImagePath,
      settingsCache: _settingsCache,
      refreshSettings: refreshSettings,
      recompileVideoCallback: _recompileVideo,
      userRanOutOfSpace: _userRanOutOfSpace,
      stabUpdateStream: _stabUpdateController.stream,
      // Global drop support
      setImportSheetOpen: (isOpen) =>
          GlobalDropService.instance.setImportSheetOpen(isOpen),
      pendingDropFiles: _pendingDropFiles,
      clearPendingDropFiles: () => setState(() => _pendingDropFiles = null),
    ),
    CameraPage(
      projectId: widget.projectId,
      projectName: widget.projectName,
      takingGuidePhoto: widget.takingGuidePhoto,
      openGallery: openGallery,
      refreshSettings: refreshSettings,
      goToPage: _onItemTapped,
    ),
    CreatePage(
      key: _createPageKey,
      projectId: widget.projectId,
      projectName: widget.projectName,
      stabilizingRunningInMain: _stabilizingActive,
      videoCreationActiveInMain: _videoCreationActive,
      currentFrame: _currentFrame,
      unstabilizedPhotoCount: _unstabilizedPhotoCount,
      photoIndex: _photoIndex,
      colourProgress: _stabProgress.colourProgress,
      stabCallback: () => _startStabilization(userAction: true),
      cancelStabCallback: _cancelStabilizationProcess,
      goToPage: _onItemTapped,
      hideNavBar: hideNavBar,
      prevIndex: _prevIndex,
      progressPercent: progressPercent,
      refreshSettings: refreshSettings,
      clearRawAndStabPhotos: clearRawAndStabPhotos,
      recompileVideoCallback: _recompileVideo,
      minutesRemaining: minutesRemaining,
    ),
    InfoPage(
      projectId: widget.projectId,
      projectName: widget.projectName,
      cancelStabCallback: _cancelStabilizationProcess,
      goToPage: _onItemTapped,
      stabilizingRunningInMain: _stabilizingActive,
    ),
  ];

  void _onItemTapped(int index) {
    int selectedIndex = _selectedIndex;

    // If already on CreatePage and tapping play icon again, trigger fullscreen
    if (selectedIndex == 3 &&
        index == 3 &&
        _createPageKey.currentState != null) {
      _createPageKey.currentState!.enterFullscreenFromNavBar();
      return;
    }

    // Pop any pushed pages in the nested navigator before switching tabs
    if (hasCustomTitleBar) {
      _nestedNavKey.currentState?.popUntil((route) => route.isFirst);
    }

    setState(() {
      _prevIndex = selectedIndex;
      _selectedIndex = index;
      _selectedIndexNotifier.value = index;
      if (index == 3) _hasUnseenVideo = false;
    });

    if (index == 3) {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.landscapeRight,
        DeviceOrientation.landscapeLeft,
      ]);
    } else {
      SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    }
    if (!_stabilizingActive && !_videoCreationActive && !_isImporting) {
      _startStabilization();
    }
  }

  void openGallery() => _onItemTapped(3);

  // ─────────────────────────────────────────────────────────────────────────────
  // Global Drag-and-Drop Handling
  // ─────────────────────────────────────────────────────────────────────────────

  Future<void> _handleGlobalDrop(DropDoneDetails details) async {
    _clearDragState();

    final paths = details.files.map((f) => f.path).toList();

    if (!_isImporting && GlobalDropService.instance.importSheetOpen) {
      final handled = await GlobalDropService.instance.handleImportSheetDrop(
        paths,
      );
      if (!handled) {
        _showErrorSnackbar('Import dialog is not ready for dropped files');
      }
      return;
    }

    // EARLY VALIDATION: Check for empty drops
    if (paths.isEmpty) {
      _showErrorSnackbar('No files to import');
      return;
    }

    // Filter to images, zip archives of images, or directories to scan
    final validPaths = paths.where((p) {
      // Directories are OK (will be scanned)
      if (Directory(p).existsSync()) return true;
      return Utils.isImportableFile(p);
    }).toList();

    if (validPaths.isEmpty) {
      _showErrorSnackbar('No supported image files found');
      return;
    }

    if (_isImporting) {
      final queued = GlobalDropService.instance.queueFiles(
        validPaths,
        widget.projectId,
      );
      if (queued) {
        _showQueuedFilesSnackbar(validPaths.length);
      } else {
        _showErrorSnackbar('Import queue is full');
      }
      return;
    }

    // Store files and navigate to gallery (only if not already there)
    _pendingDropFiles = validPaths;
    if (_selectedIndex != 1) {
      _onItemTapped(1);
    } else {
      // Already on gallery; trigger rebuild so GalleryPage detects pending files
      setState(() {});
    }
    // GalleryPage will detect pendingDropFiles via didUpdateWidget
  }

  void _showQueuedFilesSnackbar(int count) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('$count files queued, will import after current batch'),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  void _showErrorSnackbar(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: AppColors.danger),
    );
  }

  /// Shows a failed video compile, which otherwise only looks like the
  /// progress going back to 0%. A failing compile can be retried right away,
  /// so the same message is shown at most once every 30 seconds.
  void _showVideoCompileError(String? message) {
    if (message == null ||
        !message.startsWith(StabilizationService.videoCompileFailedMessage)) {
      return;
    }
    final now = DateTime.now();
    final lastAt = _lastCompileErrorAt;
    if (message == _lastCompileError &&
        lastAt != null &&
        now.difference(lastAt) < const Duration(seconds: 30)) {
      return;
    }
    _lastCompileError = message;
    _lastCompileErrorAt = now;
    // An exception's text can be very long (a ProcessException repeats the
    // whole command). The full text is in the logs.
    final shown = message.length > 200
        ? '${message.substring(0, 200)}...'
        : message;
    // With an ffmpeg that is missing or limited, the message says what to do.
    final ffmpegProblem = VideoCompileCoordinator.instance.failureMessage(
      widget.projectId,
    );
    final needsLogs = ffmpegProblem == null || !message.endsWith(ffmpegProblem);
    _showErrorSnackbar(
      '$shown.'
      '${needsLogs ? ' Please send us your logs (Info > Export Logs).' : ''}',
    );
  }

  // ─────────────────────────────────────────────────────────────────────────────

  // Show header on CreatePage when: navbar not hidden OR actively stabilizing/compiling
  // This ensures header shows during loading even after a settings-triggered reset
  bool onCreatePageDuringLoading() =>
      _selectedIndex == 3 &&
      (!_hideNavBar || _stabilizingActive || _videoCreationActive);

  static const double _sidebarWidth = 52;

  Widget _buildDesktopSidebar(List<IconData> iconList) {
    return Container(
      width: _sidebarWidth,
      color: AppColors.surface,
      child: Column(
        children: [
          const SizedBox(height: 42),
          const SizedBox(height: 12),
          ...List.generate(iconList.length, (index) {
            final isActive = _selectedIndex == index;
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 6),
              child: _DesktopNavButton(
                icon: iconList[index],
                isActive: isActive,
                onTap: () => _onItemTapped(index),
                showBadge: index == 3 && _hasUnseenVideo,
              ),
            );
          }),
          const Spacer(),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Watch ThemeProvider to rebuild when theme changes.
    // This ensures all child widgets using static AppColors get updated.
    context.watch<ThemeProvider>();
    AppColors.syncFromContext(context);

    final List<IconData> iconList = [
      Icons.home,
      Icons.collections,
      Icons.camera_alt,
      Icons.play_circle,
      Icons.info,
    ];

    Widget? appBar;
    if (_selectedIndex == 0 ||
        _selectedIndex == 1 ||
        (_selectedIndex == 2 && hasCustomTitleBar) ||
        _selectedIndex == 4 ||
        onCreatePageDuringLoading()) {
      appBar = CustomAppBar(
        projectId: widget.projectId,
        projectName: widget.projectName,
        goToPage: _onItemTapped,
        progressPercent: progressPercent,
        stabilizingRunningInMain: _stabilizingActive,
        videoCreationActiveInMain: _videoCreationActive,
        isSyncingProjectFolder: _isSyncingProjectFolder,
        selectedIndex: _selectedIndex,
        stabCallback: () => _startStabilization(userAction: true),
        cancelStabCallback: _cancelStabilizationProcess,
        importRunningInMain: _isImporting,
        settingsCache: _settingsCache,
        refreshSettings: refreshSettings,
        clearRawAndStabPhotos: clearRawAndStabPhotos,
        recompileVideoCallback: _recompileVideo,
        minutesRemaining: minutesRemaining,
        stabilizingBatchSize: _unstabilizedPhotoCount,
        colourProgress: _stabProgress.colourProgress,
        userRanOutOfSpace: _userRanOutOfSpace,
        stabUpdateStream: _stabUpdateController.stream,
      );
    }

    bool navbarShouldBeHidden() {
      return _selectedIndex == 3 &&
          _hideNavBar &&
          !_stabilizingActive &&
          !_videoCreationActive &&
          photoCount > 1;
    }

    // On macOS/Linux, use a nested Navigator so CustomAppBar stays fixed
    // during page transitions. The ValueNotifier drives tab rebuilds.
    Widget contentArea;
    if (hasCustomTitleBar) {
      contentArea = DesktopTitleBarScope(
        child: Navigator(
          key: _nestedNavKey,
          onGenerateRoute: (_) => PageRouteBuilder(
            pageBuilder: (_, _, _) => ValueListenableBuilder<int>(
              valueListenable: _selectedIndexNotifier,
              builder: (_, index, _) => _widgetOptions.elementAt(index),
            ),
            transitionDuration: Duration.zero,
          ),
        ),
      );
    } else {
      contentArea = _widgetOptions.elementAt(_selectedIndex);
    }

    final scaffold = hasCustomTitleBar
        ? Scaffold(
            backgroundColor: AppColors.surface,
            body: Row(
              children: [
                _buildDesktopSidebar(iconList),
                Expanded(
                  child: Column(
                    children: [
                      ?appBar,
                      Expanded(
                        child: ClipRRect(
                          borderRadius: const BorderRadius.only(
                            topLeft: Radius.circular(12),
                          ),
                          child: Container(
                            color: AppColors.backgroundDark,
                            child: contentArea,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          )
        : Scaffold(
            backgroundColor: AppColors.backgroundDark,
            body: Column(
              children: [
                ?appBar,
                Expanded(child: contentArea),
              ],
            ),
            bottomNavigationBar: navbarShouldBeHidden()
                ? null
                : Container(
                    decoration: BoxDecoration(
                      color: AppColors.backgroundDark,
                      border: Border(
                        top: BorderSide(
                          color: AppColors.surfaceElevated,
                          width: 0.7,
                        ),
                      ),
                    ),
                    child: AnimatedBottomNavigationBar.builder(
                      itemCount: iconList.length,
                      tabBuilder: (int index, bool isActive) {
                        final color = isActive
                            ? AppColors.accentLight
                            : AppColors.textSecondary;
                        return Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(iconList[index], size: 24, color: color),
                          ],
                        );
                      },
                      height: 60,
                      gapLocation: GapLocation.none,
                      notchSmoothness: NotchSmoothness.defaultEdge,
                      splashColor: Colors.transparent,
                      activeIndex: _selectedIndex,
                      onTap: _onItemTapped,
                      backgroundColor: AppColors.backgroundDark,
                    ),
                  ),
          );

    // Only wrap with DropTarget on desktop platforms
    if (!isDesktop) return scaffold;

    // Desktop: wrap with global drop target and overlay
    return Stack(
      children: [
        DropTarget(
          onDragEntered: (_) {
            GlobalDropService.instance.onDragEnter();
            setState(() => _globalDragActive = true);
          },
          onDragExited: (_) {
            _clearDragState();
          },
          onDragDone: (details) => _handleGlobalDrop(details),
          child: scaffold,
        ),
        // Overlay: only show if dragging AND import sheet is not open
        if (_globalDragActive && !GlobalDropService.instance.importSheetOpen)
          GlobalDropOverlay(isDragging: _globalDragActive),
      ],
    );
  }
}

class _DesktopNavButton extends StatefulWidget {
  final IconData icon;
  final bool isActive;
  final VoidCallback onTap;
  final bool showBadge;

  const _DesktopNavButton({
    required this.icon,
    required this.isActive,
    required this.onTap,
    this.showBadge = false,
  });

  @override
  State<_DesktopNavButton> createState() => _DesktopNavButtonState();
}

class _DesktopNavButtonState extends State<_DesktopNavButton> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final Color iconColor = widget.isActive
        ? AppColors.accentLight
        : _hovering
        ? AppColors.textPrimary
        : AppColors.textSecondary;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: widget.onTap,
        child: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: widget.isActive
                ? AppColors.textPrimary.withValues(alpha: 0.1)
                : _hovering
                ? AppColors.textPrimary.withValues(alpha: 0.05)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.center,
            children: [
              Icon(widget.icon, size: 22, color: iconColor),
              if (widget.showBadge)
                const Positioned(
                  top: -2,
                  right: -4,
                  child: _NotificationBadge(),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NotificationBadge extends StatelessWidget {
  const _NotificationBadge();

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0.0, end: 1.0),
      duration: const Duration(milliseconds: 500),
      curve: Curves.elasticOut,
      builder: (context, value, child) {
        return Transform.scale(scale: value, child: child);
      },
      child: Container(
        width: 16,
        height: 16,
        decoration: BoxDecoration(
          color: Colors.red,
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
              color: Colors.red.withValues(alpha: 0.4),
              blurRadius: 4,
              spreadRadius: 0.5,
            ),
          ],
        ),
        child: const Center(
          child: Text(
            '1',
            style: TextStyle(
              color: Colors.white,
              fontSize: 10,
              fontWeight: FontWeight.w700,
              height: 1,
            ),
          ),
        ),
      ),
    );
  }
}
