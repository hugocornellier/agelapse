import 'dart:convert' show ByteConversionSink;
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;

import 'atomic_file.dart';
import 'platform_utils.dart';

/// Colour profiles, from the photo to the stabilised frame.
///
/// OpenCV hands back the numbers stored in a photo and drops the profile that
/// says what they mean. An iPhone photo is Display P3, so writing its numbers
/// to a frame without saying so makes every colour come out greyer. The code
/// here reads the profile of the photo and puts it back on whatever was made
/// from it.
///
/// Stabilised frames always say what they are, in a `cICP` chunk. The PNG
/// decoder of FFmpeg reads that chunk and nothing else, and it also tells the
/// app which frames were made before colours were handled.

/// The two colour spaces a stabilised frame can be in.
enum FrameColour { srgb, displayP3 }

/// The colour space for frames made from a photo with [profile].
///
/// Display P3 frames keep every colour of an iPhone photo, but the export needs
/// an FFmpeg that can convert them. The app ships one everywhere, but on Linux
/// it uses the system's when its own does not start or there is none (ARM), and
/// no distribution has a recent enough one. Frames are therefore sRGB there,
/// except in the Flatpak.
FrameColour frameColourFor(ColourProfile profile, {bool? systemFfmpeg}) =>
    (systemFfmpeg ?? Platform.isLinux && !isFlatpak) ||
        profile._hasSrgbPrimaries
    ? FrameColour.srgb
    : FrameColour.displayP3;

/// What the numbers in an RGB image mean.
class ColourProfile {
  const ColourProfile._(this._toXyz, this._curves, {this.icc});

  static const srgb = ColourProfile._(_srgbToXyz, [
    _Curve.srgb,
    _Curve.srgb,
    _Curve.srgb,
  ]);

  static const displayP3 = ColourProfile._(_p3ToXyz, [
    _Curve.srgb,
    _Curve.srgb,
    _Curve.srgb,
  ]);

  static ColourProfile ofFrame(FrameColour colour) => switch (colour) {
    FrameColour.srgb => srgb,
    FrameColour.displayP3 => displayP3,
  };

  /// Parses an ICC profile. Returns null for anything that is not a plain RGB
  /// profile (grey, CMYK, or one built from lookup tables).
  static ColourProfile? fromIcc(Uint8List icc) {
    try {
      final data = ByteData.sublistView(icc);
      if (_ascii(icc, 16, 4) != 'RGB ' || _ascii(icc, 20, 4) != 'XYZ ') {
        return null;
      }
      final tags = <String, int>{
        for (var i = 0; i < data.getUint32(128); i++)
          _ascii(icc, 132 + i * 12, 4): data.getUint32(136 + i * 12),
      };
      final matrix = List<double>.filled(9, 0);
      final curves = <_Curve>[];
      for (final (column, channel) in const ['r', 'g', 'b'].indexed) {
        final xyz = tags['${channel}XYZ'];
        final trc = tags['${channel}TRC'];
        if (xyz == null || trc == null) return null;
        for (var row = 0; row < 3; row++) {
          matrix[row * 3 + column] = data.getInt32(xyz + 8 + row * 4) / 65536;
        }
        final curve = _Curve.parse(icc, trc);
        if (curve == null) return null;
        curves.add(curve);
      }
      final parsed = ColourProfile._(matrix, curves, icc: icc);
      if (parsed._matches(srgb)) return srgb;
      if (parsed._matches(displayP3)) {
        return ColourProfile._(_p3ToXyz, displayP3._curves, icc: icc);
      }
      return _invert(matrix) == null ? null : parsed;
    } on RangeError {
      return null;
    }
  }

  /// The profile as it was in the file, if it came from one.
  final Uint8List? icc;

  /// Linear RGB to XYZ (D50), by rows.
  final List<double> _toXyz;

  /// Red, green, blue.
  final List<_Curve> _curves;

  bool get isSrgb => _hasSrgbPrimaries && _hasSrgbCurves;

  bool get isDisplayP3 => _near(_toXyz, _p3ToXyz) && _hasSrgbCurves;

  bool get _hasSrgbPrimaries => _near(_toXyz, _srgbToXyz);

