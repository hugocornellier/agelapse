import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/models/video_background.dart';
import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/database_import_ffi.dart';
import 'package:agelapse/services/raw_decoder.dart';
import 'package:agelapse/services/updater/install_kind.dart';
import 'package:agelapse/utils/bundled_ffmpeg.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/format_decode_utils.dart';
import 'package:agelapse/utils/gallery_utils.dart';
import 'package:agelapse/utils/settings_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/utils/video_utils.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

import 'test_utils.dart';

/// The FFmpeg that ships with the Linux app is in the bundle, needs nothing
/// from the system, opens a RAW photo, and makes videos of the right bit depth.
///
/// Run with:
/// `flutter test integration_test/linux_bundled_ffmpeg_test.dart -d linux`
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  // The bundled one is for x86-64 only.
  final skip = Abi.current() != Abi.linuxX64;

  test('the bundled FFmpeg runs without the system', () async {
    final ffmpeg = bundledLinuxFfmpeg();
    expect(ffmpeg, isNotNull);
    expect(usesSystemFfmpeg(), isFalse);
    expect(await VideoUtils.resolveFfmpegPath(), ffmpeg);
    expect(await RawDecoder.resolveFfmpegPath(), ffmpeg);
    final result = await Process.run(
      ffmpeg!,
      ['-version'],
      environment: const {},
      includeParentEnvironment: false,
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout, startsWith('ffmpeg version 9.1 '));
  }, skip: skip);

  test('the app can still update itself in place', () {
    final bundle = Directory(p.dirname(Platform.resolvedExecutable));
    expect(
      [for (final e in bundle.listSync()) p.basename(e.path)],
      everyElement(isIn(kLinuxBundleEntries)),
      reason: 'the updater leaves a folder with anything else in it alone',
    );
  }, skip: skip);

  for (final (name, bytes) in [
    ('a RAW photo', _dng(red: 52000, green: 26000, blue: 9000)),
    // What a Samsung Galaxy S10 saved as a .dng.
    ('a JPEG named .dng', _jpeg(red: 52000, green: 26000, blue: 9000)),
  ]) {
    testWidgets('$name is imported and can be opened', (tester) async {
      initDatabase();
      await DB.instance.createTablesIfNotExist();
      await launchApp(tester);

      final id = await DB.instance.addProject(
        'RAW',
        'face',
        DateTime.now().millisecondsSinceEpoch,
      );
      final folder = await Directory.systemTemp.createTemp('raw_import_');
      final progress = ValueNotifier('');
      try {
        final picked = File(p.join(folder.path, 'IMG_0001.DNG'));
        await picked.writeAsBytes(bytes);
        expect(
          await GalleryUtils.importXFile(XFile(picked.path), id, progress),
          isTrue,
        );
        await tester.pump(const Duration(seconds: 3));

        final photo = (await DB.instance.getPhotosByProjectID(id)).single;
        expect(photo['fileExtension'], '.dng');
        final png = await FormatDecodeUtils.loadCvCompatibleBytes(
          await DirUtils.getRawPhotoPathFromTimestampAndProjectId(
            photo['timestamp'] as String,
            id,
          ),
        );
        final image = img.decodeImage(png!)!;
        expect([image.width, image.height], [_width, _height]);
        final middle = image.getPixel(_width ~/ 2, _height ~/ 2);
        expect(middle.r / middle.maxChannelValue, closeTo(52000 / 65535, 0.01));
        expect(middle.g / middle.maxChannelValue, closeTo(26000 / 65535, 0.01));
        expect(middle.b / middle.maxChannelValue, closeTo(9000 / 65535, 0.01));
      } finally {
        progress.dispose();
        await deleteQuietly(folder);
        await deleteQuietly(Directory(await DirUtils.getProjectDirPath(id)));
        await DB.instance.deleteProject(id);
      }
    }, skip: skip);
  }

  // What the header of the video has right before the value looked at. That is
  // the profile in an MP4 (77 is H.264 Main, 1 is HEVC Main, 2 is HEVC Main 10,
  // only the last one has 10 bits), and "there is an alpha channel" in a WebM.
  // The top three bits of the HEVC byte are not the profile (one is the tier).
  for (final (codec, bits, before, value) in [
    (VideoCodec.h264, 8, 'avcC\x01', 77),
    (VideoCodec.h264, 16, 'avcC\x01', 77),
    (VideoCodec.hevc, 8, 'hvcC\x01', 1),
    (VideoCodec.hevc, 16, 'hvcC\x01', 2),
    (VideoCodec.vp9, 8, '\x53\xC0\x81', 1),
  ]) {
    testWidgets('$bits-bit frames become the right ${codec.displayName}', (
      tester,
    ) async {
      initDatabase();
      await DB.instance.createTablesIfNotExist();
      await launchApp(tester);

      final id = await DB.instance.addProject(
        'Bit depth',
        'face',
        DateTime.now().millisecondsSinceEpoch,
      );
      try {
        await DB.instance.setSettingByTitle('video_codec', codec.name, '$id');
        await DB.instance.setSettingByTitle(
          'project_orientation',
          'landscape',
          '$id',
        );
        if (codec == VideoCodec.vp9) {
          await DB.instance.setSettingByTitle(
            'background_color',
            SettingsUtil.transparentBackgroundValue,
            '$id',
          );
          await DB.instance.setSettingByTitle(
            'video_background',
            const VideoBackground.transparent().toDbValue(),
            '$id',
          );
        }
        final folder = Directory(
          p.join(await DirUtils.getStabilizedDirPath(id), 'landscape'),
        );
        await folder.create(recursive: true);
        final frame = img.Image(
          width: 1920,
          height: 1080,
          numChannels: 4,
          format: bits == 16 ? img.Format.uint16 : img.Format.uint8,
        );
        img.fill(
          frame,
          color: frame.getColor(90, 60, 30, frame.maxChannelValue),
        );
        final png = img.encodePng(frame);
        for (final day in [1, 2, 3]) {
          final timestamp = '${1700000000000 + day * 86400000}';
          await File(p.join(folder.path, '$timestamp.png')).writeAsBytes(png);
          await DB.instance.addPhoto(
            timestamp,
            id,
            '.png',
            png.length,
            '$timestamp.png',
            'landscape',
          );
          await DB.instance.setPhotoStabilized(
            timestamp,
            id,
            'landscape',
            '16:9',
            '1080p',
            0.065,
            0.421875,
          );
        }
        expect(await VideoUtils.createTimelapseFromProjectId(id, null), isTrue);
        final video = File(
          await DirUtils.getVideoOutputPath(id, 'landscape', codec: codec),
        );
        final bytes = await video.readAsBytes();
        final at = String.fromCharCodes(bytes).indexOf(before);
        expect(at, isNonNegative);
        final found = bytes[at + before.length];
        expect(codec == VideoCodec.hevc ? found & 31 : found, value);
      } finally {
        await deleteQuietly(Directory(await DirUtils.getProjectDirPath(id)));
        await DB.instance.deleteProject(id);
      }
    }, skip: skip);
  }
}

