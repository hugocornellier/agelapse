import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:heic_native/heic_native.dart';
import 'package:path/path.dart' as path;

import '../services/log_service.dart';
import '../services/raw_decoder.dart';
import 'colour_profile.dart';
import 'gallery_utils.dart';

/// Centralized utility for decoding HEIC/AVIF/RAW bytes into cv-compatible
/// bytes that OpenCV's `cv.imdecode` can process.
class FormatDecodeUtils {
  static final Set<String> cvNativeExtensions = {
    '.jpg',
    '.jpeg',
    '.png',
    '.bmp',
    '.webp',
    '.gif',
    // TIFF and JP2 cause native crashes in cv.imdecode on Apple platforms
    // (opencv_dart's decoders segfault on macOS/iOS).
    // On non-Apple platforms, OpenCV handles these natively.
    if (!Platform.isMacOS && !Platform.isIOS) ...['.tif', '.tiff', '.jp2'],
  };

  /// Returns true if the given extension is NOT natively decodable by OpenCV
  /// and therefore needs conversion before passing to `cv.imdecode`.
  static bool needsConversion(String extension) {
    return !cvNativeExtensions.contains(extension.toLowerCase());
  }

  /// Load bytes that are guaranteed to be decodable by `cv.imdecode`.
  ///
  /// For native formats (JPG, PNG, BMP, WEBP, GIF, and TIFF/JP2 on
  /// non-Apple platforms), returns the raw file bytes unchanged.
  /// For non-native formats (HEIC, AVIF, RAW, TIFF/JP2 on Apple), performs
  /// one lossless conversion and returns the converted bytes.
  ///
  /// Returns null if the file cannot be read or conversion fails.
  static Future<Uint8List?> loadCvCompatibleBytes(String filePath) async {
    final ext = path.extension(filePath).toLowerCase();

    if (!needsConversion(ext)) {
      try {
        return await File(filePath).readAsBytes();
      } catch (e) {
        LogService.instance.log(
          '[FormatDecode] Failed to read native file $filePath: $e',
        );
        return null;
      }
    }

    final tempDir = path.dirname(filePath);
    return decodeToCvCompatibleBytes(filePath, ext, tempDir);
  }

  /// Decode a non-native format file to cv-compatible (PNG/JPG) bytes.
  ///
  /// Performs a lossless conversion where possible (see format matrix in plan).
  /// Creates a temp file, reads it, then deletes the temp file.
  /// Returns null on failure.
  static Future<Uint8List?> decodeToCvCompatibleBytes(
    String inputPath,
    String extension,
    String tempDir,
  ) async {
    final ext = extension.toLowerCase();

    if (ext == '.heic' || ext == '.heif') {
      return _decodeHeic(inputPath, tempDir);
    } else if (ext == '.avif') {
      return _decodeAvif(inputPath, tempDir);
    } else if (ext == '.tif' || ext == '.tiff') {
      return _decodeTiff(inputPath, tempDir);
    } else if (ext == '.jp2') {
      return _decodeJp2(inputPath, tempDir);
    } else if (RawDecoder.isRawExtension(ext)) {
      return _decodeRaw(inputPath, tempDir);
    }

    LogService.instance.log(
      '[FormatDecode] Unsupported extension for conversion: $ext',
    );
    return null;
  }

  /// Decode HEIC/HEIF to PNG bytes (lossless) via [HeicNative] on all platforms.
  static Future<Uint8List?> _decodeHeic(
    String inputPath,
    String tempDir,
  ) async {
    try {
      final png = await HeicNative.convertToBytes(
        inputPath,
        preserveMetadata: false,
      );
      if (png == null || hasColourProfile(png)) return png;
      // The pixels come out as they are in the file, without its profile.
      return embedColourProfile(png, await readFileColourProfile(inputPath));
    } catch (e) {
      LogService.instance.log('[FormatDecode] HEIC decode error: $e');
      return null;
    }
  }

  /// Decode TIFF to PNG bytes on Apple platforms where cv.imdecode crashes.
  /// Uses Flutter's in-process image codec (ImageIO-backed on Apple), which
  /// works under the macOS App Sandbox, unlike subprocess-based `sips`, which
  /// is denied by the sandbox in release/notarized builds.
  static Future<Uint8List?> _decodeTiff(
    String inputPath,
    String tempDir,
  ) async {
    return _decodeAppleViaFlutterCodec(inputPath, 'TIFF');
  }