  bool get _hasSrgbCurves => _curves.every((c) => c._isNear(_Curve.srgb));

  bool _matches(ColourProfile other) =>
      _near(_toXyz, other._toXyz) && _hasSrgbCurves;

  static bool _near(List<double> a, List<double> b) {
    if (identical(a, b)) return true;
    for (var i = 0; i < 9; i++) {
      if ((a[i] - b[i]).abs() > 0.003) return false;
    }
    return true;
  }
}

/// How the stored value of a channel (0 to 1) turns into light (0 to 1).
class _Curve {
  const _Curve._(this._type, this._values);

  static const srgb = _Curve._(3, [
    2.4,
    1 / 1.055,
    .055 / 1.055,
    1 / 12.92,
    .04045,
  ]);

  /// The function type of an ICC `para` curve, or [_table].
  final int _type;
  final List<double> _values;

  static const _table = -1;

  static _Curve? parse(Uint8List icc, int at) {
    final data = ByteData.sublistView(icc);
    switch (_ascii(icc, at, 4)) {
      case 'curv':
        final count = data.getUint32(at + 8);
        if (count == 0) return const _Curve._(0, [1]);
        if (count == 1) return _Curve._(0, [data.getUint16(at + 12) / 256]);
        return _Curve._(_table, [
          for (var i = 0; i < count; i++)
            data.getUint16(at + 12 + i * 2) / 65535,
        ]);
      case 'para':
        final type = data.getUint16(at + 8);
        if (type > 4) return null;
        return _Curve._(type, [
          for (var i = 0; i < const [1, 3, 4, 5, 7][type]; i++)
            data.getInt32(at + 12 + i * 4) / 65536,
        ]);
    }
    return null;
  }

  double toLight(double x) {
    final v = _values;
    double power(double base) =>
        base <= 0 ? 0 : math.pow(base, v[0]).toDouble();
    final light = switch (_type) {
      _table => _lookUp(x),
      0 => power(x),
      1 => x >= -v[2] / v[1] ? power(v[1] * x + v[2]) : 0.0,
      2 => (x >= -v[2] / v[1] ? power(v[1] * x + v[2]) : 0.0) + v[3],
      3 => x >= v[4] ? power(v[1] * x + v[2]) : v[3] * x,
      _ => x >= v[4] ? power(v[1] * x + v[2]) + v[5] : v[3] * x + v[6],
    };
    return light.clamp(0.0, 1.0);
  }

  double _lookUp(double x) {
    final at = x * (_values.length - 1);
    final low = at.floor().clamp(0, _values.length - 2);
    return _values[low] + (_values[low + 1] - _values[low]) * (at - low);
  }

  /// The inverse of [toLight]. Only used for single colours.
  double fromLight(double light) {
    var low = 0.0, high = 1.0;
    for (var i = 0; i < 30; i++) {
      final middle = (low + high) / 2;
      toLight(middle) < light ? low = middle : high = middle;
    }
    return (low + high) / 2;
  }

  bool _isNear(_Curve other) {
    if (identical(this, other)) return true;
    for (var i = 0; i <= 32; i++) {
      if ((toLight(i / 32) - other.toLight(i / 32)).abs() > 0.006) return false;
    }
    return true;
  }
}

// The primaries as they are in the profiles of Apple and the ICC, adapted to
// the D50 white of a profile.
const _srgbToXyz = [
  .436066, .385147, .143066, //
  .222488, .716873, .060608,
  .013916, .097076, .714096,
];
const _p3ToXyz = [
  .515121, .291977, .157104, //
  .241196, .692245, .066574,
  -.001053, .041885, .784073,
];

List<double>? _invert(List<double> m) {
  final c0 = m[4] * m[8] - m[5] * m[7];
  final c1 = m[5] * m[6] - m[3] * m[8];
  final c2 = m[3] * m[7] - m[4] * m[6];
  final det = m[0] * c0 + m[1] * c1 + m[2] * c2;
  if (det.abs() < 1e-6) return null;
  return [
    c0 / det,
    (m[2] * m[7] - m[1] * m[8]) / det,
    (m[1] * m[5] - m[2] * m[4]) / det,
    c1 / det,
    (m[0] * m[8] - m[2] * m[6]) / det,
    (m[2] * m[3] - m[0] * m[5]) / det,
    c2 / det,
    (m[1] * m[6] - m[0] * m[7]) / det,
    (m[0] * m[4] - m[1] * m[3]) / det,
  ];
}

