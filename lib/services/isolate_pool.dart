import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:opencv_dart/opencv_dart.dart' as cv;

import 'log_service.dart';
import '../utils/atomic_file.dart';
import '../utils/colour_profile.dart';
import '../utils/face_box_transform.dart';
import '../utils/frame_encoder.dart';
import '../utils/platform_utils.dart';

/// A task to be executed by a worker isolate.
class IsolateTask {
  final String operation;
  final Map<String, dynamic> params;
  final Completer<dynamic> completer;

  IsolateTask(this.operation, this.params, this.completer);
}

/// A persistent worker isolate that can process multiple tasks.
class _Worker {
  final Isolate isolate;
  final SendPort sendPort;
  final ReceivePort receivePort;
  bool isBusy = false;

  _Worker(this.isolate, this.sendPort, this.receivePort);

  Future<void> dispose() async {
    receivePort.close();
    isolate.kill(priority: Isolate.immediate);
  }
}

/// A pool of persistent worker isolates for image processing operations.
///
/// This eliminates the 10-50ms overhead of spawning/killing isolates per operation.
/// Workers are spawned once and reused for multiple tasks.
///
/// Usage:
/// ```dart
/// // Initialize once at app start
/// await IsolatePool.instance.initialize();
///
/// // Execute operations
/// final result = await IsolatePool.instance.execute('stabilizeCV', {...});
///
/// // Cleanup on app exit
/// await IsolatePool.instance.dispose();
/// ```
class IsolatePool {
  IsolatePool._internal();

  static final IsolatePool _instance = IsolatePool._internal();
  static IsolatePool get instance => _instance;

  /// Number of worker isolates to maintain.
  /// Desktop: 4 workers, Mobile: 2 workers.
  static int get workerCount {
    if (isDesktop) {
      return 4;
    }
    return 2;
  }

  final List<_Worker> _workers = [];
  final List<IsolateTask> _taskQueue = [];
  final Map<int, List<IsolateTask>> _stickyQueue = {};
  final Set<ReceivePort> _activeResponsePorts = {};
  bool _initialized = false;
  bool _isShuttingDown = false;
  int _generation = 0;

  /// Whether the pool is initialized and ready.
  bool get isInitialized => _initialized;

  /// Number of pending tasks in the queue.
  int get queueLength => _taskQueue.length;

  /// Number of busy workers.
  int get busyWorkers => _workers.where((w) => w.isBusy).length;

  /// Initialize the pool by spawning worker isolates.
  /// Call this once at app startup.
  Future<void> initialize() async {
    if (_initialized) return;

    final gen = _generation;
    LogService.instance.log(
      'IsolatePool: Initializing with $workerCount workers',
    );

    final workers = <_Worker>[];
    for (int i = 0; i < workerCount; i++) {
      final worker = await _spawnWorker();
      // killAll() was called while we were spawning; discard everything.
      if (gen != _generation) {
        worker.isolate.kill(priority: Isolate.immediate);
        for (final w in workers) {
          w.isolate.kill(priority: Isolate.immediate);
        }
        return;
      }
      workers.add(worker);
    }

    _workers.addAll(workers);
    _initialized = true;
    LogService.instance.log('IsolatePool: Initialized');
  }

  /// Spawn a new worker isolate.
  Future<_Worker> _spawnWorker() async {
    final receivePort = ReceivePort();
    final isolate = await Isolate.spawn(
      _workerEntryPoint,
      receivePort.sendPort,
    );

    // First message from worker is its SendPort
    final sendPort = await receivePort.first as SendPort;

    // Create new ReceivePort for subsequent messages
    final workerReceivePort = ReceivePort();
    sendPort.send(workerReceivePort.sendPort);

    return _Worker(isolate, sendPort, workerReceivePort);
  }

  /// Worker isolate entry point.
  static void _workerEntryPoint(SendPort mainSendPort) {
    final receivePort = ReceivePort();
    mainSendPort.send(receivePort.sendPort);

    cv.Mat? cachedSrcMat;
    String? cachedSrcId;

    receivePort.listen((message) async {
      if (message is Map<String, dynamic>) {
        final operation = message['operation'] as String;
        final params = message['params'] as Map<String, dynamic>;
        final replyPort = message['replyPort'] as SendPort;

        try {
          final result = await _executeOperation(
            operation,
            params,
            cachedSrcMat: cachedSrcMat,
            cachedSrcId: cachedSrcId,
            onCacheUpdate: (mat, id) {
              // Dispose the old cache before replacing it. The same id can
              // arrive again with a fresh Mat (an orientation retry decodes
              // the same photo again), and skipping the dispose then leaked
              // a full-size source Mat per retry.
              final old = cachedSrcMat;
              if (old != null && !identical(old, mat)) {
                old.dispose();
              }
              cachedSrcMat = mat;
              cachedSrcId = id;
            },
            onCacheClear: () {
              cachedSrcMat?.dispose();
              cachedSrcMat = null;
              cachedSrcId = null;
            },
          );
          replyPort.send({'success': true, 'result': result});
        } catch (e) {
          replyPort.send({'success': false, 'error': e.toString()});
        }
      }
    });
  }

