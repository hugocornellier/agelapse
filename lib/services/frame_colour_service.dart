import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as path;

import '../utils/atomic_file.dart';
import '../utils/colour_profile.dart';
import '../utils/dir_utils.dart';
import '../utils/frame_encoder.dart';
import 'database_helper.dart';
import 'face_stabilizer.dart';
import 'isolate_pool.dart';
import 'log_service.dart';
import 'model_loading/model_service.dart';
import 'stabilization_settings.dart';

/// Keeps the colour spaces of stabilized frames known.
///
/// Up to 2.8.0 stabilizing a photo dropped its colour profile, so the frames of
/// a Display P3 photo (most phones) looked greyer than the photo. New frames
/// say what their colours are; this repairs the ones that do not.
class FrameColourService {
  FrameColourService._();

  static final FrameColourService instance = FrameColourService._();

  /// 'false', 'true', or the timestamps of the photos that could not be repaired
  /// yet, because the original is not there (say on a drive that is not
  /// connected). Their frames look as before until it is.
  static const String repairedSetting = 'frame_colours_repaired';

  static const Duration _progressInterval = Duration(milliseconds: 100);

  /// What is unfinished since before this will not be finished. Not simply the
  /// time of the first repair, when an import may be writing a thumbnail.
  final int _leftoverTime = DateTime.now()
      .subtract(const Duration(hours: 1))
      .microsecondsSinceEpoch;

  /// The projects whose unfinished files were removed since the app started.
  final Set<int> _cleaned = {};

  final Map<int, Future<bool>> _repairs = {};

  /// Repairs the existing frames of [projectId], once per photo. Stops early
  /// when [isCancelled]; the next call then does the rest.
  ///
  /// [onProgress] gets how many of the photos are done. It is not called when
  /// no frame needs a repair.
  ///
  /// Returns false when it stopped because the disk is full. Anything else that
  /// goes wrong is no reason to stop a stabilization or a compile.
  Future<bool> repairProject(
    int projectId, {
    required bool Function() isCancelled,
    void Function(int done, int total)? onProgress,
  }) async {
    // A pass that is already running may be cancelled by whoever started it.
    while (_repairs[projectId] != null) {
      await _repairs[projectId];
    }
    if (isCancelled()) return true;
    final repair = _repairProject(projectId, isCancelled, onProgress);
    _repairs[projectId] = repair;
    try {
      return await repair;
    } finally {
      _repairs.remove(projectId);
    }
  }

  Future<bool> _repairProject(
    int projectId,
    bool Function() isCancelled,
    void Function(int done, int total)? onProgress,
  ) async {
    var isDiskFull = false;
    try {
      final stabilizedDir = await DirUtils.getStabilizedDirPath(projectId);
      if (_cleaned.add(projectId)) {
        for (final dir in [
          await DirUtils.getThumbnailDirPath(projectId),
          for (final orientation in _orientations) ...[
            path.join(stabilizedDir, orientation),
            path.join(stabilizedDir, orientation, DirUtils.thumbnailDirname),
          ],
        ]) {
          await deleteUnfinishedFrames(dir, _leftoverTime);
        }
      }

      final done = await DB.instance.getSettingValueByTitle(
        repairedSetting,
        projectId.toString(),
      );
      if (done == 'true') return true;
      final left = done == 'false' ? null : done.split(',').toSet();

      // A photo in Recently Deleted can come back.
      final all = await DB.instance.getAllPhotoFilesIncludingDeleted(projectId);
      final timestamps = {for (final p in all) p['timestamp'].toString()};
      final photos = [
        for (final photo in all)
          if (left == null ||
              left.contains(photo['timestamp'].toString()) ||
              // One that is gone may be there under another date.
              !timestamps.containsAll(left))
            photo,
      ];
      final background = (await StabilizationSettings.load(
        projectId,
      )).backgroundColorBGR;
      var repaired = 0;
      final pending = <String>[];

      var handled = 0;
      DateTime? shown;
      void showProgress() {
        final now = DateTime.now();
        if (shown != null &&
            handled < photos.length &&
            now.difference(shown!) < _progressInterval) {
          return;
        }
        shown = now;
        onProgress?.call(handled, photos.length);
      }

      bool isStopped() => isCancelled() || isDiskFull;
      await _forEach(photos, isStopped, (photo) async {
        final timestamp = photo['timestamp'].toString();
        try {
          final rawPath =
              await DirUtils.getRawPhotoPathFromTimestampAndProjectId(
                timestamp,
                projectId,
                fileExtension: photo['fileExtension'] as String?,
              );
          if (!await File(rawPath).exists()) {
            pending.add(timestamp);
            return;
          }
          final profile = await readFileColourProfile(rawPath);
          // The frames of these were right, except for a border of 16 bits.
          if (profile.isSrgb &&
              repairedBorder(background, profile, is16Bit: true) == null) {
            return;
          }

          await _markThumbnail(
            DirUtils.thumbnailPathForRaw(rawPath, projectId),
            profile,
          );
          for (final orientation in _orientations) {
            final frame = path.join(
              stabilizedDir,
              orientation,
              '$timestamp.png',
            );
            if (!await File(frame).exists()) continue;
            final marked = await readFileFrameColour(frame);
            // [prepareForVideo] had to call it sRGB without the original.
            final isGuess =
                left != null &&
                marked == FrameColour.srgb &&
                (profile.isSrgb || frameColourFor(profile) != FrameColour.srgb);
            if (marked != null && !isGuess) continue;
            if (profile.isSrgb && !await isFrame16Bit(frame)) continue;
            if (shown == null) showProgress();
            // Before the frame: a marked one is not looked at again.
            final thumbnail = FaceStabilizer.getStabThumbnailPath(frame);
            await _markThumbnail(thumbnail, profile);
            await _repairFrame({
              'framePath': frame,
              'profile': profile,
              'backgroundColorBGR': background,
              'ignoreMark': isGuess,
              'thumbnailPath': thumbnail,
            });
            repaired++;
          }
          // Its date was changed meanwhile.
          if (!await File(rawPath).exists()) pending.add(timestamp);
        } catch (e) {
          pending.add(timestamp);
          if (ModelService.isDiskFull(e.toString())) isDiskFull = true;
          LogService.instance.log('[COLOUR] Could not repair a frame: $e');
        } finally {
          handled++;
          if (shown != null) showProgress();
        }
      });

      LogService.instance.log(
        '[COLOUR] Project $projectId: ${photos.length} photos, '
        '$repaired frames repaired, ${pending.length} photos left',
      );
      if (repaired > 0) await DB.instance.setNewVideoNeeded(projectId);
      if (!isStopped()) {
        await DB.instance.setSettingByTitle(
          repairedSetting,
          pending.isEmpty ? 'true' : pending.join(','),
          projectId.toString(),
        );
      }
    } catch (e) {
      // Colours are no reason to stop a stabilization or a compile.
      LogService.instance.log('[COLOUR] Repair stopped: $e');
    }
    return !isDiskFull;
  }