/// Linear RGB in [from] to linear RGB in [to], with white kept exactly white.
List<double> _between(ColourProfile from, ColourProfile to) {
  final a = _invert(to._toXyz)!;
  final b = from._toXyz;
  final m = [
    for (var row = 0; row < 3; row++)
      for (var column = 0; column < 3; column++)
        a[row * 3] * b[column] +
            a[row * 3 + 1] * b[3 + column] +
            a[row * 3 + 2] * b[6 + column],
  ];
  for (var row = 0; row < 9; row += 3) {
    final sum = m[row] + m[row + 1] + m[row + 2];
    for (var i = row; i < row + 3; i++) {
      m[i] /= sum;
    }
  }
  return m;
}

/// Linear Display P3 to linear sRGB, by rows. The video command converts with
/// these numbers too.
final List<double> displayP3ToSrgb = _between(
  ColourProfile.displayP3,
  ColourProfile.srgb,
);

/// The sRGB colour [bgr] (0 to 255) as numbers in [profile], 0 to 1.
List<double> backgroundInProfile(List<int> bgr, ColourProfile profile) {
  if (profile.isSrgb) return [for (final v in bgr) v / 255];
  final light = [for (final v in bgr.reversed) _Curve.srgb.toLight(v / 255)];
  final m = _between(ColourProfile.srgb, profile);
  final rgb = [
    for (var c = 0; c < 3; c++)
      profile._curves[c].fromLight(
        (m[c * 3] * light[0] +
                m[c * 3 + 1] * light[1] +
                m[c * 3 + 2] * light[2])
            .clamp(0.0, 1.0),
      ),
  ];
  return rgb.reversed.toList();
}

/// Converts pixels in OpenCV order (BGR or BGRA) from [from] to [to], in place.
void convertPixels(
  Uint8List data, {
  required int channels,
  required bool is16Bit,
  required ColourProfile from,
  required FrameColour to,
}) {
  final target = ColourProfile.ofFrame(to);
  if (to == FrameColour.srgb ? from.isSrgb : from.isDisplayP3) return;

  final m = _between(from, target);
  final m0 = m[0], m1 = m[1], m2 = m[2];
  final m3 = m[3], m4 = m[4], m5 = m[5];
  final m6 = m[6], m7 = m[7], m8 = m[8];
  final top = is16Bit ? 65535 : 255;
  Float64List lightOf(_Curve curve) {
    final table = Float64List(top + 1);
    for (var i = 0; i <= top; i++) {
      table[i] = curve.toLight(i / top) * 65535;
    }
    return table;
  }

  final red = lightOf(from._curves[0]);
  final green = lightOf(from._curves[1]);
  final blue = lightOf(from._curves[2]);
  // Light (0 to 65535) to the stored value.
  final stored = Float64List(65537);
  for (var i = 0; i < 65537; i++) {
    final x = math.min(i / 65535, 1.0);
    stored[i] =
        top * (x <= .0031308 ? 12.92 * x : 1.055 * math.pow(x, 1 / 2.4) - .055);
  }

  if (is16Bit) {
    int store(double light) {
      if (light <= 0) return 0;
      if (light >= 65535) return 65535;
      final low = light.toInt();
      final value = stored[low];
      return (value + (stored[low + 1] - value) * (light - low) + .5).toInt();
    }

    final px = data.offsetInBytes.isEven
        ? Uint16List.sublistView(data)
        : throw ArgumentError('16-bit pixels must be aligned');
    for (var i = 0; i + 2 < px.length; i += channels) {
      final r = red[px[i + 2]], g = green[px[i + 1]], b = blue[px[i]];
      px[i + 2] = store(m0 * r + m1 * g + m2 * b);
      px[i + 1] = store(m3 * r + m4 * g + m5 * b);
      px[i] = store(m6 * r + m7 * g + m8 * b);
    }
    return;
  }

  final bytes = Uint8List(65536);
  for (var i = 0; i < 65536; i++) {
    bytes[i] = (stored[i] + .5).toInt();
  }
  int store(double light) => light <= 0
      ? 0
      : light >= 65535
      ? top
      : bytes[(light + .5).toInt()];

  // Neighbouring pixels are often equal, above all in the border.
  var last = -1;
  var outR = 0, outG = 0, outB = 0;
  for (var i = 0; i + 2 < data.length; i += channels) {
    final key = data[i] | data[i + 1] << 8 | data[i + 2] << 16;
    if (key != last) {
      last = key;
      final r = red[key >> 16], g = green[key >> 8 & 255], b = blue[key & 255];
      outR = store(m0 * r + m1 * g + m2 * b);
      outG = store(m3 * r + m4 * g + m5 * b);
      outB = store(m6 * r + m7 * g + m8 * b);
    }
    data[i] = outB;
    data[i + 1] = outG;
    data[i + 2] = outR;
  }
}

