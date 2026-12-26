import 'dart:io';
import 'package:path/path.dart' show join;
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import '../models/video_codec.dart';
import '../utils/platform_utils.dart';
import '../utils/settings_utils.dart';
import '../utils/test_mode.dart' as test_config;

import '../services/database_helper.dart';
import '../services/shared_photo_storage.dart';
import 'export_naming_utils.dart';

class DirUtils {
  static const String photosRawDirname = 'photos_raw';
  static const String stabilizedDirname = 'stabilized';
  static const String stabilizedWIPDirname = 'stabilized_wip';
  static const String watermarkDirname = 'watermark';
  static const String thumbnailDirname = 'thumbnails';
  static const String failureDirname = 'failure';
  static const String testDirname = 'test';

  static const List<String> orientations = ['portrait', 'landscape'];

  static Future<String> getProjectDirPath(int projectId) async =>
      join(await getAppDocumentsDirPath(), projectId.toString());

  static Future<String> getStabilizedDirPath(int projectId) async =>
      join(await getProjectDirPath(projectId), stabilizedDirname);

  static Future<String> getRawPhotoDirPath(int projectId) async =>
      join(await getProjectDirPath(projectId), photosRawDirname);

  static Future<String> getFailureDirPath(int projectId) async =>
      join(await getProjectDirPath(projectId), failureDirname);

  static Future<String> getWatermarkDirPath(int projectId) async =>
      join(await getProjectDirPath(projectId), watermarkDirname);

  static Future<String> getThumbnailDirPath(int projectId) async =>
      join(await getProjectDirPath(projectId), thumbnailDirname);

  static Future<String> getTestDirPath(int projectId) async =>
      join(await getProjectDirPath(projectId), testDirname);

  static Future<String> getExportsDirPath(int projectId) async =>
      join(await getProjectDirPath(projectId), 'exports');

  static Future<String> getRawPhotoPngDirPath() async =>
      join(await getTemporaryDirPath(), 'photos_raw_png');

  static Future<String> getStabilizedWIPDirPath() async =>
      join(await getTemporaryDirPath(), stabilizedWIPDirname);

  /// Returns the video output extension based on codec or transparency+platform.
  ///
  /// When [codec] is provided, uses the codec's container extension.
  /// Otherwise falls back to legacy behavior based on transparency and platform:
  /// - Transparent on Apple: .mov (ProRes 4444)
  /// - Transparent on other platforms: .webm (VP9)
  /// - Non-transparent: .mp4 (H.264/H.265)
  static String getVideoExtension({
    bool isTransparent = false,
    VideoCodec? codec,
  }) {
    if (codec != null) return codec.containerExtension;
    if (!isTransparent) return '.mp4';
    if (isApple) return '.mov';
    return '.webm';
  }

  static Future<String> getVideoOutputPath(
    int projectId,
    String projectOrientation, {
    bool isTransparent = false,
    VideoCodec? codec,
  }) async {
    final extension = getVideoExtension(
      isTransparent: isTransparent,
      codec: codec,
    );
    return join(
      await getProjectDirPath(projectId),
      'videos',
      projectOrientation,
      'agelapse$extension',
    );
  }

  static Future<String> getWatermarkFilePath(int projectId) async =>
      join(await getWatermarkDirPath(projectId), 'watermark.png');

  static Future<String> getZipFileExportPath(
    int projectId,
    String projectName,
  ) async => path.join(
    await getExportsDirPath(projectId),
    ExportNamingUtils.generateZipFilename(projectName: projectName),
  );

  /// Path of a photo's source file. For Android projects that keep their
  /// photos in Pictures/AgeLapse this is the shared file; otherwise (and on
  /// every other platform) the file in photos_raw.
  static Future<String> getRawPhotoPathFromTimestampAndProjectId(
    String timestamp,
    int projectId, {
    String? fileExtension,
  }) async {
    fileExtension ??= await DB.instance
        .getPhotoExtensionByTimestampAndProjectId(timestamp, projectId);
    final internal = join(
      await getRawPhotoDirPath(projectId),
      '$timestamp$fileExtension',
    );
    return SharedPhotoStorage.instance.resolveRawPath(
      projectId,
      '$timestamp$fileExtension',
      internal,
    );
  }

