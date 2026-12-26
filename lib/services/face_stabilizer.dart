import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'cancellation_token.dart';
import 'isolate_pool.dart';
import 'log_service.dart';
import 'model_loading/model_service.dart';
import 'stabilization_settings.dart';
import 'thumbnail_service.dart';
import 'package:pose_detection/pose_detection.dart' as pose;
import 'package:path/path.dart' as path;
import '../utils/atomic_file.dart';
import '../utils/camera_utils.dart';
import '../utils/colour_profile.dart';
import '../utils/dir_utils.dart';
import '../utils/disk_full.dart';
import '../utils/format_decode_utils.dart';
import '../utils/settings_utils.dart';
import '../utils/stabilizer_utils/stabilizer_utils.dart';
import '../utils/manual_transform_reprojection.dart';
import '../utils/transform_cache_key.dart';
import '../models/transform_cache_entry.dart';
import 'database_helper.dart';
import 'face_embedding_refresh.dart';

class StabilizationResult {
  final bool success;
  final bool cancelled; // True if operation was cancelled
  final double? preScore; // Score before two-pass (first pass)
  final double? twoPassScore; // Score after two-pass (null if not attempted)
  final double?
  threePassScore; // Score after three-pass (null if not attempted)
  final double? fourPassScore; // Score after four-pass (null if not attempted)

  // Final benchmark metrics
  final double? finalScore; // Final stabilization score
  final double?
  finalEyeDeltaY; // Final vertical difference between eyes (rotation error)
  final double? finalEyeDistance; // Final distance between eyes
  final double? goalEyeDistance; // Target eye distance
  final double? translateX;
  final double? translateY;
  final double? rotationDegrees;
  final double? scaleFactor;

  /// True when the score was estimated (fallback path, no face detected).
  final bool isEstimated;

  StabilizationResult({
    required this.success,
    this.cancelled = false,
    this.preScore,
    this.twoPassScore,
    this.threePassScore,
    this.fourPassScore,
    this.finalScore,
    this.finalEyeDeltaY,
    this.finalEyeDistance,
    this.goalEyeDistance,
    this.translateX,
    this.translateY,
    this.rotationDegrees,
    this.scaleFactor,
    this.isEstimated = false,
  });

  /// Creates a cancelled result.
  factory StabilizationResult.cancelled() =>
      StabilizationResult(success: false, cancelled: true);
}

class _FinalizedStabilizationResult {
  final bool success;
  final double? preScore;
  final double? twoPassScore;
  final double? threePassScore;
  final double? fourPassScore;
  final double? finalScore;
  final double? finalEyeDeltaY;
  final double? finalEyeDistance;
  final double translateX;
  final double translateY;
  final double rotationDegrees;
  final double scaleFactor;
  final Uint8List? savedBytes;

  const _FinalizedStabilizationResult({
    required this.success,
    this.preScore,
    this.twoPassScore,
    this.threePassScore,
    this.fourPassScore,
    this.finalScore,
    this.finalEyeDeltaY,
    this.finalEyeDistance,
    required this.translateX,
    required this.translateY,
    required this.rotationDegrees,
    required this.scaleFactor,
    this.savedBytes,
  });
}

class FaceStabilizer {
  final int projectId;
  String? projectOrientation;
  late int canvasHeight;
  late int canvasWidth;
  late double leftEyeXGoal;
  late double rightEyeXGoal;
  late double bothEyesYGoal;
  late double eyeDistanceGoal;
  late double bodyDistanceGoal;
  List<Point<double>?>? originalEyePositions;
  late String aspectRatio;
  late double? aspectRatioDecimal;
  late String resolution;
  late String projectType;
  late double originalRightAnkleX;
  late double originalRightAnkleY;
  late double originalRightHipX;
  late double originalRightHipY;
  late int pregRightAnkleYGoal;
  late int pregRightAnkleXGoal;
  late int muscRightHipYGoal;
  late int muscRightHipXGoal;
  pose.PoseDetector? _poseDetector;
  late double eyeOffsetX;
  late double eyeOffsetY;
  late List<int>? backgroundColorBGR;
  late bool lossless;

  /// Score threshold below which a stabilization result is considered successful.
  /// Lower scores are better (0 = perfect eye alignment).
  static const double _kStabSuccessScoreThreshold = 20.0;

  /// Set to false to disable cache read/write globally (e.g. in tests).
  @visibleForTesting
  static bool faceDetectionCacheEnabled = true;

  // Per-batch cache counters. Reset by StabilizationService before each batch;
  // read at end of batch to emit the summary log line.
  //
  // [estimatedTimeSavedMs] uses heuristic per-orientation costs (150/300/450/600
  // ms for original/flipped/ccw/cw hits, 600 ms for no_faces sentinels). These
  // numbers are unmeasured approximations for the summary log's "saved ~Xs"
  // readout; do not treat them as calibrated metrics.
  static int cacheHits = 0;
  static int cacheMisses = 0;
  static int noFacesSentinelHits = 0;
  static int estimatedTimeSavedMs = 0;
  static int transformCacheHits = 0;
  static int transformCacheMisses = 0;
  static int transformCacheRenderFailures = 0;

  static void resetCacheCounters() {
    cacheHits = 0;
    cacheMisses = 0;
    noFacesSentinelHits = 0;
    estimatedTimeSavedMs = 0;
    transformCacheHits = 0;
    transformCacheMisses = 0;
    transformCacheRenderFailures = 0;
  }

  /// Whether this project type uses eye-based stabilization (face, cat, dog).
  bool get _isEyeBasedProject =>
      projectType == "face" || projectType == "cat" || projectType == "dog";

  // Face embedding tracking for identity-based face matching
  int? _currentFaceCount;
  Float32List? _currentEmbedding;
  int? _currentSelectedFaceIndex;

  /// Whether the isolates have run since the photo in hand was started. If they
  /// no longer do, a cancellation has killed them.
  bool _hadIsolates = false;

  // Cached transform-cache settings hash. Invariant for the life of a
  // stabilizer instance (all inputs are set once in [initializeProjectSettings]
  // and don't change per-photo). Computed lazily on first use.
  String? _transformSettingsHashCache;

  // Set to true when _handleFallbackStabilization is used; reset each attempt.
  bool _lastScoreWasEstimated = false;

  final VoidCallback userRanOutOfSpaceCallbackIn;
  final StabilizationSettings? _preloadedSettings;

  FaceStabilizer(
    this.projectId,
    this.userRanOutOfSpaceCallbackIn, {
    StabilizationSettings? settings,
  }) : _preloadedSettings = settings;

  bool _disposed = false;

  /// Releases native resources held by the pose detector.
  /// Must be called when the stabilizer is no longer needed.
  /// Safe to call multiple times (idempotent).
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;

