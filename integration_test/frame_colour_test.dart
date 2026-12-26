import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/models/video_background.dart';
import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/database_import_ffi.dart';
import 'package:agelapse/services/face_stabilizer.dart';
import 'package:agelapse/services/frame_colour_service.dart';
import 'package:agelapse/utils/colour_profile.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/format_decode_utils.dart';
import 'package:agelapse/utils/platform_utils.dart';
import 'package:agelapse/utils/stabilizer_utils/stabilizer_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'display_p3_avif.dart';
import 'display_p3_heic.dart';
import 'test_utils.dart';
import 'video_decoder.dart';

/// Photos keep their colours: a Display P3 photo (what most phones take)
/// shows the same colours after stabilization and in the video.
///
/// Run with: `flutter test integration_test/frame_colour_test.dart -d macos`
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  const orientation = 'landscape';

  // The same colour in both colour spaces, by LittleCMS.
  const inP3 = [200, 150, 120];
  const inSrgb = [209, 147, 115];
  const hidden = [20, 90, 220];
  // The same in all colour spaces.
  const greys = [16, 32, 64, 128];
  // FFmpeg can convert Display P3, except the one of a Linux system.
  final frameSpace = Platform.isLinux && !isFlatpak
      ? FrameColour.srgb
      : FrameColour.displayP3;

  int? projectId;

  setUpAll(() async {
    initDatabase();
    await DB.instance.createTablesIfNotExist();
  });

  tearDown(() async {
    final id = projectId;
    projectId = null;
    if (id == null) return;
    try {
      await deleteQuietly(Directory(await DirUtils.getProjectDirPath(id)));
      await DB.instance.deleteProject(id);
    } catch (_) {}
  });

  Uint8List jpeg(List<int> rgb, ColourProfile profile) {
    final image = img.Image(width: 640, height: 480);
    img.fill(image, color: img.ColorRgb8(rgb[0], rgb[1], rgb[2]));
    return embedColourProfile(img.encodeJpg(image, quality: 100), profile);
  }

  void expectNear(List<num> actual, List<int> expected, num tolerance) {
    for (var i = 0; i < 3; i++) {
      expect(
        actual[i],
        closeTo(expected[i], tolerance),
        reason: 'got $actual, expected $expected',
      );
    }
  }

  /// The mean sRGB colour of a part of a frame, by its fractions.
  List<double> meanSrgb(
    Uint8List frame, [
    double left = 0.25,
    double top = 0.25,
    double right = 0.75,
    double bottom = 0.75,
  ]) {
    final image = img.decodePng(frame)!;
    final pixels = BytesBuilder();
    for (
      var y = (image.height * top).round();
      y < (image.height * bottom).round();
      y += 2
    ) {
      for (
        var x = (image.width * left).round();
        x < (image.width * right).round();
        x += 2
      ) {
        final pixel = image.getPixel(x, y);
        pixels.add([pixel.b.toInt(), pixel.g.toInt(), pixel.r.toInt()]);
      }
    }
    final bgr = pixels.toBytes();
    convertPixels(
      bgr,
      channels: 3,
      is16Bit: false,
      from: ColourProfile.ofFrame(readFrameColour(frame)!),
      to: FrameColour.srgb,
    );
    final sum = [0.0, 0.0, 0.0];
    for (var i = 0; i < bgr.length; i++) {
      sum[2 - i % 3] += bgr[i];
    }
    final count = bgr.length / 3;
    return [for (final s in sum) s / count];
  }

  testWidgets('a stabilized Display P3 photo has the colours of the photo', (
    tester,
  ) async {
    await launchApp(tester);
    final frame = await StabUtils.generateStabilizedImageBytesCVAsync(
      jpeg(inP3, ColourProfile.displayP3),
      0,
      1,
      0,
      0,
      640,
      480,
    );
    expect(readFrameColour(frame!), frameSpace);
    expectNear(meanSrgb(frame), inSrgb, 2);
  });

  /// The frame of a photo that fills it, with the size of the photo.
  Future<(Uint8List, (int, int))> photoFrame(String path) async {
    final photo = await FormatDecodeUtils.loadCvCompatibleBytes(path);
    final size = img.PngDecoder().startDecode(photo!)!;
    final frame = await StabUtils.generateStabilizedImageBytesCVAsync(
      photo,
      0,
      1,
      0,
      0,
      size.width,
      size.height,
    );
    expect(readFrameColour(frame!), frameSpace);
    return (frame, (size.width, size.height));
  }

  final patches = {
    'a HEIC photo': ('heic', displayP3Heic),
    for (final MapEntry(key: how, value: avif) in displayP3Avifs.entries)
      'an AVIF photo with $how': ('avif', avif),
  };
  for (final MapEntry(key: name, value: (type, bytes)) in patches.entries) {
    testWidgets('$name keeps its colours', (tester) async {
      await launchApp(tester);
      // On a Mac the app's folder is not there before something makes it.
      final temp = await (await getTemporaryDirectory()).create(
        recursive: true,
      );
      final folder = await temp.createTemp(type);
      try {
        final file = File(p.join(folder.path, 'photo.$type'));
        await file.writeAsBytes(bytes);
        final (frame, size) = await photoFrame(file.path);
        expect(size, (480, 640));
        // The patches in sRGB, by LittleCMS and ColorSync. Without the profile
        // each is 13 to 20 off in one channel.
        expectNear(meanSrgb(frame, 0.1, 0.1, 0.4, 0.4), [216, 81, 62], 3);
        expectNear(meanSrgb(frame, 0.6, 0.1, 0.9, 0.4), [100, 182, 102], 3);
        expectNear(meanSrgb(frame, 0.1, 0.6, 0.4, 0.9), [67, 121, 206], 3);
        expectNear(meanSrgb(frame, 0.6, 0.6, 0.9, 0.9), [216, 179, 71], 3);
      } finally {
        await deleteQuietly(folder);
      }
    });
  }

  // A photo of an iPhone 12 Pro. The app on a phone does not have the file.
  if (!Platform.isAndroid && !Platform.isIOS) {
    testWidgets('a HEIC photo from an iPhone keeps its colours', (
      tester,
    ) async {
      await launchApp(tester);
      final (frame, size) = await photoFrame(
        getFixturePath('sample-heic.HEIC'),
      );
      expect(size, (4032, 3024));
      // What ColorSync gives for the green plants in sRGB. In Display P3 they
      // are (170, 182, 102).
      expectNear(meanSrgb(frame, 3 / 12, 2 / 12, 4 / 12, 3 / 12), [
        167,
        183,
        86,
      ], 3);
    });
  }

  /// Two Display P3 photos and an sRGB one of the same colour, with frames as
  /// versions up to 2.8.0 left them: the numbers of the photo, no profile.
  /// Over a [background] they are transparent around the middle, and what is
  /// hidden there is [hidden]. Or the photo has a [border], painted with its
  /// sRGB numbers. Without both the [greys] are in a row near the top.
  Future<int> oldProject(
    String? background, {
    List<int>? border,
    VideoCodec codec = VideoCodec.h264,
  }) async {
    final id = projectId = await DB.instance.addProject(
      'Frame colours',
      'face',
      DateTime.now().millisecondsSinceEpoch,
    );
    final settings = {
      'project_orientation': orientation,
      'video_codec': codec.name,
      'framerate': '10',
      'framerate_is_default': 'false',
      if (background != null) 'background_color': '#TRANSPARENT',
      if (border != null)
        'background_color':
            '#${border.map((v) => v.toRadixString(16).padLeft(2, '0')).join()}',
      'video_background': ?background,
    };
    for (final s in settings.entries) {
      await DB.instance.setSettingByTitle(s.key, s.value, '$id');
    }
    final frames = p.join(await DirUtils.getStabilizedDirPath(id), orientation);
    final raws = await DirUtils.getRawPhotoDirPath(id);
    await Directory(p.join(frames, 'thumbnails')).create(recursive: true);
    await Directory(raws).create(recursive: true);
    for (var i = 0; i < 3; i++) {
      final isP3 = i != 1;
      final rgb = isP3 ? inP3 : inSrgb;
      final ts = '${1700000000000 + i * 86400000}';
      final raw = jpeg(
        rgb,
        isP3 ? ColourProfile.displayP3 : ColourProfile.srgb,
      );
      await File(p.join(raws, '$ts.jpg')).writeAsBytes(raw);

      final colour = img.ColorRgba8(rgb[0], rgb[1], rgb[2], 255);
      final frame = img.Image(width: 1920, height: 1080, numChannels: 4);
      if (background == null && border == null) {
        img.fill(frame, color: colour);
        for (final (i, v) in greys.indexed) {
          img.fillRect(
            frame,
            x1: 560 + i * 200,
            y1: 40,
            x2: 759 + i * 200,
            y2: 239,
            color: img.ColorRgba8(v, v, v, 255),
          );
        }
      } else {
        final around = border ?? hidden;
        img.fill(
          frame,
          color: img.ColorRgba8(
            around[0],
            around[1],
            around[2],
            border == null ? 0 : 255,
          ),
        );
        img.fillRect(frame, x1: 480, y1: 270, x2: 1439, y2: 809, color: colour);
      }
      final path = p.join(frames, '$ts.png');
      await File(path).writeAsBytes(
        img.encodePng(
          background == null ? frame.convert(numChannels: 3) : frame,
        ),
      );
      await File(
        FaceStabilizer.getStabThumbnailPath(path),
      ).writeAsBytes(jpeg(rgb, ColourProfile.srgb));

      await DB.instance.addPhoto(
        ts,
        id,
        '.jpg',
        raw.length,
        '$ts.jpg',
        orientation,
      );
      await DB.instance.setPhotoStabilized(
        ts,
        id,
        orientation,
        '16:9',
        '1080p',
        0.065,
        0.421875,
      );
    }
    return id;
  }

  testWidgets('an old border keeps its colour, and a photo that is not there '
      'is repaired when it is back', (tester) async {
    await launchApp(tester);
    const border = [30, 58, 138];
    final id = await oldProject(null, border: border);
    final dir = p.join(await DirUtils.getStabilizedDirPath(id), orientation);
    final frames = [
      for (var i = 0; i < 3; i++)
        File(p.join(dir, '${1700000000000 + i * 86400000}.png')),
    ];
    final raw = File(
      p.join(await DirUtils.getRawPhotoDirPath(id), '1700000000000.jpg'),
    );
    final away = await raw.rename('${raw.path}.away');

    Future<String> state() => DB.instance.getSettingValueByTitle(
      FrameColourService.repairedSetting,
      '$id',
    );
    Future<void> repair() =>
        FrameColourService.instance.repairProject(id, isCancelled: () => false);
    Future<void> expectRight(File file) async {
      final frame = await file.readAsBytes();
      expect(readFrameColour(frame), frameSpace);
      expectNear(meanSrgb(frame, 0.3, 0.3, 0.7, 0.7), inSrgb, 1);
      expectNear(meanSrgb(frame, 0.02, 0.02, 0.2, 0.98), border, 1);
      expectNear(meanSrgb(frame, 0.02, 0.02, 0.98, 0.2), border, 1);
      // The thumbnail is made from the repaired frame.
      final jpg = await File(
        FaceStabilizer.getStabThumbnailPath(file.path),
      ).readAsBytes();
      final corner = img.decodeJpg(jpg)!.getPixel(10, 10);
      final bgr = Uint8List.fromList([
        for (final v in [corner.b, corner.g, corner.r]) v.toInt(),
      ]);
      convertPixels(
        bgr,
        channels: 3,
        is16Bit: false,
        from: readColourProfile(jpg),
        to: FrameColour.srgb,
      );
      expectNear(bgr.reversed.toList(), border, 4);
    }

    await repair();
    expect(await state(), '1700000000000');
    expect(await readFileFrameColour(frames[0].path), isNull);
    await expectRight(frames[2]);

    // A video in between has to call the frame something.
    await FrameColourService.instance.prepareForVideo([
      for (final f in frames) f.path,
    ], isCancelled: () => false);
    await repair();
    expect(await state(), '1700000000000');

    await away.rename(raw.path);
    await repair();
    expect(await state(), 'true');
    await expectRight(frames[0]);
  });

  // The colour around the photo in the video. The blur is of the middle of the
  // photo.
  final backgrounds = {
    null: inSrgb,
    '#102030': [16, 32, 48],
    VideoBackground.blurredValue: inSrgb,
  };
  for (final MapEntry(key: background, value: around) in backgrounds.entries) {
    testWidgets('an old project gets its colours back in the video'
        '${background == null ? '' : ', over $background'}', (tester) async {
      await launchApp(tester);
      final id = await oldProject(background);
      if (background == null) {
        // A photo in Recently Deleted can come back.
        const deleted = 1700000000000 + 2 * 86400000;
        expect(await DB.instance.softDeletePhoto(deleted, id), 1);
        await FrameColourService.instance.repairProject(
          id,
          isCancelled: () => false,
        );
        expect(await DB.instance.restorePhotoFromTrash(deleted, id), 1);
      }
      expect(await VideoUtils.createTimelapseFromProjectId(id, null), isTrue);

      final dir = p.join(await DirUtils.getStabilizedDirPath(id), orientation);
      for (var i = 0; i < 3; i++) {
        final path = p.join(dir, '${1700000000000 + i * 86400000}.png');
        final frame = await File(path).readAsBytes();
        expect(
          readFrameColour(frame),
          i != 1
              ? frameSpace
              : frameSpace == FrameColour.srgb
              ? isNull
              : FrameColour.srgb,
        );
        if (readFrameColour(frame) != null) {
          expectNear(meanSrgb(frame, 0.3, 0.3, 0.7, 0.7), inSrgb, 1);
        }
        expect(
          readColourProfile(
            await File(FaceStabilizer.getStabThumbnailPath(path)).readAsBytes(),
          ).isDisplayP3,
          i != 1,
        );
      }
      expect(
        await DB.instance.getSettingValueByTitle(
          FrameColourService.repairedSetting,
          '$id',
        ),
        'true',
      );

      final video = File(
        await DirUtils.getVideoOutputPath(
          id,
          orientation,
          codec: VideoCodec.h264,
        ),
      );
      final bytes = await video.readAsBytes();
      expect(_colourTag(bytes), _bt709);

      final pixels = await decodeVideo(video);
      if (pixels == null) return;
      const width = 1920 ~/ 4, height = 1080 ~/ 4, size = width * height * 4;
      final limit = _h264Limit(3, onApple: 5);
      expect(pixels.length, greaterThanOrEqualTo(3 * size));
      expect(pixels.length % size, 0);
      for (var start = 0; start < pixels.length; start += size) {
        List<int> at(int x, int y) {
          final i = start + (y * width + x) * 4;
          return pixels.sublist(i, i + 3);
        }

        expectNear(at(width ~/ 2, height ~/ 2), inSrgb, limit);
        for (final x in [30, width - 30]) {
          for (final y in [30, height ~/ 2, height - 30]) {
            expectNear(at(x, y), around, limit);
          }
        }
        if (background != null) continue;
        // The curve of the photo, although the video says BT.709.
        for (final (i, v) in greys.indexed) {
          expectNear(at(165 + i * 50, 35), [v, v, v], limit);
        }
      }
    }, timeout: const Timeout(Duration(minutes: 5)));
  }

  final codecs = {
    for (final isTransparent in [false, true])
      for (final codec in VideoCodec.availableCodecs(
        isTransparentVideo: isTransparent,
      ))
        if (codec != VideoCodec.h264) codec: isTransparent,
  };
  for (final MapEntry(key: codec, value: isTransparent) in codecs.entries) {
    testWidgets('${codec.name} keeps the colours', (tester) async {
      await launchApp(tester);
      final id = await oldProject(null, codec: codec);
      if (isTransparent) {
        await DB.instance.setSettingByTitle(
          'background_color',
          '#TRANSPARENT',
          '$id',
        );
      }
      expect(await VideoUtils.createTimelapseFromProjectId(id, null), isTrue);
      final video = File(
        await DirUtils.getVideoOutputPath(id, orientation, codec: codec),
      );
      expect(_colourTag(await video.readAsBytes()), _bt709);
      final pixels = await decodeVideo(video);
      if (pixels == null) return;
      const width = 1920 ~/ 4, height = 1080 ~/ 4, size = width * height * 4;
      expect(pixels.length, greaterThanOrEqualTo(3 * size));
      for (var start = 0; start < pixels.length; start += size) {
        final middle = start + (height ~/ 2 * width + width ~/ 2) * 4;
        expectNear(pixels.sublist(middle, middle + 3), inSrgb, 3);
      }
    }, timeout: const Timeout(Duration(minutes: 5)));
  }

  // Flat patches of colours that are hard to convert: pure ones, dark ones and
  // ones that sRGB does not have. With the scaler of FFmpeg alone the pure blue
  // comes out as (0, 58, 243).
  const p3Photo = (FrameColour.displayP3, img.Format.uint8);
  const p3Raw = (FrameColour.displayP3, img.Format.uint16);
  const srgbPhoto = (FrameColour.srgb, img.Format.uint8);
  const both = [p3Photo, srgbPhoto, p3Raw, srgbPhoto];
  final charts = {
    'Display P3': [p3Photo, p3Raw],
    'sRGB': [srgbPhoto, srgbPhoto],
    'both': both,
    // The conversion goes by the number of the photo in the video.
    if (!Platform.isAndroid && !Platform.isIOS) _deleted: both,
  };
  for (final MapEntry(key: name, value: all) in charts.entries) {
    final photos = name == _deleted ? all.sublist(1) : all;
    testWidgets(
      'every colour of a chart is right in the video, photos in $name',
      (tester) async {
        await launchApp(tester);
        final id = projectId = await DB.instance.addProject(
          'Colour chart',
          'face',
          DateTime.now().millisecondsSinceEpoch,
        );
        for (final MapEntry(:key, :value) in {
          'project_orientation': orientation,
          'video_codec': VideoCodec.h264.name,
          'framerate': '3',
          'framerate_is_default': 'false',
        }.entries) {
          await DB.instance.setSettingByTitle(key, value, '$id');
        }
        final frames = p.join(
          await DirUtils.getStabilizedDirPath(id),
          orientation,
        );
        await Directory(frames).create(recursive: true);
        for (final (i, (colour, format)) in all.indexed) {
          final chart = img.Image(width: 1920, height: 1080, format: format);
          final unit = chart.maxChannelValue ~/ 255;
          for (final pixel in chart) {
            final [r, g, b] = _chart[pixel.y ~/ 120 * 16 + pixel.x ~/ 120];
            pixel.setRgb(r * unit, g * unit, b * unit);
          }
          final png = tagFrame(img.encodePng(chart, level: 1), colour);
          final ts = '${1700000000000 + i * 86400000}';
          await File(p.join(frames, '$ts.png')).writeAsBytes(png);
          await DB.instance.addPhoto(
            ts,
            id,
            '.png',
            png.length,
            '$ts.png',
            orientation,
          );
          await DB.instance.setPhotoStabilized(
            ts,
            id,
            orientation,
            '16:9',
            '1080p',
            0.065,
            0.421875,
          );
        }
        if (name == _deleted) {
          final first = File(p.join(frames, '1700000000000.png'));
          VideoUtils.debugBeforeDesktopEncode = (_, _) async {
            if (await first.exists()) await first.delete();
          };
          addTearDown(() => VideoUtils.debugBeforeDesktopEncode = null);
        }
        expect(await VideoUtils.createTimelapseFromProjectId(id, null), isTrue);

        final pixels = await decodeVideo(
          File(
            await DirUtils.getVideoOutputPath(
              id,
              orientation,
              codec: VideoCodec.h264,
            ),
          ),
        );
        if (pixels == null) {
          markTestSkipped('No decoder: the pictures were not checked');
          return;
        }
        const width = 1920 ~/ 4, height = 1080 ~/ 4, size = width * height * 4;
        expect(pixels.length % size, 0);
        // What 8 bit limited range YUV, the encoder and reading the video back
        // may change. In the runs on Apple systems that was up to 5 in an iPhone
        // simulator and 7 on a Mac. A wrong conversion is more than 50 off.
        final limit = _h264Limit(4, onApple: 8);
        final count = pixels.length ~/ size;
        expect(count % photos.length, 0);
        final wrong = <String>[];
        for (var f = 0; f < count; f++) {
          final (colour, format) = photos[f * photos.length ~/ count];
          for (final (i, [r, g, b]) in _chart.indexed) {
            final bgr = Uint8List.fromList([b, g, r]);
            convertPixels(
              bgr,
              channels: 3,
              is16Bit: false,
              from: ColourProfile.ofFrame(colour),
              to: FrameColour.srgb,
            );
            final expected = bgr.reversed.toList();
            final at =
                f * size + ((i ~/ 16 * 30 + 15) * width + i % 16 * 30 + 15) * 4;
            final actual = pixels.sublist(at, at + 3);
            for (var c = 0; c < 3; c++) {
              if ((actual[c] - expected[c]).abs() > limit) {
                wrong.add(
                  'frame $f, ${colour.name} ${format.name} ${[r, g, b]}: '
                  'got $actual, expected $expected',
                );
                break;
              }
            }
          }
        }
        expect(wrong, isEmpty, reason: wrong.join('\n'));
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }
}

const _deleted = 'both, the first one deleted just before the encode';

/// The colours of a chart of 16 by 9 patches.
final _chart = [
  for (var i = 0; i < 16; i++) [0, 0, i * 17],
  for (var i = 0; i < 16; i++) [i * 17, 0, i * 17],
  for (var i = 0; i < 16; i++) [i * 17, 0, 0],
  for (var i = 0; i < 16; i++) [0, i * 17, 0],
  for (var i = 0; i < 16; i++) [i * 17, i * 17, i * 17],
  for (var i = 0; i < 16; i++) [i * 2, i * 2, i * 2],
  for (var i = 0; i < 16; i++) [i * 2, i, 0],
  for (var i = 0; i < 16; i++) [0, i, i * 2],
  for (var i = 0; i < 16; i++) [255 - i * 10, 160 - i * 9, 40 + i * 14],
];

/// How far a colour in an H.264 video may be off.
///
/// The videos of a Mac and of an iPhone simulator are read by the FFmpeg of a
/// Mac, whose ARM build is less exact when it makes RGB: a #102030 that is
/// stored correctly reads as 12, 31, 44, and after the hardware encoder of a Mac
/// a grey of 32 reads as 28. A photo whose colours were not converted is 12 off.
int _h264Limit(int limit, {required int onApple}) =>
    Platform.isMacOS || Platform.isIOS ? onApple : limit;

/// Primaries, transfer and matrix of BT.709, and limited range.
const _bt709 = (primaries: 1, transfer: 1, matrix: 1, isLimited: true);

typedef _Tag = ({int primaries, int transfer, int matrix, bool isLimited});

/// What the container says about the colours of the video: the `colr` box of an
/// MP4 or MOV, or the Colour element of a WebM.
_Tag? _colourTag(Uint8List video) {
  /// The first [length] bytes after [tag].
  Uint8List? after(List<int> tag, int length) {
    for (var i = 0; i + tag.length + length <= video.length; i++) {
      var j = 0;
      while (j < tag.length && video[i + j] == tag[j]) {
        j++;
      }
      if (j == tag.length) return video.sublist(i + j, i + j + length);
    }
    return null;
  }

  // Two bytes per number. The one of a MOV has no range: ProRes is limited.
  for (final (type, hasRange) in [('nclx', true), ('nclc', false)]) {
    final box = after(ascii.encode('colr$type'), hasRange ? 7 : 6);
    if (box == null) continue;
    return (
      primaries: box[1],
      transfer: box[3],
      matrix: box[5],
      isLimited: !hasRange || box[6] & 0x80 == 0,
    );
  }

  /// A number of the Colour element: an id, a size of 1 and the number.
  int? number(int id) => after([0x55, id, 0x81], 1)?.first;
  final (primaries, transfer, matrix) = (
    number(0xBB),
    number(0xBA),
    number(0xB1),
  );
  if (primaries == null || transfer == null || matrix == null) return null;
  return (
    primaries: primaries,
    transfer: transfer,
    matrix: matrix,
    isLimited: number(0xB9) == 1,
  );
}
