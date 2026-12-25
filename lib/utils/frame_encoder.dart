import 'dart:io';
import 'dart:typed_data';

import 'package:opencv_dart/opencv_dart.dart' as cv;

import 'colour_profile.dart';

/// The border for a warp of [source], whose pixels are in [profile].
///
/// [backgroundBgr] is an sRGB colour (0 to 255), or null for a transparent
/// border.
cv.Scalar frameBorder(
  cv.Mat source,
  List<int>? backgroundBgr,
  ColourProfile profile,
) {
  if (backgroundBgr == null) return cv.Scalar(0, 0, 0, 0);
  final top = source.type.depth == cv.MatType.CV_16U ? 65535.0 : 255.0;
  final bgr = backgroundInProfile(backgroundBgr, profile);
  return cv.Scalar(bgr[0] * top, bgr[1] * top, bgr[2] * top, top);
}

/// Encodes a stabilised [frame] whose pixels are in [profile], in the colour
/// space for its frame and marked as such. May change the pixels of [frame].
Uint8List? encodeFrame(
  cv.Mat frame,
  ColourProfile profile, {
  required int compression,
}) {
  final colour = frameColourFor(profile);
  convertPixels(
    frame.data,
    channels: frame.channels,
    is16Bit: frame.type.depth == cv.MatType.CV_16U,
    from: profile,
    to: colour,
  );
  final (success, png) = cv.imencode(
    '.png',
    frame,
    params: cv.VecI32.fromList([cv.IMWRITE_PNG_COMPRESSION, compression]),
  );
  return success ? tagFrame(png, colour) : null;
}

/// Marks the frame at [framePath] with its colour space when it is not marked,
/// or not in the colour space frames have on this platform. Returns that colour
/// space.
///
/// Frames from before they were marked hold the colour numbers of their photo:
/// those are in the [profile] given, or in that of the photo at [rawPath].
///
/// Returns null when the frame was replaced meanwhile. The replacement is
/// already right.
Future<FrameColour?> repairFrameColour(
  String framePath, {
  ColourProfile? profile,
  String? rawPath,
}) async {
  final file = File(framePath);
  final before = await file.stat();
  final marked = await readFileFrameColour(framePath);
  final current = marked != null
      ? ColourProfile.ofFrame(marked)
      : profile ??
            (rawPath != null
                ? await readFileColourProfile(rawPath)
                : ColourProfile.srgb);
  final colour = frameColourFor(current);
  if (marked == colour) return colour;

  final Uint8List png = await file.readAsBytes();
  final Uint8List repaired;
  if (current.isSrgb || current.isDisplayP3 && colour != FrameColour.srgb) {
    repaired = tagFrame(png, colour);
  } else {
    final frame = cv.imdecode(png, cv.IMREAD_UNCHANGED);
    try {
      final encoded = frame.isEmpty
          ? null
          : encodeFrame(frame, current, compression: 1);
      if (encoded == null) {
        throw FileSystemException('Could not convert the frame', framePath);
      }
      repaired = encoded;
    } finally {
      frame.dispose();
    }
  }

  final temp = File('$framePath.${DateTime.now().microsecondsSinceEpoch}.tmp');
  try {
    await temp.writeAsBytes(repaired, flush: true);
    final after = await file.stat();
    if (after.type == FileSystemEntityType.notFound ||
        after.modified != before.modified ||
        after.size != before.size) {
      await temp.delete();
      return null;
    }
    await temp.rename(framePath);
  } catch (_) {
    if (await temp.exists()) await temp.delete();
    rethrow;
  }
  return colour;
}