const _width = 64, _height = 48;

/// An ordinary JPEG photo of one colour, given as 16-bit values.
Uint8List _jpeg({required int red, required int green, required int blue}) {
  final photo = img.Image(width: _width, height: _height);
  img.fill(photo, color: img.ColorRgb8(red >> 8, green >> 8, blue >> 8));
  return img.encodeJpg(photo);
}

/// A RAW photo of one colour, given as 16-bit values: what a sensor behind
/// red, green and blue filters (RGGB) sees, in an uncompressed DNG file.
Uint8List _dng({required int red, required int green, required int blue}) {
  const headerSize = 8, shortType = 3, longType = 4, byteType = 1;
  final tags = <(int tag, int type, List<int> values)>[
    (254, longType, [0]), // the photo itself, not a preview
    (256, longType, [_width]),
    (257, longType, [_height]),
    (258, shortType, [16]), // bits per sample
    (259, shortType, [1]), // not compressed
    (262, shortType, [32803]), // behind colour filters
    (273, longType, [headerSize + 2 + 14 * 12 + 4]), // where the pixels start
    (277, shortType, [1]), // samples per pixel
    (278, longType, [_height]), // rows per strip
    (279, longType, [_width * _height * 2]),
    (33421, shortType, [2, 2]), // the filters repeat every 2 by 2 pixels
    (33422, byteType, [0, 1, 1, 2]), // red, green, green, blue
    (50706, byteType, [1, 4, 0, 0]), // DNG version
    (50717, longType, [65535]), // white
  ];
  final bytes = BytesBuilder();
  void short(int v) => bytes.add([v & 0xff, v >> 8]);
  void long(int v) {
    short(v & 0xffff);
    short(v >> 16);
  }

  bytes.add([0x49, 0x49, 42, 0]);
  long(headerSize);
  short(tags.length);
  for (final (tag, type, values) in tags) {
    short(tag);
    short(type);
    long(values.length);
    final end = bytes.length + 4;
    for (final v in values) {
      switch (type) {
        case byteType:
          bytes.addByte(v);
        case shortType:
          short(v);
        default:
          long(v);
      }
    }
    bytes.add(List.filled(end - bytes.length, 0));
  }
  long(0);
  for (var y = 0; y < _height; y++) {
    for (var x = 0; x < _width; x++) {
      short(switch ((x.isEven, y.isEven)) {
        (true, true) => red,
        (false, false) => blue,
        _ => green,
      });
    }
  }
  return bytes.takeBytes();
}