// ---------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------

/// The data ended before the profile could be ruled out.
class _Truncated implements Exception {}

/// The profile of an encoded JPEG, PNG, WebP, HEIC or AVIF. An image without
/// one, or with one that cannot be used, is sRGB, as it is everywhere else.
ColourProfile readColourProfile(Uint8List bytes) {
  try {
    return _read(bytes);
  } on _Truncated {
    return ColourProfile.srgb;
  }
}

/// [readColourProfile] for a file, without reading all of it.
Future<ColourProfile> readFileColourProfile(String path) async {
  final file = await File(path).open();
  try {
    final length = await file.length();
    // The profile sits before the pixels, normally within the first 100 KB.
    for (final size in const [1 << 18, 1 << 23]) {
      await file.setPosition(0);
      final head = await file.read(math.min(size, length));
      try {
        return _read(head);
      } on _Truncated {
        if (size >= length) break;
      }
    }
    return ColourProfile.srgb;
  } finally {
    await file.close();
  }
}

ColourProfile _read(Uint8List bytes) {
  final Uint8List? icc;
  if (_isPng(bytes)) {
    switch (readFrameColour(bytes)) {
      case FrameColour.srgb:
        return ColourProfile.srgb;
      case FrameColour.displayP3:
        return ColourProfile.displayP3;
      case null:
        icc = _pngIcc(bytes);
    }
  } else if (_isJpeg(bytes)) {
    icc = _jpegIcc(bytes);
  } else if (_isRiffWebp(bytes)) {
    icc = _webpIcc(bytes);
  } else if (_isHeif(bytes)) {
    return _heifProfile(bytes);
  } else {
    icc = null;
  }
  return icc == null
      ? ColourProfile.srgb
      : ColourProfile.fromIcc(icc) ?? ColourProfile.srgb;
}

/// How many bytes of a frame [readFrameColour] needs.
const frameColourHeadLength = 49;

/// The colour space a PNG says it is in with a `cICP` chunk, or null if it has
/// none. Frames made by the app have it right after the header.
FrameColour? readFrameColour(Uint8List png) {
  if (png.length < frameColourHeadLength || !_isPng(png)) return null;
  if (_ascii(png, 37, 4) != 'cICP') return null;
  return switch ((png[41], png[42], png[43])) {
    (1, 13, 0) => FrameColour.srgb,
    (12, 13, 0) => FrameColour.displayP3,
    _ => null,
  };
}

/// [readFrameColour] for a file.
Future<FrameColour?> readFileFrameColour(String path) async =>
    readFrameColour(await readFrameHead(path));

/// The start of a frame: its header and, if it has one, its `cICP` chunk.
Future<Uint8List> readFrameHead(String path) async {
  final file = await File(path).open();
  try {
    return await file.read(frameColourHeadLength);
  } finally {
    await file.close();
  }
}

/// Whether the pixels of a PNG have transparency and more than 8 bits, or null
/// if [head] is not the start of a PNG.
({bool hasAlpha, bool highBitDepth})? readFrameFormat(Uint8List head) =>
    _isPng(head)
    ? (hasAlpha: head[25] & 4 != 0, highBitDepth: head[24] > 8)
    : null;