    await _poseDetector?.dispose();
    _poseDetector = null;
  }

  Future<void>? _initFuture;
  bool _ready = false;

  Future<void> init() {
    return _initFuture ??= _doInit().catchError((Object e) {
      // A failed init (for example ModelsNotReadyException before a pose
      // download) must not stick: the next init() after the download retries.
      _initFuture = null;
      throw e;
    });
  }

  Future<void> _doInit() async {
    await initializeProjectSettings();
    _ready = true;
  }

  Future<void> _ensureReady() async {
    if (_ready) return;
    await init();
  }

  Future<void> initializeProjectSettings() async {
    // Use preloaded settings if available, otherwise load from DB
    final settings =
        _preloadedSettings ?? await StabilizationSettings.load(projectId);

    projectType = settings.projectType;
    projectOrientation = settings.projectOrientation;
    resolution = settings.resolution;
    aspectRatio = settings.aspectRatio;
    aspectRatioDecimal = settings.aspectRatioDecimal;
    eyeOffsetX = settings.eyeOffsetX;
    eyeOffsetY = settings.eyeOffsetY;
    backgroundColorBGR = settings.backgroundColorBGR;
    lossless = settings.lossless;

    if (!_isEyeBasedProject) {
      final poseDetector = pose.PoseDetector();
      await poseDetector.initialize(
        mode: pose.PoseMode.boxesAndLandmarks,
        landmarkModel: pose.PoseLandmarkModel.heavy,
        // pose_detection >= 2.0.3 defaults to Metal on iOS, which shifts results.
        performanceConfig: Platform.isIOS
            ? pose.PerformanceConfig.disabled
            : const pose.PerformanceConfig(),
        // Downloaded on demand: read from the verified cache only, never the
        // network. A missing file throws ModelsNotReadyException, which the
        // callers turn into the download prompt (never a failed photo).
        models: ModelService.instance.poseModels(),
      );
      _poseDetector = poseDetector;
    }

    final dims = StabUtils.getOutputDimensions(
      resolution,
      aspectRatio,
      projectOrientation!,
    );
    canvasWidth = dims!.$1;
    canvasHeight = dims.$2;

    _initializeGoalsAndOffsets();
  }

  void _initializeGoalsAndOffsets() {
    final double xAxisCenter = canvasWidth / 2;
    leftEyeXGoal = (xAxisCenter - eyeOffsetX * canvasWidth);
    rightEyeXGoal = (xAxisCenter + eyeOffsetX * canvasWidth);
    eyeDistanceGoal = rightEyeXGoal - leftEyeXGoal;
    bothEyesYGoal = (canvasHeight * eyeOffsetY);
    bodyDistanceGoal = canvasHeight * 0.7;
    pregRightAnkleXGoal = xAxisCenter.toInt();
    pregRightAnkleYGoal = (canvasHeight * 0.85).toInt();
    muscRightHipXGoal = (xAxisCenter - eyeOffsetX * canvasWidth).toInt();
    muscRightHipYGoal = (canvasHeight * 0.8).toInt();
  }

  Future<StabilizationResult> stabilize(
    String rawPhotoPath,
    CancellationToken? token,
    void Function() userRanOutOfSpaceCallback, {
    Rect? targetBoundingBox,
    String? knownFingerprint,
  }) async {
    try {
      token?.throwIfCancelled();
      _hadIsolates = IsolatePool.instance.isInitialized;
      await _ensureReady();

      if (_isEyeBasedProject) {
        return await _stabilizeWithOrientationRetry(
          rawPhotoPath,
          token,
          userRanOutOfSpaceCallback,
          targetBoundingBox: targetBoundingBox,
          knownFingerprint: knownFingerprint,
        );
      } else {
        final result = await _stabilizeSingleAttempt(
          rawPhotoPath,
          rawPhotoPath,
          token,
          userRanOutOfSpaceCallback,
          targetBoundingBox: targetBoundingBox,
        );
        // Non-eye projects (pregnancy, musc) have no orientation retry, so any
        // non-success-non-cancelled result is terminal. Mark the photo failed
        // so the re-check loop and next-session scan do not re-pick it.
        if (!result.success && !result.cancelled) {
          try {
            final String timestamp = path.basenameWithoutExtension(
              rawPhotoPath,
            );
            await DB.instance.setPhotoStabFailed(timestamp, projectId);
            unawaited(
              _emitThumbnailFailure(rawPhotoPath, ThumbnailStatus.stabFailed),
            );
          } catch (markErr) {
            LogService.instance.log(
              '[STAB_ERROR] Failed to mark non-eye photo stabFailed: $markErr',
            );
          }
        }
        return result;
      }
    } on CancelledException {
      LogService.instance.log("Stabilization cancelled");
      return StabilizationResult.cancelled();
    } on ModelsNotReadyException {
      // The models this project needs are not downloaded (or were removed).
      // Not a photo failure: the photo stays unstabilized and the caller
      // asks for the download.
      rethrow;
    } catch (e, stackTrace) {
      LogService.instance.log(
        '[STAB_ERROR] projectId=$projectId '
        'photo=${path.basename(rawPhotoPath)} '
        'phase=stabilize_entry '
        'error=${e.runtimeType}: $e\n$stackTrace',
      );
      // The turned photos are files too.
      if (isDiskFull(e)) {
        userRanOutOfSpaceCallbackIn();
        return StabilizationResult.cancelled();
      }
      try {
        final String timestamp = path.basenameWithoutExtension(rawPhotoPath);
        await DB.instance.setPhotoStabFailed(timestamp, projectId);
        unawaited(
          _emitThumbnailFailure(rawPhotoPath, ThumbnailStatus.stabFailed),
        );
      } catch (markErr) {
        LogService.instance.log(
          '[STAB_ERROR] Failed to mark photo stabFailed: $markErr',
        );
      }
      return StabilizationResult(success: false);
    } finally {
      await IsolatePool.instance.clearMatCache();
      _lastCvBytes = null;
      _lastRawFaces = null;
      _lastDetectedFaceLikes = null;
      _currentSelectedFaceIndex = null;
    }
  }

  /// Tries to stabilize an eye-based project by attempting multiple orientations:
  /// original, flipped, counter-clockwise rotation, clockwise rotation.
  /// Returns the first successful result, or StabilizationResult(success: false) if all fail.
  /// Transforms [originalPath] using [transformFn], runs a stabilization attempt,
  /// and registers the temp file in [tempFiles] for cleanup.
  /// Returns the result if success or cancelled; returns null to continue retrying.
  Future<StabilizationResult?> _tryTransformedAttempt(
    String originalPath,
    CancellationToken? token,
    void Function() userRanOutOfSpaceCallback,
    Uint8List? preDecodedBytes,
    List<String> tempFiles,
    Future<File> Function(String, {Uint8List? preDecodedBytes}) transformFn,
  ) async {
    token?.throwIfCancelled();
    final File transformed = await transformFn(
      originalPath,
      preDecodedBytes: preDecodedBytes,
    );
    tempFiles.add(transformed.path);
    final result = await _stabilizeSingleAttempt(
      transformed.path,
      originalPath,
      token,
      userRanOutOfSpaceCallback,
      targetBoundingBox: null,
    );
    if (result.success || result.cancelled) return result;
    return null;
  }

  /// Looks up a cached detection for [originalPath] and, on hit, stabilizes
  /// directly using the cached faces and winning orientation. Returns the
  /// stabilization result on hit, or `null` when there was no usable cache
  /// entry (so the caller falls through to the retry loop).
  ///
  /// Side effects: increments [cacheHits]/[noFacesSentinelHits], registers any
  /// transformed temp file in [tempFiles], and on `no_faces` sentinels marks
  /// the photo via `setPhotoNoFacesFound` and emits a thumbnail-failure event.
  Future<StabilizationResult?> _tryCachedAttempt(
    String originalPath,
    String timestamp,
    String fingerprint,
    Uint8List? preDecodedBytes,
    CancellationToken? token,
    void Function() userRanOutOfSpaceCallback,
    List<String> tempFiles,
  ) async {
    final cached = await DB.instance.getFaceDetectionCache(
      timestamp,
      projectId,
      StabUtils.detectorModelVersionForProjectType(projectType),
      fingerprint,
    );
    if (cached == null) return null;

    if (cached.isNoFaces) {
      LogService.instance.log(
        '[cache] $timestamp: HIT no_faces (skipped 4 orientation attempts)',
      );
      noFacesSentinelHits++;
      cacheHits++;
      estimatedTimeSavedMs += 600;
      await DB.instance.setPhotoNoFacesFound(timestamp, projectId);
      unawaited(
        _emitThumbnailFailure(originalPath, ThumbnailStatus.noFacesFound),
      );
      return StabilizationResult(success: false);
    }

    final List<FaceLike> preloaded = cached.faces
        .map(
          (f) => FaceLike(
            boundingBox: f.boundingBox,
            leftEye: f.leftEye,
            rightEye: f.rightEye,
          ),
        )
        .toList();

    if (projectType == 'face' &&
        preloaded.length > 1 &&
        !_isValidSelectedFaceIndex(
          cached.selectedFaceIndex,
          preloaded.length,
        )) {
      LogService.instance.log(
        '[cache] $timestamp: multi-face HIT missing selected face index, '
        'ignoring cache',
      );
      return null;
    }

    if (cached.orientation == 'original') {
      LogService.instance.log(
        '[cache] $timestamp: HIT orientation=original'
        ' faces=${preloaded.length} (skipped detection)',
      );
      cacheHits++;
      estimatedTimeSavedMs += 150;
      return await _stabilizeSingleAttempt(
        originalPath,
        originalPath,
        token,
        userRanOutOfSpaceCallback,
        preloadedFaces: preloaded,
        preselectedFaceIndex: cached.selectedFaceIndex,
      );
    }

    final Future<File> Function(String, {Uint8List? preDecodedBytes})
    transformFn;
    final int hitTimeSavedMs;
    switch (cached.orientation) {
      case 'flipped':
        transformFn = StabUtils.flipImageHorizontally;
        hitTimeSavedMs = 300;
      case 'ccw':
        transformFn = StabUtils.rotateImageCounterClockwise;
        hitTimeSavedMs = 450;
      case 'cw':
        transformFn = StabUtils.rotateImageClockwise;
        hitTimeSavedMs = 600;
      default:
        LogService.instance.log(
          '[cache] $timestamp: unknown cached orientation'
          ' "${cached.orientation}", ignoring cache',
        );
        return null;
    }

    LogService.instance.log(
      '[cache] $timestamp: HIT orientation=${cached.orientation}'
      ' faces=${preloaded.length} (skipped detection + retries)',
    );
    cacheHits++;
    estimatedTimeSavedMs += hitTimeSavedMs;
    final File transformed = await transformFn(
      originalPath,
      preDecodedBytes: preDecodedBytes,
    );
    tempFiles.add(transformed.path);
    return await _stabilizeSingleAttempt(
      transformed.path,
      originalPath,
      token,
      userRanOutOfSpaceCallback,
      preloadedFaces: preloaded,
      preselectedFaceIndex: cached.selectedFaceIndex,
    );
  }

  bool _isValidSelectedFaceIndex(int? selectedFaceIndex, int faceCount) {
    return selectedFaceIndex != null &&
        selectedFaceIndex >= 0 &&
        selectedFaceIndex < faceCount;
  }

  /// Concurrency-safe transform-cache fast path.
  ///
  /// Returns a successful [StabilizationResult] when the transform cache has a
  /// valid entry for this photo (the warp runs and the stabilized output is
  /// saved). Returns `null` on a cache miss or any ineligibility (unsupported
  /// project type, missing fingerprint, invalid hit, render failure).
  ///
  /// Unlike [stabilize], this method does **not** read or write the per-photo
  /// instance fields on [FaceStabilizer] (`_lastRawFaces`, `_currentFaceCount`,
  /// `_currentEmbedding`, etc.), so multiple calls may run concurrently on a
  /// shared instance. Callers MUST fall through to [stabilize] on a null
  /// result; the slow path is the one that runs detection and mutates state.
  Future<StabilizationResult?> tryTransformCacheFastPath(
    String rawPhotoPath,
    CancellationToken? token, {
    String? knownFingerprint,
  }) async {
    if (!faceDetectionCacheEnabled) return null;
    await _ensureReady();
    if (!_supportsTransformCache) return null;

    token?.throwIfCancelled();

    final timestamp = path.basenameWithoutExtension(rawPhotoPath);

    String? fingerprint = knownFingerprint;
    if (fingerprint == null || fingerprint.isEmpty) {
      fingerprint = await StabUtils.resolvePhotoFingerprint(
        timestamp: timestamp,
        projectId: projectId,
        rawPhotoPath: rawPhotoPath,
      );
      if (fingerprint == null) return null;
    }

    // Don't pre-decode here: on a miss, the bytes get discarded and phase 2
    // re-decodes. _tryTransformCacheAttempt already decodes on hit when the
    // pre-decoded bytes are null, so passing null costs nothing on hits.
    final tempFiles = <String>[];
    try {
      return await _tryTransformCacheAttempt(
        rawPhotoPath,
        timestamp,
        fingerprint,
        null,
        token,
        tempFiles,
      );
    } on CancelledException {
      rethrow;
    } catch (e) {
      LogService.instance.log(
        '[transform-cache] $timestamp: fast path error: $e',
      );
      return null;
    } finally {
      for (final p in tempFiles) {
        try {
          await File(p).delete();
        } catch (_) {}
      }
    }
  }

  Future<StabilizationResult> _stabilizeWithOrientationRetry(
    String originalPath,
    CancellationToken? token,
    void Function() userRanOutOfSpaceCallback, {
    Rect? targetBoundingBox,
    String? knownFingerprint,
  }) async {
    // Pre-decode on main thread so the isolate receives cv-compatible bytes
    // (avoids crash for TIFF/JP2 on Apple where cv.imdecode segfaults).
    final Uint8List? preDecodedBytes =
        FormatDecodeUtils.needsConversion(path.extension(originalPath))
        ? await FormatDecodeUtils.loadCvCompatibleBytes(originalPath)
        : null;

    final String timestamp = path.basenameWithoutExtension(originalPath);
    final tempFiles = <String>[];

    // Reset per-photo detection state so stale values from the prior photo
    // never leak into cache write or embedding matching for this photo.
    _lastRawFaces = null;
    _lastCvBytes = null;
    _lastDetectedFaceLikes = null;
    _currentFaceCount = null;
    _currentEmbedding = null;
    _currentSelectedFaceIndex = null;

    // ── Cache read/write (skipped when targetBoundingBox is set: bbox coords
    // are orientation-specific and don't survive transforms) ──────────────────
    final bool cacheEnabled =
        faceDetectionCacheEnabled && targetBoundingBox == null;

    // One fingerprint keys everything written or read for this photo: the
    // face cache, the transform cache and a hand-picked face. The service
    // passes the stored value as knownFingerprint; callers without it (the
    // "stabilize on a different face" page) resolve the same stored value
    // here, so a pick lands in the row the next full run looks up (#35).
    String? fingerprint;
    if (cacheEnabled || targetBoundingBox != null) {
      fingerprint = (knownFingerprint != null && knownFingerprint.isNotEmpty)
          ? knownFingerprint
          : await StabUtils.resolvePhotoFingerprint(
              timestamp: timestamp,
              projectId: projectId,
              rawPhotoPath: originalPath,
            );
    }

    try {
      if (cacheEnabled && fingerprint != null) {
        final transformCachedResult = await _tryTransformCacheAttempt(
          originalPath,
          timestamp,
          fingerprint,
          preDecodedBytes,
          token,
          tempFiles,
        );
        if (transformCachedResult != null) return transformCachedResult;

        final cachedResult = await _tryCachedAttempt(
          originalPath,
          timestamp,
          fingerprint,
          preDecodedBytes,
          token,
          userRanOutOfSpaceCallback,
          tempFiles,
        );
        if (cachedResult != null) return cachedResult;
      }

      // ── Normal orientation-retry loop (cache miss or cache disabled) ────────
      cacheMisses++;
      // Attempt 1: original image, pass targetBoundingBox (it references original coords)
      token?.throwIfCancelled();
      final result1 = await _stabilizeSingleAttempt(
        originalPath,
        originalPath,
        token,
        userRanOutOfSpaceCallback,
        targetBoundingBox: targetBoundingBox,
      );
      if (result1.success) {
        if (targetBoundingBox != null && fingerprint != null) {
          final cleared = await _clearTransformCacheForFingerprint(
            timestamp: timestamp,
            fingerprint: fingerprint,
            reason: 'target-face save',
          );
          if (cleared) {
            // Persist the selected face index to the detection cache so that
            // re-stabilization at any resolution always picks the correct face.
            // No transform cache entry here; the algorithm should re-run fresh
            // at the actual canvas size rather than scaling a stored transform.
            await _writeFacesToCache(timestamp, fingerprint, 'original');
          }
        }
        if (cacheEnabled && fingerprint != null) {
          await _writeFacesToCache(timestamp, fingerprint, 'original');
          await _writeTransformToCache(
            timestamp: timestamp,
            fingerprint: fingerprint,
            sourceOrientation: 'original',
            result: result1,
          );
        }
        return result1;
      }
      if (result1.cancelled) return result1;

      // Attempts 2-4: transformed variants (bounding box not meaningful after transform)
      final orientationNames = ['flipped', 'ccw', 'cw'];
      final transformFns = [
        StabUtils.flipImageHorizontally,
        StabUtils.rotateImageCounterClockwise,
        StabUtils.rotateImageClockwise,
      ];
      for (int i = 0; i < transformFns.length; i++) {
        final r = await _tryTransformedAttempt(
          originalPath,
          token,
          userRanOutOfSpaceCallback,
          preDecodedBytes,
          tempFiles,
          transformFns[i],
        );
        if (r != null) {
          if (r.cancelled) return r;
          if (r.success && targetBoundingBox != null && fingerprint != null) {
            await _clearTransformCacheForFingerprint(
              timestamp: timestamp,
              fingerprint: fingerprint,
              reason: 'target-face save',
            );
          }
          if (r.success && cacheEnabled && fingerprint != null) {
            await _writeFacesToCache(
              timestamp,
              fingerprint,
              orientationNames[i],
            );
            await _writeTransformToCache(
              timestamp: timestamp,
              fingerprint: fingerprint,
              sourceOrientation: orientationNames[i],
              result: r,
            );
          }
          return r;
        }
      }

      // All orientations failed: write no_faces sentinel
      if (cacheEnabled && fingerprint != null) {
        try {
          await DB.instance.writeNoFacesSentinel(
            timestamp,
            projectId,
            StabUtils.detectorModelVersionForProjectType(projectType),
            fingerprint,
          );
          LogService.instance.log(
            '[cache] $timestamp: MISS → no_faces (wrote sentinel)',
          );
        } catch (e) {
          LogService.instance.log(
            '[cache] $timestamp: write sentinel error: $e',
          );
        }
      }

      await DB.instance.setPhotoNoFacesFound(timestamp, projectId);
      unawaited(
        _emitThumbnailFailure(originalPath, ThumbnailStatus.noFacesFound),
      );
      return StabilizationResult(success: false);
    } finally {
      for (final p in tempFiles) {
        try {
          await File(p).delete();
        } catch (_) {}
      }
    }
  }

  /// Converts [_lastDetectedFaceLikes] to the row format expected by
  /// [DB.instance.writeFaceDetectionCache] and writes to cache. No-op if
  /// no faces are recorded (writeFaceDetectionCache rejects empty lists).
  Future<void> _writeFacesToCache(
    String timestamp,
    String fingerprint,
    String orientation,
  ) async {
    try {
      final faces = _lastDetectedFaceLikes;
      if (faces == null || faces.isEmpty) {
        LogService.instance.log(
          '[cache] $timestamp: skip write, detected faces unavailable',
        );
        return;
      }
      int? selectedFaceIndex = _currentSelectedFaceIndex;
      if (!_isValidSelectedFaceIndex(selectedFaceIndex, faces.length)) {
        selectedFaceIndex = faces.length == 1 ? 0 : null;
      }
      final faceRows = faces.map((face) {
        return <String, Object?>{
          'boundingBoxLeft': face.boundingBox.left,
          'boundingBoxTop': face.boundingBox.top,
          'boundingBoxRight': face.boundingBox.right,
          'boundingBoxBottom': face.boundingBox.bottom,
          'leftEyeX': face.leftEye?.x,
          'leftEyeY': face.leftEye?.y,
          'rightEyeX': face.rightEye?.x,
          'rightEyeY': face.rightEye?.y,
        };
      }).toList();
      await DB.instance.writeFaceDetectionCache(
        timestamp,
        projectId,
        orientation,
        faceRows,
        StabUtils.detectorModelVersionForProjectType(projectType),
        fingerprint,
        selectedFaceIndex: selectedFaceIndex,
      );
      LogService.instance.log(
        '[cache] $timestamp: MISS → orientation=$orientation'
        ' faces=${faceRows.length} selected=$selectedFaceIndex'
        ' (wrote to cache)',
      );
    } catch (e) {
      LogService.instance.log('[cache] $timestamp: write cache error: $e');
    }
  }

  Future<StabilizationResult?> _tryTransformCacheAttempt(
    String originalPath,
    String timestamp,
    String fingerprint,
    Uint8List? preDecodedBytes,
    CancellationToken? token,
    List<String> tempFiles,
  ) async {
    if (!_supportsTransformCache) return null;

    // Manual override takes precedence; survives settings changes.
    TransformCacheEntry? hit;
    bool legacyManualHit = false;
    final manualCacheKey = _buildManualTransformCacheKey(
      fingerprint: fingerprint,
    );
    final manualHit = await DB.instance.getTransformCache(manualCacheKey);
    final legacyManual = manualHit == null
        ? await DB.instance.getTransformCache(
            _buildManualTransformCacheKey(
              fingerprint: fingerprint,
              legacy: true,
            ),
          )
        : null;
    if (manualHit != null && _isValidTransformCacheHit(manualHit)) {
      hit = manualHit;
    } else if (legacyManual != null &&
        _isValidTransformCacheHit(legacyManual)) {
      // A row written before re-projection existed. Its key encodes the eye
      // offsets and aspect ratio, so it is only found while those are still
      // what it was saved with.
      hit = legacyManual;
      legacyManualHit = true;
    } else {
      final settingsHash = _buildTransformSettingsHash();
      final autoCacheKey = _buildTransformCacheKey(
        fingerprint: fingerprint,
        settingsHash: settingsHash,
      );
      final autoHit = await DB.instance.getTransformCache(autoCacheKey);
      if (autoHit != null && _isValidTransformCacheHit(autoHit)) {
        hit = autoHit;
      }
    }

    if (hit == null) {
      transformCacheMisses++;
      return null;
    }

    try {
      final double renderTx;
      final double renderTy;
      final double renderRot;
      final double renderSf;
      if (hit.scope == TransformCacheKey.manualScope) {
        // A manual row is re-projected from the eye offsets and canvas it was
        // saved under onto the current ones. A legacy row carries no eye
        // offsets; its key only matched because the current ones are what it
        // was saved with. Under unchanged settings this is the saved edit.
        final reprojected = ManualTransformReprojection.reproject(
          rotationDegrees: hit.rotationDegrees,
          scaleFactor: hit.scaleFactor,
          translateX: hit.translateX,
          translateY: hit.translateY,
          savedCanvasWidth: hit.canvasWidth,
          savedCanvasHeight: hit.canvasHeight,
          savedEyeOffsetX: hit.eyeOffsetX ?? eyeOffsetX,
          savedEyeOffsetY: hit.eyeOffsetY ?? eyeOffsetY,
          canvasWidth: canvasWidth,
          canvasHeight: canvasHeight,
          eyeOffsetX: eyeOffsetX,
          eyeOffsetY: eyeOffsetY,
        );
        if (reprojected == null) {
          transformCacheMisses++;
          LogService.instance.log(
            '[transform-cache] $timestamp: manual HIT rejected, cannot '
            're-project from ${hit.canvasWidth}x${hit.canvasHeight} '
            'offsets (${hit.eyeOffsetX}, ${hit.eyeOffsetY}) to '
            '${canvasWidth}x$canvasHeight offsets ($eyeOffsetX, $eyeOffsetY)',
          );
          return null;
        }
        renderTx = reprojected.translateX;
        renderTy = reprojected.translateY;
        renderRot = reprojected.rotationDegrees;
        renderSf = reprojected.scaleFactor;
      } else {
        renderTx = hit.translateX;
        renderTy = hit.translateY;
        renderRot = hit.rotationDegrees;
        renderSf = hit.scaleFactor;
      }

      token?.throwIfCancelled();
      final baseBytes =
          preDecodedBytes ??
          await FormatDecodeUtils.loadCvCompatibleBytes(originalPath);
      if (baseBytes == null) {
        transformCacheRenderFailures++;
        return null;
      }

      token?.throwIfCancelled();
      final orientedBytes = await _loadTransformCacheSourceBytes(
        originalPath: originalPath,
        originalBytes: baseBytes,
        sourceOrientation: hit.sourceOrientation,
        tempFiles: tempFiles,
      );
      if (orientedBytes == null) {
        transformCacheRenderFailures++;
        return null;
      }

      token?.throwIfCancelled();
      final srcId = '$timestamp:${hit.sourceOrientation}:transform-cache';
      final imageBytesStabilized =
          await StabUtils.generateStabilizedImageBytesCVAsync(
            orientedBytes,
            renderRot,
            renderSf,
            renderTx,
            renderTy,
            canvasWidth,
            canvasHeight,
            token: token,
            srcId: srcId,
            backgroundColorBGR: backgroundColorBGR,
            preserveBitDepth: lossless,
          );
      if (imageBytesStabilized == null) {
        transformCacheRenderFailures++;
        return null;
      }

      final stabilizedPhotoPath = await StabUtils.getStabilizedImagePath(
        originalPath,
        projectId,
        projectOrientation,
      );

      token?.throwIfCancelled();
      final (success, savedBytes) = await saveStabilizedImage(
        imageBytesStabilized,
        originalPath,
        stabilizedPhotoPath,
        hit.finalScore ?? 0.0,
        translateX: renderTx,
        translateY: renderTy,
        rotationDegrees: renderRot,
        scaleFactor: renderSf,
      );
      if (!success) {
        transformCacheRenderFailures++;
        return StabilizationResult(success: false);
      }

      if (legacyManualHit) {
        await _rekeyLegacyManualRow(hit, timestamp: timestamp);
      }

      unawaited(
        createStabThumbnail(
          path.setExtension(stabilizedPhotoPath, '.png'),
          imageBytes: savedBytes,
        ),
      );

      transformCacheHits++;
      final bool reprojected =
          hit.scope == TransformCacheKey.manualScope &&
          (hit.canvasWidth != canvasWidth ||
              hit.canvasHeight != canvasHeight ||
              (hit.eyeOffsetX ?? eyeOffsetX) != eyeOffsetX ||
              (hit.eyeOffsetY ?? eyeOffsetY) != eyeOffsetY);
      final String detail = reprojected
          ? 're-projected manual transform: tx=$renderTx ty=$renderTy '
                'rot=$renderRot sc=$renderSf'
          : 'rendered final transform';
      LogService.instance.log(
        '[transform-cache] $timestamp: HIT scope=${hit.scope} '
        'orientation=${hit.sourceOrientation} ($detail)',
      );

      return StabilizationResult(
        success: true,
        preScore: hit.preScore,
        twoPassScore: hit.rotationPassScore,
        threePassScore: hit.scalePassScore,
        fourPassScore: hit.translationPassScore,
        finalScore: hit.finalScore,
        finalEyeDeltaY: hit.finalEyeDeltaY,
        finalEyeDistance: hit.finalEyeDistance,
        goalEyeDistance: hit.goalEyeDistance,
        translateX: renderTx,
        translateY: renderTy,
        rotationDegrees: renderRot,
        scaleFactor: renderSf,
      );
    } on CancelledException {
      rethrow;
    } catch (e) {
      transformCacheRenderFailures++;
      LogService.instance.log('[transform-cache] $timestamp: render error: $e');
      return null;
    }
  }

  /// Writes a manual row found under its 2.7.0/2.8.0 key again under the
  /// current key, with the eye offsets it was saved with (the current ones,
  /// since the legacy key encodes them), so the next settings change finds
  /// it and re-projects it. Best effort: the legacy row stays and keeps
  /// working under unchanged settings if this fails.
  Future<void> _rekeyLegacyManualRow(
    TransformCacheEntry hit, {
    required String timestamp,
  }) async {
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      await DB.instance.writeTransformCache(
        hit.copyWith(
          cacheKey: _buildManualTransformCacheKey(fingerprint: hit.fingerprint),
          settingsHash: _buildManualReuseHash(),
          eyeOffsetX: eyeOffsetX,
          eyeOffsetY: eyeOffsetY,
          createdAt: now,
          updatedAt: now,
        ),
      );
      LogService.instance.log(
        '[transform-cache] $timestamp: re-keyed legacy manual row '
        'under the re-projection key',
      );
    } catch (e) {
      LogService.instance.log(
        '[transform-cache] $timestamp: re-keying legacy manual row failed: $e',
      );
    }
  }

  bool _isValidTransformCacheHit(TransformCacheEntry hit) {
    final isManual = hit.scope == TransformCacheKey.manualScope;

    if (!isManual) {
      // Auto entries: reject multi-face photos because the selected face can
      // shift as new embedding references are added.
      if (hit.faceCount != 1) return false;
      if (hit.scope != TransformCacheKey.defaultScope) return false;
      // Auto entries must match canvas exactly (settingsHash already encodes dims).
      if (hit.canvasWidth != canvasWidth || hit.canvasHeight != canvasHeight) {
        return false;
      }
    }
    // Manual entries: canvas dims and eye offsets may differ from the current
    // ones; the render path re-projects them (ManualTransformReprojection).
    // No canvas-dim check here.

    if (hit.projectId != projectId) return false;
    if (hit.projectType != projectType) return false;
    if (hit.modelVersion !=
        StabUtils.detectorModelVersionForProjectType(projectType)) {
      return false;
    }
    if (hit.transformAlgorithmVersion !=
        TransformCacheKey.transformAlgorithmVersion) {
      return false;
    }
    if (hit.isEstimated) return false;
    if (!const {
      'original',
      'flipped',
      'ccw',
      'cw',
    }.contains(hit.sourceOrientation)) {
      return false;
    }
    return hit.translateX.isFinite &&
        hit.translateY.isFinite &&
        hit.rotationDegrees.isFinite &&
        hit.scaleFactor.isFinite;
  }

  Future<Uint8List?> _loadTransformCacheSourceBytes({
    required String originalPath,
    required Uint8List originalBytes,
    required String sourceOrientation,
    required List<String> tempFiles,
  }) async {
    if (sourceOrientation == 'original') return originalBytes;

    final Future<File> Function(String, {Uint8List? preDecodedBytes})
    transformFn;
    switch (sourceOrientation) {
      case 'flipped':
        transformFn = StabUtils.flipImageHorizontally;
      case 'ccw':
        transformFn = StabUtils.rotateImageCounterClockwise;
      case 'cw':
        transformFn = StabUtils.rotateImageClockwise;
      default:
        return null;
    }

    final transformed = await transformFn(
      originalPath,
      preDecodedBytes: originalBytes,
    );
    tempFiles.add(transformed.path);
    return transformed.readAsBytes();
  }

  bool get _supportsTransformCache => projectType == 'face';

  String _buildTransformSettingsHash() {
    return _transformSettingsHashCache ??= TransformCacheKey.buildSettingsHash(
      settings: StabilizationSettings(
        projectOrientation: projectOrientation!,
        resolution: resolution,
        aspectRatio: aspectRatio,
        aspectRatioDecimal:
            aspectRatioDecimal ??
            StabUtils.getAspectRatioAsDecimal(aspectRatio) ??
            (16 / 9),
        eyeOffsetX: eyeOffsetX,
        eyeOffsetY: eyeOffsetY,
        projectType: projectType,
        backgroundColorBGR: backgroundColorBGR,
        lossless: lossless,
      ),
      canvasWidth: canvasWidth,
      canvasHeight: canvasHeight,
    );
  }

  String _buildTransformCacheKey({
    required String fingerprint,
    required String settingsHash,
  }) {
    return TransformCacheKey.buildCacheKey(
      projectId: projectId,
      fingerprint: fingerprint,
      projectType: projectType,
      modelVersion: StabUtils.detectorModelVersionForProjectType(projectType),
      settingsHash: settingsHash,
    );
  }

  // Manual entries key on the project orientation only, not the full
  // settings hash: a change of eye position, aspect ratio or resolution does
  // not invalidate them, it re-projects them (ManualTransformReprojection) at
  // render time. [legacy] builds the key rows carried from 2.7.0 and 2.8.0
  // were written under, which also encoded the aspect ratio and eye offsets.
  String _buildManualTransformCacheKey({
    required String fingerprint,
    bool legacy = false,
  }) {
    return TransformCacheKey.buildCacheKey(
      projectId: projectId,
      fingerprint: fingerprint,
      projectType: projectType,
      modelVersion: StabUtils.detectorModelVersionForProjectType(projectType),
      settingsHash: legacy
          ? _buildLegacyManualReuseHash()
          : _buildManualReuseHash(),
      scope: TransformCacheKey.manualScope,
    );
  }

  String _buildManualReuseHash() => TransformCacheKey.buildManualReuseHash(
    projectOrientation: projectOrientation!,
  );

  String _buildLegacyManualReuseHash() =>
      TransformCacheKey.buildLegacyManualReuseHash(
        aspectRatio: aspectRatio,
        eyeOffsetX: eyeOffsetX,
        eyeOffsetY: eyeOffsetY,
        projectOrientation: projectOrientation!,
      );

  bool _hasFiniteTransform(StabilizationResult result) {
    final values = [
      result.translateX,
      result.translateY,
      result.rotationDegrees,
      result.scaleFactor,
    ];
    return values.every((value) => value != null && value.isFinite);
  }

  Future<void> _writeTransformToCache({
    required String timestamp,
    required String fingerprint,
    required String sourceOrientation,
    required StabilizationResult result,
    bool isManual = false,
  }) async {
    if (!_supportsTransformCache) return;
    if (!result.success || result.cancelled || result.isEstimated) return;
    if (!_hasFiniteTransform(result)) return;
    if (!const {
      'original',
      'flipped',
      'ccw',
      'cw',
    }.contains(sourceOrientation)) {
      return;
    }

    try {
      final String scope;
      final String settingsHash;
      final String cacheKey;
      if (isManual) {
        scope = TransformCacheKey.manualScope;
        settingsHash = _buildManualReuseHash();
        cacheKey = _buildManualTransformCacheKey(fingerprint: fingerprint);
      } else {
        scope = TransformCacheKey.defaultScope;
        settingsHash = _buildTransformSettingsHash();
        cacheKey = _buildTransformCacheKey(
          fingerprint: fingerprint,
          settingsHash: settingsHash,
        );
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      final faceCount = _currentFaceCount;
      int? selectedFaceIndex = _currentSelectedFaceIndex;
      if (faceCount != null) {
        if (!_isValidSelectedFaceIndex(selectedFaceIndex, faceCount)) {
          selectedFaceIndex = faceCount == 1 ? 0 : null;
        }
      } else {
        selectedFaceIndex = null;
      }

      await DB.instance.writeTransformCache(
        TransformCacheEntry(
          cacheKey: cacheKey,
          projectId: projectId,
          fingerprint: fingerprint,
          projectType: projectType,
          modelVersion: StabUtils.detectorModelVersionForProjectType(
            projectType,
          ),
          transformAlgorithmVersion:
              TransformCacheKey.transformAlgorithmVersion,
          settingsHash: settingsHash,
          scope: scope,
          sourceOrientation: sourceOrientation,
          selectedFaceIndex: selectedFaceIndex,
          faceCount: faceCount,
          canvasWidth: canvasWidth,
          canvasHeight: canvasHeight,
          eyeOffsetX: eyeOffsetX,
          eyeOffsetY: eyeOffsetY,
          translateX: result.translateX!,
          translateY: result.translateY!,
          rotationDegrees: result.rotationDegrees!,
          scaleFactor: result.scaleFactor!,
          finalScore: result.finalScore,
          finalEyeDeltaY: result.finalEyeDeltaY,
          finalEyeDistance: result.finalEyeDistance,
          goalEyeDistance: result.goalEyeDistance,
          preScore: result.preScore,
          rotationPassScore: result.twoPassScore,
          scalePassScore: result.threePassScore,
          translationPassScore: result.fourPassScore,
          exampleTimestamp: timestamp,
          createdAt: now,
          updatedAt: now,
        ),
      );
      LogService.instance.log(
        '[transform-cache] $timestamp: MISS -> scope=$scope '
        'orientation=$sourceOrientation selected=$selectedFaceIndex '
        '(wrote transform)',
      );
    } catch (e) {
      LogService.instance.log(
        '[transform-cache] $timestamp: write transform error: $e',
      );
    }
  }

  /// Called by the manual stabilization page after the user saves a hand-tuned
  /// transform. Clears any auto transform cache entry for this photo and writes
  /// a scope='manual' entry so the user's work survives future re-stabilization
  /// triggered by settings changes.
  Future<void> persistManualTransform({
    required String rawPhotoPath,
    required String timestamp,
    required double translateX,
    required double translateY,
    required double rotationDegrees,
    required double scaleFactor,
  }) async {
    if (!_supportsTransformCache) return;
    try {
      final fingerprint = await StabUtils.resolvePhotoFingerprint(
        timestamp: timestamp,
        projectId: projectId,
        rawPhotoPath: rawPhotoPath,
      );
      if (fingerprint == null) {
        LogService.instance.log(
          '[transform-cache] $timestamp: manual save skipped, no fingerprint',
        );
        return;
      }
      final cacheKey = _buildManualTransformCacheKey(fingerprint: fingerprint);
      final now = DateTime.now().millisecondsSinceEpoch;
      // Write the manual entry first. If this throws, nothing has been cleared
      // yet and the previous cache state is fully preserved.
      await DB.instance.writeTransformCache(
        TransformCacheEntry(
          cacheKey: cacheKey,
          projectId: projectId,
          fingerprint: fingerprint,
          projectType: projectType,
          modelVersion: StabUtils.detectorModelVersionForProjectType(
            projectType,
          ),
          transformAlgorithmVersion:
              TransformCacheKey.transformAlgorithmVersion,
          settingsHash: _buildManualReuseHash(),
          scope: TransformCacheKey.manualScope,
          sourceOrientation: 'original',
          selectedFaceIndex: null,
          faceCount: null,
          canvasWidth: canvasWidth,
          canvasHeight: canvasHeight,
          eyeOffsetX: eyeOffsetX,
          eyeOffsetY: eyeOffsetY,
          translateX: translateX,
          translateY: translateY,
          rotationDegrees: rotationDegrees,
          scaleFactor: scaleFactor,
          finalScore: null,
          finalEyeDeltaY: null,
          finalEyeDistance: null,
          goalEyeDistance: null,
          preScore: null,
          rotationPassScore: null,
          scalePassScore: null,
          translationPassScore: null,
          exampleTimestamp: timestamp,
          createdAt: now,
          updatedAt: now,
        ),
      );
      // Write succeeded; now remove the stale auto entry. If this throws,
      // both entries exist but the manual entry takes precedence in
      // _tryTransformCacheAttempt, so the state is still correct.
      await DB.instance.clearTransformCacheForFingerprint(
        projectId,
        fingerprint,
        scope: TransformCacheKey.defaultScope,
      );
      LogService.instance.log(
        '[transform-cache] $timestamp: wrote manual override '
        'tx=$translateX ty=$translateY rot=$rotationDegrees sc=$scaleFactor',
      );
    } catch (e) {
      LogService.instance.log(
        '[transform-cache] $timestamp: persistManualTransform failed: $e',
      );
    }
  }

  /// Clears every transform cache entry for [fingerprint]. Returns whether
  /// the clear went through.
  Future<bool> _clearTransformCacheForFingerprint({
    required String timestamp,
    required String fingerprint,
    required String reason,
  }) async {
    try {
      // Clear all scopes (auto + manual) so a prior manual-slider override
      // cannot shadow a new face selection via stab-on-diff-face.
      await DB.instance.clearTransformCacheForFingerprint(
        projectId,
        fingerprint,
        scope: null,
      );
      LogService.instance.log(
        '[transform-cache] $timestamp: cleared all transform cache entries '
        'after $reason',
      );
      return true;
    } catch (e) {
      LogService.instance.log(
        '[transform-cache] $timestamp: clear after $reason failed: $e',
      );
      return false;
    }
  }

  /// Processes a single image attempt. [inputPath] is the image to process
  /// (may be flipped/rotated). [originalPath] is the canonical source path
  /// used for output naming and DB lookups.
  Future<StabilizationResult> _stabilizeSingleAttempt(
    String inputPath,
    String originalPath,
    CancellationToken? token,
    void Function() userRanOutOfSpaceCallback, {
    Rect? targetBoundingBox,
    List<FaceLike>? preloadedFaces,
    int? preselectedFaceIndex,
  }) async {
    _lastScoreWasEstimated = false;
    final String srcId = path.basenameWithoutExtension(originalPath);

    double? rotationDegrees, scaleFactor, translateX, translateY;

    token?.throwIfCancelled();
    final Uint8List? srcBytes = await FormatDecodeUtils.loadCvCompatibleBytes(
      inputPath,
    );
    if (srcBytes == null) return StabilizationResult(success: false);

    token?.throwIfCancelled();
    // Face projects run the initial pass as a raw Mat (see the warp branch
    // below). For those, decode the source once on the sticky warp worker —
    // caching it under srcId AND returning its dimensions — so the initial
    // warp reuses that Mat (useCachedSrc) instead of decoding the source a
    // second time just to read dimensions. Other project types keep the
    // standalone dimensions decode.
    final bool useRawInitialPass =
        projectType == "face" && IsolatePool.instance.isInitialized;
    // A run elsewhere may have started them since.
    if (useRawInitialPass) _hadIsolates = true;
    final (int, int)? dims;
    if (useRawInitialPass) {
      dims = await StabUtils.prepareSourceMatAndGetDims(
        srcBytes,
        srcId,
        preserveBitDepth: lossless,
      );
    } else {
      dims = await StabUtils.getImageDimensionsFromBytesAsync(
        srcBytes,
        token: token,
      );
    }
    if (dims == null) return StabilizationResult(success: false);
    final (int imgWidth, int imgHeight) = dims;

    token?.throwIfCancelled();
    (scaleFactor, rotationDegrees) = await _calculateRotationAndScale(
      originalPath,
      imgWidth,
      imgHeight,
      targetBoundingBox,
      userRanOutOfSpaceCallback,
      cvBytes: srcBytes,
      preloadedFaces: preloadedFaces,
      preselectedFaceIndex: preselectedFaceIndex,
    );
    if (rotationDegrees == null || scaleFactor == null) {
      return StabilizationResult(success: false);
    }

    (translateX, translateY) = _calculateTranslateData(
      scaleFactor,
      rotationDegrees,
      imgWidth,
      imgHeight,
    );
    if (translateX == null || translateY == null) {
      return StabilizationResult(success: false);
    }

    if (projectType == "musc") translateY = 0;

    token?.throwIfCancelled();
    // Face projects generate the initial pass as raw Mat bytes (like the
    // refinement passes) so the warp output skips a PNG encode/decode
    // round-trip on its way to face detection; PNG encoding happens only when
    // bytes are saved. Cat/dog detectors can't consume raw Mats, and non-eye
    // projects save immediately, so both keep the PNG path.
    Uint8List? imageBytesStabilized;
    Map<String, dynamic>? initialRaw;
    if (useRawInitialPass) {
      // useCachedSrc: the source Mat was already decoded and cached on this
      // sticky worker by prepareSourceMatAndGetDims above, so the warp reuses
      // it instead of decoding the source bytes a second time.
      initialRaw = await _generateCachedPassRaw(
        srcBytes: srcBytes,
        rotation: rotationDegrees,
        scale: scaleFactor,
        tx: translateX,
        ty: translateY,
        token: token,
        srcId: srcId,
      );
      if (initialRaw == null) {
        return StabilizationResult(success: false);
      }
    } else {
      imageBytesStabilized =
          await StabUtils.generateStabilizedImageBytesCVAsync(
            srcBytes,
            rotationDegrees,
            scaleFactor,
            translateX,
            translateY,
            canvasWidth,
            canvasHeight,
            token: token,
            srcId: srcId,
            backgroundColorBGR: backgroundColorBGR,
            preserveBitDepth: lossless,
          );
      if (imageBytesStabilized == null) {
        return StabilizationResult(success: false);
      }
    }

    final String stabilizedPhotoPath = await StabUtils.getStabilizedImagePath(
      originalPath,
      projectId,
      projectOrientation,
    );

    token?.throwIfCancelled();
    final finalized = await _finalizeStabilization(
      originalPath,
      stabilizedPhotoPath,
      imgWidth,
      imgHeight,
      translateX,
      translateY,
      rotationDegrees,
      scaleFactor,
      imageBytesStabilized,
      initialRaw,
      srcBytes,
      token,
      srcId,
    );

    LogService.instance.log("Result => '${finalized.success}'");

    if (finalized.success) {
      unawaited(
        createStabThumbnail(
          path.setExtension(stabilizedPhotoPath, '.png'),
          imageBytes: finalized.savedBytes,
        ),
      );
    }

    return StabilizationResult(
      success: finalized.success,
      preScore: finalized.preScore,
      twoPassScore: finalized.twoPassScore,
      threePassScore: finalized.threePassScore,
      fourPassScore: finalized.fourPassScore,
      finalScore: finalized.finalScore,
      finalEyeDeltaY: finalized.finalEyeDeltaY,
      finalEyeDistance: finalized.finalEyeDistance,
      goalEyeDistance: eyeDistanceGoal,
      translateX: finalized.translateX,
      translateY: finalized.translateY,
      rotationDegrees: finalized.rotationDegrees,
      scaleFactor: finalized.scaleFactor,
      isEstimated: _lastScoreWasEstimated,
    );
  }

  Future<_FinalizedStabilizationResult> _handleFallbackStabilization({
    required String rawPhotoPath,
    required String stabilizedJpgPhotoPath,
    required Uint8List imageBytesStabilized,
    required int imgWidth,
    required int imgHeight,
    required double scaleFactor,
    required double rotationDegrees,
    required double translateX,
    required double translateY,
    required Point<double> goalLeftEye,
    required Point<double> goalRightEye,
    required bool markNoFacesFound,
  }) async {
    final eyesXY = _estimatedEyesAfterTransform(
      imgWidth,
      imgHeight,
      scaleFactor,
      rotationDegrees,
      translateX: translateX,
      translateY: translateY,
    );
    final score = calculateStabScore(eyesXY, goalLeftEye, goalRightEye);
    final (success, savedBytes) = await saveStabilizedImage(
      imageBytesStabilized,
      rawPhotoPath,
      stabilizedJpgPhotoPath,
      score,
      translateX: translateX,
      translateY: translateY,
      rotationDegrees: rotationDegrees,
      scaleFactor: scaleFactor,
    );
    // A saved frame clears the mark.
    if (!success && markNoFacesFound) {
      await DB.instance.setPhotoNoFacesFound(
        path.basenameWithoutExtension(rawPhotoPath),
        projectId,
      );
      unawaited(
        _emitThumbnailFailure(rawPhotoPath, ThumbnailStatus.noFacesFound),
      );
    }
    _lastScoreWasEstimated = true;
    return _FinalizedStabilizationResult(
      success: success,
      preScore: score,
      finalScore: score,
      translateX: translateX,
      translateY: translateY,
      rotationDegrees: rotationDegrees,
      scaleFactor: scaleFactor,
      savedBytes: savedBytes,
    );
  }

  /// Returns the final saved result and the transform used to generate it.
  ///
  /// Exactly one of [imageBytesStabilized] (PNG bytes) and [initialRaw]
  /// (raw Mat data map from [StabUtils.generateStabilizedRawCVAsync]) is
  /// non-null. The raw form is used by face projects to skip PNG round-trips;
  /// it is encoded to PNG lazily, only when bytes need to be saved.
  Future<_FinalizedStabilizationResult> _finalizeStabilization(
    String rawPhotoPath,
    String stabilizedJpgPhotoPath,
    int imgWidth,
    int imgHeight,
    double translateX,
    double translateY,
    double rotationDegrees,
    double scaleFactor,
    Uint8List? imageBytesStabilized,
    Map<String, dynamic>? initialRaw,
    Uint8List srcBytes,
    CancellationToken? token,
    String srcId,
  ) async {
    if (!_isEyeBasedProject) {
      await StabUtils.writeImagesBytesToJpgFile(
        imageBytesStabilized!,
        stabilizedJpgPhotoPath,
      );
      final (success, savedBytes) = await saveStabilizedImage(
        imageBytesStabilized,
        rawPhotoPath,
        stabilizedJpgPhotoPath,
        0.0,
        translateX: translateX,
        translateY: translateY,
        rotationDegrees: rotationDegrees,
        scaleFactor: scaleFactor,
      );
      return _FinalizedStabilizationResult(
        success: success,
        translateX: translateX,
        translateY: translateY,
        rotationDegrees: rotationDegrees,
        scaleFactor: scaleFactor,
        savedBytes: savedBytes,
      ); // No scores for non-eye-based projects
    }

    final Point<double> goalLeftEye = Point(leftEyeXGoal, bothEyesYGoal);
    final Point<double> goalRightEye = Point(rightEyeXGoal, bothEyesYGoal);

    // Resolves the initial stabilized image as PNG bytes for code paths that
    // save it directly. Lazy: in the raw flow the encode only runs when one of
    // those paths is actually taken.
    Future<Uint8List?> resolveInitialPngBytes() async {
      if (imageBytesStabilized != null) return imageBytesStabilized;
      return StabUtils.encodeRawToPngAsync(
        initialRaw!['data'] as Uint8List,
        initialRaw['width'] as int,
        initialRaw['height'] as int,
        initialRaw['matType'] as int,
        profile: initialRaw['profile'] as ColourProfile,
      );
    }

    _FinalizedStabilizationResult encodeFailure() {
      LogService.instance.log(
        "PNG encode of initial pass failed; aborting attempt",
      );
      return _FinalizedStabilizationResult(
        success: false,
        translateX: translateX,
        translateY: translateY,
        rotationDegrees: rotationDegrees,
        scaleFactor: scaleFactor,
      );
    }

    // Detect faces directly from bytes using face_detection_tflite (works on all platforms)
    final List<FaceLike>? stabFaces;
    if (initialRaw != null) {
      // Map a detector error (null) to an empty list for parity with the PNG
      // path, which cannot distinguish error from no-faces either.
      stabFaces =
          await _detectFacesFromRaw(
            initialRaw,
            filterByFaceSize: false,
            imageWidth: canvasWidth,
          ) ??
          <FaceLike>[];
    } else {
      stabFaces = await _detectFaces(
        imageBytesStabilized!,
        filterByFaceSize: false,
        imageWidth: canvasWidth,
      );
    }

    if (stabFaces == null || stabFaces.isEmpty) {
      final Uint8List? initialPng = await resolveInitialPngBytes();
      if (initialPng == null) return encodeFailure();
      return _handleFallbackStabilization(
        rawPhotoPath: rawPhotoPath,
        stabilizedJpgPhotoPath: stabilizedJpgPhotoPath,
        imageBytesStabilized: initialPng,
        imgWidth: imgWidth,
        imgHeight: imgHeight,
        scaleFactor: scaleFactor,
        rotationDegrees: rotationDegrees,
        translateX: translateX,
        translateY: translateY,
        goalLeftEye: goalLeftEye,
        goalRightEye: goalRightEye,
        markNoFacesFound: stabFaces != null && stabFaces.isEmpty,
      );
    }

    List<Point<double>?> eyes = await _filterAndCenterEyesAsync(stabFaces);

    if (!_areEyesValid(eyes)) {
      final Uint8List? initialPng = await resolveInitialPngBytes();
      if (initialPng == null) return encodeFailure();
      return _handleFallbackStabilization(
        rawPhotoPath: rawPhotoPath,
        stabilizedJpgPhotoPath: stabilizedJpgPhotoPath,
        imageBytesStabilized: initialPng,
        imgWidth: imgWidth,
        imgHeight: imgHeight,
        scaleFactor: scaleFactor,
        rotationDegrees: rotationDegrees,
        translateX: translateX,
        translateY: translateY,
        goalLeftEye: goalLeftEye,
        goalRightEye: goalRightEye,
        markNoFacesFound: true,
      );
    }

    LogService.instance.log(
      "Goal: L$goalLeftEye R$goalRightEye | Init: L${eyes[0]} R${eyes[1]}",
    );

    List<String> toDelete = [stabilizedJpgPhotoPath];

    final result = await _performMultiPassFix(
      stabFaces,
      eyes,
      goalLeftEye,
      goalRightEye,
      translateX,
      translateY,
      rotationDegrees,
      scaleFactor,
      imageBytesStabilized,
      initialRaw,
      rawPhotoPath,
      stabilizedJpgPhotoPath,
      toDelete,
      imgWidth,
      imgHeight,
      srcBytes,
      token,
      srcId,
    );

    await DirUtils.tryDeleteFiles(toDelete);
    return result;
  }

  List<Point<double>> _estimatedEyesAfterTransform(
    int imgWidth,
    int imgHeight,
    double scale,
    double rotationDegrees, {
    double translateX = 0,
    double translateY = 0,
  }) {
    final Point<double> left0 = originalEyePositions![0]!;
    final Point<double> right0 = originalEyePositions![1]!;

    final a = transformPointByCanvasSize(
      originalPointX: left0.x.toDouble(),
      originalPointY: left0.y.toDouble(),
      scale: scale,
      rotationDegrees: rotationDegrees,
      canvasWidth: canvasWidth.toDouble(),
      canvasHeight: canvasHeight.toDouble(),
      originalWidth: imgWidth.toDouble(),
      originalHeight: imgHeight.toDouble(),
    );
    final b = transformPointByCanvasSize(
      originalPointX: right0.x.toDouble(),
      originalPointY: right0.y.toDouble(),
      scale: scale,
      rotationDegrees: rotationDegrees,
      canvasWidth: canvasWidth.toDouble(),
      canvasHeight: canvasHeight.toDouble(),
      originalWidth: imgWidth.toDouble(),
      originalHeight: imgHeight.toDouble(),
    );

    final ax = (a['x']! + translateX);
    final ay = (a['y']! + translateY);
    final bx = (b['x']! + translateX);
    final by = (b['y']! + translateY);

    return [Point(ax, ay), Point(bx, by)];
  }

  /// Scores are null if that pass was not attempted.
  ///
  /// FAST MODE: Translation-only multi-pass (up to 4 passes)
  /// SLOW MODE: Full affine refinement (rotation, scale, translation passes)
  Future<_FinalizedStabilizationResult> _performMultiPassFix(
    List<dynamic> stabFaces,
    List<Point<double>?> eyes,
    Point<double> goalLeftEye,
    Point<double> goalRightEye,
    double translateX,
    double translateY,
    double rotationDegrees,
    double scaleFactor,
    Uint8List? imageBytesStabilized,
    Map<String, dynamic>? initialRaw,
    String rawPhotoPath,
    String stabilizedJpgPhotoPath,
    List<String> toDelete,
    int imgWidth,
    int imgHeight,
    Uint8List srcBytes,
    CancellationToken? token,
    String srcId,
  ) async {
    return _performSlowMultiPass(
      stabFaces,
      eyes,
      goalLeftEye,
      goalRightEye,
      translateX,
      translateY,
      rotationDegrees,
      scaleFactor,
      imageBytesStabilized,
      initialRaw,
      rawPhotoPath,
      stabilizedJpgPhotoPath,
      toDelete,
      imgWidth,
      imgHeight,
      srcBytes,
      token,
      srcId,
    );
  }

  /// Generate a stabilized image with cached source, returning raw Mat bytes
  /// instead of a PNG to avoid encode/decode overhead for intermediate passes.
  Future<Map<String, dynamic>?> _generateCachedPassRaw({
    required Uint8List srcBytes,
    required double rotation,
    required double scale,
    required double tx,
    required double ty,
    required CancellationToken? token,
    required String srcId,
  }) async {
    final raw = await StabUtils.generateStabilizedRawCVAsync(
      srcBytes,
      rotation,
      scale,
      tx,
      ty,
      canvasWidth,
      canvasHeight,
      token: token,
      srcId: srcId,
      backgroundColorBGR: backgroundColorBGR,
      preserveBitDepth: lossless,
      useCachedSrc: true,
    );
    if (_hadIsolates && !IsolatePool.instance.isInitialized) {
      throw const CancelledException();
    }
    return raw;
  }

  /// SLOW MODE: Full affine refinement with rotation, scale, and translation passes.
  ///
  /// Sequential refinement approach:
  /// 1. Rotation Pass: Fix eye angle (make eyes horizontal)
  /// 2. Scale Pass: Fix eye distance
  /// 3. Translation Passes: Fix eye position
  Future<_FinalizedStabilizationResult> _performSlowMultiPass(
    List<dynamic> stabFaces,
    List<Point<double>?> eyes,
    Point<double> goalLeftEye,
    Point<double> goalRightEye,
    double translateX,
    double translateY,
    double rotationDegrees,
    double scaleFactor,
    Uint8List? imageBytesStabilized,
    Map<String, dynamic>? initialRaw,
    String rawPhotoPath,
    String stabilizedJpgPhotoPath,
    List<String> toDelete,
    int imgWidth,
    int imgHeight,
    Uint8List srcBytes,
    CancellationToken? token,
    String srcId,
  ) async {
    bool successfulStabilization = false;

    // Encodes a raw pass result to PNG, always at compression 1. Decoded
    // pixels are identical at every zlib level, and level 3 cost ~32 ms more
    // per photo (73.8 vs 41.5 ms on a 1080x1920 frame) for ~5% smaller files.
    // Refinement-pass winners were already saved at level 1; this unifies the
    // initial-pass winner, which previously kept level 3 for byte-compat with
    // the legacy non-raw flow.
    Future<Uint8List?> encodeRaw(Map<String, dynamic> raw) {
      return StabUtils.encodeRawToPngAsync(
        raw['data'] as Uint8List,
        raw['width'] as int,
        raw['height'] as int,
        raw['matType'] as int,
        pngCompression: 1,
        profile: raw['profile'] as ColourProfile,
      );
    }

    final double firstPassScore = calculateStabScore(
      eyes,
      goalLeftEye,
      goalRightEye,
    );

    // Log initial eye positions for debugging
    final double initialEyeDeltaY = eyes[1]!.y - eyes[0]!.y;
    final double initialEyeDistance = _eyeDistance(eyes);
    LogService.instance.log(
      "Init: score=${firstPassScore.toStringAsFixed(2)}, tilt=${initialEyeDeltaY.toStringAsFixed(1)}px, dist=${initialEyeDistance.toStringAsFixed(1)}→$eyeDistanceGoal",
    );

    final (
      double overshotLeftX,
      double overshotLeftY,
      double overshotRightX,
      double overshotRightY,
    ) = _calculateOvershots(
      eyes,
      goalLeftEye,
      goalRightEye,
    );

    if (!correctionIsNeeded(
      firstPassScore,
      overshotLeftX,
      overshotRightX,
      overshotLeftY,
      overshotRightY,
    )) {
      // No correction needed; save with first pass result
      final Uint8List? initialBytes =
          imageBytesStabilized ?? await encodeRaw(initialRaw!);
      if (initialBytes == null) {
        LogService.instance.log(
          "PNG encode of initial pass failed; aborting attempt",
        );
        return _FinalizedStabilizationResult(
          success: false,
          preScore: firstPassScore,
          finalScore: firstPassScore,
          translateX: translateX,
          translateY: translateY,
          rotationDegrees: rotationDegrees,
          scaleFactor: scaleFactor,
        );
      }
      final (s, savedBytes) = await saveStabilizedImage(
        initialBytes,
        rawPhotoPath,
        stabilizedJpgPhotoPath,
        firstPassScore,
        translateX: translateX,
        translateY: translateY,
        rotationDegrees: rotationDegrees,
        scaleFactor: scaleFactor,
      );
      successfulStabilization = s;
      return _FinalizedStabilizationResult(
        success: successfulStabilization,
        preScore: firstPassScore,
        finalScore: firstPassScore,
        finalEyeDeltaY: initialEyeDeltaY,
        finalEyeDistance: initialEyeDistance,
        translateX: translateX,
        translateY: translateY,
        rotationDegrees: rotationDegrees,
        scaleFactor: scaleFactor,
        savedBytes: savedBytes,
      );
    }

    final String stabilizedPhotoPath = await StabUtils.getStabilizedImagePath(
      rawPhotoPath,
      projectId,
      projectOrientation,
    );

    // Track best result across all passes
    Uint8List? bestBytes = imageBytesStabilized;
    double bestScore = firstPassScore;
    double bestTX = translateX;
    double bestTY = translateY;
    double bestRotation = rotationDegrees;
    double bestScale = scaleFactor;

    // Track raw Mat data when the best pass exists in raw form. In the raw
    // flow this starts as the initial pass itself (bestBytes is null there).
    Map<String, dynamic>? bestRaw = initialRaw;

    // Track scores for each pass type
    double? rotationPassScore, scalePassScore, translationPassScore;
    List<Point<double>?>? currentEyes = eyes;

    // === ROTATION REFINEMENT PASSES ===
    const int maxRotationPasses = 3;
    double eyeDeltaY = currentEyes[1]!.y - currentEyes[0]!.y;
    final double rotStartEyeDeltaY = eyeDeltaY;
    int rotPassCount = 0;

    for (int rotPass = 1; rotPass <= maxRotationPasses; rotPass++) {
      token?.throwIfCancelled();

      if (!_areEyesValid(currentEyes)) break;

      double eyeDeltaX = currentEyes![1]!.x - currentEyes[0]!.x;
      double detectedAngleDeg = atan2(eyeDeltaY, eyeDeltaX) * 180 / pi;

      if (detectedAngleDeg.abs() <= 0.1) break;

      double newRotation = bestRotation - detectedAngleDeg;
      final (double? rotTX, double? rotTY) = _calculateTranslateData(
        bestScale,
        newRotation,
        imgWidth,
        imgHeight,
      );

      if (rotTX == null || rotTY == null) break;

      Map<String, dynamic>? rotPassRaw = await _generateCachedPassRaw(
        srcBytes: srcBytes,
        rotation: newRotation,
        scale: bestScale,
        tx: rotTX,
        ty: rotTY,
        token: token,
        srcId: srcId,
      );

      if (rotPassRaw == null) break;

      final rotPassEyes = await _detectAndFilterEyesFromRaw(rotPassRaw);

      if (rotPassEyes == null) {
        rotPassRaw = null;
        break;
      }

      double newEyeDeltaY = rotPassEyes[1]!.y - rotPassEyes[0]!.y;
      rotationPassScore = calculateStabScore(
        rotPassEyes,
        goalLeftEye,
        goalRightEye,
      );

      if (newEyeDeltaY.abs() < eyeDeltaY.abs()) {
        rotPassCount++;
        bestRaw = rotPassRaw;
        bestScore = rotationPassScore;
        bestTX = rotTX;
        bestTY = rotTY;
        bestRotation = newRotation;
        currentEyes = rotPassEyes;
        eyeDeltaY = newEyeDeltaY;
      } else {
        // This pass didn't improve, release its memory
        rotPassRaw = null;
        break;
      }
    }

    if (rotPassCount > 0) {
      LogService.instance.log(
        "Rot: |${rotStartEyeDeltaY.toStringAsFixed(1)}|→|${eyeDeltaY.toStringAsFixed(1)}|px ($rotPassCount pass${rotPassCount > 1 ? 'es' : ''})",
      );
    }

    // === SCALE REFINEMENT PASSES ===
    const int maxScalePasses = 3;
    double currentEyeDistance = _areEyesValid(currentEyes)
        ? _eyeDistance(currentEyes!)
        : eyeDistanceGoal;
    double scaleError = (currentEyeDistance - eyeDistanceGoal).abs();
    final double initialScaleError = scaleError;
    int scalePassCount = 0;

    for (int scalePass = 1; scalePass <= maxScalePasses; scalePass++) {
      token?.throwIfCancelled();

      if (!_areEyesValid(currentEyes)) break;

      if (scaleError <= 1.0) break;
      if (currentEyeDistance < 1.0) break;

      double scaleCorrection = eyeDistanceGoal / currentEyeDistance;
      double newScale = bestScale * scaleCorrection;

      final (double? scaleTX, double? scaleTY) = _calculateTranslateData(
        newScale,
        bestRotation,
        imgWidth,
        imgHeight,
      );

      if (scaleTX == null || scaleTY == null) break;

      Map<String, dynamic>? scalePassRaw = await _generateCachedPassRaw(
        srcBytes: srcBytes,
        rotation: bestRotation,
        scale: newScale,
        tx: scaleTX,
        ty: scaleTY,
        token: token,
        srcId: srcId,
      );

      if (scalePassRaw == null) break;

      final scalePassEyes = await _detectAndFilterEyesFromRaw(scalePassRaw);

      if (scalePassEyes == null) {
        scalePassRaw = null;
        break;
      }

      double newEyeDistance = _eyeDistance(scalePassEyes);
      double newScaleError = (newEyeDistance - eyeDistanceGoal).abs();
      scalePassScore = calculateStabScore(
        scalePassEyes,
        goalLeftEye,
        goalRightEye,
      );

      if (newScaleError < scaleError) {
        scalePassCount++;
        bestRaw = scalePassRaw;
        bestScore = scalePassScore;
        bestTX = scaleTX;
        bestTY = scaleTY;
        bestScale = newScale;
        currentEyes = scalePassEyes;
        currentEyeDistance = newEyeDistance;
        scaleError = newScaleError;
      } else {
        // This pass didn't improve, release its memory
        scalePassRaw = null;
        break;
      }
    }

    if (scalePassCount > 0) {
      LogService.instance.log(
        "Scale: ${initialScaleError.toStringAsFixed(1)}→${scaleError.toStringAsFixed(1)}px ($scalePassCount pass${scalePassCount > 1 ? 'es' : ''})",
      );
    }

    // === TRANSLATION REFINEMENT PASSES ===
    token?.throwIfCancelled();

    if (!_areEyesValid(currentEyes)) {
      // Can't do translation passes without valid eyes, save current best and return
      final Uint8List? saveBytesNoTrans;
      final capturedRawNoTrans = bestRaw;
      if (capturedRawNoTrans != null) {
        final encoded = await encodeRaw(capturedRawNoTrans);
        saveBytesNoTrans = encoded ?? bestBytes;
      } else {
        saveBytesNoTrans = bestBytes;
      }
      if (saveBytesNoTrans == null) {
        LogService.instance.log(
          "PNG encode of best pass failed; aborting attempt",
        );
        return _FinalizedStabilizationResult(
          success: false,
          preScore: firstPassScore,
          twoPassScore: rotationPassScore,
          threePassScore: scalePassScore,
          finalScore: bestScore,
          translateX: bestTX,
          translateY: bestTY,
          rotationDegrees: bestRotation,
          scaleFactor: bestScale,
        );
      }
      final (success, savedBytes) = await saveStabilizedImage(
        saveBytesNoTrans,
        rawPhotoPath,
        stabilizedPhotoPath,
        bestScore,
        translateX: bestTX,
        translateY: bestTY,
        rotationDegrees: bestRotation,
        scaleFactor: bestScale,
      );
      return _FinalizedStabilizationResult(
        success: success,
        preScore: firstPassScore,
        twoPassScore: rotationPassScore,
        threePassScore: scalePassScore,
        finalScore: bestScore,
        translateX: bestTX,
        translateY: bestTY,
        rotationDegrees: bestRotation,
        scaleFactor: bestScale,
        savedBytes: savedBytes,
      );
    }

    var (double ovLX, double ovLY, double ovRX, double ovRY) =
        _calculateOvershots(currentEyes!, goalLeftEye, goalRightEye);

    double currentTX = bestTX;
    double currentTY = bestTY;

    const int maxTranslationPasses = 3;
    const double convergenceThreshold = 0.05;
    final double initialTransScore = bestScore;
    int transPassCount = 0;

    for (int passNum = 1; passNum <= maxTranslationPasses; passNum++) {
      token?.throwIfCancelled();

      if (!correctionIsNeeded(bestScore, ovLX, ovRX, ovLY, ovRY)) break;

      final (double transTX, double transTY) = _calculateNewTranslations(
        currentTX,
        currentTY,
        ovLX,
        ovRX,
        ovLY,
        ovRY,
      );

      Map<String, dynamic>? transPassRaw = await _generateCachedPassRaw(
        srcBytes: srcBytes,
        rotation: bestRotation,
        scale: bestScale,
        tx: transTX,
        ty: transTY,
        token: token,
        srcId: srcId,
      );

      if (transPassRaw == null) break;

      final transPassEyes = await _detectAndFilterEyesFromRaw(transPassRaw);

      if (transPassEyes == null) {
        transPassRaw = null;
        break;
      }

      double passScore = calculateStabScore(
        transPassEyes,
        goalLeftEye,
        goalRightEye,
      );

      double improvement = bestScore - passScore;

      if (passScore < bestScore) {
        transPassCount++;
        bestRaw = transPassRaw;
        bestScore = passScore;
        bestTX = transTX;
        bestTY = transTY;
        currentEyes = transPassEyes;
        currentTX = transTX;
        currentTY = transTY;
        translationPassScore = passScore;

        // Update overshots for next pass
        (ovLX, ovLY, ovRX, ovRY) = _calculateOvershots(
          currentEyes,
          goalLeftEye,
          goalRightEye,
        );

        // Check convergence
        if (improvement > 0 && improvement < convergenceThreshold) break;
      } else {
        // This pass didn't improve, release its memory
        transPassRaw = null;
        currentTX = transTX;
        currentTY = transTY;
        (ovLX, ovLY, ovRX, ovRY) = _calculateOvershots(
          transPassEyes,
          goalLeftEye,
          goalRightEye,
        );
      }
    }

    if (transPassCount > 0) {
      LogService.instance.log(
        "Trans: ${initialTransScore.toStringAsFixed(2)}→${bestScore.toStringAsFixed(2)} ($transPassCount pass${transPassCount > 1 ? 'es' : ''})",
      );
    }

    // === FINAL CLEANUP PASS ===
    token?.throwIfCancelled();

    final Point<double>? cleanupLeftEye =
        (currentEyes != null && currentEyes.isNotEmpty) ? currentEyes[0] : null;
    final Point<double>? cleanupRightEye =
        (currentEyes != null && currentEyes.length > 1) ? currentEyes[1] : null;

    double cleanupEyeDeltaY = 0;
    double cleanupEyeDistance = eyeDistanceGoal;
    double cleanupScaleError = 0;
    double cleanupRotationAngle = 0;
    bool needsCleanup = false;

    if (cleanupLeftEye != null && cleanupRightEye != null) {
      cleanupEyeDeltaY = cleanupRightEye.y - cleanupLeftEye.y;
      cleanupEyeDistance = sqrt(
        pow(cleanupRightEye.x - cleanupLeftEye.x, 2) +
            pow(cleanupRightEye.y - cleanupLeftEye.y, 2),
      );
      cleanupScaleError = (cleanupEyeDistance - eyeDistanceGoal).abs();
      cleanupRotationAngle =
          atan2(cleanupEyeDeltaY, cleanupRightEye.x - cleanupLeftEye.x) *
          180 /
          pi;
      needsCleanup = cleanupEyeDeltaY.abs() > 1.5 || cleanupScaleError > 2.0;
    }

    if (needsCleanup && bestScore > 0.5) {
      double cleanupRotation = bestRotation;
      double cleanupScale = bestScale;

      if (cleanupEyeDeltaY.abs() > 1.5) {
        cleanupRotation = bestRotation - cleanupRotationAngle;
      }

      if (cleanupScaleError > 2.0 && cleanupEyeDistance >= 1.0) {
        double scaleCorrection = eyeDistanceGoal / cleanupEyeDistance;
        cleanupScale = bestScale * scaleCorrection;
      }

      // Apply cleanup transform
      final (double? cleanupTX, double? cleanupTY) = _calculateTranslateData(
        cleanupScale,
        cleanupRotation,
        imgWidth,
        imgHeight,
      );

      if (cleanupTX != null && cleanupTY != null) {
        Map<String, dynamic>? cleanupRaw = await _generateCachedPassRaw(
          srcBytes: srcBytes,
          rotation: cleanupRotation,
          scale: cleanupScale,
          tx: cleanupTX,
          ty: cleanupTY,
          token: token,
          srcId: srcId,
        );

        if (cleanupRaw != null) {
          final cleanupEyes = await _detectAndFilterEyesFromRaw(cleanupRaw);

          if (cleanupEyes != null) {
            double cleanupScore = calculateStabScore(
              cleanupEyes,
              goalLeftEye,
              goalRightEye,
            );

            if (cleanupScore < bestScore) {
              LogService.instance.log(
                "Cleanup: ${bestScore.toStringAsFixed(2)}→${cleanupScore.toStringAsFixed(2)}",
              );
              bestRaw = cleanupRaw;
              bestScore = cleanupScore;
              bestTX = cleanupTX;
              bestTY = cleanupTY;
              bestRotation = cleanupRotation;
              bestScale = cleanupScale;
              currentEyes = cleanupEyes;
            } else {
              // Cleanup didn't improve, release its memory
              cleanupRaw = null;
            }
          } else {
            cleanupRaw = null;
          }
        }
      }
    }

    double? finalEyeDeltaY;
    double? finalEyeDistance;
    if (_areEyesValid(currentEyes)) {
      finalEyeDeltaY = currentEyes![1]!.y - currentEyes[0]!.y;
      finalEyeDistance = _eyeDistance(currentEyes);
      LogService.instance.log(
        "Final: score=${bestScore.toStringAsFixed(2)}, tilt=${finalEyeDeltaY.toStringAsFixed(1)}px, dist=${finalEyeDistance.toStringAsFixed(1)}px",
      );
    }

    // Resolve bytes to save: encode raw if the best pass exists in raw form
    final Uint8List? bytesToSave;
    final capturedRawSlow = bestRaw;
    if (capturedRawSlow != null) {
      final encoded = await encodeRaw(capturedRawSlow);
      bytesToSave = encoded ?? bestBytes;
    } else {
      bytesToSave = bestBytes;
    }
    if (bytesToSave == null) {
      LogService.instance.log(
        "PNG encode of best pass failed; aborting attempt",
      );
      return _FinalizedStabilizationResult(
        success: false,
        preScore: firstPassScore,
        twoPassScore: rotationPassScore,
        threePassScore: scalePassScore,
        fourPassScore: translationPassScore,
        finalScore: bestScore,
        translateX: bestTX,
        translateY: bestTY,
        rotationDegrees: bestRotation,
        scaleFactor: bestScale,
      );
    }

    // Save the best result
    Uint8List? savedBytes;
    if (bestScore < _kStabSuccessScoreThreshold) {
      final (s, sb) = await saveStabilizedImage(
        bytesToSave,
        rawPhotoPath,
        stabilizedPhotoPath,
        bestScore,
        translateX: bestTX,
        translateY: bestTY,
        rotationDegrees: bestRotation,
        scaleFactor: bestScale,
      );
      successfulStabilization = s;
      savedBytes = sb;
    } else {
      LogService.instance.log("STAB FAILURE. STAB SCORE: $bestScore");
      await StabUtils.writeImagesBytesToJpgFile(
        bytesToSave,
        stabilizedPhotoPath,
      );
      await _handleStabilizationFailure(
        rawPhotoPath,
        stabilizedPhotoPath,
        toDelete,
      );
      successfulStabilization = false;
    }

    return _FinalizedStabilizationResult(
      success: successfulStabilization,
      preScore: firstPassScore,
      twoPassScore: rotationPassScore,
      threePassScore: scalePassScore,
      fourPassScore: translationPassScore,
      finalScore: bestScore,
      finalEyeDeltaY: finalEyeDeltaY,
      finalEyeDistance: finalEyeDistance,
      translateX: bestTX,
      translateY: bestTY,
      rotationDegrees: bestRotation,
      scaleFactor: bestScale,
      savedBytes: savedBytes,
    );
  }

  Future<(bool, Uint8List?)> saveStabilizedImage(
    Uint8List imageBytes,
    String rawPhotoPath,
    String stabilizedPhotoPath,
    double score, {
    double? translateX,
    double? translateY,
    double? rotationDegrees,
    double? scaleFactor,
  }) async {
    final tx = translateX ?? 0;
    final ty = translateY ?? 0;
    final rot = rotationDegrees ?? 0;
    final sc = scaleFactor ?? 1;

    if (tx.isInfinite || ty.isInfinite || rot.isInfinite || sc.isInfinite) {
      LogService.instance.log('ABORT save: infinite transform values detected');
      return (false, null);
    }

    // Race guard: the stabilization batch snapshots its work list at the
    // start, so a photo that the user soft-deleted (or permanently deleted)
    // mid-batch can still arrive here. Re-check the row state before we
    // commit any bytes to disk; otherwise we'd resurrect a stabilized PNG
    // for a photo that's already in (or past) Recently Deleted, leaving an
    // orphaned file the user can't see or recover from.
    final String timestampForCheck = path.basenameWithoutExtension(
      rawPhotoPath,
    );
    if (int.tryParse(timestampForCheck) != null) {
      try {
        final row = await DB.instance.getActivePhotoByTimestamp(
          timestampForCheck,
          projectId,
        );
        if (row == null) {
          LogService.instance.log(
            "saveStabilizedImage: $timestampForCheck no longer active "
            "(deleted mid-batch); skipping write",
          );
          return (false, null);
        }
      } catch (e) {
        // A DB read failure shouldn't block stabilization; fall through and
        // accept the (rare) risk of an orphan file over losing the result.
        LogService.instance.log(
          "saveStabilizedImage: row-state recheck failed for "
          "$timestampForCheck: $e",
        );
      }
    }
    // else: non-timestamp basename, skip recheck and proceed to write

    // stabilizeCV already produced the correct channel format for both modes:
    //   - transparent projects: 4-channel BGRA PNG (alpha preserved in borders)
    //   - opaque projects:      3-channel BGR PNG (borders filled with solid color)
    // Compositing here destroys alpha for transparent projects and breaks
    // ProRes 4444 / VP9 transparent video export (regression fix v2.6.0).
    final Uint8List pngBytes = imageBytes;

    final String result = await saveBytesToPngFile(
      pngBytes,
      path.setExtension(stabilizedPhotoPath, '.png'),
    );

    if (result != "success") {
      if (result == "NoSpaceLeftError") {
        LogService.instance.log("User is out of space...");
        userRanOutOfSpaceCallbackIn();
        // Not a failure of this photo: it is done again once there is space.
        throw const CancelledException('No storage space');
      }
      return (false, null);
    }

    await setPhotoStabilized(
      rawPhotoPath,
      translateX: tx,
      translateY: ty,
      rotationDegrees: rot,
      scaleFactor: sc,
    );

    // Store face count and embedding (if available) for future reference
    if (_currentFaceCount != null) {
      final String timestamp = path.basenameWithoutExtension(rawPhotoPath);
      Uint8List? embeddingBytes;
      if (_currentEmbedding != null) {
        embeddingBytes = StabUtils.embeddingToBytes(_currentEmbedding!);
      }
      await DB.instance.setPhotoFaceData(
        timestamp,
        projectId,
        _currentFaceCount!,
        embedding: embeddingBytes,
      );
      LogService.instance.log(
        "Stored face data: count=$_currentFaceCount, hasEmbedding=${embeddingBytes != null}",
      );
    }

    LogService.instance.log(
      "SUCCESS! STAB SCORE: $score (closer to 0 is better)",
    );
    LogService.instance.log(
      "FINAL TRANSFORM -> translateX: $tx, translateY: $ty, rotationDegrees: $rot, scaleFactor: $sc",
    );

    return (true, pngBytes);
  }

  Future<void> _handleStabilizationFailure(
    String rawPhotoPath,
    String stabilizedJpgPhotoPath,
    List<String> toDelete,
  ) async {
    final String timestamp = path.basenameWithoutExtension(rawPhotoPath);
    await DB.instance.setPhotoStabFailed(timestamp, projectId);
    unawaited(_emitThumbnailFailure(rawPhotoPath, ThumbnailStatus.stabFailed));

    final String failureDir = await DirUtils.getFailureDirPath(projectId);
    final String failureImgPath = path.join(
      failureDir,
      path.basename(stabilizedJpgPhotoPath),
    );
    await DirUtils.createDirectoryIfNotExists(failureImgPath);
    await copyFile(stabilizedJpgPhotoPath, failureImgPath);

    final String stabilizedPngPath = stabilizedJpgPhotoPath.replaceAll(
      ".jpg",
      ".png",
    );
    toDelete.add(stabilizedPngPath);
  }

  Future<void> createStabThumbnail(
    String stabilizedPhotoPath, {
    Uint8List? imageBytes,
  }) => ThumbnailService.instance.track(
    _createStabThumbnail(stabilizedPhotoPath, imageBytes),
  );

  Future<void> _createStabThumbnail(
    String stabilizedPhotoPath,
    Uint8List? imageBytes,
  ) async {
    // Check if transparent background is enabled
    final bgColor = await SettingsUtil.loadBackgroundColor(
      projectId.toString(),
    );
    final isTransparent = SettingsUtil.isTransparent(bgColor);

    final String stabThumbnailPath = getStabThumbnailPath(
      stabilizedPhotoPath,
      preserveAlpha: isTransparent,
    );
    final String timestamp = path.basenameWithoutExtension(stabilizedPhotoPath);
    try {
      await DirUtils.createDirectoryIfNotExists(stabThumbnailPath);
      final bytes =
          imageBytes ??
          await CameraUtils.readBytesInIsolate(stabilizedPhotoPath);
      if (bytes == null) {
        LogService.instance.log(
          "createStabThumbnail: bytes null for $stabilizedPhotoPath",
        );
        // Still emit success; widget will fall back to full image
        ThumbnailService.instance.emit(
          ThumbnailEvent(
            thumbnailPath: stabThumbnailPath,
            status: ThumbnailStatus.success,
            projectId: projectId,
            timestamp: timestamp,
          ),
        );
        return;
      }
      Uint8List thumbnailBytes;
      try {
        thumbnailBytes = isTransparent
            ? await StabUtils.thumbnailPngFromPngBytes(bytes)
            : await StabUtils.thumbnailJpgFromPngBytes(bytes);
      } on CancelledException {
        // The frame is saved, and what is there may be the thumbnail of an
        // older one.
        thumbnailBytes = bytes;
      }
      await replaceFile(stabThumbnailPath, thumbnailBytes, mayOverwrite: true);

      ThumbnailService.instance.emit(
        ThumbnailEvent(
          thumbnailPath: stabThumbnailPath,
          status: ThumbnailStatus.success,
          projectId: projectId,
          timestamp: timestamp,
        ),
      );
    } catch (e) {
      LogService.instance.log("createStabThumbnail error (non-fatal): $e");
      // Still emit success so widget doesn't stay stuck; it will fall back to full image
      ThumbnailService.instance.emit(
        ThumbnailEvent(
          thumbnailPath: stabThumbnailPath,
          status: ThumbnailStatus.success,
          projectId: projectId,
          timestamp: timestamp,
        ),
      );
    }
  }

  /// Creates thumbnail and waits for completion. Use this for manual
  /// restabilization where we need the thumbnail ready before UI updates.
  Future<String> createStabThumbnailFromRawPath(String rawPhotoPath) async {
    final String stabilizedPath = await StabUtils.getStabilizedImagePath(
      rawPhotoPath,
      projectId,
      projectOrientation,
    );
    final String pngPath = path.setExtension(stabilizedPath, '.png');
    await createStabThumbnail(pngPath);
    return getStabThumbnailPath(pngPath);
  }

  Future<void> _emitThumbnailFailure(
    String rawPhotoPath,
    ThumbnailStatus status,
  ) async {
    final String timestamp = path
        .basenameWithoutExtension(rawPhotoPath)
        .replaceAll('_flipped', '')
        .replaceAll('_rotated_counter_clockwise', '')
        .replaceAll('_rotated_clockwise', '');
    final String stabilizedPath = await StabUtils.getStabilizedImagePath(
      rawPhotoPath,
      projectId,
      projectOrientation,
    );
    // Pass preserveAlpha explicitly so the path matches createStabThumbnail's
    // path for the same project. Without this, auto-detect returns .jpg when
    // the file doesn't exist yet (failure case), diverging from the .png path
    // that createStabThumbnail emits for transparent projects.
    final String thumbnailPath = getStabThumbnailPath(
      path.setExtension(stabilizedPath, '.png'),
      preserveAlpha: backgroundColorBGR == null,
    );

    ThumbnailService.instance.emit(
      ThumbnailEvent(
        thumbnailPath: thumbnailPath,
        status: status,
        projectId: projectId,
        timestamp: timestamp,
      ),
    );
  }

  Future<(double?, double?)> _calculateRotationAndScale(
    String rawPhotoPath,
    int imgWidth,
    int imgHeight,
    Rect? targetBoundingBox,
    userRanOutOfSpaceCallback, {
    Uint8List? cvBytes,
    List<FaceLike>? preloadedFaces,
    int? preselectedFaceIndex,
  }) async {
    try {
      if (projectType == "face") {
        return await _calculateRotationAngleAndScaleFace(
          rawPhotoPath,
          imgWidth,
          imgHeight,
          targetBoundingBox,
          userRanOutOfSpaceCallback,
          cvBytes: cvBytes,
          preloadedFaces: preloadedFaces,
          preselectedFaceIndex: preselectedFaceIndex,
        );
      } else if (projectType == "cat" || projectType == "dog") {
        return await _calculateRotationAngleAndScaleAnimal(
          rawPhotoPath,
          imgWidth,
          imgHeight,
          targetBoundingBox,
          userRanOutOfSpaceCallback,
          cvBytes: cvBytes,
          preloadedFaces: preloadedFaces,
          preselectedFaceIndex: preselectedFaceIndex,
        );
      } else if (projectType == "pregnancy") {
        final Uint8List? bytes =
            cvBytes ??
            await FormatDecodeUtils.loadCvCompatibleBytes(rawPhotoPath);
        if (bytes == null) return (null, null);
        return await _calculateRotationAngleAndScalePregnancy(bytes);
      } else if (projectType == "musc") {
        final Uint8List? bytes =
            cvBytes ??
            await FormatDecodeUtils.loadCvCompatibleBytes(rawPhotoPath);
        if (bytes == null) return (null, null);
        return await _calculateRotationAngleAndScaleMusc(bytes);
      } else {
        return (null, null);
      }
    } on ModelsNotReadyException {
      rethrow;
    } catch (e) {
      LogService.instance.log("Error caught: $e");
      return (null, null);
    }
  }

  /// Shared scaffold for eye-based rotation/scale calculation (face, cat, dog).
  ///
  /// Uses [preloadedFaces] if provided (avoiding a redundant detection call),
  /// otherwise calls [getFacesFromRawPhotoPath]. Handles [targetBoundingBox]
  /// selection, extracts eyes, then delegates multi-face selection to
  /// [selectEyes]. Validates the result, stores [originalEyePositions] and
  /// returns the eye metrics.
  Future<(double?, double?)> _calculateRotationAngleAndScaleEye(
    String rawPhotoPath,
    int imgWidth,
    int imgHeight,
    Rect? targetBoundingBox,
    String noFacesLogMessage, {
    Uint8List? cvBytes,
    List<FaceLike>? preloadedFaces,
    required Future<List<Point<double>?>> Function(
      List<dynamic> facesToUse,
      List<Point<double>?> eyes,
    )
    selectEyes,
  }) async {
    final List<dynamic>? faces;
    if (preloadedFaces != null) {
      faces = preloadedFaces;
    } else {
      final bool noFaceSizeFilter = targetBoundingBox != null;
      faces = await getFacesFromRawPhotoPath(
        rawPhotoPath,
        imgWidth,
        filterByFaceSize: !noFaceSizeFilter,
        cvBytes: cvBytes,
      );
    }

    if (faces == null || faces.isEmpty) {
      LogService.instance.log(noFacesLogMessage);
      return (null, null);
    }

    List<dynamic> facesToUse = faces;
    if (targetBoundingBox != null) {
      final idx = await _pickFaceIndexByBoxAsync(faces, targetBoundingBox);
      if (idx != -1) {
        facesToUse = [faces[idx]];
        _currentSelectedFaceIndex = idx;
      }
    }

    List<Point<double>?> eyes = await getEyesFromFacesAsync(facesToUse);

    if (facesToUse.length > 1) {
      eyes = await selectEyes(facesToUse, eyes);
    }

    if (!_areEyesValid(eyes)) {
      await DB.instance.setPhotoNoFacesFound(
        path.basenameWithoutExtension(rawPhotoPath),
        projectId,
      );
      unawaited(
        _emitThumbnailFailure(rawPhotoPath, ThumbnailStatus.noFacesFound),
      );
      return (null, null);
    }

    originalEyePositions = eyes;
    return _calculateEyeMetrics(eyes);
  }

  /// Cat/dog stabilization: like face but without embedding-based multi-face
  /// matching. A subject the user picked ("Stabilize on Other Faces") is
  /// stored with the cached detections and honored here on every later run,
  /// as for faces; otherwise the centermost animal is used and recorded.
  Future<(double?, double?)> _calculateRotationAngleAndScaleAnimal(
    String rawPhotoPath,
    int imgWidth,
    int imgHeight,
    Rect? targetBoundingBox,
    userRanOutOfSpaceCallback, {
    Uint8List? cvBytes,
    List<FaceLike>? preloadedFaces,
    int? preselectedFaceIndex,
  }) async {
    return _calculateRotationAngleAndScaleEye(
      rawPhotoPath,
      imgWidth,
      imgHeight,
      targetBoundingBox,
      "No $projectType faces found.",
      cvBytes: cvBytes,
      preloadedFaces: preloadedFaces,
      selectEyes: (facesToUse, eyes) async {
        if (_isValidSelectedFaceIndex(
          preselectedFaceIndex,
          facesToUse.length,
        )) {
          final selectedEyes = _eyesForFaceIndex(eyes, preselectedFaceIndex!);
          if (selectedEyes != null) {
            _currentSelectedFaceIndex = preselectedFaceIndex;
            LogService.instance.log(
              "Using cached selected $projectType at index "
              "$preselectedFaceIndex",
            );
            return selectedEyes;
          }
        }
        // No embedding support for cat/dog: use the centermost subject and
        // remember which one so the cache row records the choice.
        LogService.instance.log(
          "Multiple ${projectType}s detected, using centermost",
        );
        return _selectCentermostEyesAndRememberIndex(
          eyes,
          facesToUse,
          imgWidth,
          imgHeight,
        );
      },
    );
  }

  Future<(double?, double?)> _calculateRotationAngleAndScaleFace(
    String rawPhotoPath,
    int imgWidth,
    int imgHeight,
    Rect? targetBoundingBox,
    userRanOutOfSpaceCallback, {
    Uint8List? cvBytes,
    List<FaceLike>? preloadedFaces,
    int? preselectedFaceIndex,
  }) async {
    // Reset face tracking for this photo
    _currentFaceCount = null;
    _currentEmbedding = null;
    _currentSelectedFaceIndex = null;

    final List<FaceLike> faces;
    if (preloadedFaces != null) {
      if (preloadedFaces.isEmpty) {
        LogService.instance.log("No faces found (preloaded empty).");
        return (null, null);
      }
      faces = preloadedFaces;
      _currentFaceCount = faces.length;
      if (_isValidSelectedFaceIndex(preselectedFaceIndex, faces.length)) {
        _currentSelectedFaceIndex = preselectedFaceIndex;
      } else if (faces.length == 1) {
        _currentSelectedFaceIndex = 0;
      }
    } else {
      // Load faces up front to track count and extract embedding before delegating.
      final bool noFaceSizeFilter = targetBoundingBox != null;
      final detected = await getFacesFromRawPhotoPath(
        rawPhotoPath,
        imgWidth,
        filterByFaceSize: !noFaceSizeFilter,
        cvBytes: cvBytes,
      );
      if (detected == null || detected.isEmpty) {
        LogService.instance.log("No faces found.");
        return (null, null);
      }
      // Both cat/dog and face detection paths produce FaceLike instances;
      // getFacesFromRawPhotoPath's List<dynamic> return type is historical.
      faces = detected.cast<FaceLike>();

      // Track face count for embedding storage
      _currentFaceCount = faces.length;

      // For single-face photos, extract embedding for future reference
      if (faces.length == 1) {
        _currentSelectedFaceIndex = 0;
        await _extractAndStoreEmbedding(rawPhotoPath);
      }
    }

    return _calculateRotationAngleAndScaleEye(
      rawPhotoPath,
      imgWidth,
      imgHeight,
      targetBoundingBox,
      "No faces found.",
      preloadedFaces: faces,
      selectEyes: (facesToUse, eyes) async {
        if (_isValidSelectedFaceIndex(
          preselectedFaceIndex,
          facesToUse.length,
        )) {
          final selectedEyes = _eyesForFaceIndex(eyes, preselectedFaceIndex!);
          if (selectedEyes != null) {
            _currentSelectedFaceIndex = preselectedFaceIndex;
            LogService.instance.log(
              "Using cached selected face at index $preselectedFaceIndex",
            );
            return selectedEyes;
          }
        }

        // Multiple faces detected; try embedding-based selection first
        final int? embeddingPickedIdx = await _tryPickFaceByEmbedding(
          rawPhotoPath,
          facesToUse.length,
        );

        if (embeddingPickedIdx != null && embeddingPickedIdx >= 0) {
          // Embedding match found; use that face
          LogService.instance.log(
            "Using embedding-matched face at index $embeddingPickedIdx",
          );
          final int li = 2 * embeddingPickedIdx;
          final int ri = li + 1;
          if (ri < eyes.length && eyes[li] != null && eyes[ri] != null) {
            _currentSelectedFaceIndex = embeddingPickedIdx;
            return [eyes[li]!, eyes[ri]!];
          } else {
            // Fallback to centermost if eyes extraction failed for matched face
            return _selectCentermostEyesAndRememberIndex(
              eyes,
              facesToUse,
              imgWidth,
              imgHeight,
            );
          }
        } else {
          // No usable reference, or matching failed; fallback to centermost
          LogService.instance.log("No embedding match, using centermost face");
          return _selectCentermostEyesAndRememberIndex(
            eyes,
            facesToUse,
            imgWidth,
            imgHeight,
          );
        }
      },
    );
  }

  /// Tries to pick the correct face using embedding similarity.
  /// Returns the face index if a reference embedding was found and matching succeeded.
  /// Returns null or -1 if there is no reference embedding from the current
  /// model, or matching failed (fallback to centermost).
  /// Uses cached PNG bytes and raw faces from previous detection to avoid redundant work.
  Future<int?> _tryPickFaceByEmbedding(
    String rawPhotoPath,
    int faceCount,
  ) async {
    try {
      final String timestamp = path.basenameWithoutExtension(rawPhotoPath);

      // Query for the closest single-face photo's embedding
      var closestSingleFace = await DB.instance.getClosestSingleFacePhoto(
        timestamp,
        projectId,
      );
      // Right after an upgrade every reference can still be an older model's.
      if (closestSingleFace == null &&
          await FaceEmbeddingRefresh.instance.refreshNearest(
            projectId,
            timestamp,
          )) {
        closestSingleFace = await DB.instance.getClosestSingleFacePhoto(
          timestamp,
          projectId,
        );
      }

      if (closestSingleFace == null) {
        LogService.instance.log(
          "No single-face reference photos found for embedding matching",
        );
        return null;
      }

      final Uint8List? embeddingBytes =
          closestSingleFace['faceEmbedding'] as Uint8List?;
      if (embeddingBytes == null) {
        return null;
      }

      final Float32List referenceEmbedding = StabUtils.bytesToEmbedding(
        embeddingBytes,
      );
      final String refTimestamp = closestSingleFace['timestamp'] as String;
      LogService.instance.log(
        "Using reference embedding from photo $refTimestamp for face matching",
      );

      final Uint8List? imageBytes =
          _lastCvBytes ??
          await FormatDecodeUtils.loadCvCompatibleBytes(rawPhotoPath);
      if (imageBytes == null) return null;

      final List<dynamic>? rawFaces = _lastRawFaces;

      final int bestIdx = await StabUtils.pickFaceIndexByEmbedding(
        referenceEmbedding,
        imageBytes,
        preDetectedFaces: rawFaces?.cast(),
      );

      return bestIdx;
    } catch (e) {
      LogService.instance.log("Error in embedding-based face selection: $e");
      return null;
    }
  }

  /// Extracts and stores the face embedding for a single-face photo.
  Future<void> _extractAndStoreEmbedding(String rawPhotoPath) async {
    try {
      final Uint8List? imageBytes =
          _lastCvBytes ??
          await FormatDecodeUtils.loadCvCompatibleBytes(rawPhotoPath);
      if (imageBytes == null) return;

      // Reuse the face detected for this photo when available, running the
      // embedding model directly skips the redundant detection pass inside
      // getFaceEmbeddingFromBytes (and aligns on the same face the
      // stabilization itself used).
      final List<dynamic>? rawFaces = _lastRawFaces;
      final Float32List? embedding;
      if (rawFaces != null && rawFaces.isNotEmpty) {
        embedding = await StabUtils.getFaceEmbeddingForFace(
          rawFaces.first,
          imageBytes,
        );
      } else {
        embedding = await StabUtils.getFaceEmbeddingFromBytes(imageBytes);
      }

      if (embedding != null) {
        _currentEmbedding = embedding;
        LogService.instance.log(
          "Extracted face embedding (${embedding.length} dims) for single-face photo",
        );
      }
    } catch (e) {
      LogService.instance.log("Error extracting face embedding: $e");
    }
  }

  // ============================================================
  // ISOLATE-BACKED COORDINATE PROCESSING METHODS
  // ============================================================

  /// Filters faces to valid eye pairs and selects the centermost when
  /// multiple remain. Runs inline: the math is microseconds of arithmetic on
  /// a handful of coordinates, far cheaper than an isolate round-trip.
  Future<List<Point<double>?>> _filterAndCenterEyesAsync(
    List<dynamic> stabFaces,
  ) async {
    if (stabFaces.isEmpty) return [];

    final facesData = stabFaces.map((f) => (f as FaceLike).toMap()).toList();

    final List<dynamic> result = IsolatePool.filterAndCenterEyesSync({
      'faces': facesData,
      'imgWidth': canvasWidth,
      'imgHeight': canvasHeight,
      'eyeDistanceGoal': eyeDistanceGoal,
    });

    if (result.isEmpty) return [];

    return result.map((e) {
      if (e == null) return null;
      final list = e as List;
      return Point<double>(
        (list[0] as num).toDouble(),
        (list[1] as num).toDouble(),
      );
    }).toList();
  }

  /// Extracts eye coordinates from faces. Runs inline (see
  /// [_filterAndCenterEyesAsync]).
  Future<List<Point<double>?>> getEyesFromFacesAsync(
    List<dynamic> faces,
  ) async {
    if (faces.isEmpty) return [];

    final facesData = faces.map((f) => (f as FaceLike).toMap()).toList();

    final List<dynamic> result = IsolatePool.getEyesFromFacesSync({
      'faces': facesData,
    });

    return result.map((e) {
      if (e == null) return null;
      final list = e as List;
      return Point<double>(
        (list[0] as num).toDouble(),
        (list[1] as num).toDouble(),
      );
    }).toList();
  }

  List<Point<double>>? _eyesForFaceIndex(
    List<Point<double>?> eyes,
    int faceIndex,
  ) {
    final int li = 2 * faceIndex;
    final int ri = li + 1;
    if (faceIndex < 0 || ri >= eyes.length) return null;

    final leftEye = eyes[li];
    final rightEye = eyes[ri];
    if (leftEye == null || rightEye == null) return null;

    return [leftEye, rightEye];
  }

  Future<List<Point<double>>> _selectCentermostEyesAndRememberIndex(
    List<Point<double>?> eyes,
    List<dynamic> faces,
    int imgWidth,
    int imgHeight,
  ) async {
    final int? selectedFaceIndex = _pickCentermostFaceIndex(
      eyes,
      faces,
      imgWidth,
      imgHeight,
    );
    if (selectedFaceIndex != null) {
      final selectedEyes = _eyesForFaceIndex(eyes, selectedFaceIndex);
      if (selectedEyes != null) {
        _currentSelectedFaceIndex = selectedFaceIndex;
        return selectedEyes;
      }
    }

    return getCentermostEyesAsync(eyes, faces, imgWidth, imgHeight);
  }

  int? _pickCentermostFaceIndex(
    List<Point<double>?> eyes,
    List<dynamic> faces,
    int imgWidth,
    int imgHeight,
  ) {
    double smallestDistance = double.infinity;
    int? selectedFaceIndex;

    final double marginPx = max(4.0, imgWidth * 0.01);
    bool touchesEdge(Rect bbox) {
      return bbox.left <= marginPx ||
          bbox.top <= marginPx ||
          bbox.right >= imgWidth - marginPx ||
          bbox.bottom >= imgHeight - marginPx;
    }

    final int pairCount = eyes.length ~/ 2;
    final int limit = faces.length < pairCount ? faces.length : pairCount;

    for (var i = 0; i < limit; i++) {
      final face = faces[i] as FaceLike;
      if (face.leftEye == null || face.rightEye == null) continue;
      if (touchesEdge(face.boundingBox)) continue;

      final selectedEyes = _eyesForFaceIndex(eyes, i);
      if (selectedEyes == null) continue;

      final double distance =
          (selectedEyes[0].x - imgWidth ~/ 2).abs() +
          (selectedEyes[1].x - imgWidth ~/ 2).abs();

      if (distance < smallestDistance) {
        smallestDistance = distance;
        selectedFaceIndex = i;
      }
    }

    if (selectedFaceIndex == null &&
        eyes.length >= 2 &&
        eyes[0] != null &&
        eyes[1] != null) {
      selectedFaceIndex = 0;
    }

    return selectedFaceIndex;
  }

  /// Selects the centermost eye pair across faces. Runs inline (see
  /// [_filterAndCenterEyesAsync]).
  Future<List<Point<double>>> getCentermostEyesAsync(
    List<Point<double>?> eyes,
    List<dynamic> faces,
    int imgWidth,
    int imgHeight,
  ) async {
    if (eyes.isEmpty || faces.isEmpty) return [];

    final eyesData = eyes.map((e) => e != null ? [e.x, e.y] : null).toList();
    final facesData = faces.map((f) => (f as FaceLike).toMap()).toList();

    final List<dynamic> result = IsolatePool.getCentermostEyesSync({
      'eyes': eyesData,
      'faces': facesData,
      'imgWidth': imgWidth,
      'imgHeight': imgHeight,
    });

    if (result.isEmpty) return [];

    return result.map((e) {
      final list = e as List;
      return Point<double>(
        (list[0] as num).toDouble(),
        (list[1] as num).toDouble(),
      );
    }).toList();
  }

  /// Picks the face index best matching a target box. Runs inline (see
  /// [_filterAndCenterEyesAsync]).
  Future<int> _pickFaceIndexByBoxAsync(
    List<dynamic> faces,
    Rect targetBox,
  ) async {
    if (faces.isEmpty) return -1;

    final facesData = faces.map((f) => (f as FaceLike).toMap()).toList();

    return IsolatePool.pickFaceIndexByBoxSync({
      'faces': facesData,
      'targetBox': [
        targetBox.left,
        targetBox.top,
        targetBox.right,
        targetBox.bottom,
      ],
    });
  }

  /// Runs the pose detector and returns the first detected pose, or null if none found.
  Future<pose.Pose?> _detectFirstPose(Uint8List cvBytes) async {
    List<pose.Pose>? poses;
    try {
      poses = await _poseDetector?.detect(cvBytes);
    } on ModelsNotReadyException {
      rethrow;
    } catch (e) {
      LogService.instance.log("Error caught => $e");
    }
    if (poses == null || poses.isEmpty) return null;
    return poses.first;
  }

  Future<(double?, double?)> _calculateRotationAngleAndScalePregnancy(
    Uint8List cvBytes,
  ) async {
    final pose.Pose? p = await _detectFirstPose(cvBytes);
    if (p == null) return (null, null);
    final Point rightAnklePos = Point(
      p.getLandmark(pose.PoseLandmarkType.rightAnkle)!.x,
      p.getLandmark(pose.PoseLandmarkType.rightAnkle)!.y,
    );
    final Point nosePos = Point(
      p.getLandmark(pose.PoseLandmarkType.nose)!.x,
      p.getLandmark(pose.PoseLandmarkType.nose)!.y,
    );

    originalRightAnkleX = rightAnklePos.x.toDouble();
    originalRightAnkleY = rightAnklePos.y.toDouble();
    final double verticalDistance = (originalRightAnkleY - nosePos.y).abs();
    final double horizontalDistance = (originalRightAnkleX - nosePos.x).abs();
    double hypotenuse = sqrt(
      pow(verticalDistance, 2) + pow(horizontalDistance, 2),
    );
    if (hypotenuse < 1.0) return (null, null);
    double scaleFactor = bodyDistanceGoal / hypotenuse;
    double rotationDegreesRaw =
        90 - (atan2(verticalDistance, horizontalDistance) * (180 / pi));
    double rotationGoal = 6;
    double rotationDegrees = (rotationGoal - rotationDegreesRaw);

    return (scaleFactor, rotationDegrees);
  }

  Future<(double?, double?)> _calculateRotationAngleAndScaleMusc(
    Uint8List cvBytes,
  ) async {
    final pose.Pose? p = await _detectFirstPose(cvBytes);
    if (p == null) return (null, null);
    final Point leftHipPos = Point(
      p.getLandmark(pose.PoseLandmarkType.leftHip)!.x,
      p.getLandmark(pose.PoseLandmarkType.leftHip)!.y,
    );
    final Point rightHipPos = Point(
      p.getLandmark(pose.PoseLandmarkType.rightHip)!.x,
      p.getLandmark(pose.PoseLandmarkType.rightHip)!.y,
    );

    originalRightHipX = rightHipPos.x.toDouble();
    originalRightHipY = rightHipPos.y.toDouble();
    final num verticalDistance = (rightHipPos.y - leftHipPos.y).abs();
    final num horizontalDistance = (rightHipPos.x - leftHipPos.x).abs();
    double rotationDegrees =
        atan2(verticalDistance, horizontalDistance) *
        (180 / pi) *
        (rightHipPos.y > leftHipPos.y ? -1 : 1);
    double hypotenuse = sqrt(
      pow(verticalDistance.toDouble(), 2) +
          pow(horizontalDistance.toDouble(), 2),
    );
    if (hypotenuse < 1.0) return (null, null);
    double scaleFactor = eyeDistanceGoal / hypotenuse;

    return (scaleFactor, rotationDegrees);
  }

  /// Returns the thumbnail path for a stabilized photo.
  /// When [preserveAlpha] is null (default), checks if a .png thumbnail exists
  /// first, then falls back to .jpg. When explicitly set, uses that format.
  static String getStabThumbnailPath(
    String stabilizedPhotoPath, {
    bool? preserveAlpha,
  }) {
    final String dirname = path.dirname(stabilizedPhotoPath);
    final String basenameWithoutExt = path.basenameWithoutExtension(
      stabilizedPhotoPath,
    );
    final thumbDir = path.join(dirname, DirUtils.thumbnailDirname);

    // If explicitly specified, use that format
    if (preserveAlpha != null) {
      final ext = preserveAlpha ? '.png' : '.jpg';
      return path.join(thumbDir, "$basenameWithoutExt$ext");
    }

    // Auto-detect: prefer .png if it exists, otherwise .jpg
    final pngPath = path.join(thumbDir, "$basenameWithoutExt.png");
    if (File(pngPath).existsSync()) {
      return pngPath;
    }
    return path.join(thumbDir, "$basenameWithoutExt.jpg");
  }

  (double?, double?) _calculateTranslateData(
    double scaleFactor,
    double rotationDegrees,
    int imgWidth,
    int imgHeight,
  ) {
    num goalX;
    num goalY;
    if (_isEyeBasedProject) {
      goalX = leftEyeXGoal;
      goalY = bothEyesYGoal;
    } else if (projectType == "pregnancy") {
      goalX = pregRightAnkleXGoal;
      goalY = pregRightAnkleYGoal;
    } else {
      goalX = muscRightHipXGoal;
      goalY = muscRightHipYGoal;
    }
    Map<String, double> transformedPoint = transformPoint(
      scaleFactor,
      rotationDegrees,
      imgWidth,
      imgHeight,
    );
    double? translateX = (goalX - transformedPoint['x']!);
    double? translateY = (goalY - transformedPoint['y']!);
    return (translateX, translateY);
  }

  /// Not in an isolate that a cancellation can kill, see [IsolatePool].
  static Future<String> saveBytesToPngFile(
    Uint8List imageBytes,
    String saveToPath,
  ) async {
    await DirUtils.createDirectoryIfNotExists(saveToPath);
    try {
      await replaceFile(saveToPath, imageBytes, mayOverwrite: true);
      return 'success';
    } catch (e) {
      LogService.instance.log('Could not save a frame: $e');
      return isDiskFull(e) ? 'NoSpaceLeftError' : 'Error';
    }
  }

  (double, double, double, double) _calculateOvershots(
    List<Point<double>?> eyes,
    Point<double> goalLeftEye,
    Point<double> goalRightEye,
  ) {
    final double overshotLeftX = eyes[0]!.x - goalLeftEye.x;
    final double overshotLeftY = eyes[0]!.y - goalLeftEye.y;
    final double overshotRightX = eyes[1]!.x - goalRightEye.x;
    final double overshotRightY = eyes[1]!.y - goalRightEye.y;
    return (overshotLeftX, overshotLeftY, overshotRightX, overshotRightY);
  }

  (double, double) _calculateNewTranslations(
    double translateX,
    double translateY,
    double overshotLeftX,
    double overshotRightX,
    double overshotLeftY,
    double overshotRightY,
  ) {
    final double overshotAverageX = (overshotLeftX + overshotRightX) / 2;
    final double overshotAverageY = (overshotLeftY + overshotRightY) / 2;
    final double newTranslateX = translateX - overshotAverageX.toDouble();
    final double newTranslateY = translateY - overshotAverageY.toDouble();
    return (newTranslateX, newTranslateY);
  }

  List<Point<double>> getCentermostEyes(
    List<Point<double>?> eyes,
    List<dynamic> faces,
    int imgWidth,
    int imgHeight,
  ) {
    double smallestDistance = double.infinity;
    List<Point<double>> centeredEyes = [];

    // Filter to faces with detected eyes
    faces = faces.where((face) {
      return face.leftEye != null && face.rightEye != null;
    }).toList();

    final double marginPx = max(4.0, imgWidth * 0.01);

    bool touchesEdge(Rect bbox) {
      return bbox.left <= marginPx ||
          bbox.top <= marginPx ||
          bbox.right >= imgWidth - marginPx ||
          bbox.bottom >= imgHeight - marginPx;
    }

    final int pairCount = eyes.length ~/ 2;
    final int limit = faces.length < pairCount ? faces.length : pairCount;

    for (var i = 0; i < limit; i++) {
      final Rect bbox = faces[i].boundingBox;
      if (touchesEdge(bbox)) continue;

      final int li = 2 * i, ri = li + 1;
      final Point<double>? leftEye = eyes[li];
      final Point<double>? rightEye = eyes[ri];
      if (leftEye == null || rightEye == null) continue;

      final double distance =
          (leftEye.x - imgWidth ~/ 2).abs() +
          (rightEye.x - imgWidth ~/ 2).abs();

      if (distance < smallestDistance) {
        smallestDistance = distance;
        centeredEyes = [leftEye, rightEye];
      }
    }

    if (centeredEyes.isEmpty &&
        eyes.length >= 2 &&
        eyes[0] != null &&
        eyes[1] != null) {
      centeredEyes = [eyes[0]!, eyes[1]!];
    }

    eyes.clear();
    eyes.addAll(centeredEyes);
    return centeredEyes;
  }

  Uint8List? _lastCvBytes;
  List<dynamic>? _lastRawFaces;
  List<FaceLike>? _lastDetectedFaceLikes;

  /// Dispatches face detection to the correct detector based on project type.
  /// Used by multi-pass refinement to re-detect faces in stabilized images.
  Future<List<FaceLike>?> _detectFaces(
    Uint8List bytes, {
    bool filterByFaceSize = true,
    int? imageWidth,
  }) async {
    return StabUtils.getFacesFromBytesForProjectType(
      projectType,
      bytes,
      filterByFaceSize: filterByFaceSize,
      imageWidth: imageWidth,
    );
  }

  /// Detects faces from raw Mat bytes without PNG encode/decode overhead.
  Future<List<FaceLike>?> _detectFacesFromRaw(
    Map<String, dynamic> rawData, {
    bool filterByFaceSize = true,
    int? imageWidth,
  }) async {
    final data = rawData['data'] as Uint8List;
    final width = rawData['width'] as int;
    final height = rawData['height'] as int;
    final matType = rawData['matType'] as int;

    // Cat/dog detectors don't support Mat input: fall back to PNG
    if (projectType == 'cat' || projectType == 'dog') {
      final pngBytes = await StabUtils.encodeRawToPngAsync(
        data,
        width,
        height,
        matType,
      );
      if (pngBytes == null) return null;
      return _detectFaces(
        pngBytes,
        filterByFaceSize: filterByFaceSize,
        imageWidth: imageWidth,
      );
    }

    return StabUtils.getFacesFromRawMatBytes(
      data,
      width,
      height,
      matType,
      filterByFaceSize: filterByFaceSize,
    );
  }

  /// Like [_detectAndFilterEyes] but from raw Mat bytes.
  Future<List<Point<double>?>?> _detectAndFilterEyesFromRaw(
    Map<String, dynamic> rawData,
  ) async {
    final faces = await _detectFacesFromRaw(
      rawData,
      filterByFaceSize: false,
      imageWidth: canvasWidth,
    );
    if (faces == null) return null;
    final eyes = await _filterAndCenterEyesAsync(faces);
    if (!_areEyesValid(eyes)) return null;
    return eyes;
  }

  Future<List<dynamic>?> getFacesFromRawPhotoPath(
    String rawPhotoPath,
    int width, {
    bool filterByFaceSize = true,
    Uint8List? cvBytes,
  }) async {
    await _ensureReady();
    cvBytes ??= await FormatDecodeUtils.loadCvCompatibleBytes(rawPhotoPath);
    if (cvBytes == null) return null;
    _lastCvBytes = cvBytes;

    // Cat/dog don't return raw faces (no embedding support)
    if (projectType == "cat" || projectType == "dog") {
      final faces = await _detectFaces(
        cvBytes,
        filterByFaceSize: filterByFaceSize,
        imageWidth: width,
      );
      _lastRawFaces = null;
      _lastDetectedFaceLikes = faces;
      return faces;
    }

    final result = await StabUtils.getFacesFromBytesWithRaw(
      cvBytes,
      filterByFaceSize: filterByFaceSize,
      imageWidth: width,
    );

    if (result == null) return null;
    _lastRawFaces = result.$2;
    _lastDetectedFaceLikes = result.$1;

    return result.$1;
  }

  List<Point<double>?> getEyesFromFaces(dynamic faces) {
    final List<Point<double>?> eyes = [];
    for (final f in (faces as List)) {
      Point<double>? a = f.leftEye == null
          ? null
          : Point<double>(f.leftEye!.x.toDouble(), f.leftEye!.y.toDouble());
      Point<double>? b = f.rightEye == null
          ? null
          : Point<double>(f.rightEye!.x.toDouble(), f.rightEye!.y.toDouble());

      if (a == null || b == null) {
        final Rect bb = f.boundingBox as Rect;
        final double ey = bb.top + bb.height * 0.42;
        a = Point((bb.left + bb.width * 0.33), ey);
        b = Point((bb.left + bb.width * 0.67), ey);
      }

      if (a.x > b.x) {
        final tmp = a;
        a = b;
        b = tmp;
      }
      eyes
        ..add(a)
        ..add(b);
    }
    return eyes;
  }

  Future<void> setPhotoStabilized(
    String rawPhotoPath, {
    double? translateX,
    double? translateY,
    double? rotationDegrees,
    double? scaleFactor,
  }) async {
    final String timestamp = path.basenameWithoutExtension(rawPhotoPath);
    await DB.instance.setPhotoStabilized(
      timestamp,
      projectId,
      projectOrientation!, // Use cached value; initialized in initializeProjectSettings()
      aspectRatio,
      resolution,
      eyeOffsetX,
      eyeOffsetY,
      translateX: translateX,
      translateY: translateY,
      rotationDegrees: rotationDegrees,
      scaleFactor: scaleFactor,
    );
  }

  double calculateStabScore(
    List<Point<double>?> eyes,
    Point<double> goalLeftEye,
    Point<double> goalRightEye,
  ) {
    final double distanceLeftEye = calculateDistance(eyes[0]!, goalLeftEye);
    final double distanceRightEye = calculateDistance(eyes[1]!, goalRightEye);
    return ((distanceLeftEye + distanceRightEye) * 1000 / 2) / canvasHeight;
  }

  double calculateDistance(Point<double> point1, Point<double> point2) {
    return sqrt(pow(point1.x - point2.x, 2) + pow(point1.y - point2.y, 2));
  }

  bool correctionIsNeeded(
    double score,
    double overshotLeftX,
    double overshotRightX,
    double overshotLeftY,
    double overshotRightY,
  ) {
    if (score > 0.5) return true;
    return ((overshotLeftX > 0 && overshotRightX > 0) ||
        (overshotLeftX < 0 && overshotRightX < 0) ||
        (overshotLeftY > 0 && overshotRightY > 0) ||
        (overshotLeftY < 0 && overshotRightY < 0));
  }

  Future<void> copyFile(String sourcePath, String destinationPath) async {
    try {
      final File file = File(sourcePath);
      if (await file.exists()) {
        await file.copy(destinationPath);
      }
    } catch (e) {
      LogService.instance.log('Error copying file: $e');
    }
  }

  Map<String, double> transformPoint(
    double scaleFactor,
    double rotationDegrees,
    int imgWidth,
    int imgHeight,
  ) {
    final double originalPointX;
    final double originalPointY;
    if (_isEyeBasedProject) {
      originalPointX = originalEyePositions![0]!.x.toDouble();
      originalPointY = originalEyePositions![0]!.y.toDouble();
    } else if (projectType == "pregnancy") {
      originalPointX = originalRightAnkleX;
      originalPointY = originalRightAnkleY;
    } else {
      originalPointX = originalRightHipX;
      originalPointY = originalRightHipY;
    }
    return transformPointByCanvasSize(
      originalPointX: originalPointX,
      originalPointY: originalPointY,
      scale: scaleFactor,
      rotationDegrees: rotationDegrees,
      canvasWidth: canvasWidth.toDouble(),
      canvasHeight: canvasHeight.toDouble(),
      originalWidth: imgWidth.toDouble(),
      originalHeight: imgHeight.toDouble(),
    );
  }

  Map<String, double> transformPointByCanvasSize({
    required double originalPointX,
    required double originalPointY,
    required double scale,
    required double rotationDegrees,
    required double canvasWidth,
    required double canvasHeight,
    required double originalWidth,
    required double originalHeight,
  }) {
    double scaledWidth = originalWidth * scale;
    double scaledHeight = originalHeight * scale;

    double translatedX = originalPointX * scale - scaledWidth / 2;
    double translatedY = originalPointY * scale - scaledHeight / 2;

    double angleRadians = rotationDegrees * pi / 180;
    double rotatedX =
        translatedX * cos(angleRadians) - translatedY * sin(angleRadians);
    double rotatedY =
        translatedX * sin(angleRadians) + translatedY * cos(angleRadians);

    double finalX =
        rotatedX + scaledWidth / 2 + (canvasWidth - scaledWidth) / 2;
    double finalY =
        rotatedY + scaledHeight / 2 + (canvasHeight - scaledHeight) / 2;

    return {'x': finalX, 'y': finalY};
  }

  (double, double) _calculateEyeMetrics(List<Point<double>?> detectedEyes) {
    final Point<double> leftEye = detectedEyes[0]!;
    final Point<double> rightEye = detectedEyes[1]!;
    final double verticalDistance = (rightEye.y - leftEye.y).abs();
    final double horizontalDistance = (rightEye.x - leftEye.x).abs();
    double rotationDegrees =
        atan2(verticalDistance, horizontalDistance) *
        (180 / pi) *
        (rightEye.y > leftEye.y ? -1 : 1);
    double hypotenuse = sqrt(
      pow(verticalDistance, 2) + pow(horizontalDistance, 2),
    );
    if (hypotenuse < 1.0) return (1.0, 0.0);
    double scaleFactor = eyeDistanceGoal / hypotenuse;

    return (scaleFactor, rotationDegrees);
  }

  /// Returns true if [eyes] has at least two non-null entries.
  bool _areEyesValid(List<Point<double>?>? eyes) {
    return eyes != null &&
        eyes.length >= 2 &&
        eyes[0] != null &&
        eyes[1] != null;
  }

  /// Returns the Euclidean distance between the two eye points.
  double _eyeDistance(List<Point<double>?> eyes) {
    return sqrt(
      pow(eyes[1]!.x - eyes[0]!.x, 2) + pow(eyes[1]!.y - eyes[0]!.y, 2),
    );
  }
}