  /// Decode JPEG 2000 to PNG bytes on Apple platforms where cv.imdecode crashes.
  /// Same in-process path as TIFF, see [_decodeTiff].
  static Future<Uint8List?> _decodeJp2(String inputPath, String tempDir) async {
    return _decodeAppleViaFlutterCodec(inputPath, 'JP2');
  }

  static Future<Uint8List?> _decodeAppleViaFlutterCodec(
    String inputPath,
    String formatLabel,
  ) async {
    try {
      final bytes = await File(inputPath).readAsBytes();
      final result = await _decodeWithFlutterCodec(bytes);
      if (result == null) {
        LogService.instance.log(
          '[FormatDecode] Flutter codec $formatLabel→PNG returned null',
        );
      }
      return result;
    } catch (e) {
      LogService.instance.log('[FormatDecode] $formatLabel decode error: $e');
      return null;
    }
  }

  /// Decodes [bytes] to PNG via Flutter's image codec.
  /// Used on iOS for formats (TIFF, JP2) that the codec handles natively.
  static Future<Uint8List?> _decodeWithFlutterCodec(Uint8List bytes) async {
    try {
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      final byteData = await frame.image.toByteData(
        format: ui.ImageByteFormat.png,
      );
      codec.dispose();
      frame.image.dispose();
      return byteData?.buffer.asUint8List();
    } catch (_) {
      return null;
    }
  }

  /// Decode AVIF to PNG bytes entirely in-process (no temp file).
  static Future<Uint8List?> _decodeAvif(
    String inputPath,
    String tempDir,
  ) async {
    try {
      final bytes = await GalleryUtils.decodeAvifToPngBytes(inputPath);
      if (bytes == null) {
        LogService.instance.log('[FormatDecode] AVIF conversion failed');
      }
      return bytes;
    } catch (e) {
      LogService.instance.log('[FormatDecode] AVIF decode error: $e');
      return null;
    }
  }

  /// Decode RAW/DNG to PNG/TIFF bytes using [RawDecoder.decodeToFile].
  static Future<Uint8List?> _decodeRaw(String inputPath, String tempDir) async {
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    // RawDecoder picks the output filename based on the input basename,
    // so we copy the input to a uniquely-named temp file first to avoid
    // collisions.
    final uniqueBaseName = '_fmt_decode_$timestamp';
    final inputExt = path.extension(inputPath);
    final tempInputPath = path.join(tempDir, '$uniqueBaseName$inputExt');

    try {
      // Copy input to temp location with unique name so RawDecoder
      // produces a uniquely-named output.
      await File(inputPath).copy(tempInputPath);

      final decodedPath = await RawDecoder.decodeToFile(tempInputPath, tempDir);

      // Clean up the temp copy of the input.
      _tryDelete(tempInputPath);

      if (decodedPath == null || !await File(decodedPath).exists()) {
        LogService.instance.log('[FormatDecode] RAW decode produced no output');
        return null;
      }

      return await _readAndCleanup(decodedPath);
    } catch (e) {
      LogService.instance.log('[FormatDecode] RAW decode error: $e');
      _tryDelete(tempInputPath);
      return null;
    }
  }

  /// Read bytes from [filePath], then delete the file.
  static Future<Uint8List?> _readAndCleanup(String filePath) async {
    try {
      final file = File(filePath);
      final bytes = await file.readAsBytes();
      _tryDelete(filePath);
      return bytes;
    } catch (e) {
      LogService.instance.log('[FormatDecode] Read/cleanup error: $e');
      _tryDelete(filePath);
      return null;
    }
  }

  /// Best-effort deletion of a temp file. Failures are logged but not thrown.
  static void _tryDelete(String filePath) {
    try {
      final file = File(filePath);
      if (file.existsSync()) {
        file.deleteSync();
      }
    } catch (e) {
      LogService.instance.log(
        '[FormatDecode] Failed to delete temp file $filePath: $e',
      );
    }
  }
}