String _ascii(Uint8List b, int at, int length) =>
    String.fromCharCodes(b, at, at + length);

bool _isPng(Uint8List b) =>
    b.length > 33 && b[0] == 0x89 && _ascii(b, 1, 3) == 'PNG';

bool _isJpeg(Uint8List b) =>
    b.length > 4 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF;

bool _isRiffWebp(Uint8List b) =>
    b.length > 16 && _ascii(b, 0, 4) == 'RIFF' && _ascii(b, 8, 4) == 'WEBP';

/// HEIC or AVIF.
bool _isHeif(Uint8List b) => b.length > 16 && _ascii(b, 4, 4) == 'ftyp';

Uint8List _slice(Uint8List b, int start, int end) =>
    end > b.length ? throw _Truncated() : Uint8List.sublistView(b, start, end);

Uint8List? _pngIcc(Uint8List b) {
  final data = ByteData.sublistView(b);
  for (var at = 8; ;) {
    if (at + 8 > b.length) throw _Truncated();
    final length = data.getUint32(at);
    final type = _ascii(b, at + 4, 4);
    if (type == 'IDAT' || type == 'IEND') return null;
    if (type == 'iCCP') {
      final chunk = _slice(b, at + 8, at + 8 + length);
      final nameEnd = chunk.indexOf(0);
      if (nameEnd < 0 || nameEnd + 2 > chunk.length) return null;
      final profile = _UnpackedProfile();
      try {
        zlib.decoder.startChunkedConversion(profile)
          ..add(Uint8List.sublistView(chunk, nameEnd + 2))
          ..close();
      } on FormatException {
        return null;
      }
      return profile.bytes.takeBytes();
    }
    at += length + 12;
  }
}

/// Stops at a size that no profile has: a small file can unpack to gigabytes.
class _UnpackedProfile extends ByteConversionSink {
  static const _maxLength = 1 << 22;

  final bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> chunk) {
    if (bytes.length + chunk.length > _maxLength) {
      throw const FormatException('Not a colour profile');
    }
    bytes.add(chunk);
  }

  @override
  void close() {}
}

const _iccMarker = 'ICC_PROFILE\u0000';

Uint8List? _jpegIcc(Uint8List b) {
  final parts = <int, Uint8List>{};
  Uint8List? join() {
    if (parts.isEmpty) return null;
    final order = parts.keys.toList()..sort();
    final icc = BytesBuilder(copy: false);
    for (final i in order) {
      icc.add(parts[i]!);
    }
    return icc.toBytes();
  }

  for (var at = 2; ;) {
    if (at + 4 > b.length) throw _Truncated();
    if (b[at] != 0xFF) return join();
    final marker = b[at + 1];
    if (marker == 0xFF) {
      at++;
      continue;
    }
    // Start of the pixels, or the end.
    if (marker == 0xDA || marker == 0xD9) return join();
    final end = at + 2 + (b[at + 2] << 8 | b[at + 3]);
    if (marker == 0xE2) {
      final segment = _slice(b, at + 4, math.max(at + 4, end));
      if (segment.length > 14 && _ascii(segment, 0, 12) == _iccMarker) {
        parts[segment[12]] = Uint8List.sublistView(segment, 14);
      }
    }
    at = end;
  }
}

Uint8List? _webpIcc(Uint8List b) {
  final data = ByteData.sublistView(b);
  for (var at = 12; at < data.getUint32(4, Endian.little) + 8;) {
    if (at + 8 > b.length) throw _Truncated();
    final type = _ascii(b, at, 4);
    final length = data.getUint32(at + 4, Endian.little);
    if (type == 'ICCP') return _slice(b, at + 8, at + 8 + length);
    // The profile has to come before the pixels.
    if (type.startsWith('VP8') && type != 'VP8X') return null;
    at += 8 + length + (length & 1);
  }
  return null;
}

