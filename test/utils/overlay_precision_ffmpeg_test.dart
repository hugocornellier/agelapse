import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:agelapse/services/frame_colour_service.dart';
import 'package:agelapse/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

/// Runs the filter graphs of the app with a real ffmpeg on 16 bit frames, and
/// compares every pixel of the 10 bit video with one whose backgrounds and
/// watermarks were mixed here, exactly. Mixed by ffmpeg in 8 bit, the video
/// would have about 250 of its 870 shades.
///
/// Uses the ffmpeg in AGELAPSE_TEST_FFMPEG, else the one on the PATH: those in
/// the app cannot write the plain pictures that this compares. Before 6.1 ffmpeg
/// cannot mix in 10 bit. The videos must then be as before.
void main() {
  final ffmpeg = _findFfmpeg();
  final skip = ffmpeg == null ? 'no ffmpeg found' : null;
  // Homebrew's ffmpeg cannot write text.
  final writes =
      ffmpeg != null &&
      '${Process.runSync(ffmpeg, ['-hide_banner', '-h', 'filter=drawtext']).stdout}'
          .contains('fontfile');
  late FfmpegCapabilities capabilities;
  late Directory dir;

  setUpAll(() async {
    if (skip != null) return;
    dir = await Directory.systemTemp.createTemp('agelapse_overlay_');
    await File(
      p.join('assets', 'fonts', 'Inter', 'Inter-Medium.ttf'),
    ).copy(p.join(dir.path, 'font.ttf'));
    Future<String> ask(List<String> args) async =>
        '${(await Process.run(ffmpeg!, ['-hide_banner', ...args])).stdout}';
    capabilities = FfmpegCapabilities.from(
      versionOutput: await ask(['-version']),
      longHelp: await ask(['-h', 'long']),
      overlayHelp: await ask(['-h', 'filter=overlay']),
      unpremultiplyHelp: await ask(['-h', 'filter=unpremultiply']),
    );
    // ignore: avoid_print
    print(
      'ffmpeg ${capabilities.version}: 10 bit ${capabilities.mixesIn10Bit}, '
      'transparent ${capabilities.unpremultiplies}',
    );
  });

  tearDownAll(() async {
    if (skip == null) await dir.delete(recursive: true);
  });

  /// The frames of a video in [format], made from [inputs] with the app's own
  /// graph for these overlays. [exact] frames need no overlays any more.
  Future<List<_Planes>> render(
    _Case c,
    String format, {
    required List<_Picture> photos,
    bool exact = false,
    bool in10Bit = false,
    bool blurOnly = false,
  }) async {
    final solid = !exact && c.background == _Background.solid;
    final blur = !exact && c.background == _Background.blur;
    final mark = !exact && c.mark != null;
    final list = StringBuffer();
    for (final (i, photo) in photos.indexed) {
      final path = p.join(dir.path, 'photo$i.png');
      await File(path).writeAsBytes(photo.encode());
      list.writeln("file '${path.replaceAll(r'\', '/')}'");
    }
    final listPath = p.join(dir.path, 'list.txt');
    await File(listPath).writeAsString('$list');
    if (mark) {
      await File(p.join(dir.path, 'mark.png')).writeAsBytes(_markPng);
    }

    DateStampOverlayInfo? stamp;
    if (c.dateStamp) {
      final font = VideoUtils.drawtextFontLocation(
        p.join(dir.path, 'font.ttf'),
        isWindows: Platform.isWindows,
      );
      final (graph, label) = VideoUtils.dateStampDrawtextChain(
        dateRanges: [
          (date: 'Dec 26', startFrame: 0, endFrame: photos.length - 1),
        ],
        fontFilePath: font.fontFileArg,
        fontSize: 18,
        // Clear of the watermark.
        xExpr: 'W/2',
        yExpr: 'H/2',
        fps: 10,
        inputLabel: solid || blur ? 'base' : '0:v',
      );
      stamp = DateStampOverlayInfo(
        filterComplex: graph,
        outputMapLabel: label,
        workingDirectory: font.workingDirectory,
      );
    }
    final chain = VideoUtils.buildFilterChain(
      colorOverlayFilter: solid
          ? VideoUtils.buildSolidFilter(_w, _h, in10Bit: in10Bit)
          : blur
          ? VideoUtils.buildBlurFilter(_w, _h, in10Bit: in10Bit)
          : null,
      dateStampOverlay: stamp,
      watermarkFilterPart: mark
          ? VideoUtils.getWatermarkFilter(_opacity, c.mark!, _offset)
          : null,
      watermarkInputIndex: solid ? 2 : 1,
      pixelFormat: format,
      framesInput: solid ? 1 : 0,
      frames: VideoFrames(
        highBitDepth: true,
        hasAlpha: exact
            ? c.background == _Background.transparent
            : c.background != _Background.none,
      ),
      videoWidth: _w,
      videoHeight: _h,
      in10Bit: in10Bit,
    );
    var graph = chain.filterComplex;
    if (blurOnly) {
      // What is behind the photos, before they are laid over it.
      final back = in10Bit ? 'scale=in_color_matrix=bt709:in_range=tv,' : '';
      graph = '${graph.split('[blurred];').first},${back}format=rgb48le[vout]';
      graph = graph.replaceFirst('split=2[orig][bg];[bg]', '');
    }
    final second = capabilities.withSecondInput(
      graph,
      inputCount: 1 + (solid ? 1 : 0) + (mark ? 1 : 0),
      fps: 10,
    );
    final out = File(p.join(dir.path, 'video.raw'));
    final result = await Process.run(ffmpeg!, [
      '-v', 'error', '-nostdin', //
      if (solid) ...[
        '-f', 'lavfi', '-i', //
        VideoUtils.solidColorSource(_solidHex, _w, _h, 10, in10Bit: in10Bit),
      ],
      ...VideoUtils.framesInputArgs(10), '-i', listPath, //
      if (mark) ...['-i', p.join(dir.path, 'mark.png')],
      ...second.inputArgs,
      '-filter_complex', second.graph, '-map', '[vout]', //
      ...capabilities.frameRateArgs(10),
      '-f', 'rawvideo', '-y', out.path, //
    ], workingDirectory: stamp?.workingDirectory);
    if (result.exitCode != 0) throw StateError('${result.stderr}\n$graph');
    final values = Uint16List.sublistView(await out.readAsBytes());
    final frames = _Planes.split(values, blurOnly ? 'rgb48le' : format);
    expect(frames, hasLength(photos.length));
    return frames;
  }

  for (final c in _cases) {
    for (final format in c.formats) {
      test('${c.name}, $format', () async {
        final photos = [
          for (var i = 0; i < 3; i++) _Picture.photo(i, c.background),
        ];
        final in10Bit = VideoUtils.mixesIn10Bit(
          ffmpeg: capabilities,
          frames: VideoFrames(
            highBitDepth: true,
            hasAlpha: c.background != _Background.none,
          ),
          pixelFormat: format,
          hasBackground:
              c.background == _Background.solid ||
              c.background == _Background.blur,
          hasWatermark: c.mark != null,
          videoWidth: _w,
          videoHeight: _h,
        );
        final needs = c.background == _Background.transparent
            ? capabilities.unpremultiplies
            : capabilities.mixesIn10Bit;
        expect(in10Bit, needs && c.hasOverlay);

        // The blurred copy is ffmpeg's own; what counts here is the mixing.
        final behind = c.background == _Background.blur
            ? await render(
                c.withoutExtras,
                format,
                photos: [for (final photo in photos) photo.in16Bit()],
                in10Bit: in10Bit,
                blurOnly: true,
              )
            : null;
        final expected = await render(
          c,
          format,
          exact: true,
          photos: [
            for (final (i, photo) in photos.indexed)
              photo.mixed(c, behind?[i].all),
          ],
        );
        final before = await render(c, format, photos: photos);
        final now = await render(c, format, photos: photos, in10Bit: in10Bit);
        for (var i = 0; i < photos.length; i++) {
          final was = _Error(before[i], expected[i]);
          final fixed = _Error(now[i], expected[i]);
          // ignore: avoid_print
          print('${c.name}, $format, photo $i: 8 bit $was; now $fixed');
          final deep = i != 1;
          if (!c.hasOverlay || !in10Bit) {
            expect(fixed.toString(), was.toString());
            continue;
          }
          // Of 1023. An 8 bit photo alone is up to 4 off.
          expect(fixed.worst, lessThanOrEqualTo(deep ? 4 : 6));
          // An 8 bit photo is rounded either way.
          expect(fixed.mean, lessThan(deep ? was.mean : was.mean + 0.1));
          if (!deep) continue;
          expect(fixed.shades, greaterThan(fixed.exactShades * 0.97));
          // That the test can tell: the 8 bit graph must not pass.
          expect(was.shades, lessThan(was.exactShades * 0.7));
          if (c.background == _Background.transparent) {
            expect(fixed.alphas, greaterThan(fixed.exactAlphas * 0.97));
            expect(was.alphas, lessThan(was.exactAlphas * 0.5));
          }
        }
      }, skip: skip ?? (c.dateStamp && !writes ? 'no drawtext' : null));
    }
  }
}