  /// Path of a photo's file in the app's own photos_raw, wherever the
  /// project keeps its photos (staging for new photos, the trash).
  static Future<String> getInternalRawPhotoPath(
    String timestamp,
    int projectId,
    String fileExtension,
  ) async =>
      join(await getRawPhotoDirPath(projectId), '$timestamp$fileExtension');

  /// Whether [filePath] is a source photo (photos_raw or Pictures/AgeLapse)
  /// rather than a stabilized image.
  static bool isRawPhotoPath(String filePath) =>
      filePath.contains(photosRawDirname) ||
      SharedPhotoStorage.instance.isSharedPath(filePath);

  /// The gallery thumbnail of the source photo at [rawPath].
  static String thumbnailPathForRaw(String rawPath, int projectId) {
    final name = '${path.basenameWithoutExtension(rawPath)}.jpg';
    final docs = _documentsDirCache;
    if (rawPath.contains(photosRawDirname) || docs == null) {
      final switched = rawPath.replaceAll(photosRawDirname, thumbnailDirname);
      return join(path.dirname(switched), name);
    }
    return join(docs, projectId.toString(), thumbnailDirname, name);
  }

  static String? _documentsDirCache;

  static Future<String> getStabilizedImagePath(
    String rawImagePath,
    int projectId,
  ) async {
    return getStabilizedImagePathFromRawPathAndProjectOrientation(
      projectId,
      rawImagePath,
      await SettingsUtil.loadProjectOrientation(projectId.toString()),
    );
  }

  static Future<String> getStabilizedDirPathFromProjectIdAndOrientation(
    int projectId,
    String projectOrientation,
  ) async {
    return path.join(
      await getStabilizedDirPath(projectId),
      projectOrientation.toLowerCase(),
    );
  }

  /// Constructs stabilized image path directly from timestamp and orientation.
  /// Used for incremental gallery updates to avoid DB lookups.
  static Future<String> getStabilizedImagePathFromTimestamp(
    int projectId,
    String timestamp,
    String projectOrientation,
  ) async {
    return path.join(
      await getStabilizedDirPath(projectId),
      projectOrientation.toLowerCase(),
      '$timestamp.png',
    );
  }

  /// Constructs a stabilized image path from its components without any I/O.
  static String buildStabilizedImagePath(
    String stabilizedDirPath,
    String orientation,
    String rawImagePath,
  ) => path.join(
    stabilizedDirPath,
    orientation.toLowerCase(),
    "${path.basenameWithoutExtension(rawImagePath)}.png",
  );

  static Future<String> getStabilizedImagePathFromRawPathAndProjectOrientation(
    int projectId,
    String rawImagePath,
    String projectOrientation,
  ) async => buildStabilizedImagePath(
    await getStabilizedDirPath(projectId),
    projectOrientation,
    rawImagePath,
  );

  // Cross-platform temp & permanent data directory path fetchers
  static Future<String> getTemporaryDirPath() async =>
      (await getTemporaryDirectory()).path;

  static Future<String> getAppDocumentsDirPath() async {
    if (isDesktop) {
      if (test_config.isTestMode) {
        final appRoot = Directory(
          path.join(Directory.systemTemp.path, 'agelapse_test_$pid'),
        );
        if (!await appRoot.exists()) {
          await appRoot.create(recursive: true);
        }
        return appRoot.path;
      }

      final supportDir = await getApplicationSupportDirectory();
      final appRoot = Directory(path.join(supportDir.path, 'AgeLapse'));
      if (!await appRoot.exists()) {
        await appRoot.create(recursive: true);
      }
      return appRoot.path;
    } else {
      return _documentsDirCache =
          (await getApplicationDocumentsDirectory()).path;
    }
  }

  static Future<void> createDirectoryIfNotExists(String imagePath) async {
    final directory = Directory(path.dirname(imagePath));
    if (!await directory.exists()) {
      await directory.create(recursive: true);
    }
  }

