import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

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

typedef _Frame = ({
  FrameColour? colour,
  ({bool hasAlpha, bool highBitDepth})? format,
});

/// What a frame of a video is, as far as its colours have to be converted.
typedef FrameKind = ({bool displayP3, bool highBitDepth});

/// What the frames of one video are, all taken together.
///
/// They need not be alike. A RAW or 10 bit photo makes a 16 bit frame next to
/// the 8 bit ones of JPEGs, and Display P3 photos sit next to sRGB ones.
class VideoFrames {
  const VideoFrames({
    this.hasDisplayP3 = false,
    this.hasAlpha = false,
    this.highBitDepth = false,
    this.kinds = const {},
  });

  /// Whether any frame is in Display P3.
  final bool hasDisplayP3;

  /// Whether any frame has transparency.
  final bool hasAlpha;

  /// Whether any frame has more than 8 bits per channel.
  final bool highBitDepth;

  /// Every frame by its path, in the order of the video. Empty if none is in
  /// Display P3.
  final Map<String, FrameKind> kinds;

  /// The same for a video of [paths]. It has one kind for each of them, as they
  /// are counted: a frame that nothing is known of is taken for sRGB.
  VideoFrames only(List<String> paths) {
    if (kinds.isEmpty) return this;
    const srgb = (displayP3: false, highBitDepth: false);
    final left = {for (final path in paths) path: kinds[path] ?? srgb};
    return VideoFrames(
      hasDisplayP3: left.values.any((kind) => kind.displayP3),
      hasAlpha: hasAlpha,
      highBitDepth: highBitDepth,
      kinds: left,
    );
  }

  /// The FFmpeg pixel format that holds every frame without loss. The app
  /// writes no frames with a palette, whose transparency would not show here.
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

  /// Makes the frames in [paths] ready for one video, and returns what they are,
  /// or null when the disk is too full for it.
  ///
  /// FFmpeg gives a frame that does not say what it is the colour space of the
  /// frame before it, so either all of them say it or none is in Display P3.
  Future<VideoFrames?> prepareForVideo(
    List<String> paths, {
    required bool Function() isCancelled,
  }) async {
    final frames = await _scan(paths);
    final p3 = [
      for (final f in frames.entries)
        if (f.value.colour == FrameColour.displayP3) f.key,
    ];
    VideoFrames found({required bool hasDisplayP3}) => VideoFrames(
      hasDisplayP3: hasDisplayP3,
      hasAlpha: frames.values.any((f) => f.format?.hasAlpha ?? false),
      highBitDepth: frames.values.any((f) => f.format?.highBitDepth ?? false),
      kinds: {
        if (hasDisplayP3)
          for (final MapEntry(key: path, value: frame) in frames.entries)
            path: (
              displayP3: frame.colour == FrameColour.displayP3,
              highBitDepth: frame.format?.highBitDepth ?? false,
            ),
      },
    );
    if (p3.isEmpty) return found(hasDisplayP3: false);

    // Display P3 frames where none are made come from a project made elsewhere.
    final becomesSrgb =
        frameColourFor(ColourProfile.displayP3) == FrameColour.srgb;
    final wrong = becomesSrgb
        ? p3
        : [
            for (final f in frames.entries)
              if (f.value.colour == null) f.key,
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
    return isDiskFull ? null : found(hasDisplayP3: !becomesSrgb);
  }

  // Not a closure in [prepareForVideo]: it would take the variables there along
  // to the isolate, and those cannot all be sent.
  static Future<Map<String, _Frame>> _scan(List<String> paths) =>
      Isolate.run(() => _readFrames(paths));

  static Future<Map<String, _Frame>> _readFrames(List<String> paths) async {
    final frames = <String, _Frame>{};
    for (final path in paths) {
      try {
        frames[path] = _readFrame(await readFrameHead(path));
      } on PathNotFoundException {
        // Its photo was deleted just now. The video is made without it.
      }
    }
    return frames;
  }

  static _Frame _readFrame(Uint8List head) =>
      (colour: readFrameColour(head), format: readFrameFormat(head));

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