const _w = 320, _h = 200;
const _solidHex = '#20C060';
const _solid = [0x20, 0xC0, 0x60];
const _opacity = 0.6;
const _offset = 9;

/// What is behind the photos. With [none] they fill the video, with
/// [transparent] the video itself has transparency.
enum _Background { none, solid, blur, transparent }

class _Case {
  const _Case(
    this.name, {
    this.background = _Background.none,
    this.mark,
    this.dateStamp = false,
  });

  final String name;
  final _Background background;

  /// The position of the watermark.
  final String? mark;
  final bool dateStamp;

  bool get hasOverlay =>
      mark != null ||
      background == _Background.solid ||
      background == _Background.blur;

  _Case get withoutExtras => _Case(name, background: background);

  List<String> get formats => background == _Background.transparent
      ? const ['yuva444p10le']
      : const ['yuv420p10le', 'yuv422p10le'];
}

const _cases = [
  _Case('nothing'),
  _Case('date stamp', dateStamp: true),
  _Case('watermark lower left', mark: 'lower left'),
  _Case('watermark lower right', mark: 'lower right'),
  _Case('watermark upper left', mark: 'upper left'),
  _Case('watermark upper right', mark: 'upper right'),
  _Case('watermark and date stamp', mark: 'lower right', dateStamp: true),
  _Case('solid', background: _Background.solid),
  _Case(
    'solid, watermark and date stamp',
    background: _Background.solid,
    mark: 'lower left',
    dateStamp: true,
  ),
  _Case('blur', background: _Background.blur),
  _Case(
    'blur, watermark and date stamp',
    background: _Background.blur,
    mark: 'lower left',
    dateStamp: true,
  ),
  _Case('transparent', background: _Background.transparent),
  _Case(
    'transparent, date stamp',
    background: _Background.transparent,
    dateStamp: true,
  ),
  _Case(
    'transparent, watermark',
    background: _Background.transparent,
    mark: 'lower left',
  ),
  _Case(
    'transparent, watermark and date stamp',
    background: _Background.transparent,
    mark: 'lower right',
    dateStamp: true,
  ),
];