ColourProfile _heifProfile(Uint8List b) {
  final data = ByteData.sublistView(b);

  /// The boxes between [start] and [end] as (type, body start, end).
  Iterable<(String, int, int)> boxes(int start, int end) sync* {
    for (var at = start; at + 8 <= end;) {
      if (at + 16 > b.length) throw _Truncated();
      var size = data.getUint32(at);
      var body = at + 8;
      if (size == 1) {
        size = data.getUint32(at + 8) << 32 | data.getUint32(at + 12);
        body += 8;
      } else if (size == 0) {
        size = end - at;
      }
      if (size < body - at) return;
      // Before it is added to anything: it can be close to 2^63.
      if (size > b.length - at) throw _Truncated();
      yield (_ascii(b, at + 4, 4), body, at + size);
      at += size;
    }
  }

  /// What the properties of the image say about its colours, in the order in
  /// which items refer to them. Null for a property that says nothing.
  final properties = <_HeifColour?>[];
  final associations = <Uint8List>[];
  Uint8List? primary, references;
  for (final (type, start, end) in boxes(0, b.length)) {
    if (type != 'meta') continue;
    for (final (type, start, end) in boxes(start + 4, end)) {
      if (type == 'pitm') primary = _slice(b, start, end);
      if (type == 'iref') references = _slice(b, start, end);
      if (type != 'iprp') continue;
      for (final (type, start, end) in boxes(start, end)) {
        if (type == 'ipma') associations.add(_slice(b, start, end));
        if (type != 'ipco') continue;
        for (final (type, start, end) in boxes(start, end)) {
          properties.add(
            type == 'colr' ? _heifColour(_slice(b, start, end)) : null,
          );
        }
      }
    }
    break;
  }

  // Other items can have other colours: a thumbnail, a depth map, a gain map.
  ColourProfile? ofPrimary;
  try {
    ofPrimary = _heifPrimaryProfile(
      properties,
      associations,
      primary,
      references,
    );
  } on RangeError {
    // A box that is shorter than what it says it holds.
  }
  return ofPrimary ?? _pickHeifColour(properties) ?? ColourProfile.srgb;
}

typedef _HeifColour = ({ColourProfile profile, bool isIcc});

/// What a `colr` property says. Null if that is nothing the app knows, such as
/// the grey profile of a depth map.
_HeifColour? _heifColour(Uint8List box) {
  if (box.length < 11) return null;
  switch (_ascii(box, 0, 4)) {
    case 'prof' || 'rICC':
      final profile = ColourProfile.fromIcc(Uint8List.sublistView(box, 4));
      return profile == null ? null : (profile: profile, isIcc: true);
    case 'nclx':
      final isP3 = box[5] == 12 && box[7] == 13;
      return (
        profile: isP3 ? ColourProfile.displayP3 : ColourProfile.srgb,
        isIcc: false,
      );
  }
  return null;
}

/// An ICC profile counts before colour numbers.
ColourProfile? _pickHeifColour(Iterable<_HeifColour?> colours) {
  ColourProfile? numbers;
  for (final colour in colours.nonNulls) {
    if (colour.isIcc) return colour.profile;
    if (numbers == null || numbers.isSrgb) numbers = colour.profile;
  }
  return numbers;
}