  static Future<void> tryDeleteFiles(List<String> filepathList) async {
    for (String filepath in filepathList) {
      await deleteFileIfExists(filepath);
    }
  }

  static Future<void> deleteFileIfExists(String filePath) async {
    try {
      final file = File(filePath);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (e) {
      // Ignore deletion errors for cleanup operations
    }
  }

  /// Empties [directory], also while something else makes, renames or deletes
  /// files in it. A file that is gone already is no error. Whoever writes there
  /// has to be done or stopped before, this is only for what still slips in.
  static Future<void> deleteDirectoryContents(Directory directory) async {
    final List<FileSystemEntity> entities;
    try {
      entities = await directory.list().toList();
    } on PathNotFoundException {
      return;
    }
    for (final entity in entities) {
      if (entity is File) {
        try {
          await entity.delete();
        } on PathNotFoundException {
          continue;
        }
      } else if (entity is Directory) {
        for (var triesLeft = 9; ; triesLeft--) {
          try {
            await entity.delete(recursive: true);
            break;
          } on FileSystemException catch (e) {
            if (!_hasChanged(e) || triesLeft == 0) rethrow;
            if (!await entity.exists()) break;
          }
        }
      }
    }
  }

  /// Whether a folder could not be deleted because a file in it was deleted or
  /// made meanwhile: not found, or not empty on Linux, macOS or Windows.
  static bool _hasChanged(FileSystemException e) =>
      e is PathNotFoundException ||
      const {39, 66, 145}.contains(e.osError?.errorCode);

  /// Clears temporary files created during stabilization.
  /// Safe to call on app startup; all temp files are regenerable.
  /// Targets only app-specific temp subdirectories to avoid affecting other processes.
  static Future<void> clearStabilizationTempFiles() async {
    try {
      // Clear PNG conversion directory
      final pngDir = Directory(await getRawPhotoPngDirPath());
      if (await pngDir.exists()) {
        await pngDir.delete(recursive: true);
      }

      // Clear WIP directory
      final wipDir = Directory(await getStabilizedWIPDirPath());
      if (await wipDir.exists()) {
        await wipDir.delete(recursive: true);
      }

      // Clear flipped/rotated temp images from temp directory root
      final tempDir = Directory(await getTemporaryDirPath());
      if (await tempDir.exists()) {
        await for (final entity in tempDir.list()) {
          if (entity is File) {
            final name = path.basename(entity.path);
            if (name.contains('_flipped') ||
                name.contains('_rotated_clockwise') ||
                name.contains('_rotated_counter_clockwise')) {
              await deleteFileIfExists(entity.path);
            }
          }
        }
      }
    } catch (_) {
      // Best-effort cleanup; ignore errors
    }
  }

  static Future<String> getGuideImagePath(
    int projectId,
    Map<String, Object?>? guidePhoto,
  ) async {
    if (guidePhoto == null) {
      return "";
    }

    final List<Future<String>> futures = [
      DirUtils.getStabilizedDirPath(projectId),
      SettingsUtil.loadProjectOrientation(projectId.toString()),
    ];

    final List<String> results = await Future.wait(futures);

    final String directoryPath = results[0];
    final String projectOrientation = results[1];
    final String stabDirPath = path.join(directoryPath, projectOrientation);
    final String guideImagePath = path.join(
      stabDirPath,
      "${guidePhoto['timestamp']}.png",
    );

    return guideImagePath;
  }

  static Future<Map<String, Object?>?> getGuidePhoto(
    double offsetX,
    int projectId,
  ) async {
    List<Map<String, Object?>> validGuidePhotos = await DB.instance
        .getSetEyePhoto(offsetX, projectId);

    if (validGuidePhotos.isEmpty) {
      return null;
    }

    return validGuidePhotos.first;
  }

  /// Deletes [filePath] synchronously if it exists. Silently ignores errors.
  static void safeDeleteFileSync(String filePath) {
    try {
      final f = File(filePath);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }
}
