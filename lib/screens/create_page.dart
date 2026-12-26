import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:chewie/chewie.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';
import 'package:file_selector/file_selector.dart';
import 'package:path/path.dart' as path;

import '../models/video_codec.dart';
import '../services/crash_loop_guard.dart';
import '../services/database_helper.dart';
import '../services/stabilization_service.dart';
import '../services/video_compile_coordinator.dart';
import '../services/video_diagnostics.dart';
import '../styles/styles.dart';
import '../utils/dir_utils.dart';
import '../utils/export_naming_utils.dart';
import '../utils/settings_utils.dart';
import '../utils/platform_utils.dart';
import '../utils/stabilizer_utils/stabilizer_utils.dart';
import '../utils/utils.dart';
import '../utils/video_utils.dart';

class CreatePage extends StatefulWidget {
  final int projectId;
  final String projectName;
  final bool stabilizingRunningInMain;
  final bool videoCreationActiveInMain;
  final int unstabilizedPhotoCount;
  final int photoIndex;

  /// "12 of 340" while the colours of an older project are corrected.
  final String? colourProgress;
  final int currentFrame;
  final Future<void> Function() cancelStabCallback;
  final void Function(int index) goToPage;
  final int prevIndex;
  final Future<void> Function() hideNavBar;
  final double progressPercent;
  final Future<void> Function() stabCallback;
  final Future<void> Function() refreshSettings;
  final void Function() clearRawAndStabPhotos;
  final Future<void> Function() recompileVideoCallback;
  final String minutesRemaining;

  const CreatePage({
    super.key,
    required this.projectId,
    required this.projectName,
    required this.stabilizingRunningInMain,
    required this.unstabilizedPhotoCount,
    required this.photoIndex,
    this.colourProgress,
    required this.videoCreationActiveInMain,
    required this.currentFrame,
    required this.cancelStabCallback,
    required this.goToPage,
    required this.prevIndex,
    required this.hideNavBar,
    required this.progressPercent,
    required this.stabCallback,
    required this.refreshSettings,
    required this.clearRawAndStabPhotos,
    required this.recompileVideoCallback,
    required this.minutesRemaining,
  });

  @override
  CreatePageState createState() => CreatePageState();
}