/// The colours of the primary item, or null if nothing says them. The colours
/// of an image made of tiles can be on the image or only on the tiles.
///
/// Throws a [RangeError] when a box is cut off.
ColourProfile? _heifPrimaryProfile(
  List<_HeifColour?> properties,
  List<Uint8List> associations,
  Uint8List? primary,
  Uint8List? references,
) {
  if (primary == null) return null;
  final propertiesOf = <int, List<int>>{};
  for (final box in associations) {
    final data = ByteData.sublistView(box);
    final isLongId = box[0] > 0, isLongIndex = box[3] & 1 == 1;
    var at = 8;
    for (var left = data.getUint32(4); left > 0; left--) {
      final item = isLongId ? data.getUint32(at) : data.getUint16(at);
      at += isLongId ? 4 : 2;
      final indexes = propertiesOf[item] ??= [];
      for (var count = box[at++]; count > 0; count--) {
        // The highest bit is a flag. Zero is no property.
        indexes.add(isLongIndex ? data.getUint16(at) & 0x7FFF : box[at] & 0x7F);
        at += isLongIndex ? 2 : 1;
      }
    }
  }

  /// The first image that [item] is made of.
  int? firstPart(int item) {
    if (references == null) return null;
    final data = ByteData.sublistView(references);
    final isLongId = references[0] > 0;
    int id(int at) => isLongId ? data.getUint32(at) : data.getUint16(at);
    for (var at = 4; at < references.length;) {
      final size = data.getUint32(at);
      if (size < 8) return null;
      final parts = at + 8 + (isLongId ? 4 : 2);
      if (_ascii(references, at + 4, 4) == 'dimg' &&
          id(at + 8) == item &&
          data.getUint16(parts) > 0) {
        return id(parts + 2);
      }
      at += size;
    }
    return null;
  }

  final data = ByteData.sublistView(primary);
  int? item = primary[0] > 0 ? data.getUint32(4) : data.getUint16(4);
  // An image made of images made of tiles, at most.
  for (var depth = 0; depth < 4 && item != null; depth++) {
    final colour = _pickHeifColour([
      for (final index in propertiesOf[item] ?? const <int>[])
        if (index > 0 && index <= properties.length) properties[index - 1],
    ]);
    if (colour != null) return colour;
    item = firstPart(item);
  }
  return null;
}

// ---------------------------------------------------------------------------
// Writing
// ---------------------------------------------------------------------------

/// Marks [png] as being in [colour], replacing anything it said before.
Uint8List tagFrame(Uint8List png, FrameColour colour) {
  final isP3 = colour == FrameColour.displayP3;
  return _withPngChunks(png, [
    _pngChunk('cICP', [isP3 ? 12 : 1, 13, 0, 1]),
    // For readers that do not know cICP. Without either, a PNG is sRGB.
    if (isP3) _iccpChunk(displayP3Icc),
  ]);
}

/// Puts the profile of [from] on [to], an image with the same colour numbers.
/// Both are encoded; [to] has to be a JPEG or a PNG to be changed.
Uint8List carryColourProfile(Uint8List from, Uint8List to) =>
    embedColourProfile(to, readColourProfile(from));

/// [carryColourProfile] for files. A profile that [to] already has is kept.
Future<void> carryFileColourProfile(String from, String to) async {
  final profile = await readFileColourProfile(from);
  if (profile.isSrgb) return;
  final file = File(to);
  final image = await file.readAsBytes();
  if (hasColourProfile(image)) return;
  await replaceFile(to, embedColourProfile(image, profile));
}

/// Whether a JPEG or PNG says what its colours are.
bool hasColourProfile(Uint8List image) {
  try {
    return _isPng(image)
        ? readFrameColour(image) != null || _pngIcc(image) != null
        : _isJpeg(image) && _jpegIcc(image) != null;
  } on _Truncated {
    return false;
  }
}

/// Puts [profile] on a JPEG or PNG. sRGB images are left alone.
Uint8List embedColourProfile(Uint8List image, ColourProfile profile) {
  if (profile.isSrgb) return image;
  final icc = profile.icc ?? displayP3Icc;
  if (_isPng(image)) return _withPngChunks(image, [_iccpChunk(icc)]);
  if (!_isJpeg(image)) return image;

  // After the JFIF header, which has to come first.
  final at = image[3] == 0xE0 ? 4 + (image[4] << 8 | image[5]) : 2;
  const most = 65519;
  final count = (icc.length / most).ceil();
  final out = BytesBuilder(copy: false)
    ..add(Uint8List.sublistView(image, 0, at));
  for (var i = 0; i < count; i++) {
    final part = Uint8List.sublistView(
      icc,
      i * most,
      math.min((i + 1) * most, icc.length),
    );
    final length = part.length + 16;
    out
      ..add([0xFF, 0xE2, length >> 8, length & 255])
      ..add(_iccMarker.codeUnits)
      ..add([i + 1, count])
      ..add(part);
  }
  out.add(Uint8List.sublistView(image, at));
  return out.toBytes();
}

