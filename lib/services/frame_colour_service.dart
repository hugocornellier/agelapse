import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as path;

import '../utils/colour_profile.dart';
import '../utils/dir_utils.dart';
import '../utils/frame_encoder.dart';
import 'database_helper.dart';
import 'face_stabilizer.dart';
import 'isolate_pool.dart';
import 'log_service.dart';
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

  final Map<int, Future<void>> _repairs = {};

  /// Repairs the existing frames of [projectId], once per photo. Stops early
  /// when [isCancelled]; the next call then does the rest.
  Future<void> repairProject(
    int projectId, {
    required bool Function() isCancelled,
  }) async {
    // A pass that is already running may be cancelled by whoever started it.
    while (_repairs[projectId] != null) {
      await _repairs[projectId];
    }
    if (isCancelled()) return;
    final repair = _repairProject(projectId, isCancelled);
    _repairs[projectId] = repair;
    try {
      await repair;
    } finally {
      _repairs.remove(projectId);
    }
  }

  Future<void> _repairProject(
    int projectId,
    bool Function() isCancelled,
  ) async {
    try {
      final done = await DB.instance.getSettingValueByTitle(
        repairedSetting,
        projectId.toString(),
      );
      if (done == 'true') return;
      final left = done == 'false' ? null : done.split(',').toSet();

      final photos = [
        // A photo in Recently Deleted can come back.
        for (final photo in await DB.instance.getAllPhotoFilesIncludingDeleted(
          projectId,
        ))
          if (left?.contains(photo['timestamp'].toString()) ?? true) photo,
      ];
      final background = (await StabilizationSettings.load(
        projectId,
      )).backgroundColorBGR;
      final stabilizedDir = await DirUtils.getStabilizedDirPath(projectId);
      var repaired = 0;
      final pending = <String>[];

      await _forEach(photos, isCancelled, (photo) async {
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
          for (final orientation in const ['portrait', 'landscape']) {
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
            // Before the frame: a marked one is not looked at again.
            final thumbnail = FaceStabilizer.getStabThumbnailPath(frame);
            await _markThumbnail(thumbnail, profile);
            await IsolatePool.instance
                .execute<FrameColour>('repairFrameColour', {
                  'framePath': frame,
                  'profile': profile,
                  'backgroundColorBGR': background,
                  'ignoreMark': isGuess,
                  'thumbnailPath': thumbnail,
                });
            repaired++;
          }
        } catch (e) {
          pending.add(timestamp);
          LogService.instance.log('[COLOUR] Could not repair a frame: $e');
        }
      });

      LogService.instance.log(
        '[COLOUR] Project $projectId: ${photos.length} photos, '
        '$repaired frames repaired, ${pending.length} photos left',
      );
      if (repaired > 0) await DB.instance.setNewVideoNeeded(projectId);
      if (!isCancelled()) {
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
  }

  /// Makes the frames in [framesDir] ready for one video, and returns whether
  /// any is in Display P3.
  ///
  /// FFmpeg gives a frame that does not say what it is the colour space of the
  /// frame before it, so either all of them say it or none is in Display P3.
  Future<bool> prepareForVideo(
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
    await _forEach(wrong, isCancelled, (frame) async {
      try {
        await IsolatePool.instance.execute<FrameColour>('repairFrameColour', {
          'framePath': frame,
          'profile': ColourProfile.srgb,
        });
      } catch (e) {
        LogService.instance.log('[COLOUR] Could not mark a frame: $e');
      }
    });
    return !becomesSrgb;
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
    await file.writeAsBytes(embedColourProfile(image, profile), flush: true);
  }

  /// Runs [action] on every item, as many at a time as there are workers.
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

    await Future.wait([for (var i = 0; i < 4; i++) work()]);
  }
}
