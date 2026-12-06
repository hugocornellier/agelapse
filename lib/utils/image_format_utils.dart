import 'package:path/path.dart' as path;

class ImageFormats {
  static const Set<String> acceptedExtensions = {
    '.jpg',
    '.jpeg',
    '.jfif',
    '.pjpeg',
    '.pjp',
    '.png',
    '.apng',
    '.webp',
    '.bmp',
    '.tif',
    '.tiff',
    '.heic',
    '.heif',
    '.avif',
    '.gif',
    '.dng',
    '.cr2',
    '.cr3',
    '.nef',
    '.arw',
    '.raf',
    '.orf',
    '.rw2',
    '.jp2',
  };

  static bool isAcceptedPath(String filePath) {
    final extension = path.extension(filePath).toLowerCase();
    return acceptedExtensions.contains(extension);
  }

  /// True for a `.zip` archive. Zips are not images, so they are kept out of
  /// [acceptedExtensions]; the import flow extracts the images inside them.
  static bool isZipPath(String filePath) {
    return path.extension(filePath).toLowerCase() == '.zip';
  }

  /// True for anything the import flow can take directly: an accepted image
  /// or a zip archive of images.
  static bool isImportablePath(String filePath) {
    return isAcceptedPath(filePath) || isZipPath(filePath);
  }
}