Uint8List _pngChunk(String type, List<int> body) {
  final chunk = Uint8List(body.length + 12);
  final data = ByteData.sublistView(chunk)..setUint32(0, body.length);
  chunk
    ..setAll(4, type.codeUnits)
    ..setAll(8, body);
  final crc = getCrc32(Uint8List.sublistView(chunk, 4, 8 + body.length));
  data.setUint32(8 + body.length, crc);
  return chunk;
}

Uint8List _iccpChunk(Uint8List icc) =>
    _pngChunk('iCCP', [...'ICC'.codeUnits, 0, 0, ...zlib.encode(icc)]);

/// [png] with [chunks] right after the header, and without the colour chunks
/// it had.
Uint8List _withPngChunks(Uint8List png, List<Uint8List> chunks) {
  const colourChunks = {'cICP', 'iCCP', 'sRGB', 'gAMA', 'cHRM'};
  final data = ByteData.sublistView(png);
  final out = BytesBuilder(copy: false)..add(Uint8List.sublistView(png, 0, 33));
  chunks.forEach(out.add);
  var at = 33;
  while (at + 12 <= png.length) {
    final type = _ascii(png, at + 4, 4);
    if (type == 'IDAT') break;
    final end = math.min(at + 12 + data.getUint32(at), png.length);
    if (!colourChunks.contains(type)) {
      out.add(Uint8List.sublistView(png, at, end));
    }
    at = end;
  }
  out.add(Uint8List.sublistView(png, at));
  return out.toBytes();
}

/// A Display P3 profile with the values of Apple's.
final Uint8List displayP3Icc = () {
  List<int> fixed(List<double> values) {
    final data = ByteData(values.length * 4);
    for (final (i, v) in values.indexed) {
      data.setInt32(i * 4, (v * 65536).round());
    }
    return data.buffer.asUint8List();
  }

  List<int> be32(int v) => [
    v >> 24 & 255,
    v >> 16 & 255,
    v >> 8 & 255,
    v & 255,
  ];
  List<int> tag(String type, List<int> body) => [
    ...type.codeUnits, 0, 0, 0, 0, ...body, //
  ];
  List<int> text(String s) => tag('mluc', [
    ...be32(1), ...be32(12), ...'enUS'.codeUnits, //
    ...be32(s.length * 2), ...be32(28),
    for (final c in s.codeUnits) ...[0, c],
  ]);
  List<int> primary(int c) =>
      tag('XYZ ', fixed([_p3ToXyz[c], _p3ToXyz[3 + c], _p3ToXyz[6 + c]]));
  final curve = tag('para', [0, 3, 0, 0, ...fixed(_Curve.srgb._values)]);

  final tags = <String, List<int>>{
    'desc': text('Display P3'),
    'cprt': text('CC0'),
    'wtpt': tag('XYZ ', fixed([.9642, 1, .8249])),
    'chad': tag(
      'sf32',
      fixed([
        1.047882, .022918, -.050217, //
        .029587, .990479, -.017059,
        -.009232, .015076, .751678,
      ]),
    ),
    'rXYZ': primary(0),
    'gXYZ': primary(1),
    'bXYZ': primary(2),
    'rTRC': curve,
    'gTRC': curve,
    'bTRC': curve,
  };

  final table = <int>[...be32(tags.length)];
  final body = <int>[];
  final placed = <List<int>, int>{};
  final bodyAt = 128 + 4 + tags.length * 12;
  tags.forEach((name, data) {
    final at = placed.putIfAbsent(data, () {
      while (body.length % 4 != 0) {
        body.add(0);
      }
      body.addAll(data);
      return bodyAt + body.length - data.length;
    });
    table.addAll([...name.codeUnits, ...be32(at), ...be32(data.length)]);
  });
  while (body.length % 4 != 0) {
    body.add(0);
  }

  final header = Uint8List(128)
    ..setAll(0, be32(bodyAt + body.length))
    ..setAll(8, [4, 0x40])
    ..setAll(12, 'mntrRGB XYZ '.codeUnits)
    // 1 January 2026.
    ..setAll(24, [0x07, 0xEA, 0, 1, 0, 1])
    ..setAll(36, 'acsp'.codeUnits)
    ..setAll(68, fixed([.9642, 1, .8249]));
  return Uint8List.fromList([...header, ...table, ...body]);
}();