  static ColourProfile _profileFor(Map<String, dynamic> params) {
    final srcBytes = params['srcBytes'];
    return params['profile'] as ColourProfile? ??
        (srcBytes is Uint8List
            ? readColourProfile(srcBytes)
            : ColourProfile.srgb);
  }

  static Uint8List? _thumbnailFromPng(Uint8List input) {
    var mat = cv.imdecode(input, cv.IMREAD_UNCHANGED);
    if (mat.isEmpty) {
      mat.dispose();
      return null;
    }

    // Thumbnails are always 8-bit JPEG: downcast 16-bit sources
    if (mat.type.depth != 0) {
      // depth 0 = CV_8U
      final mat8 = mat.convertTo(
        cv.MatType.CV_8UC(mat.channels),
        alpha: 1.0 / 256.0,
      );
      mat.dispose();
      mat = mat8;
    }

    cv.Mat composited;
    if (mat.channels == 4) {
      final bg = cv.Mat.zeros(mat.rows, mat.cols, cv.MatType.CV_8UC3);
      final channels = cv.split(mat);
      final bgr = cv.merge(
        cv.VecMat.fromList([channels[0], channels[1], channels[2]]),
      );
      final alpha = channels[3];
      bgr.copyTo(bg, mask: alpha);
      for (final ch in channels) {
        ch.dispose();
      }
      bgr.dispose();
      composited = bg;
    } else {
      composited = mat.clone();
    }
    mat.dispose();

    final aspectRatio = composited.rows / composited.cols;
    final height = (800 * aspectRatio).round();
    final thumb = cv.resize(composited, (
      800,
      height,
    ), interpolation: cv.INTER_CUBIC);
    composited.dispose();

    final (success, jpgBytes) = cv.imencode(
      '.jpg',
      thumb,
      params: cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, 90]),
    );
    thumb.dispose();
    return success ? carryColourProfile(input, jpgBytes) : null;
  }

  /// Execute an operation in the worker isolate.
  static Future<dynamic> _executeOperation(
    String operation,
    Map<String, dynamic> params, {
    cv.Mat? cachedSrcMat,
    String? cachedSrcId,
    void Function(cv.Mat, String)? onCacheUpdate,
    void Function()? onCacheClear,
  }) async {
    switch (operation) {
      case 'writePngFromBytes':
        // Atomic write: temp file + rename to prevent partial writes
        final filePath = params['filePath'] as String;
        final bytes = params['bytes'] as Uint8List;
        // Use unique temp name to prevent collision with concurrent writers
        final tempPath =
            '$filePath.${DateTime.now().microsecondsSinceEpoch}.tmp';
        final tempFile = File(tempPath);
        try {
          await tempFile.writeAsBytes(bytes, flush: true);
          // Delete target first for Windows compatibility
          final targetFile = File(filePath);
          if (await targetFile.exists()) {
            await targetFile.delete();
          }
          await tempFile.rename(filePath);
          return 'File written successfully';
        } catch (e) {
          // Clean up temp file on any failure
          try {
            if (await tempFile.exists()) await tempFile.delete();
          } catch (_) {}
          rethrow;
        }

      case 'writeJpg':
        final filePath = params['filePath'] as String;
        final bytes = params['bytes'] as Uint8List;
        final mat = cv.imdecode(bytes, cv.IMREAD_COLOR);
        if (mat.isEmpty) {
          mat.dispose();
          return 'Decoded mat is empty';
        }
        final (success, jpgBytes) = cv.imencode(
          '.jpg',
          mat,
          params: cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, 90]),
        );
        mat.dispose();
        if (success) {
          await replaceFile(
            filePath,
            carryColourProfile(bytes, jpgBytes),
            mayOverwrite: true,
          );
          return 'File written successfully';
        }
        return 'Failed to encode JPG';

      case 'compositeBlackPng':
        final input = params['bytes'] as Uint8List;
        final mat = cv.imdecode(input, cv.IMREAD_UNCHANGED);
        if (mat.isEmpty) {
          mat.dispose();
          return null;
        }

        cv.Mat result;
        if (mat.channels == 4) {
          final bgType =
              mat.type.depth ==
                  2 // CV_16U
              ? cv.MatType.CV_16UC3
              : cv.MatType.CV_8UC3;
          final bg = cv.Mat.zeros(mat.rows, mat.cols, bgType);
          final channels = cv.split(mat);
          final bgr = cv.merge(
            cv.VecMat.fromList([channels[0], channels[1], channels[2]]),
          );
          final alpha = channels[3];
          bgr.copyTo(bg, mask: alpha);
          for (final ch in channels) {
            ch.dispose();
          }
          bgr.dispose();
          result = bg;
        } else {
          result = mat.clone();
        }
        mat.dispose();

        final (success, pngBytes) = cv.imencode(
          '.png',
          result,
          params: cv.VecI32.fromList([cv.IMWRITE_PNG_COMPRESSION, 1]),
        );
        result.dispose();
        return success ? carryColourProfile(input, pngBytes) : null;

      case 'thumbnailFromPng':
        return _thumbnailFromPng(params['bytes'] as Uint8List);

      case 'thumbnailFromPngKeepAlpha':
        final inputAlpha = params['bytes'] as Uint8List;
        final matAlpha = cv.imdecode(inputAlpha, cv.IMREAD_UNCHANGED);
        if (matAlpha.isEmpty) {
          matAlpha.dispose();
          return null;
        }

        final aspectRatioAlpha = matAlpha.rows / matAlpha.cols;
        final heightAlpha = (800 * aspectRatioAlpha).round();
        final thumbAlpha = cv.resize(matAlpha, (
          800,
          heightAlpha,
        ), interpolation: cv.INTER_CUBIC);
        matAlpha.dispose();

        final (successAlpha, pngBytesAlpha) = cv.imencode(
          '.png',
          thumbAlpha,
          params: cv.VecI32.fromList([cv.IMWRITE_PNG_COMPRESSION, 1]),
        );
        thumbAlpha.dispose();
        return successAlpha
            ? carryColourProfile(inputAlpha, pngBytesAlpha)
            : null;

      case 'getImageDimensions':
        final bytes = params['bytes'] as Uint8List;
        final mat = cv.imdecode(bytes, cv.IMREAD_COLOR);
        if (mat.isEmpty) {
          mat.dispose();
          return null;
        }
        final dims = (mat.cols, mat.rows);
        mat.dispose();
        return dims;

      case 'cropFaceThumbnails':
        // Decode the raw source ONCE, then crop every requested face out of it.
        // Boxes arrive in the detector's successful-orientation space; they are
        // inverse-mapped to original-image pixels here (see FaceBoxTransform).
        // Returns a List<Uint8List?> aligned to the input box order — a null
        // entry means that one face could not be cropped (degenerate box, etc.).
        final cropBytes = params['bytes'] as Uint8List;
        final orientation = params['orientation'] as String;
        final rawBoxes = params['boxes'] as List<dynamic>;
        final maxDimension = (params['maxDimension'] as int?) ?? 256;
        final paddingFraction = (params['paddingFraction'] as double?) ?? 0.15;
        final quality = (params['quality'] as int?) ?? 85;

        final srcMat = cv.imdecode(cropBytes, cv.IMREAD_COLOR);
        if (srcMat.isEmpty) {
          srcMat.dispose();
          return null;
        }
        final cropProfile = readColourProfile(cropBytes);
        final int srcW = srcMat.cols;
        final int srcH = srcMat.rows;
        final List<Uint8List?> crops = [];
        for (final raw in rawBoxes) {
          final b = (raw as List).cast<num>();
          final bounds = FaceBoxTransform.originalSpaceCropBounds(
            b[0].toDouble(),
            b[1].toDouble(),
            b[2].toDouble(),
            b[3].toDouble(),
            orientation,
            srcW,
            srcH,
            paddingFraction: paddingFraction,
          );
          if (bounds == null) {
            crops.add(null);
            continue;
          }
          final (x, y, w, h) = bounds;
          cv.Mat? region;
          cv.Mat? resized;
          try {
            // region() returns a view over srcMat's pixels; resize/encode it
            // before srcMat is disposed (done after the loop).
            region = srcMat.region(cv.Rect(x, y, w, h));
            final int longest = w > h ? w : h;
            final double scale = longest > maxDimension
                ? maxDimension / longest
                : 1.0;
            final int tw = (w * scale).round().clamp(1, maxDimension);
            final int th = (h * scale).round().clamp(1, maxDimension);
            resized = cv.resize(region, (tw, th), interpolation: cv.INTER_AREA);
            final (ok, jpg) = cv.imencode(
              '.jpg',
              resized,
              params: cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, quality]),
            );
            crops.add(ok ? embedColourProfile(jpg, cropProfile) : null);
          } catch (_) {
            crops.add(null);
          } finally {
            region?.dispose();
            resized?.dispose();
          }
        }
        srcMat.dispose();
        return crops;

      case 'prepareSourceMat':
        // Decode the source once and cache it under srcId (the exact Mat the
        // warp would produce, using the same decode flags), returning its
        // dimensions. Lets the caller read image dimensions AND seed the
        // warp's source cache with a single decode, instead of decoding once
        // for dimensions and a second time for the warp. Dispatch via
        // executeSticky(srcId) so the cache lands on the warp's worker.
        final prepBytes = params['bytes'] as Uint8List;
        final prepSrcId = params['srcId'] as String;
        final prepPreserveBitDepth =
            params['preserveBitDepth'] as bool? ?? false;
        final prepFlag = prepPreserveBitDepth
            ? (cv.IMREAD_ANYDEPTH | cv.IMREAD_COLOR)
            : cv.IMREAD_COLOR;
        final prepMat = cv.imdecode(prepBytes, prepFlag);
        if (prepMat.isEmpty) {
          prepMat.dispose();
          return null;
        }
        final prepDims = (prepMat.cols, prepMat.rows);
        if (onCacheUpdate != null) {
          onCacheUpdate(prepMat, prepSrcId);
        } else {
          prepMat.dispose();
        }
        return prepDims;

      case 'stabilizeCV':
        final srcBytes = params['srcBytes'] as Uint8List?;
        final rotationDegrees = params['rotationDegrees'] as double;
        final scaleFactor = params['scaleFactor'] as double;
        final translateX = params['translateX'] as double;
        final translateY = params['translateY'] as double;
        final canvasWidth = params['canvasWidth'] as int;
        final canvasHeight = params['canvasHeight'] as int;
        final srcId = params['srcId'] as String?;
        final backgroundColorBGR = params['backgroundColorBGR'] as List<int>?;
        final preserveBitDepth = params['preserveBitDepth'] as bool? ?? false;
        final profile = _profileFor(params);
        // null backgroundColorBGR means transparent background
        final isTransparent = backgroundColorBGR == null;

        // Use cached source Mat if available and matching, otherwise decode
        cv.Mat srcMat;
        bool usedCache = false;
        bool srcMatCacheHandedOff = false;

        if (srcId != null &&
            cachedSrcId == srcId &&
            cachedSrcMat != null &&
            !cachedSrcMat.isEmpty) {
          // Cache hit; reuse decoded Mat
          srcMat = cachedSrcMat;
          usedCache = true;
        } else if (srcBytes != null) {
          // Cache miss; decode and optionally cache
          final decodeFlag = preserveBitDepth
              ? (cv.IMREAD_ANYDEPTH | cv.IMREAD_COLOR)
              : cv.IMREAD_COLOR;
          srcMat = cv.imdecode(srcBytes, decodeFlag);
          if (srcMat.isEmpty) {
            srcMat.dispose();
            return null;
          }
          // shouldCache implies srcId != null, safe to use directly
          if (srcId != null && onCacheUpdate != null) {
            onCacheUpdate(srcMat, srcId);
            srcMatCacheHandedOff = true;
          }
        } else {
          // No bytes and no cache; cannot proceed
          return null;
        }

        // For transparent backgrounds, convert to BGRA (4 channels)
        cv.Mat srcMatForWarp;
        bool needsDisposeSrcForWarp = false;
        if (isTransparent) {
          srcMatForWarp = cv.cvtColor(srcMat, cv.COLOR_BGR2BGRA);
          needsDisposeSrcForWarp = true;
        } else {
          srcMatForWarp = srcMat;
        }

        cv.Mat? rotMat;
        cv.Mat? dst;
        try {
          final iw = srcMatForWarp.cols;
          final ih = srcMatForWarp.rows;

          rotMat = cv.getRotationMatrix2D(
            cv.Point2f(iw / 2.0, ih / 2.0),
            -rotationDegrees,
            scaleFactor,
          );

          final offsetX = (canvasWidth - iw) / 2.0 + translateX;
          final offsetY = (canvasHeight - ih) / 2.0 + translateY;
          rotMat.set<double>(0, 2, rotMat.at<double>(0, 2) + offsetX);
          rotMat.set<double>(1, 2, rotMat.at<double>(1, 2) + offsetY);

          dst = cv.warpAffine(
            srcMatForWarp,
            rotMat,
            (canvasWidth, canvasHeight),
            flags: cv.INTER_CUBIC,
            borderMode: cv.BORDER_CONSTANT,
            borderValue: frameBorder(
              srcMatForWarp,
              backgroundColorBGR,
              profile,
            ),
          );

          final pngCompression = params['pngCompression'] as int? ?? 3;
          return encodeFrame(dst, profile, compression: pngCompression);
        } finally {
          rotMat?.dispose();
          dst?.dispose();
          if (needsDisposeSrcForWarp) {
            srcMatForWarp.dispose();
          }
          // Only dispose srcMat if we have sole ownership:
          // not cached (handed off to cache) and not from cache hit.
          if (!srcMatCacheHandedOff && !usedCache) {
            srcMat.dispose();
          }
        }

      case 'stabilizeCVRaw':
        final rawSrcBytes = params['srcBytes'] as Uint8List?;
        final rawRotationDegrees = params['rotationDegrees'] as double;
        final rawScaleFactor = params['scaleFactor'] as double;
        final rawTranslateX = params['translateX'] as double;
        final rawTranslateY = params['translateY'] as double;
        final rawCanvasWidth = params['canvasWidth'] as int;
        final rawCanvasHeight = params['canvasHeight'] as int;
        final rawSrcId = params['srcId'] as String?;
        final rawBackgroundColorBGR =
            params['backgroundColorBGR'] as List<int>?;
        final rawPreserveBitDepth =
            params['preserveBitDepth'] as bool? ?? false;
        final rawProfile = _profileFor(params);
        final rawIsTransparent = rawBackgroundColorBGR == null;

        cv.Mat rawSrcMat;
        bool rawUsedCache = false;
        bool rawSrcMatCacheHandedOff = false;

        if (rawSrcId != null &&
            cachedSrcId == rawSrcId &&
            cachedSrcMat != null &&
            !cachedSrcMat.isEmpty) {
          rawSrcMat = cachedSrcMat;
          rawUsedCache = true;
        } else if (rawSrcBytes != null) {
          final rawDecodeFlag = rawPreserveBitDepth
              ? (cv.IMREAD_ANYDEPTH | cv.IMREAD_COLOR)
              : cv.IMREAD_COLOR;
          rawSrcMat = cv.imdecode(rawSrcBytes, rawDecodeFlag);
          if (rawSrcMat.isEmpty) {
            rawSrcMat.dispose();
            return null;
          }
          if (rawSrcId != null && onCacheUpdate != null) {
            onCacheUpdate(rawSrcMat, rawSrcId);
            rawSrcMatCacheHandedOff = true;
          }
        } else {
          return null;
        }

        cv.Mat rawSrcMatForWarp;
        bool rawNeedsDisposeSrcForWarp = false;
        if (rawIsTransparent) {
          rawSrcMatForWarp = cv.cvtColor(rawSrcMat, cv.COLOR_BGR2BGRA);
          rawNeedsDisposeSrcForWarp = true;
        } else {
          rawSrcMatForWarp = rawSrcMat;
        }

        cv.Mat? rawRotMat;
        cv.Mat? rawDst;
        try {
          final rawIw = rawSrcMatForWarp.cols;
          final rawIh = rawSrcMatForWarp.rows;

          rawRotMat = cv.getRotationMatrix2D(
            cv.Point2f(rawIw / 2.0, rawIh / 2.0),
            -rawRotationDegrees,
            rawScaleFactor,
          );

          final rawOffsetX = (rawCanvasWidth - rawIw) / 2.0 + rawTranslateX;
          final rawOffsetY = (rawCanvasHeight - rawIh) / 2.0 + rawTranslateY;
          rawRotMat.set<double>(0, 2, rawRotMat.at<double>(0, 2) + rawOffsetX);
          rawRotMat.set<double>(1, 2, rawRotMat.at<double>(1, 2) + rawOffsetY);

          rawDst = cv.warpAffine(
            rawSrcMatForWarp,
            rawRotMat,
            (rawCanvasWidth, rawCanvasHeight),
            flags: cv.INTER_CUBIC,
            borderMode: cv.BORDER_CONSTANT,
            borderValue: frameBorder(
              rawSrcMatForWarp,
              rawBackgroundColorBGR,
              rawProfile,
            ),
          );

          // Return raw Mat data instead of encoding to PNG.
          // TransferableTypedData.fromList copies straight out of the native
          // Mat view (Mat.data is zero-copy), so no intermediate Dart-heap
          // copy is needed; the Mat outlives this expression, dispose runs
          // in the finally below.
          return {
            'data': TransferableTypedData.fromList([rawDst.data]),
            'width': rawDst.cols,
            'height': rawDst.rows,
            'matType': rawDst.type.value,
            'profile': rawProfile,
          };
        } finally {
          rawRotMat?.dispose();
          rawDst?.dispose();
          if (rawNeedsDisposeSrcForWarp) {
            rawSrcMatForWarp.dispose();
          }
          if (!rawSrcMatCacheHandedOff && !rawUsedCache) {
            rawSrcMat.dispose();
          }
        }

      case 'encodeRawToPng':
        final encData = params['data'] as Uint8List;
        final encWidth = params['width'] as int;
        final encHeight = params['height'] as int;
        final encMatType = params['matType'] as int;
        final encCompression = params['pngCompression'] as int? ?? 3;
        // Reconstruct the Mat via create + bulk copy into its native data
        // view. Mat.fromList takes List<num> and copies the data twice
        // (~2.5ms per ~1MB frame, more on a full canvas); writing the raw
        // bytes straight into Mat.data is ~125x faster and byte-identical.
        final encMat = cv.Mat.create(
          rows: encHeight,
          cols: encWidth,
          type: cv.MatType(encMatType),
        );
        encMat.data.setAll(0, encData);
        try {
          return encodeFrame(
            encMat,
            _profileFor(params),
            compression: encCompression,
          );
        } finally {
          encMat.dispose();
        }

      case 'repairFrameColour':
        // The pool turns an error into null, which is also what a stopped pool
        // gives. The caller has to know why a frame was not repaired.
        try {
          await repairFrameColour(
            params['framePath'] as String,
            params['profile'] as ColourProfile,
            backgroundBgr: params['backgroundColorBGR'] as List<int>?,
            ignoreMark: params['ignoreMark'] as bool? ?? false,
            thumbnailPath: params['thumbnailPath'] as String?,
            makeThumbnail: _thumbnailFromPng,
          );
          return (error: null);
        } catch (e) {
          return (error: e.toString());
        }

      case 'clearMatCache':
        // Clear the cached source Mat to free memory
        onCacheClear?.call();
        return 'Cache cleared';

      case 'filterAndCenterEyes':
        return filterAndCenterEyesSync(params);

      case 'getEyesFromFaces':
        return getEyesFromFacesSync(params);

      case 'getCentermostEyes':
        return getCentermostEyesSync(params);

      case 'pickFaceIndexByBox':
        return pickFaceIndexByBoxSync(params);

      default:
        throw UnsupportedError('Unknown operation: $operation');
    }
  }

  // ============================================================
  // COORDINATE PROCESSING ISOLATE FUNCTIONS
  // ============================================================

  /// Isolate implementation: Extract eye coordinates from serialized faces.
  static List<List<double>?> getEyesFromFacesSync(Map<String, dynamic> params) {
    final facesData = params['faces'] as List;
    final List<List<double>?> eyes = [];

    for (final faceMap in facesData) {
      final Map<String, dynamic> f = faceMap as Map<String, dynamic>;
      final leftEyeData = f['leftEye'] as List?;
      final rightEyeData = f['rightEye'] as List?;

      List<double>? a = leftEyeData != null
          ? [
              (leftEyeData[0] as num).toDouble(),
              (leftEyeData[1] as num).toDouble(),
            ]
          : null;
      List<double>? b = rightEyeData != null
          ? [
              (rightEyeData[0] as num).toDouble(),
              (rightEyeData[1] as num).toDouble(),
            ]
          : null;

      // Fallback to bounding box estimation if eyes missing
      if (a == null || b == null) {
        final bbox = f['bbox'] as List;
        final left = (bbox[0] as num).toDouble();
        final top = (bbox[1] as num).toDouble();
        final right = (bbox[2] as num).toDouble();
        final bottom = (bbox[3] as num).toDouble();
        final width = right - left;
        final height = bottom - top;
        final ey = top + height * 0.42;
        a = [left + width * 0.33, ey];
        b = [left + width * 0.67, ey];
      }

      // Ensure left eye is actually on the left
      if (a[0] > b[0]) {
        final tmp = a;
        a = b;
        b = tmp;
      }

      eyes.add(a);
      eyes.add(b);
    }

    return eyes;
  }

  /// Isolate implementation: Get centermost eyes from multiple faces.
  static List<List<double>> getCentermostEyesSync(Map<String, dynamic> params) {
    final eyesData = params['eyes'] as List;
    final facesData = params['faces'] as List;
    final imgWidth = params['imgWidth'] as int;
    final imgHeight = params['imgHeight'] as int;

    // Convert serialized data to working format
    final List<List<double>?> eyes = eyesData
        .map(
          (e) => e != null
              ? [(e[0] as num).toDouble(), (e[1] as num).toDouble()]
              : null,
        )
        .toList();

    // Filter to faces with detected eyes
    final validFaces = <Map<String, dynamic>>[];
    for (final faceMap in facesData) {
      final f = faceMap as Map<String, dynamic>;
      if (f['leftEye'] != null && f['rightEye'] != null) {
        validFaces.add(f);
      }
    }

    final double marginPx = max(4.0, imgWidth * 0.01);

    bool touchesEdge(List bbox) {
      final left = (bbox[0] as num).toDouble();
      final top = (bbox[1] as num).toDouble();
      final right = (bbox[2] as num).toDouble();
      final bottom = (bbox[3] as num).toDouble();
      return left <= marginPx ||
          top <= marginPx ||
          right >= imgWidth - marginPx ||
          bottom >= imgHeight - marginPx;
    }

    double calcHorizontalProximity(List<double> point) {
      final centerX = imgWidth ~/ 2;
      return (point[0] - centerX).abs();
    }

    double smallestDistance = double.infinity;
    List<List<double>> centeredEyes = [];

    final int pairCount = eyes.length ~/ 2;
    final int limit = validFaces.length < pairCount
        ? validFaces.length
        : pairCount;

    for (var i = 0; i < limit; i++) {
      final bbox = validFaces[i]['bbox'] as List;
      if (touchesEdge(bbox)) continue;

      final int li = 2 * i, ri = li + 1;
      final leftEye = eyes[li];
      final rightEye = eyes[ri];
      if (leftEye == null || rightEye == null) continue;

      final double distance =
          calcHorizontalProximity(leftEye) + calcHorizontalProximity(rightEye);

      if (distance < smallestDistance) {
        smallestDistance = distance;
        centeredEyes = [leftEye, rightEye];
      }
    }

    // Fallback to first valid pair
    if (centeredEyes.isEmpty &&
        eyes.length >= 2 &&
        eyes[0] != null &&
        eyes[1] != null) {
      centeredEyes = [eyes[0]!, eyes[1]!];
    }

    return centeredEyes;
  }

  /// Isolate implementation: Filter eyes and get centermost if multiple faces.
  static List<List<double>?> filterAndCenterEyesSync(
    Map<String, dynamic> params,
  ) {
    final facesData = params['faces'] as List;
    final imgWidth = params['imgWidth'] as int;
    final imgHeight = params['imgHeight'] as int;
    final eyeDistanceGoal = (params['eyeDistanceGoal'] as num).toDouble();

    // Get all eyes from faces
    final allEyes = getEyesFromFacesSync({'faces': facesData});

    final List<List<double>> validPairs = [];
    final List<Map<String, dynamic>> validFaces = [];

    for (int faceIdx = 0; faceIdx < facesData.length; faceIdx++) {
      final int li = 2 * faceIdx;
      final int ri = li + 1;
      if (ri >= allEyes.length) break;

      final leftEye = allEyes[li];
      final rightEye = allEyes[ri];
      if (leftEye == null || rightEye == null) continue;

      // Check eye distance validity
      if ((rightEye[0] - leftEye[0]).abs() > 0.75 * eyeDistanceGoal) {
        validPairs.add(leftEye);
        validPairs.add(rightEye);
        validFaces.add(facesData[faceIdx] as Map<String, dynamic>);
      }
    }

    // If multiple valid faces, get centermost
    if (validFaces.length > 1 && validPairs.length > 2) {
      return getCentermostEyesSync({
        'eyes': validPairs,
        'faces': validFaces,
        'imgWidth': imgWidth,
        'imgHeight': imgHeight,
      });
    }

    return validPairs.isEmpty ? [] : validPairs;
  }

  /// Isolate implementation: Pick face index by bounding box IoU.
  static int pickFaceIndexByBoxSync(Map<String, dynamic> params) {
    final facesData = params['faces'] as List;
    final targetBbox = params['targetBox'] as List;
    final targetLeft = (targetBbox[0] as num).toDouble();
    final targetTop = (targetBbox[1] as num).toDouble();
    final targetRight = (targetBbox[2] as num).toDouble();
    final targetBottom = (targetBbox[3] as num).toDouble();
    final targetCenterX = (targetLeft + targetRight) / 2;
    final targetCenterY = (targetTop + targetBottom) / 2;

    double rectIoU(List bbox) {
      final aLeft = (bbox[0] as num).toDouble();
      final aTop = (bbox[1] as num).toDouble();
      final aRight = (bbox[2] as num).toDouble();
      final aBottom = (bbox[3] as num).toDouble();

      final x1 = aLeft > targetLeft ? aLeft : targetLeft;
      final y1 = aTop > targetTop ? aTop : targetTop;
      final x2 = aRight < targetRight ? aRight : targetRight;
      final y2 = aBottom < targetBottom ? aBottom : targetBottom;

      final w = x2 - x1;
      final h = y2 - y1;
      if (w <= 0 || h <= 0) return 0.0;

      final inter = w * h;
      final areaA = (aRight - aLeft) * (aBottom - aTop);
      final areaB = (targetRight - targetLeft) * (targetBottom - targetTop);
      final union = areaA + areaB - inter;
      return union <= 0 ? 0.0 : inter / union;
    }

    double bestIoU = 0.0;
    int bestIdx = -1;

    for (int i = 0; i < facesData.length; i++) {
      final face = facesData[i] as Map<String, dynamic>;
      final bbox = face['bbox'] as List;
      final iou = rectIoU(bbox);
      if (iou > bestIoU) {
        bestIoU = iou;
        bestIdx = i;
      }
    }

    if (bestIdx != -1) return bestIdx;

    // Fallback to distance-based selection
    double bestDist = double.infinity;
    for (int i = 0; i < facesData.length; i++) {
      final face = facesData[i] as Map<String, dynamic>;
      final bbox = face['bbox'] as List;
      final left = (bbox[0] as num).toDouble();
      final top = (bbox[1] as num).toDouble();
      final right = (bbox[2] as num).toDouble();
      final bottom = (bbox[3] as num).toDouble();
      final centerX = (left + right) / 2;
      final centerY = (top + bottom) / 2;
      final dx = centerX - targetCenterX;
      final dy = centerY - targetCenterY;
      final d2 = dx * dx + dy * dy;
      if (d2 < bestDist) {
        bestDist = d2;
        bestIdx = i;
      }
    }

    return bestIdx;
  }

  /// Execute an operation on a pooled worker.
  /// Returns the result of the operation.
  Future<T?> execute<T>(String operation, Map<String, dynamic> params) async {
    if (!_initialized) {
      await initialize();
    }

    if (_isShuttingDown) {
      throw StateError('IsolatePool is shutting down');
    }

    // Find an available worker
    final worker = _workers.firstWhereOrNull((w) => !w.isBusy);

    if (worker != null) {
      return await _executeOnWorker<T>(worker, operation, params);
    } else {
      // All workers busy; queue the task
      final completer = Completer<dynamic>();
      _taskQueue.add(IsolateTask(operation, params, completer));
      return await completer.future as T?;
    }
  }

  /// Execute an operation on a worker pinned to [stickyKey].
  ///
  /// All calls sharing the same [stickyKey] are routed to the same worker,
  /// which keeps the per-worker Mat cache warm across multi-pass stabilization.
  /// The target worker is chosen deterministically via
  /// `stickyKey.hashCode % workerCount`. If that worker is busy the task is
  /// held in [_stickyQueue] for that specific worker instead of being picked
  /// up by any free worker.
  Future<T?> executeSticky<T>(
    String stickyKey,
    String operation,
    Map<String, dynamic> params,
  ) async {
    if (!_initialized) {
      await initialize();
    }

    if (_isShuttingDown) {
      throw StateError('IsolatePool is shutting down');
    }

    final workerIndex = stickyKey.hashCode.abs() % _workers.length;
    final worker = _workers[workerIndex];

    if (!worker.isBusy) {
      return await _executeOnWorker<T>(worker, operation, params);
    } else {
      final completer = Completer<dynamic>();
      _stickyQueue.putIfAbsent(workerIndex, () => []);
      _stickyQueue[workerIndex]!.add(IsolateTask(operation, params, completer));
      return await completer.future as T?;
    }
  }

  Future<T?> _executeOnWorker<T>(
    _Worker worker,
    String operation,
    Map<String, dynamic> params,
  ) async {
    worker.isBusy = true;
    final gen = _generation;
    // Declared before try so it's accessible in finally for cleanup.
    final responsePort = ReceivePort();
    _activeResponsePorts.add(responsePort);

    try {
      worker.sendPort.send({
        'operation': operation,
        'params': params,
        'replyPort': responsePort.sendPort,
      });

      final response = await responsePort.first as Map<String, dynamic>;
      responsePort.close();

      if (response['success'] == true) {
        return response['result'] as T?;
      } else {
        LogService.instance.log('IsolatePool error: ${response['error']}');
        return null;
      }
    } on StateError {
      // Port was closed during killAll(), expected during cancellation.
      return null;
    } finally {
      _activeResponsePorts.remove(responsePort);
      // Don't touch pool state if killAll() has reset it since we started.
      if (gen == _generation) {
        worker.isBusy = false;
        _processQueue();
      }
    }
  }

  void _processQueue() {
    // Drain sticky queues: for each worker that just became free, give it its
    // pinned task first before falling through to the general queue.
    for (int i = 0; i < _workers.length; i++) {
      final worker = _workers[i];
      if (worker.isBusy) continue;

      final stickyList = _stickyQueue[i];
      if (stickyList != null && stickyList.isNotEmpty) {
        final task = stickyList.removeAt(0);
        if (stickyList.isEmpty) _stickyQueue.remove(i);
        _executeOnWorker(worker, task.operation, task.params)
            .then((result) {
              task.completer.complete(result);
            })
            .catchError((e) {
              task.completer.completeError(e);
            });
        // Move on, this worker is now busy again.
        continue;
      }
    }

    if (_taskQueue.isEmpty) return;

    final worker = _workers.firstWhereOrNull((w) => !w.isBusy);
    if (worker == null) return;

    final task = _taskQueue.removeAt(0);
    _executeOnWorker(worker, task.operation, task.params)
        .then((result) {
          task.completer.complete(result);
        })
        .catchError((e) {
          task.completer.completeError(e);
        });
  }

  /// Clear cached Mat in all workers (call after finishing a photo).
  /// This frees memory held by decoded source images.
  Future<void> clearMatCache() async {
    if (!_initialized) return;

    // Send clear command to all workers
    final futures = <Future>[];
    for (final worker in _workers) {
      if (!worker.isBusy) {
        futures.add(_executeOnWorker(worker, 'clearMatCache', {}));
      }
    }
    await Future.wait(futures);
  }

  /// Kill all workers instantly (for cancellation).
  void killAll() {
    LogService.instance.log('IsolatePool: Killing all workers');
    _generation++;

    // Close all active response ports first: this causes responsePort.first
    // to throw StateError, unblocking any awaiting _executeOnWorker callers.
    final ports = _activeResponsePorts.toList();
    _activeResponsePorts.clear();
    for (final port in ports) {
      port.close();
    }

    for (final worker in _workers) {
      worker.isolate.kill(priority: Isolate.immediate);
    }
    _workers.clear();
    _initialized = false;

    // Fail all queued tasks
    for (final task in _taskQueue) {
      task.completer.completeError(StateError('Pool was killed'));
    }
    _taskQueue.clear();

    // Fail all sticky-queued tasks
    for (final taskList in _stickyQueue.values) {
      for (final task in taskList) {
        task.completer.completeError(StateError('Pool was killed'));
      }
    }
    _stickyQueue.clear();
  }

  /// Gracefully dispose of the pool.
  Future<void> dispose() async {
    if (!_initialized) return;

    _isShuttingDown = true;
    LogService.instance.log('IsolatePool: Disposing');

    // Wait for busy workers to finish
    while (_workers.any((w) => w.isBusy)) {
      await Future.delayed(const Duration(milliseconds: 50));
    }

    for (final worker in _workers) {
      await worker.dispose();
    }
    _workers.clear();
    _initialized = false;
    _isShuttingDown = false;

    LogService.instance.log('IsolatePool: Disposed');
  }
}

extension _FirstWhereOrNull<T> on Iterable<T> {
  T? firstWhereOrNull(bool Function(T) test) {
    for (final element in this) {
      if (test(element)) return element;
    }
    return null;
  }
}