/// RGBA from 0 to 1.
class _Picture {
  _Picture(this.values, {this.deep = true, this.alpha = true});

  /// Above, a grey slope with every shade. Below, strong colours in blocks
  /// that start and end at odd pixels. Photo 1 is an 8 bit one. The left side
  /// is transparent and the top left fades, unless the photo fills the video.
  factory _Picture.photo(int index, _Background background) {
    final random = Random(index);
    final blocks = [
      for (var i = 0; i < 400; i++)
        [for (var c = 0; c < 3; c++) random.nextInt(5) / 4],
    ];
    final deep = index != 1;
    final steps = deep ? 65535 : 255;
    final values = Float64List(_w * _h * 4);
    for (var y = 0; y < _h; y++) {
      for (var x = 0; x < _w; x++) {
        final at = (y * _w + x) * 4;
        final slope = (x + y / _h) / _w;
        final block = blocks[y ~/ 11 * 25 % 400 + x ~/ 13];
        var alpha = 1.0;
        if (background != _Background.none) {
          // Slanted, so that the edge crosses pixels everywhere.
          alpha = (x - 60 - y / 7).clamp(0.0, 1.0);
          if (y < 50) alpha *= slope;
        }
        for (var c = 0; c < 3; c++) {
          values[at + c] = alpha == 0
              ? 0
              : ((y < 100 ? slope : block[c]) * steps).round() / steps;
        }
        values[at + 3] = (alpha * steps).round() / steps;
      }
    }
    return _Picture(values, deep: deep, alpha: background != _Background.none);
  }

  final Float64List values;
  final bool deep;
  final bool alpha;

  _Picture in16Bit() => _Picture(values, alpha: alpha);

  Uint8List encode() {
    final image = img.Image(
      width: _w,
      height: _h,
      format: deep ? img.Format.uint16 : img.Format.uint8,
      numChannels: alpha ? 4 : 3,
    );
    final top = image.maxChannelValue;
    for (final at in image) {
      final i = (at.y * _w + at.x) * 4;
      final [r, g, b, a] = [
        for (var c = 0; c < 4; c++) (values[i + c] * top).round(),
      ];
      at.setRgba(r, g, b, a);
    }
    return img.encodePng(image, level: 1);
  }

