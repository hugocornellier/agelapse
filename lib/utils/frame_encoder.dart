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

/// What the border of a frame from before colours were handled has to become.
/// It was painted with the sRGB numbers of [backgroundBgr] among pixels in
/// [profile]. Null when those are the right numbers, as they are for black.
List<int>? repairedBorder(List<int>? backgroundBgr, ColourProfile profile) {
  if (backgroundBgr == null) return null;
  final bgr = [
    for (final v in backgroundInProfile(backgroundBgr, profile))
      (v * 255).round(),
  ];
  for (var i = 0; i < 3; i++) {
    if (bgr[i] != backgroundBgr[i]) return bgr;
  }
  return null;
}

/// Repaints the border of [frame] from [old] to [bgr]. Returns whether it has
/// one.
///
/// The photo in a frame is a turned rectangle, so every pixel of the border can
/// be reached from an edge in a straight line.
bool _repaintBorder(cv.Mat frame, List<int> old, List<int> bgr) {
  // A border of 16 bits was nearly black: the numbers were not scaled.
  if (frame.type.depth != cv.MatType.CV_8U || frame.channels != 3) return false;
  final px = frame.data;
  final width = frame.cols, height = frame.rows;
  bool isBorder(int x, int y) {
    final i = (y * width + x) * 3;
    return px[i] == old[0] && px[i + 1] == old[1] && px[i + 2] == old[2];
  }

  final left = Int32List(height), right = Int32List(height);
  for (var y = 0; y < height; y++) {
    var a = 0, b = width - 1;
    while (a < width && isBorder(a, y)) {
      a++;
    }
    while (b > a && isBorder(b, y)) {
      b--;
    }
    left[y] = a;
    right[y] = b;
  }
  final top = Int32List(width), bottom = Int32List(width);
  for (var x = 0; x < width; x++) {
    var a = 0, b = height - 1;
    while (a < height && isBorder(x, a)) {
      a++;
    }
    while (b > a && isBorder(x, b)) {
      b--;
    }
    top[x] = a;
    bottom[x] = b;
  }
  var found = false;
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      if (x < left[y] || x > right[y] || y < top[x] || y > bottom[x]) {
        px.setAll((y * width + x) * 3, bgr);
        found = true;
      }
    }
  }
  return found;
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
/// those are in its [profile], around them a border of [backgroundBgr]. With
/// [ignoreMark] the frame is such a one although it is marked.
///
/// Returns null when the frame was replaced meanwhile. The replacement is
/// already right.
Future<FrameColour?> repairFrameColour(
  String framePath,
  ColourProfile profile, {
  List<int>? backgroundBgr,
  bool ignoreMark = false,
}) async {
  final file = File(framePath);
  final before = await file.stat();
  final marked = ignoreMark ? null : await readFileFrameColour(framePath);
  final current = marked != null ? ColourProfile.ofFrame(marked) : profile;
  final colour = frameColourFor(current);
  if (marked == colour) return colour;
  final border = marked == null ? repairedBorder(backgroundBgr, profile) : null;

  final Uint8List png = await file.readAsBytes();
  final Uint8List repaired;
  final isRight =
      current.isSrgb || current.isDisplayP3 && colour != FrameColour.srgb;
  if (border == null && isRight) {
    repaired = tagFrame(png, colour);
  } else {
    final frame = cv.imdecode(png, cv.IMREAD_UNCHANGED);
    try {
      final isRepainted =
          border != null &&
          !frame.isEmpty &&
          _repaintBorder(frame, backgroundBgr!, border);
      final encoded = frame.isEmpty
          ? null
          : isRight && !isRepainted
          ? tagFrame(png, colour)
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