class CreatePageState extends State<CreatePage>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static const Duration _videoControlsHideDelay = Duration(milliseconds: 700);
  VideoPlayerController? _videoPlayerController;
  ChewieController? _chewieController;
  // media_kit player for Linux (handles 8K better with texture scaling)
  Player? _mediaKitPlayer;
  VideoController? _mediaKitController;
  bool stabilizingActive = true;
  bool videoCreationActive = false;
  bool loadingComplete = false;
  bool videoPlayerBuilt = false;
  bool lessThan2Photos = false;
  String loadingText = "";
  int? videoFps;
  int? photoCount;
  String resolution = "";
  String aspectRatio = "";
  double _configuredVideoAspectRatio = 16 / 9;
  double playbackSpeed = 1.0;
  bool showOverlayIcon = false;
  IconData overlayIcon = Icons.play_arrow;
  bool _isWaiting = false;
  bool _showMediaKitControls = true;
  late AnimationController _animationController;
  late Animation<double> _opacityAnimation;
  Timer? _mediaKitControlsHideTimer;

  bool get _useMediaKit => Platform.isLinux;

  // Playback unsupported (codec not decodable on this platform)
  bool _playbackUnsupported = false;
  // Linux: the preview is played by the system's libmpv, which is not there.
  bool _libmpvMissing = false;

  // Playback diagnostics (see VideoDiagnostics)
  final GlobalKey _videoPlayerKey = GlobalKey();
  Timer? _frameCheckTimer;
  bool _platformViewFallback = false;
  bool _loggedPlaybackError = false;

  // The published video can be replaced by a better encode of it while it is
  // open here (see VideoCompileCoordinator.replacements).
  StreamSubscription<int>? _replacements;
  bool _settingUpPlayer = false;
  bool _replacedDuringSetup = false;

  // Manual compile state (when auto-compile is disabled)
  bool _autoCompileEnabled = true;
  // Auto-compile is on in Settings, but CrashLoopGuard paused it because the
  // app kept closing during this project's compiles.
  bool _autoCompilePaused = false;
  bool _manualCompileInProgress = false;
  int _manualFrame = 0;
  ({int done, int total})? _manualColours;
  String _manualEta = '';
  bool _videoExists = false;
  DateTime? _lastVideoDate;
  int _newPhotosSinceLastVideo = 0;

  // Video metadata for info display
  String _projectOrientation = 'portrait';
  VideoCodec _effectiveCodec = VideoCodec.h264;

  @override
  void initState() {
    super.initState();
    waitForMain();
    _animationController = AnimationController(
      duration: const Duration(seconds: 1),
      vsync: this,
    );
    _opacityAnimation = Tween<double>(
      begin: 1.0,
      end: 0.0,
    ).animate(_animationController);

    WidgetsBinding.instance.addObserver(this);
    _replacements = VideoCompileCoordinator.instance.replacements
        .where((projectId) => projectId == widget.projectId)
        .listen((_) => unawaited(_openReplacement()));
  }

  @override
  void dispose() {
    unawaited(_replacements?.cancel());
    _mediaKitControlsHideTimer?.cancel();
    _disposeVideoControllers();
    _animationController.dispose();

    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _disposeVideoControllers() {
    _frameCheckTimer?.cancel();
    _frameCheckTimer = null;

    _chewieController?.dispose();
    _chewieController = null;

    _videoPlayerController?.removeListener(_handleStandardVideoMetricsChanged);
    _videoPlayerController?.dispose();
    _videoPlayerController = null;

    _mediaKitPlayer?.dispose();
    _mediaKitPlayer = null;
    _mediaKitController = null;
  }

  @override
  void didUpdateWidget(CreatePage oldWidget) {
    super.didUpdateWidget(oldWidget);

    // Detect transition: not compiling → compiling (either stabilization or video)
    final wasIdle =
        !oldWidget.stabilizingRunningInMain &&
        !oldWidget.videoCreationActiveInMain;
    final nowActive =
        widget.stabilizingRunningInMain || widget.videoCreationActiveInMain;

    // If we were showing the video and compilation started, reset to loading state
    if (loadingComplete && !lessThan2Photos && wasIdle && nowActive) {
      _resetToLoadingState();
    }
  }

  void _resetToLoadingState() {
    // Dispose existing video controllers
    _disposeVideoControllers();

    // Reset state flags
    setState(() {
      loadingComplete = false;
      videoPlayerBuilt = false;
      loadingText = "";
      _playbackUnsupported = false;
    });

    // Re-enter waiting loop
    waitForMain();
  }

  Future<void> waitForMain() async {
    // Prevent concurrent executions
    if (_isWaiting) return;
    _isWaiting = true;

    try {
      final List<Map<String, dynamic>> rawPhotos = await DB.instance
          .getPhotosByProjectID(widget.projectId);

      // Check if there are no photos
      if (rawPhotos.length < 2) {
        setStateIfMounted(() {
          lessThan2Photos = true;
          loadingComplete = true;
        });
        return;
      }

      // Load auto-compile setting, and whether CrashLoopGuard paused it
      final autoCompileSetting = await SettingsUtil.loadAutoCompileVideo(
        widget.projectId.toString(),
      );
      _autoCompilePaused =
          autoCompileSetting &&
          await CrashLoopGuard.instance.isAutoCompilePaused(widget.projectId);
      _autoCompileEnabled = autoCompileSetting && !_autoCompilePaused;

      // Cache photo count before polling loop; it won't change during compilation
      photoCount = await getStabilizedPhotoCount();

      // If manual compile is in progress, show progress UI
      if (_manualCompileInProgress) {
        // Wait handled by _triggerManualCompilation
        return;
      }

      while (widget.stabilizingRunningInMain ||
          widget.videoCreationActiveInMain) {
        await Future.delayed(const Duration(milliseconds: 300));
        if (!mounted) return;
        final double percentUnrounded = widget.currentFrame / photoCount! * 100;
        final String percent = percentUnrounded.toStringAsFixed(1);
        final String etaDisplay = widget.minutesRemaining.isNotEmpty
            ? widget.minutesRemaining
            : "Calculating ETA";
        setState(() {
          loadingText = "Compiling video...\n$percent% complete\n$etaDisplay";
        });
      }

      // Check if auto-compile is disabled; show manual compile options
      if (!_autoCompileEnabled) {
        await _checkVideoState();
        if (!mounted) return;
        if (!_videoExists) {
          // No video exists, show compile button only
          setState(() {
            loadingComplete = true;
          });
          return;
        }
        // Video exists, show two-option UI
        setState(() {
          loadingComplete = true;
        });
        return;
      }

      setupVideoPlayer();
    } finally {
      _isWaiting = false;
    }
  }

  /// Checks if a video exists and gets metadata for the manual compile UI.
  Future<void> _checkVideoState() async {
    final info = await _loadVideoInfo();
    final File videoFile = info.videoFile;

    _videoExists = await videoFile.exists() && await videoFile.length() > 0;

    if (_videoExists) {
      // Get video modification date
      final stat = await videoFile.stat();
      _lastVideoDate = stat.modified;

      // Get newest video from DB to calculate new photos since
      final newestVideo = await DB.instance.getNewestVideoByProjectId(
        widget.projectId,
      );
      if (newestVideo != null) {
        final int videoPhotoCount = newestVideo['photoCount'] ?? 0;
        final int currentPhotoCount = photoCount ?? 0;
        _newPhotosSinceLastVideo = currentPhotoCount - videoPhotoCount;
        if (_newPhotosSinceLastVideo < 0) _newPhotosSinceLastVideo = 0;
      }
    }
  }

  /// Triggers manual video compilation when auto-compile is disabled.
  Future<void> _triggerManualCompilation() async {
    setState(() {
      _manualCompileInProgress = true;
      loadingComplete = false;
      loadingText = "Preparing to compile...";
      _manualFrame = 0;
      _manualColours = null;
      _manualEta = '';
    });

    // Start ETA tracking
    final int totalFrames = photoCount ?? 0;
    VideoUtils.resetVideoStopwatch(totalFrames);

    final service = StabilizationService.instance;
    var isAwake = false;
    // Serialized with every other compile; it clears the "new video needed"
    // flag itself when it publishes.
    final outcome = await VideoUtils.compileVideo(
      widget.projectId,
      (frame) {
        final double percentUnrounded = totalFrames > 0
            ? (frame / totalFrames * 100)
            : 0;
        final String percent = percentUnrounded.toStringAsFixed(1);
        final String? eta = VideoUtils.calculateVideoEta(frame);
        final String etaDisplay = eta ?? "Calculating ETA";
        if (mounted) {
          setState(() {
            loadingText = "Compiling video...\n$percent% complete\n$etaDisplay";
            _manualFrame = frame;
            _manualColours = null;
            _manualEta = etaDisplay;
          });
        }
      },
      onColourProgress: (done, total) {
        // This can take minutes, and a phone that locks stops it.
        if (!isAwake) unawaited(service.setWakelock(true));
        isAwake = true;
        if (!mounted) return;
        setState(() => _manualColours = (done: done, total: total));
      },
      reason: 'manual compile',
    );

    VideoUtils.stopVideoStopwatch();
    if (isAwake && !service.isActive) unawaited(service.setWakelock(false));

    if (!mounted) return;
    setState(() {
      _manualCompileInProgress = false;
      _manualColours = null;
    });

    switch (outcome) {
      case CompileOutcome.published:
        setupVideoPlayer();
      case CompileOutcome.cancelled:
        // Superseded or stopped (e.g. a new photo arrived, or the app went to
        // the background): back to the compile options.
        await _checkVideoState();
        if (!mounted) return;
        setState(() {
          loadingComplete = true;
          loadingText = "";
        });
      case CompileOutcome.failed:
        setState(() {
          loadingComplete = true;
          loadingText = "Failed to compile video";
        });
        // The page itself only goes back to the compile options.
        final reason =
            VideoCompileCoordinator.instance.failureMessage(widget.projectId) ??
            'the video could not be encoded. '
                'Please send us your logs (Info > Export Logs)';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Video compilation failed: $reason.'),
            backgroundColor: AppColors.danger,
          ),
        );
      case CompileOutcome.diskFull:
        setState(() {
          loadingComplete = true;
          loadingText = "";
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No storage space on device.')),
        );
    }
  }

  /// Views the last compiled video without recompiling.
  void _viewLastVideo() {
    setupVideoPlayer();
  }

  /// Resolves the effective video codec for the current project settings.
  Future<VideoCodec> _loadEffectiveCodec() async {
    final projectIdStr = widget.projectId.toString();
    final bgColor = await SettingsUtil.loadBackgroundColor(projectIdStr);
    final isTransparent = SettingsUtil.isTransparent(bgColor);

    if (!isTransparent) {
      return SettingsUtil.loadVideoCodec(projectIdStr);
    }

    final videoBg = await SettingsUtil.loadVideoBackground(projectIdStr);
    if (videoBg.keepTransparent) {
      return VideoCodec.defaultCodec(isTransparentVideo: true);
    }
    return SettingsUtil.loadVideoCodec(projectIdStr);
  }

  /// Loads orientation, codec, video path, and File object for the current project.
  Future<
    ({String videoPath, VideoCodec codec, String orientation, File videoFile})
  >
  _loadVideoInfo() async {
    final String orientation = await SettingsUtil.loadProjectOrientation(
      widget.projectId.toString(),
    );
    final VideoCodec codec = await _loadEffectiveCodec();
    final String videoPath = await DirUtils.getVideoOutputPath(
      widget.projectId,
      orientation,
      codec: codec,
    );
    return (
      videoPath: videoPath,
      codec: codec,
      orientation: orientation,
      videoFile: File(videoPath),
    );
  }

  /// Checks if a video file exists and is valid.
  Future<bool> _checkVideoFileExists() async {
    final info = await _loadVideoInfo();
    final exists =
        await info.videoFile.exists() && await info.videoFile.length() > 0;
    return exists;
  }

  /// Shows the video that has just replaced the one open here, from the same
  /// position, playing or paused as before.
  Future<void> _openReplacement() async {
    if (!mounted || _useMediaKit) return;
    if (_settingUpPlayer) {
      _replacedDuringSetup = true;
      return;
    }
    if (_playbackUnsupported) return setupVideoPlayer();
    final chewie = _chewieController;
    if (chewie == null) return;
    if (chewie.isFullScreen) {
      // The full screen page has its own hold on this controller.
      late final VoidCallback onChange;
      onChange = () {
        if (chewie.isFullScreen) return;
        chewie.removeListener(onChange);
        Future.delayed(const Duration(seconds: 1), _openReplacement);
      };
      chewie.addListener(onChange);
      return;
    }
    final video = (await _loadVideoInfo()).videoFile;
    if (!mounted) return;
    if (chewie != _chewieController) return _openReplacement();
    final ready = await _setupStandardVideoPlayer(
      video,
      fallbackAspectRatio: _configuredVideoAspectRatio,
      replacing: chewie,
    );
    if (!ready || !mounted) return;
    setState(() {});
    _scheduleFrameCheck(video);
  }

  Future<void> setupVideoPlayer() async {
    _settingUpPlayer = true;
    _replacedDuringSetup = false;
    try {
      await _setupVideoPlayer();
    } finally {
      _settingUpPlayer = false;
    }
    if (_replacedDuringSetup) await _openReplacement();
  }

  Future<void> _setupVideoPlayer() async {
    // Check if video file exists; don't create directly, let stabilization service handle it
    final videoExists = await _checkVideoFileExists();
    if (!mounted) return;
    if (!videoExists) {
      setState(() {
        loadingText = "Video is being compiled...";
      });
      return;
    }

    final info = await _loadVideoInfo();
    if (!mounted) return;
    unawaited(
      VideoDiagnostics.logVideoOpened(
        projectId: widget.projectId,
        file: info.videoFile,
        codec: info.codec,
        orientation: info.orientation,
      ),
    );
    final projectIdStr = widget.projectId.toString();
    final metadata = await Future.wait([
      SettingsUtil.loadVideoResolution(projectIdStr),
      SettingsUtil.loadAspectRatio(projectIdStr),
      SettingsUtil.loadFramerate(projectIdStr),
    ]);
    if (!mounted) return;

    final configuredResolution = metadata[0] as String;
    final configuredAspectRatio = metadata[1] as String;
    final configuredVideoAspectRatio = _resolveConfiguredVideoAspectRatio(
      resolutionSetting: configuredResolution,
      aspectRatioSetting: configuredAspectRatio,
      orientation: info.orientation,
    );

    resolution = configuredResolution;
    aspectRatio = configuredAspectRatio;
    _configuredVideoAspectRatio = configuredVideoAspectRatio;
    videoFps = metadata[2] as int;

    bool playerReady = true;

    // On Linux, use media_kit directly with texture scaling for 8K support
    if (_useMediaKit) {
      playerReady = await _setupMediaKitPlayer(info.videoFile);
    } else {
      playerReady = await _setupStandardVideoPlayer(
        info.videoFile,
        fallbackAspectRatio: configuredVideoAspectRatio,
      );
    }

    if (!mounted) return;
    setResolution(fallbackResolution: configuredResolution);

    // Load additional metadata for the info section
    _projectOrientation = info.orientation;
    _effectiveCodec = info.codec;

    if (!playerReady) {
      return;
    }

    // Don't hide nav bar; keep the standard page layout
    playVideo();
    if (!_useMediaKit) _scheduleFrameCheck(info.videoFile);

    final bool hasViewedFirstVideo = await SettingsUtil.hasSeenFirstVideo(
      projectIdStr,
    );
    if (!hasViewedFirstVideo) {
      await SettingsUtil.setHasSeenFirstVideoToTrue(projectIdStr);
      widget.refreshSettings();
    }
  }

  Future<bool> _setupMediaKitPlayer(File videoFile) async {
    try {
      MediaKit.ensureInitialized();
    } catch (e) {
      // The only cause: the system has no libmpv (see main.dart).
      VideoDiagnostics.logPlayerFailed(e);
      setStateIfMounted(() {
        loadingComplete = true;
        _playbackUnsupported = true;
        _libmpvMissing = true;
      });
      return false;
    }
    // Build into locals so a dispose/teardown during the awaits below can't
    // null the fields out from under us (force-unwrap crash) or leave an
    // orphaned player behind.
    final player = Player();
    // Create video controller with scaled-down texture for preview
    // This allows 8K video to play by scaling the preview to 1080p
    final controller = VideoController(
      player,
      configuration: const VideoControllerConfiguration(
        enableHardwareAcceleration: false,
        width: 1920,
        height: 1080,
      ),
    );

    await player.open(Media(videoFile.path));
    player.setPlaylistMode(PlaylistMode.loop);
    player.setRate(playbackSpeed);

    // Wait for controller to be ready after opening media
    await controller.waitUntilFirstFrameRendered;

    if (!mounted) {
      await player.dispose();
      return false;
    }

    // Dispose any previously committed player before replacing it.
    _mediaKitPlayer?.dispose();
    _mediaKitPlayer = player;
    _mediaKitController = controller;
    _showMediaKitControlsTemporarily();
    return true;
  }

  Future<bool> _setupStandardVideoPlayer(
    File videoFile, {
    required double fallbackAspectRatio,
    ChewieController? replacing,
  }) async {
    // Build into a local so a dispose during initialize() can't strand a
    // half-initialized controller in the field or trigger a force-unwrap.
    final viewType = _platformViewFallback
        ? VideoViewType.platformView
        : VideoViewType.textureView;
    final controller = VideoPlayerController.file(
      videoFile,
      viewType: viewType,
    );

    try {
      await controller.initialize();
    } catch (e) {
      VideoDiagnostics.logPlayerFailed(e);
      await controller.dispose();
      if (replacing != null) return false;
      setStateIfMounted(() {
        loadingComplete = true;
        _playbackUnsupported = true;
      });
      return false;
    }

    var speed = playbackSpeed;
    if (replacing != null && replacing == _chewieController) {
      final before = replacing.videoPlayerController.value;
      speed = before.playbackSpeed;
      await controller.setVolume(before.volume);
      await controller.seekTo(before.position);
    }

    if (!mounted) {
      await controller.dispose();
      return false;
    }
    // The player to replace was itself replaced, or went full screen.
    if (replacing != null &&
        (replacing != _chewieController || replacing.isFullScreen)) {
      await controller.dispose();
      await _openReplacement();
      return false;
    }

    VideoDiagnostics.logPlayerInitialized(controller.value, viewType: viewType);
    _loggedPlaybackError = false;
    _playbackUnsupported = false;
    controller.setLooping(true);
    controller.setPlaybackSpeed(speed);
    controller.addListener(_handleStandardVideoMetricsChanged);

    final play = replacing?.videoPlayerController.value.isPlaying ?? true;

    // Replace any previously committed controllers before swapping in the new.
    _videoPlayerController?.removeListener(_handleStandardVideoMetricsChanged);
    _videoPlayerController?.dispose();
    _chewieController?.dispose();
    _videoPlayerController = controller;
    _chewieController = _buildChewieController(
      aspectRatio: _resolveStandardVideoAspectRatio(
        fallbackAspectRatio: fallbackAspectRatio,
      ),
      autoPlay: play,
    );
    return true;
  }

  /// iOS: a few seconds into playback, checks that frames decode and actually
  /// reach the screen. A user reported a player that ran normally but showed
  /// only black, with no error to catch.
  void _scheduleFrameCheck(File videoFile) {
    if (!Platform.isIOS || _platformViewFallback) return;
    _frameCheckTimer?.cancel();
    _frameCheckTimer = Timer(
      const Duration(seconds: 3),
      () => _runFrameCheck(videoFile),
    );
  }

  Future<void> _runFrameCheck(File videoFile) async {
    final controller = _videoPlayerController;
    final box =
        _videoPlayerKey.currentContext?.findRenderObject() as RenderBox?;
    if (!mounted || controller == null || box == null || !box.hasSize) return;

    final check = await VideoDiagnostics.checkFrames(
      videoFile,
      box.localToGlobal(Offset.zero) & box.size,
    );
    if (!mounted || check == null || controller != _videoPlayerController) {
      return;
    }
    if (check.shouldFallBackToPlatformView) {
      await _fallBackToPlatformView(videoFile);
    }
  }

  /// Rebuilds the player as a platform view, which draws through AVPlayerLayer
  /// instead of a Flutter texture. Kept for the rest of this page's life.
  Future<void> _fallBackToPlatformView(File videoFile) async {
    VideoDiagnostics.logFallbackToPlatformView();
    _platformViewFallback = true;
    final ready = await _setupStandardVideoPlayer(
      videoFile,
      fallbackAspectRatio: _configuredVideoAspectRatio,
    );
    if (!ready || !mounted) return;
    playVideo();
    // Snapshots can't see AVPlayerLayer content, so log its readiness instead.
    _frameCheckTimer = Timer(
      const Duration(seconds: 2),
      VideoDiagnostics.logPlayerLayers,
    );
  }

  void playVideo() {
    setState(() {
      loadingComplete = true;
      if (_useMediaKit) {
        _mediaKitPlayer?.play();
      } else {
        _videoPlayerController!.play();
      }
    });
  }

  void setResolution({required String fallbackResolution}) {
    final nextResolution = _resolveDisplayedResolution(
      fallbackResolution: fallbackResolution,
    );
    if (!mounted) {
      resolution = nextResolution;
      return;
    }
    setState(() {
      resolution = nextResolution;
    });
  }

  (double, double) getVideoResolution() {
    final Size size = _videoPlayerController?.value.size ?? Size.zero;
    return (size.width, size.height);
  }

  void _handleStandardVideoMetricsChanged() {
    final controller = _videoPlayerController;
    if (controller == null) return;

    if (controller.value.hasError && !_loggedPlaybackError) {
      _loggedPlaybackError = true;
      VideoDiagnostics.logPlaybackError(controller.value.errorDescription);
    }

    final size = controller.value.size;
    if (!_hasValidVideoSize(size)) {
      return;
    }

    final nextAspectRatio = controller.value.aspectRatio;
    final currentAspectRatio = _chewieController?.aspectRatio ?? 0;
    final nextResolution = _resolveDisplayedResolution(
      fallbackResolution: resolution,
    );
    final aspectRatioChanged =
        (nextAspectRatio - currentAspectRatio).abs() > 0.001;
    final resolutionChanged = nextResolution != resolution;

    if (!aspectRatioChanged && !resolutionChanged) {
      return;
    }

    if (aspectRatioChanged) {
      final oldChewieController = _chewieController;
      _chewieController = _buildChewieController(aspectRatio: nextAspectRatio);
      oldChewieController?.dispose();
    }

    if (!mounted) {
      resolution = nextResolution;
      return;
    }

    setState(() {
      resolution = nextResolution;
    });
  }

  double getSmallerSide(double width, double height) =>
      width < height ? width : height;

  bool _hasValidVideoSize(Size size) => size.width > 0 && size.height > 0;

  String _resolveDisplayedResolution({required String fallbackResolution}) {
    if (_useMediaKit) {
      return fallbackResolution;
    }

    final (double width, double height) = getVideoResolution();
    if (width <= 0 || height <= 0) {
      return fallbackResolution;
    }

    final double smallerSide = getSmallerSide(width, height);
    if (smallerSide == 4320.0) {
      return "8K";
    }
    if (smallerSide == 2304.0) {
      return "4K";
    }
    if (smallerSide == 1080.0) {
      return "1080p";
    }

    // Custom resolution: show as "1728p" format
    return "${smallerSide.toInt()}p";
  }

  double _resolveConfiguredVideoAspectRatio({
    required String resolutionSetting,
    required String aspectRatioSetting,
    required String orientation,
  }) {
    final dims = StabUtils.getOutputDimensions(
      resolutionSetting,
      aspectRatioSetting,
      orientation,
    );
    if (dims != null && dims.$2 != 0) {
      return dims.$1 / dims.$2;
    }

    return StabUtils.getAspectRatioAsDecimal(aspectRatioSetting) ?? (16 / 9);
  }

  double _resolveStandardVideoAspectRatio({
    required double fallbackAspectRatio,
  }) {
    final controller = _videoPlayerController;
    if (controller == null) {
      return fallbackAspectRatio;
    }

    final size = controller.value.size;
    if (_hasValidVideoSize(size)) {
      return controller.value.aspectRatio;
    }

    return fallbackAspectRatio;
  }

  ChewieController _buildChewieController({
    required double aspectRatio,
    bool autoPlay = true,
  }) {
    return ChewieController(
      videoPlayerController: _videoPlayerController!,
      aspectRatio: aspectRatio,
      autoPlay: autoPlay,
      looping: true,
      allowFullScreen: true,
      showControlsOnInitialize: true,
      showControls: true,
      allowPlaybackSpeedChanging: true,
      playbackSpeeds: const [0.5, 1.0, 1.5, 2.0],
      hideControlsTimer: _videoControlsHideDelay,
      deviceOrientationsOnEnterFullScreen: [
        DeviceOrientation.landscapeRight,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.portraitUp,
      ],
      deviceOrientationsAfterFullScreen: [DeviceOrientation.portraitUp],
    );
  }

  void togglePlayback() {
    setState(() {
      if (_useMediaKit) {
        _mediaKitPlayer?.playOrPause();
        final isPlaying = _mediaKitPlayer?.state.playing ?? false;
        overlayIcon = isPlaying ? Icons.pause : Icons.play_arrow;
        _showMediaKitControls = true;
      } else {
        if (_videoPlayerController!.value.isPlaying) {
          _videoPlayerController!.pause();
          overlayIcon = Icons.pause;
        } else {
          _videoPlayerController!.play();
          overlayIcon = Icons.play_arrow;
        }
      }
      showOverlayIcon = true;
      _animationController.reset();
      _animationController.forward();
    });

    if (_useMediaKit) {
      _showMediaKitControlsTemporarily();
    }

    Future.delayed(const Duration(seconds: 1), () {
      if (mounted) {
        setState(() {
          showOverlayIcon = false;
        });
      }
    });
  }

  void _showMediaKitControlsTemporarily() {
    _mediaKitControlsHideTimer?.cancel();
    if (mounted && !_showMediaKitControls) {
      setState(() {
        _showMediaKitControls = true;
      });
    }
    _mediaKitControlsHideTimer = Timer(_videoControlsHideDelay, () {
      setStateIfMounted(() {
        _showMediaKitControls = false;
      });
    });
  }

  void _hideMediaKitControlsSoon() {
    _mediaKitControlsHideTimer?.cancel();
    _mediaKitControlsHideTimer = Timer(_videoControlsHideDelay, () {
      setStateIfMounted(() {
        _showMediaKitControls = false;
      });
    });
  }

  Widget _buildModalCard(List<Widget> children) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Container(
          padding: const EdgeInsets.all(32),
          decoration: BoxDecoration(
            color: AppColors.settingsCardBackground,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: AppColors.settingsCardBorder, width: 1),
          ),
          child: Column(mainAxisSize: MainAxisSize.min, children: children),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      body: _readyToShowVideoPlayer()
          ? _buildVideoPlayerSection()
          : buildLoadingView(),
    );
  }

  bool _readyToShowVideoPlayer() {
    if (_playbackUnsupported) return true;
    if (_useMediaKit) {
      return loadingComplete &&
          (lessThan2Photos || _mediaKitController != null);
    }
    return (loadingComplete &&
        (lessThan2Photos ||
            (_chewieController != null &&
                _chewieController!.videoPlayerController.value.isInitialized)));
  }

  Widget buildLoadingView() {
    if (lessThan2Photos) {
      return _buildNoPhotosMessage();
    }

    // If auto-compile is disabled and not currently compiling, show manual options
    if (!_autoCompileEnabled &&
        !_manualCompileInProgress &&
        !widget.stabilizingRunningInMain &&
        !widget.videoCreationActiveInMain) {
      return _buildManualCompileOptions();
    }

    // If nothing is actively compiling, we're just loading the player,
    // show a plain spinner instead of the "Compiling Video 0%" card.
    if (!widget.stabilizingRunningInMain &&
        !widget.videoCreationActiveInMain &&
        !_manualCompileInProgress) {
      return const Center(child: CircularProgressIndicator());
    }

    final bool isStabilizing = widget.stabilizingRunningInMain;
    final manualColours = _manualColours;
    final String? colourProgress = isStabilizing
        ? widget.colourProgress
        : manualColours == null
        ? null
        : '${manualColours.done} of ${manualColours.total}';
    final double percent = isStabilizing
        ? widget.progressPercent
        : manualColours != null
        ? manualColours.done * 100 / manualColours.total
        : _manualCompileInProgress
        ? (photoCount != null && photoCount! > 0
              ? (_manualFrame * 100.0 / photoCount!)
              : 0.0)
        : (photoCount != null && photoCount! > 0)
        ? (widget.currentFrame * 100.0 / photoCount!)
        : 0.0;
    final double progressValue = percent.clamp(0.0, 100.0) / 100.0;

    return _buildModalCard([
      // Circular progress with percentage
      SizedBox(
        width: 120,
        height: 120,
        child: Stack(
          alignment: Alignment.center,
          children: [
            SizedBox(
              width: 120,
              height: 120,
              child: CircularProgressIndicator(
                value: progressValue,
                strokeWidth: 8,
                backgroundColor: AppColors.settingsCardBorder,
                valueColor: AlwaysStoppedAnimation<Color>(
                  isStabilizing
                      ? AppColors.accentLight
                      : AppColors.settingsAccent,
                ),
              ),
            ),
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '${percent.toStringAsFixed(1)}%',
                  style: TextStyle(
                    fontSize: AppTypography.display,
                    fontWeight: FontWeight.bold,
                    color: AppColors.settingsTextPrimary,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
      const SizedBox(height: 24),
      // Status text
      Text(
        colourProgress != null
            ? 'Correcting Colors'
            : isStabilizing
            ? 'Stabilizing'
            : 'Compiling Video',
        style: TextStyle(
          fontSize: AppTypography.xxl,
          fontWeight: FontWeight.w600,
          color: AppColors.settingsTextPrimary,
          letterSpacing: -0.5,
        ),
      ),
      const SizedBox(height: 8),
      Text(
        colourProgress != null
            ? '$colourProgress photos'
            : _manualCompileInProgress && _manualEta.isNotEmpty
            ? _manualEta
            : 'Your video will be available here when complete',
        style: TextStyle(
          fontSize: AppTypography.md,
          color: AppColors.settingsTextSecondary,
        ),
        textAlign: TextAlign.center,
      ),
    ]);
  }

  /// Builds the manual compile options UI when auto-compile is disabled.
  Widget _buildManualCompileOptions() {
    final String dateStr = _lastVideoDate != null
        ? '${_lastVideoDate!.month}/${_lastVideoDate!.day}/${_lastVideoDate!.year}'
        : 'Unknown';

    return _buildModalCard([
      Icon(
        Icons.videocam_outlined,
        size: 64,
        color: AppColors.settingsTextSecondary,
      ),
      const SizedBox(height: 16),
      Text(
        _videoExists ? 'Video Available' : 'No Video Yet',
        style: TextStyle(
          fontSize: AppTypography.xxl,
          fontWeight: FontWeight.w600,
          color: AppColors.settingsTextPrimary,
          letterSpacing: -0.5,
        ),
      ),
      const SizedBox(height: 8),
      if (_videoExists) ...[
        Text(
          'Last compiled: $dateStr',
          style: TextStyle(
            fontSize: AppTypography.md,
            color: AppColors.settingsTextSecondary,
          ),
        ),
        if (_newPhotosSinceLastVideo > 0) ...[
          const SizedBox(height: 4),
          Text(
            '$_newPhotosSinceLastVideo new photo${_newPhotosSinceLastVideo == 1 ? '' : 's'} since then',
            style: TextStyle(
              fontSize: AppTypography.md,
              color: AppColors.settingsAccent,
            ),
          ),
        ],
      ] else ...[
        Text(
          'You have ${photoCount ?? 0} stabilized photos',
          style: TextStyle(
            fontSize: AppTypography.md,
            color: AppColors.settingsTextSecondary,
          ),
        ),
      ],
      const SizedBox(height: 24),
      if (_videoExists) ...[
        // View Last Video button
        SizedBox(
          width: double.infinity,
          child: ElevatedButton.icon(
            onPressed: _viewLastVideo,
            icon: const Icon(Icons.play_arrow),
            label: const Text('View Last Video'),
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.settingsAccent,
              foregroundColor: AppColors.textPrimary,
              padding: const EdgeInsets.symmetric(vertical: 16),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
      ],
      // Compile New Video button
      SizedBox(
        width: double.infinity,
        child: ElevatedButton.icon(
          onPressed: _triggerManualCompilation,
          icon: const Icon(Icons.refresh),
          label: Text(_videoExists ? 'Compile New Video' : 'Compile Video'),
          style: ElevatedButton.styleFrom(
            backgroundColor: _videoExists
                ? AppColors.settingsCardBorder
                : AppColors.settingsAccent,
            foregroundColor: _videoExists
                ? AppColors.settingsTextPrimary
                : AppColors.textPrimary,
            padding: const EdgeInsets.symmetric(vertical: 16),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
        ),
      ),
      const SizedBox(height: 16),
      Text(
        _autoCompilePaused
            ? 'Auto-compile is paused because the app closed while compiling'
            : 'Auto-compile is disabled in Settings',
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: AppTypography.sm,
          color: _autoCompilePaused
              ? AppColors.settingsTextSecondary
              : AppColors.settingsTextSecondary.withValues(alpha: 0.7),
        ),
      ),
    ]);
  }

  Widget _buildVideoPlayerSection() {
    if (_playbackUnsupported) {
      return _buildPlaybackUnsupportedMessage();
    }

    if (!videoPlayerBuilt) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => videoPlayerBuilt = true);
      });
    }

    if (lessThan2Photos) {
      return _buildNoPhotosMessage();
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final aspectRatio = _getVideoAspectRatio();

        // Fixed heights for bottom section
        const normalBottomRowHeight = 140.0;
        const compactBottomRowHeight = 56.0;

        // First pass: estimate if we'll need compact mode
        final maxWidth = constraints.maxWidth - 32;
        final estimatedVideoHeight =
            constraints.maxHeight - normalBottomRowHeight - 16;
        final estimatedWidth = estimatedVideoHeight * aspectRatio;
        final useCompactInfo = estimatedWidth.clamp(200.0, maxWidth) < 680;

        // Use actual bottom row height based on compact mode
        final bottomRowHeight = useCompactInfo
            ? compactBottomRowHeight
            : normalBottomRowHeight;
        final verticalPadding = useCompactInfo ? 8.0 : 24.0;

        // Top spacer matches the breathing room beneath the export button.
        final topSpacing = useCompactInfo ? 16.0 : 32.0;

        // Calculate video dimensions based on available space
        final availableVideoHeight =
            constraints.maxHeight -
            bottomRowHeight -
            verticalPadding -
            topSpacing;
        final videoWidthFromHeight = availableVideoHeight * aspectRatio;

        // Content width matches video width, clamped to screen bounds
        final contentWidth = videoWidthFromHeight.clamp(200.0, maxWidth);

        return Center(
          child: SizedBox(
            width: contentWidth,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(height: topSpacing),

                // Video player sized by aspect ratio
                AspectRatio(
                  aspectRatio: aspectRatio,
                  child: _buildVideoContainer(),
                ),

                // Bottom row (fixed): Info + Export
                SizedBox(
                  height: bottomRowHeight,
                  child: useCompactInfo
                      ? Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Row(
                            children: [
                              _buildCompactInfoButton(),
                              const SizedBox(width: 8),
                              Expanded(
                                child: _buildExportButton(compact: true),
                              ),
                            ],
                          ),
                        )
                      : Padding(
                          padding: const EdgeInsets.only(top: 20),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                child: _buildVideoInfoSection(compact: false),
                              ),
                              const SizedBox(width: 16),
                              SizedBox(
                                width: 280,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    _buildSectionHeader(
                                      'EXPORT',
                                      Icons.ios_share,
                                    ),
                                    const SizedBox(height: 8),
                                    _buildExportButton(compact: false),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildVideoContainer() {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.overlay,
        border: Border.all(color: AppColors.surfaceElevated, width: 1),
      ),
      clipBehavior: Clip.hardEdge,
      child: _useMediaKit
          ? _buildMediaKitVideoPlayer()
          : _buildChewieVideoPlayer(),
    );
  }

  Widget _buildVideoInfoSection({bool compact = false}) {
    final infoChips = [
      _VideoInfoChip(label: 'Photos', value: '${photoCount ?? 0}'),
      _VideoInfoChip(label: 'Resolution', value: resolution),
      _VideoInfoChip(label: 'Codec', value: _effectiveCodec.displayName),
      _VideoInfoChip(label: 'Framerate', value: '${videoFps ?? 30} FPS'),
      _VideoInfoChip(label: 'Aspect', value: aspectRatio),
      _VideoInfoChip(
        label: 'Orientation',
        value: _capitalizeFirstLetter(_projectOrientation),
      ),
    ];

    // Compact mode: show button that opens popup
    if (compact) {
      return InkWell(
        onTap: () => _showVideoInfoPopup(infoChips),
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: AppColors.surfaceElevated, width: 1),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.movie_outlined,
                size: 16,
                color: AppColors.textSecondary,
              ),
              const SizedBox(width: 8),
              Text(
                'Video Info',
                style: TextStyle(
                  fontSize: AppTypography.sm,
                  fontWeight: FontWeight.w500,
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.chevron_right,
                size: 16,
                color: AppColors.textSecondary,
              ),
            ],
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildSectionHeader('VIDEO INFO', Icons.movie_outlined),
        const SizedBox(height: 8),

        // Info Chips
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: infoChips
              .map((chip) => _buildInfoChipWidget(chip))
              .toList(),
        ),
      ],
    );
  }

  Widget _buildSectionHeader(String text, IconData icon) {
    return Row(
      children: [
        Icon(icon, size: 16, color: AppColors.textSecondary),
        const SizedBox(width: 6),
        Text(
          text,
          style: TextStyle(
            fontSize: AppTypography.xs,
            fontWeight: FontWeight.w600,
            color: AppColors.textSecondary,
            letterSpacing: 1.2,
          ),
        ),
      ],
    );
  }

  void _showVideoInfoPopup(List<_VideoInfoChip> chips) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            Icon(
              Icons.movie_outlined,
              size: 20,
              color: AppColors.textSecondary,
            ),
            const SizedBox(width: 8),
            Text(
              'Video Info',
              style: TextStyle(
                fontSize: AppTypography.lg,
                fontWeight: FontWeight.w600,
                color: AppColors.textPrimary,
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: chips
              .map(
                (chip) => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        chip.label,
                        style: TextStyle(
                          color: AppColors.textSecondary,
                          fontSize: AppTypography.md,
                        ),
                      ),
                      Text(
                        chip.value,
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontSize: AppTypography.md,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              )
              .toList(),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text('Close', style: TextStyle(color: AppColors.accent)),
          ),
        ],
      ),
    );
  }

  Widget _buildInfoChipWidget(_VideoInfoChip chip) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.surfaceElevated, width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            chip.label,
            style: TextStyle(
              color: AppColors.textSecondary,
              fontSize: AppTypography.xs,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(width: 4),
          Text(
            chip.value,
            style: TextStyle(
              color: AppColors.textPrimary,
              fontSize: AppTypography.xs,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCompactInfoButton() {
    final infoChips = [
      _VideoInfoChip(label: 'Photos', value: '${photoCount ?? 0}'),
      _VideoInfoChip(label: 'Resolution', value: resolution),
      _VideoInfoChip(label: 'Codec', value: _effectiveCodec.displayName),
      _VideoInfoChip(label: 'Framerate', value: '${videoFps ?? 30} FPS'),
      _VideoInfoChip(label: 'Aspect', value: aspectRatio),
      _VideoInfoChip(
        label: 'Orientation',
        value: _capitalizeFirstLetter(_projectOrientation),
      ),
    ];

    return Expanded(
      child: OutlinedButton.icon(
        onPressed: () => _showVideoInfoPopup(infoChips),
        icon: Icon(Icons.info_outline, size: 16, color: AppColors.textPrimary),
        label: Text(
          'Info',
          style: TextStyle(
            fontSize: AppTypography.sm,
            fontWeight: FontWeight.w600,
            color: AppColors.textPrimary,
          ),
        ),
        style: OutlinedButton.styleFrom(
          padding: const EdgeInsets.symmetric(vertical: 12),
          side: BorderSide(color: AppColors.surfaceElevated, width: 1),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
      ),
    );
  }

  Widget _buildExportButton({bool compact = false}) {
    return SizedBox(
      width: double.infinity,
      child: ElevatedButton.icon(
        onPressed: _shareVideo,
        icon: Icon(
          isMobile ? Icons.share : Icons.download,
          size: compact ? 16 : 18,
        ),
        label: Text(
          compact
              ? (isMobile ? 'Share' : 'Export')
              : (isMobile ? 'Share Video' : 'Export Video'),
          style: TextStyle(
            fontSize: AppTypography.sm,
            fontWeight: FontWeight.w600,
          ),
        ),
        style: ElevatedButton.styleFrom(
          backgroundColor: AppColors.accentDark,
          foregroundColor: AppColors.onAccent,
          padding: EdgeInsets.symmetric(
            vertical: 12,
            horizontal: compact ? 12 : 20,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
          elevation: 0,
        ),
      ),
    );
  }

  String _capitalizeFirstLetter(String input) {
    if (input.isEmpty) return input;
    return input[0].toUpperCase() + input.substring(1).toLowerCase();
  }

  Widget _buildMediaKitVideoPlayer() {
    return AspectRatio(
      aspectRatio: _getVideoAspectRatio(),
      child: MouseRegion(
        onEnter: (_) => _showMediaKitControlsTemporarily(),
        onExit: (_) => _hideMediaKitControlsSoon(),
        child: GestureDetector(
          onTap: togglePlayback,
          onDoubleTap: _enterFullscreen,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Video(
                controller: _mediaKitController!,
                controls: (state) => _buildMediaKitControls(state),
              ),
              if (showOverlayIcon)
                FadeTransition(
                  opacity: _opacityAnimation,
                  child: Container(
                    width: 80,
                    height: 80,
                    decoration: BoxDecoration(
                      color: AppColors.overlay.withAlpha(128),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      overlayIcon,
                      color: AppColors.textPrimary,
                      size: 50,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMediaKitControls(VideoState state) {
    // Simple controls for media_kit on Linux
    return IgnorePointer(
      ignoring: !_showMediaKitControls,
      child: AnimatedOpacity(
        opacity: _showMediaKitControls ? 1.0 : 0.0,
        duration: const Duration(milliseconds: 150),
        child: Stack(
          children: [
            // Fullscreen button in top-right
            Positioned(
              top: 8,
              right: 8,
              child: IconButton(
                icon: Icon(
                  Icons.fullscreen,
                  color: AppColors.textPrimary,
                  size: 28,
                ),
                onPressed: _enterFullscreen,
              ),
            ),
            // Playback speed in bottom-left
            Positioned(
              bottom: 8,
              left: 8,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: AppColors.overlay.withAlpha(180),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: PopupMenuButton<double>(
                  initialValue: playbackSpeed,
                  onOpened: _showMediaKitControlsTemporarily,
                  onSelected: (speed) {
                    setState(() {
                      playbackSpeed = speed;
                      _mediaKitPlayer?.setRate(speed);
                    });
                    _showMediaKitControlsTemporarily();
                  },
                  itemBuilder: (context) => [
                    for (final speed in [0.5, 1.0, 1.5, 2.0])
                      PopupMenuItem(value: speed, child: Text('${speed}x')),
                  ],
                  child: Text(
                    '${playbackSpeed}x',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: AppTypography.sm,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  double _getVideoAspectRatio() {
    if (_useMediaKit) {
      return _configuredVideoAspectRatio;
    }

    final controller = _videoPlayerController;
    if (controller == null) {
      return _configuredVideoAspectRatio;
    }

    final size = controller.value.size;
    if (_hasValidVideoSize(size)) {
      return controller.value.aspectRatio;
    }

    return _configuredVideoAspectRatio;
  }

  void _enterFullscreen() {
    if (_useMediaKit) {
      // For media_kit, we'd need to implement native fullscreen
      // For now, just maximize the video area
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Double-tap or use F11 for fullscreen'),
          duration: Duration(seconds: 2),
        ),
      );
    } else {
      _chewieController?.enterFullScreen();
    }
  }

  /// Called from MainNavigation when user taps play icon while already on CreatePage.
  /// Enters fullscreen mode if video is ready.
  void enterFullscreenFromNavBar() {
    if (_readyToShowVideoPlayer() && !lessThan2Photos) {
      _enterFullscreen();
    }
  }

  Widget _buildChewieVideoPlayer() {
    return AspectRatio(
      key: _videoPlayerKey,
      aspectRatio: _chewieController!.aspectRatio ?? _getVideoAspectRatio(),
      child: Chewie(controller: _chewieController!),
    );
  }

  Widget _buildPlaybackUnsupportedMessage() {
    return _buildModalCard([
      Icon(
        Icons.videocam_outlined,
        size: 64,
        color: AppColors.settingsTextSecondary,
      ),
      const SizedBox(height: 16),
      Text(
        'Preview Unavailable',
        style: TextStyle(
          fontSize: AppTypography.xxl,
          fontWeight: FontWeight.w600,
          color: AppColors.settingsTextPrimary,
          letterSpacing: -0.5,
        ),
      ),
      const SizedBox(height: 8),
      Text(
        _libmpvMissing
            ? 'Install libmpv to preview videos here, then restart AgeLapse. '
                  'Your video was compiled successfully, use Export to save it.'
            : '${_effectiveCodec.displayName} videos cannot be previewed on this device. '
                  'Your video was compiled successfully, use Export to save it.',
        style: TextStyle(
          fontSize: AppTypography.md,
          color: AppColors.settingsTextSecondary,
        ),
        textAlign: TextAlign.center,
      ),
      const SizedBox(height: 24),
      _buildExportButton(compact: false),
    ]);
  }

  Widget _buildNoPhotosMessage() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24.0),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.videocam_off_outlined,
              size: 64,
              color: AppColors.textSecondary,
            ),
            const SizedBox(height: 16),
            Text(
              'Not Enough Photos',
              style: TextStyle(
                fontSize: AppTypography.xl,
                fontWeight: FontWeight.w600,
                color: AppColors.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'You need at least 2 photos in your gallery to create a video.',
              style: TextStyle(
                fontSize: AppTypography.md,
                color: AppColors.textSecondary,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            ElevatedButton.icon(
              onPressed: () => widget.goToPage(1),
              icon: const Icon(Icons.photo_library),
              label: const Text('Open Gallery'),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.accentDark,
                foregroundColor: AppColors.onAccent,
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 12,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _saveVideoDesktop(String sourcePath) async {
    try {
      final File src = File(sourcePath);
      if (!await src.exists()) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Video not found on disk')),
          );
        }
        return;
      }

      final VideoCodec codec = await _loadEffectiveCodec();
      final String videoExt = codec.containerExtension.replaceFirst('.', '');
      final String suggestedName = ExportNamingUtils.generateVideoFilename(
        projectName: widget.projectName,
        videoExtension: videoExt,
      );

      final String typeLabel = '${codec.displayName} video';

      final FileSaveLocation? location = await getSaveLocation(
        suggestedName: suggestedName,
        acceptedTypeGroups: [
          XTypeGroup(label: typeLabel, extensions: [videoExt]),
        ],
      );
      if (location == null) return;

      String targetPath = location.path;
      if (path.extension(targetPath).toLowerCase() != '.$videoExt') {
        targetPath = '$targetPath.$videoExt';
      }

      final File dest = File(targetPath);
      if (!await dest.parent.exists()) {
        await dest.parent.create(recursive: true);
      }

      if (await dest.exists()) {
        // Choosing the project's own video as the destination would delete
        // it before copying.
        if (await FileSystemEntity.identical(src.path, dest.path)) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Choose a location outside the project'),
              ),
            );
          }
          return;
        }
        await dest.delete();
      }
      await src.copy(dest.path);

      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Saved to ${dest.path}')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed to save video: $e')));
    }
  }

  void _shareVideo() async {
    final info = await _loadVideoInfo();
    final String videoOutputPath = info.videoPath;

    if (isMobile) {
      final result = await SharePlus.instance.share(
        ShareParams(files: [XFile(videoOutputPath)]),
      );
      if (result.status == ShareResultStatus.success) {
        // maybe a confirmation at some point
      }
      return;
    }

    await _saveVideoDesktop(videoOutputPath);
  }

  Future<int> getStabilizedPhotoCount() async {
    String projectOrientation = await SettingsUtil.loadProjectOrientation(
      widget.projectId.toString(),
    );
    return await DB.instance.getStabilizedPhotoCountByProjectID(
      widget.projectId,
      projectOrientation,
    );
  }
}

class _VideoInfoChip {
  final String label;
  final String value;

  const _VideoInfoChip({required this.label, required this.value});
}