  /// This photo over its background and under the watermark. The date stamp is
  /// left to ffmpeg, as it is not mixed by an overlay.
  _Picture mixed(_Case c, Uint16List? blurred) {
    final out = Float64List.fromList(values);
    final transparent = c.background == _Background.transparent;
    final mark = _mark;
    final left = c.mark?.contains('left') ?? false
        ? _offset
        : _w - _offset - mark.width;
    final top = c.mark?.contains('upper') ?? false
        ? _offset
        : _h - _offset - mark.height;
    for (var y = 0; y < _h; y++) {
      for (var x = 0; x < _w; x++) {
        final at = (y * _w + x) * 4;
        var a = out[at + 3];
        if (!transparent && a < 1) {
          for (var i = 0; i < 3; i++) {
            final behind = blurred != null
                ? blurred[(y * _w + x) * 3 + i] / 65535
                : _solid[i] / 255;
            out[at + i] = out[at + i] * a + behind * (1 - a);
          }
          a = 1;
        }
        final (mx, my) = (x - left, y - top);
        if (c.mark != null &&
            mx >= 0 &&
            my >= 0 &&
            mx < mark.width &&
            my < mark.height) {
          final pixel = mark.getPixel(mx, my);
          final share = (pixel.a * _opacity).round() / 255;
          final all = share + a * (1 - share);
          final colours = [pixel.r, pixel.g, pixel.b];
          for (var i = 0; i < 3 && all > 0; i++) {
            out[at + i] =
                (colours[i] / 255 * share + out[at + i] * a * (1 - share)) /
                all;
          }
          a = all;
        }
        out[at + 3] = a;
      }
    }
    return _Picture(out, alpha: transparent);
  }
}

/// A logo with an odd size and hard edges, and one half that fades.
final img.Image _mark = () {
  final mark = img.Image(width: 61, height: 45, numChannels: 4);
  for (final at in mark) {
    final on = (at.x ~/ 5 + at.y ~/ 7).isEven;
    at.setRgba(255, on ? 60 : 255, 20, at.y < 22 ? 255 : at.x * 4);
  }
  return mark;
}();

final Uint8List _markPng = img.encodePng(_mark);

/// One frame: Y, U, V and maybe A.
class _Planes {
  _Planes(this.all, this.planes);

  static List<_Planes> split(Uint16List values, String format) {
    const n = _w * _h;
    final sizes = switch (format) {
      'yuv420p10le' => [n, n ~/ 4, n ~/ 4],
      'yuv422p10le' => [n, n ~/ 2, n ~/ 2],
      'yuva444p10le' => [n, n, n, n],
      _ => [n * 3],
    };
    final size = sizes.reduce((a, b) => a + b);
    return [
      for (var at = 0; at + size <= values.length; at += size)
        () {
          final frame = values.sublist(at, at + size);
          var start = 0;
          return _Planes(frame, [
            for (final s in sizes) frame.sublist(start, start += s),
          ]);
        }(),
    ];
  }

  final Uint16List all;
  final List<Uint16List> planes;
}

/// How far a frame is from the exact one. Where that is partly transparent,
/// colours count as much as they are seen.
class _Error {
  _Error(_Planes frame, _Planes exact) {
    final alpha = exact.planes.length == 4 ? exact.planes[3] : null;
    var sum = 0.0, count = 0;
    for (final (plane, values) in frame.planes.indexed) {
      for (var i = 0; i < values.length; i++) {
        final seen = alpha == null || plane == 3 ? 1 : alpha[i] / 1023;
        final error = (values[i] - exact.planes[plane][i]).abs() * seen;
        worst = max(worst, error.toDouble());
        sum += error;
        count++;
      }
    }
    mean = sum / count;
    // The slope, where the photo is opaque.
    int inSlope(List<int> plane) => {
      for (var y = 60; y < 100; y++)
        for (var x = 80; x < _w; x++) plane[y * _w + x],
    }.length;
    shades = inSlope(frame.planes[0]);
    exactShades = inSlope(exact.planes[0]);
    if (alpha != null) {
      alphas = frame.planes[3].toSet().length;
      exactAlphas = alpha.toSet().length;
    }
  }

  double worst = 0;
  late final double mean;
  late final int shades, exactShades;
  int alphas = 0, exactAlphas = 0;

  @override
  String toString() =>
      'worst ${worst.toStringAsFixed(1)} mean ${mean.toStringAsFixed(3)} '
      'shades $shades/$exactShades'
      '${exactAlphas == 0 ? '' : ' alphas $alphas/$exactAlphas'}';
}

String? _findFfmpeg() {
  final env = Platform.environment['AGELAPSE_TEST_FFMPEG'];
  if (env != null && env.isNotEmpty) return env;
  // There the app makes no 10 bit videos.
  if (Platform.isWindows) return null;
  final path = '${Process.runSync('which', ['ffmpeg']).stdout}'.trim();
  return path.isEmpty ? null : path;
}
