import 'dart:io';
import 'dart:typed_data';

import 'package:opencv_dart/opencv_dart.dart' as cv;

import 'atomic_file.dart';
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
/// [profile], also with 16 bits, where those are nearly black. Null when they
/// are the right numbers, as they are for black.
List<int>? repairedBorder(
  List<int>? backgroundBgr,
  ColourProfile profile, {
  required bool is16Bit,
}) {
  if (backgroundBgr == null) return null;
  final top = is16Bit ? 65535 : 255;
  final bgr = [
    for (final v in backgroundInProfile(backgroundBgr, profile))
      (v * top).round(),
  ];
  for (var i = 0; i < 3; i++) {
    if (bgr[i] != backgroundBgr[i]) return bgr;
  }
  return null;
}

/// Whether the frame at [path] has 16 bits per channel.
Future<bool> isFrame16Bit(String path) async {
  final file = await File(path).open();
  try {
    return _is16Bit(await file.read(25));
  } finally {
    await file.close();
  }
}

bool _is16Bit(Uint8List png) => png.length > 24 && png[24] == 16;

/// Repaints the border of [frame] from [old] to [bgr]. Returns whether it has
/// one.
///
/// The photo in a frame is a turned rectangle, so every pixel of the border can
/// be reached from an edge in a straight line. Next to the photo the two are
/// blended, and those pixels stay as they are.
bool _repaintBorder(cv.Mat frame, List<int> old, List<int> bgr) {
  if (frame.channels != 3) return false;
  final List<int> px = frame.type.depth == cv.MatType.CV_16U
      ? Uint16List.sublistView(frame.data)
      : frame.data;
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

/// [image] as a JPEG in the same colour space, or null when it is no image.
Uint8List? encodeJpg(Uint8List image) {
  final mat = cv.imdecode(image, cv.IMREAD_COLOR);
  try {
    if (mat.isEmpty) return null;
    final (success, jpg) = cv.imencode(
      '.jpg',
      mat,
      params: cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, 90]),
    );
    return success ? carryColourProfile(image, jpg) : null;
  } finally {
    mat.dispose();
  }
}

/// Marks the frame at [framePath] with its colour space when it is not marked,
/// or not in the colour space frames have on this platform. Returns that colour
/// space.
///
/// Frames from before they were marked hold the colour numbers of their photo:
/// those are in its [profile], around them a border of [backgroundBgr]. With
/// [ignoreMark] the frame is such a one although it is marked.
///
/// A new border also needs a new thumbnail: [makeThumbnail] makes the one at
/// [thumbnailPath] from the repaired frame. It is written before the frame, so
/// that a repair that is cut off is done again.
///
/// Returns null when the frame was replaced meanwhile. The replacement is
/// already right.
Future<FrameColour?> repairFrameColour(
  String framePath,
  ColourProfile profile, {
  List<int>? backgroundBgr,
  bool ignoreMark = false,
  String? thumbnailPath,
  Uint8List? Function(Uint8List frame)? makeThumbnail,
}) async {
  final file = File(framePath);
  final before = await file.stat();
  final marked = ignoreMark ? null : await readFileFrameColour(framePath);
  final current = marked != null ? ColourProfile.ofFrame(marked) : profile;
  final colour = frameColourFor(current);
  if (marked == colour) return colour;

  final Uint8List png = await file.readAsBytes();
  final border = marked == null
      ? repairedBorder(backgroundBgr, profile, is16Bit: _is16Bit(png))
      : null;
  final Uint8List repaired;
  var isRepainted = false;
  final isRight =
      current.isSrgb || current.isDisplayP3 && colour != FrameColour.srgb;
  if (border == null && isRight) {
    repaired = tagFrame(png, colour);
  } else {
    final frame = cv.imdecode(png, cv.IMREAD_UNCHANGED);
    try {
      isRepainted =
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

  Future<bool> isReplaced() async {
    final after = await file.stat();
    return after.type == FileSystemEntityType.notFound ||
        after.modified != before.modified ||
        after.size != before.size;
  }

  final thumbnail =
      isRepainted && thumbnailPath != null && await File(thumbnailPath).exists()
      ? makeThumbnail?.call(repaired)
      : null;
  if (thumbnail != null) {
    await replaceFile(thumbnailPath!, thumbnail, isObsolete: isReplaced);
  }
  if (!await replaceFile(framePath, repaired, isObsolete: isReplaced)) {
    return null;
  }
  return colour;
}
