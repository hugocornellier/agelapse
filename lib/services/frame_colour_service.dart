import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as path;

import '../utils/colour_profile.dart';
import '../utils/dir_utils.dart';
import 'database_helper.dart';
import 'face_stabilizer.dart';
import 'isolate_pool.dart';
import 'log_service.dart';

typedef _Frame = ({
  FrameColour? colour,
  ({bool hasAlpha, bool highBitDepth})? format,
});

/// What the frames of one video are, all taken together.
///
/// They need not be alike. A RAW or 10 bit photo makes a 16 bit frame next to
/// the 8 bit ones of JPEGs, and Display P3 photos sit next to sRGB ones.
class VideoFrames {
  const VideoFrames({
    this.hasDisplayP3 = false,
    this.hasAlpha = false,
    this.highBitDepth = false,
  });

  /// Whether any frame is in Display P3.
  final bool hasDisplayP3;

  /// Whether any frame has transparency.
  final bool hasAlpha;

  /// Whether any frame has more than 8 bits per channel.
  final bool highBitDepth;

  /// The FFmpeg pixel format that holds every frame without loss.
  String get pixelFormat => switch ((hasAlpha, highBitDepth)) {
    (false, false) => 'rgb24',
    (true, false) => 'rgba',
    (false, true) => 'rgb48',
    (true, true) => 'rgba64',
  };
}

/// Keeps the colour spaces of stabilized frames known.
///
/// Up to 2.8.0 stabilizing a photo dropped its colour profile, so the frames of
/// a Display P3 photo (most phones) looked greyer than the photo. New frames
/// say what their colours are; this repairs the ones that do not.
class FrameColourService {
  FrameColourService._();

  static final FrameColourService instance = FrameColourService._();

  static const String repairedSetting = 'frame_colours_repaired';

  final Map<int, Future<void>> _repairs = {};

  /// Repairs the existing frames of [projectId], once per project. Stops early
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

      final photos = await DB.instance.getPhotosByProjectID(projectId);
      final stabilizedDir = await DirUtils.getStabilizedDirPath(projectId);
      var repaired = 0;
      var failed = 0;

      await _forEach(photos, isCancelled, (photo) async {
        try {
          final timestamp = photo['timestamp'].toString();
          final rawPath =
              await DirUtils.getRawPhotoPathFromTimestampAndProjectId(
                timestamp,
                projectId,
                fileExtension: photo['fileExtension'] as String?,
              );
          if (!await File(rawPath).exists()) return;
          final profile = await readFileColourProfile(rawPath);
          if (profile.isSrgb) return;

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
            if (!await File(frame).exists() ||
                await readFileFrameColour(frame) != null) {
              continue;
            }
            await IsolatePool.instance.execute<FrameColour>(
              'repairFrameColour',
              {'framePath': frame, 'profile': profile},
            );
            await _markThumbnail(
              FaceStabilizer.getStabThumbnailPath(frame),
              profile,
            );
            repaired++;
          }
        } catch (e) {
          failed++;
          LogService.instance.log('[COLOUR] Could not repair a frame: $e');
        }
      });

      LogService.instance.log(
        '[COLOUR] Project $projectId: ${photos.length} photos, '
        '$repaired frames repaired, $failed failed',
      );
      if (repaired > 0) await DB.instance.setNewVideoNeeded(projectId);
      if (failed == 0 && !isCancelled()) {
        await DB.instance.setSettingByTitle(
          repairedSetting,
          'true',
          projectId.toString(),
        );
      }
    } catch (e) {
      // Colours are no reason to stop a stabilization or a compile.
      LogService.instance.log('[COLOUR] Repair stopped: $e');
    }
  }

  /// Makes the frames in [framesDir] ready for one video, and returns what they
  /// are.
  ///
  /// FFmpeg gives a frame that does not say what it is the colour space of the
  /// frame before it, so either all of them say it or none is in Display P3.
  Future<VideoFrames> prepareForVideo(
    String framesDir, {
    required bool Function() isCancelled,
  }) async {
    final frames = await _scan(framesDir);
    final p3 = [
      for (final f in frames.entries)
        if (f.value.colour == FrameColour.displayP3) f.key,
    ];
    VideoFrames found({required bool hasDisplayP3}) => VideoFrames(
      hasDisplayP3: hasDisplayP3,
      hasAlpha: frames.values.any((f) => f.format?.hasAlpha ?? false),
      highBitDepth: frames.values.any((f) => f.format?.highBitDepth ?? false),
    );
    if (p3.isEmpty) return found(hasDisplayP3: false);

    // Display P3 frames on Linux come from a project made elsewhere.
    final becomesSrgb =
        frameColourFor(ColourProfile.displayP3) == FrameColour.srgb;
    final wrong = becomesSrgb
        ? p3
        : [
            for (final f in frames.entries)
              if (f.value.colour == null) f.key,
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
    return found(hasDisplayP3: !becomesSrgb);
  }

  // Not a closure in [prepareForVideo]: it would take the variables there along
  // to the isolate, and those cannot all be sent.
  static Future<Map<String, _Frame>> _scan(String framesDir) =>
      Isolate.run(() => _readFrames(framesDir));

  static Future<Map<String, _Frame>> _readFrames(String framesDir) async => {
    await for (final entry in Directory(framesDir).list())
      if (entry is File && entry.path.toLowerCase().endsWith('.png'))
        entry.path: _readFrame(await readFrameHead(entry.path)),
  };

  static _Frame _readFrame(Uint8List head) =>
      (colour: readFrameColour(head), format: readFrameFormat(head));

  /// Puts [profile] on a thumbnail, which has the colour numbers of the photo.
  Future<void> _markThumbnail(String thumbnail, ColourProfile profile) async {
    final file = File(thumbnail);
    if (!await file.exists()) return;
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