  static const _orientations = ['portrait', 'landscape'];

  /// Repairs one frame. Not in the pool, whose workers can be killed while they
  /// have the frame open.
  static Future<void> _repairFrame(Map<String, dynamic> params) => Isolate.run(
    () => repairFrameColour(
      params['framePath'] as String,
      params['profile'] as ColourProfile,
      backgroundBgr: params['backgroundColorBGR'] as List<int>?,
      ignoreMark: params['ignoreMark'] as bool? ?? false,
      thumbnailPath: params['thumbnailPath'] as String?,
      makeThumbnail: IsolatePool.thumbnailFromPng,
    ),
  );

  /// Makes the frames in [framesDir] ready for one video, and returns whether
  /// any is in Display P3, or null when the disk is too full for it.
  ///
  /// FFmpeg gives a frame that does not say what it is the colour space of the
  /// frame before it, so either all of them say it or none is in Display P3.
  Future<bool?> prepareForVideo(
    String framesDir, {
    required bool Function() isCancelled,
  }) async {
    final frames = await _scan(framesDir);
    final p3 = [
      for (final f in frames.entries)
        if (f.value == FrameColour.displayP3) f.key,
    ];
    if (p3.isEmpty) return false;

    // Display P3 frames on Linux come from a project made elsewhere.
    final becomesSrgb =
        frameColourFor(ColourProfile.displayP3) == FrameColour.srgb;
    final wrong = becomesSrgb
        ? p3
        : [
            for (final f in frames.entries)
              if (f.value == null) f.key,
          ];
    var isDiskFull = false;
    await _forEach(wrong, () => isCancelled() || isDiskFull, (frame) async {
      try {
        await _repairFrame({'framePath': frame, 'profile': ColourProfile.srgb});
      } catch (e) {
        if (ModelService.isDiskFull(e.toString())) isDiskFull = true;
        LogService.instance.log('[COLOUR] Could not mark a frame: $e');
      }
    });
    return isDiskFull ? null : !becomesSrgb;
  }

  // Not a closure in [prepareForVideo]: it would take the variables there along
  // to the isolate, and those cannot all be sent.
  static Future<Map<String, FrameColour?>> _scan(String framesDir) =>
      Isolate.run(() => _readFrameColours(framesDir));

  static Future<Map<String, FrameColour?>> _readFrameColours(
    String framesDir,
  ) async => {
    await for (final entry in Directory(framesDir).list())
      if (entry is File && entry.path.toLowerCase().endsWith('.png'))
        entry.path: await readFileFrameColour(entry.path),
  };

  /// Puts [profile] on a thumbnail, which has the colour numbers of the photo.
  Future<void> _markThumbnail(String thumbnail, ColourProfile profile) async {
    final file = File(thumbnail);
    if (profile.isSrgb || !await file.exists()) return;
    final image = await file.readAsBytes();
    if (hasColourProfile(image)) return;
    await replaceFile(thumbnail, embedColourProfile(image, profile));
  }

  /// Runs [action] on every item, as many at a time as the pool has workers.
  static Future<void> _forEach<T>(
    List<T> items,
    bool Function() isCancelled,
    Future<void> Function(T item) action,
  ) async {
    final left = items.iterator;
    Future<void> work() async {
      while (!isCancelled() && left.moveNext()) {
        await action(left.current);
      }
    }

    await Future.wait([
      for (var i = 0; i < IsolatePool.workerCount; i++) work(),
    ]);
  }
}
