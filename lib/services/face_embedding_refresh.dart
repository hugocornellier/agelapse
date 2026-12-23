import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../utils/dir_utils.dart';
import '../utils/format_decode_utils.dart';
import '../utils/stabilizer_utils/stabilizer_utils.dart';
import 'cancellation_token.dart';
import 'database_helper.dart';
import 'log_service.dart';
import 'shared_photo_storage.dart';
import 'updater/update_controller.dart';

/// Returns the embedding of the only face in the photo at [rawPath], or null
/// when it does not have exactly one face. Throws [CancelledException] once
/// [shouldStop] returns true, and anything else when the photo can't be read.
typedef EmbedPhoto =
    Future<Float32List?> Function(String rawPath, bool Function() shouldStop);

/// Replaces face embeddings made by an older model, from the raw photos, in
/// the background.
///
/// Embeddings from different models can't be compared, so until this is done
/// a photo with several faces only has the newly embedded photos to match
/// against, or the one [refreshNearest] makes when there are none. It writes the embedding columns and nothing else: stabilized
/// photos, transforms and cached detections stay as they are.
///
/// All progress is in the database (an old embedding is one still to do), so
/// a killed app simply carries on at the next launch.
class FaceEmbeddingRefresh {
  FaceEmbeddingRefresh({
    EmbedPhoto? embed,
    Future<void> Function(Duration)? pause,
    bool Function()? isBusy,
    Future<void> Function()? release,
  }) : _embed = embed ?? _embedFromFile,
       _pause = pause ?? Future<void>.delayed,
       _isBusy = isBusy ?? _appIsBusy,
       _release = release ?? StabUtils.releaseFaceDetector;

  static final FaceEmbeddingRefresh instance = FaceEmbeddingRefresh();

  /// Leaves the launch, and a stabilization started right after it, alone.
  static const Duration startDelay = Duration(seconds: 30);
  static const Duration photoPause = Duration(seconds: 2);
  static const Duration busyPause = Duration(seconds: 10);
  static const int maxNearest = 3;

  final EmbedPhoto _embed;
  final Future<void> Function(Duration) _pause;
  final bool Function() _isBusy;
  final Future<void> Function() _release;

  Future<void>? _run;

  /// Goes through the old embeddings once per session. Never throws.
  Future<void> start() => _run ??= _refreshAll();

  Future<void> _refreshAll() async {
    int replaced = 0;
    int? lastId;
    try {
      await _pause(startDelay);
      while (true) {
        while (_isBusy()) {
          await _pause(busyPause);
        }
        final photo = await DB.instance.getNextOldEmbeddingPhoto(
          beforeId: lastId,
        );
        if (photo == null) break;
        final id = photo['id'] as int;
        try {
          if (await _refreshPhoto(id, photo, _isBusy)) replaced++;
          lastId = id;
        } on CancelledException {
          // Something more important started; same photo again afterwards.
        }
        await _pause(photoPause);
      }
      if (lastId == null) return;
      LogService.instance.log(
        '[FaceEmbeddingRefresh] Done, $replaced embeddings replaced',
      );
      if (!_isBusy()) await _release();
    } catch (e) {
      LogService.instance.log('[FaceEmbeddingRefresh] Stopped: $e');
    }
  }

  /// Replaces the old embedding nearest to [timestamp] right away, for a
  /// photo that needs a reference before the background run made one.
  /// Returns whether there is a new one. Tries [maxNearest] photos at most.
  Future<bool> refreshNearest(int projectId, String timestamp) async {
    for (var i = 0; i < maxNearest; i++) {
      final photo = await DB.instance.getClosestOldEmbeddingPhoto(
        timestamp,
        projectId,
      );
      if (photo == null) return false;
      if (await _refreshPhoto(photo['id'] as int, photo, () => false)) {
        return true;
      }
    }
    return false;
  }

  /// Returns whether the embedding was replaced.
  Future<bool> _refreshPhoto(
    int id,
    Map<String, Object?> photo,
    bool Function() shouldStop,
  ) async {
    final timestamp = photo['timestamp'] as String;
    // Counted before the attempt, so a photo that crashes the app is not
    // tried at every launch.
    await DB.instance.addEmbeddingTries(id, 1);
    try {
      final rawPath = await DirUtils.getRawPhotoPathFromTimestampAndProjectId(
        timestamp,
        photo['projectID'] as int,
        fileExtension: photo['fileExtension'] as String?,
      );
      final embedding = await _embed(rawPath, shouldStop);
      if (embedding == null) {
        LogService.instance.log(
          '[FaceEmbeddingRefresh] $timestamp: not exactly one face, skipped',
        );
        // The same photo gives the same answer, so no more tries.
        await DB.instance.addEmbeddingTries(id, DB.maxEmbeddingTries);
        return false;
      }
      await DB.instance.replaceOldEmbedding(
        id,
        StabUtils.embeddingToBytes(embedding),
      );
      return true;
    } on CancelledException {
      await DB.instance.addEmbeddingTries(id, -1);
      rethrow;
    } catch (e) {
      LogService.instance.log('[FaceEmbeddingRefresh] $timestamp failed: $e');
      return false;
    }
  }

  static Future<Float32List?> _embedFromFile(
    String rawPath,
    bool Function() shouldStop,
  ) async {
    final bytes = await FormatDecodeUtils.loadCvCompatibleBytes(rawPath);
    if (bytes == null) throw StateError('photo missing or unreadable');
    return StabUtils.embedOnlyFace(bytes, shouldStop: shouldStop);
  }

  /// Also waits while the app is in the background on a phone.
  static bool _appIsBusy() =>
      UpdateController.appBusy() ||
      SharedPhotoStorage.instance.anyMigrating ||
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused;
}
