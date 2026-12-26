import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/services/database_import_ffi.dart';
import 'package:agelapse/utils/colour_profile.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:agelapse/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

import 'test_utils.dart';

/// Every video setting the platform offers gives a video that shows it: each
/// codec over each background, with and without a date stamp and a watermark.
///
/// Linux only, where FFmpeg comes from the system or, in the Flatpak, from
/// flatpak/ffmpeg.yaml. Elsewhere nothing can decode the videos.
///
/// Run with: `flutter test integration_test/export_settings_test.dart -d linux`
/// In the Flatpak: .github/workflows/flatpak.yml
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test_config.isTestMode = true;

  const width = 1920, height = 1080;
  const orientation = 'landscape';

  // Two photos of one day, then two of days with other digits.
  final times = [
    DateTime(2023, 11, 14, 10),
    DateTime(2023, 11, 14, 15),
    DateTime(2024, 7, 28, 12),
    DateTime(2025, 6, 9, 12),
  ];

  int? projectId;

  setUpAll(() async {
    initDatabase();
    await DB.instance.createTablesIfNotExist();
  });

  tearDown(() async {
    final id = projectId;
    projectId = null;
    if (id == null) return;
    await deleteQuietly(Directory(await DirUtils.getProjectDirPath(id)));
    await DB.instance.deleteProject(id);
  });

  List<int> photoColour(int i) => [60 + i * 40, 200 - i * 40, 128];

  /// A project of finished frames in [photoColour]s, or all in [colour]. With
  /// [margin] the photo has a transparent edge that shows the background.
  Future<int> setUpProject(
    Map<String, String> settings, {
    required bool margin,
    bool sixteenBit = false,
    FrameColour? space,
    List<int>? colour,
  }) async {
    final id = projectId = await DB.instance.addProject(
      'Export settings',
      'face',
      DateTime.now().millisecondsSinceEpoch,
    );
    final all = {
      'video_resolution': '1080p',
      'project_orientation': orientation,
      'framerate': '10',
      'framerate_is_default': 'false',
      'watermark_opacity': '1.0',
      ...settings,
    };
    for (final MapEntry(:key, :value) in all.entries) {
      await DB.instance.setSettingByTitle(key, value, '$id');
      // These are read from the settings that all projects share.
      if (key.startsWith('watermark_')) {
        final before = await DB.instance.getSettingValueByTitle(key);
        addTearDown(() => DB.instance.setSettingByTitle(key, before));
        await DB.instance.setSettingByTitle(key, value);
      }
    }

    final frames = p.join(await DirUtils.getStabilizedDirPath(id), orientation);
    await Directory(frames).create(recursive: true);
    for (var i = 0; i < times.length; i++) {
      final [r, g, b] = colour ?? photoColour(i);
      final frame = img.Image(
        width: width,
        height: height,
        numChannels: margin ? 4 : 3,
        format: sixteenBit ? img.Format.uint16 : img.Format.uint8,
      );
      final edge = margin ? 100 : 0;
      final scale = sixteenBit ? 257 : 1;
      for (var y = edge; y < height - edge; y++) {
        for (var x = edge; x < width - edge; x++) {
          frame.setPixelRgba(
            x,
            y,
            r * scale,
            g * scale,
            b * scale,
            255 * scale,
          );
        }
      }
      var png = img.encodePng(frame, level: 1);
      if (space != null) png = tagFrame(png, space);
      final ts = '${times[i].millisecondsSinceEpoch}';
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

    final mark = img.Image(width: 300, height: 60);
    img.fill(mark, color: img.ColorRgb8(255, 0, 255));
    final markFile = File(await DirUtils.getWatermarkFilePath(id));
    await markFile.parent.create(recursive: true);
    await markFile.writeAsBytes(img.encodePng(mark));
    return id;
  }

  /// Exports the project and returns the frames of the video as RGBA pixels.
  /// The video has 10 bits per colour if [tenBit], else 8.
  Future<List<Uint8List>> export(
    int id,
    VideoCodec codec, {
    bool stamp = false,
    bool watermark = false,
    bool tenBit = false,
  }) async {
    await DB.instance.setSettingByTitle(
      'export_date_stamp_enabled',
      '$stamp',
      '$id',
    );
    await DB.instance.setSettingByTitle(
      'enable_watermark',
      '$watermark',
      '$id',
    );
    expect(
      await VideoUtils.createTimelapseFromProjectId(id, null),
      isTrue,
      reason: 'export, date stamp: $stamp, watermark: $watermark',
    );
    final video = await DirUtils.getVideoOutputPath(
      id,
      orientation,
      codec: codec,
    );
    // The app's own FFmpeg may only be able to write videos.
    final bin = await File('/usr/bin/ffmpeg').exists() ? '/usr/bin/' : '';
    // An encoder that lacks the format the app asks for gets another one,
    // without an error.
    final probed = await Process.run('${bin}ffprobe', [
      '-v', 'error', '-show_entries', 'stream=pix_fmt', //
      '-of', 'csv=p=0', video, //
    ]);
    expect(
      (probed.stdout as String).trim(),
      tenBit ? 'yuv420p10le' : 'yuv420p',
      reason: 'pixel format. ${probed.stderr}',
    );
    final decoded = await Process.run('${bin}ffmpeg', [
      '-v', 'error', //
      // FFmpeg's own VP9 decoder leaves out the transparency.
      if (codec == VideoCodec.vp9) ...['-c:v', 'libvpx-vp9'],
      '-i', video,
      '-vf', 'scale=in_color_matrix=bt709:in_range=tv,format=rgba',
      '-f', 'rawvideo', '-', //
    ], stdoutEncoding: null);
    final bytes = Uint8List.fromList(decoded.stdout as List<int>);
    const size = width * height * 4;
    expect(
      bytes.length,
      times.length * size,
      reason: 'one frame per photo. ${decoded.stderr}',
    );
    return [
      for (var i = 0; i < times.length; i++)
        Uint8List.sublistView(bytes, i * size, (i + 1) * size),
    ];
  }

  List<int> at(Uint8List frame, int x, int y) =>
      frame.sublist((y * width + x) * 4, (y * width + x) * 4 + 4);

  void expectColour(List<int> actual, List<int> expected, String what) {
    for (var c = 0; c < expected.length; c++) {
      expect(
        actual[c],
        closeTo(expected[c], 4),
        reason: '$what is $actual, expected $expected',
      );
    }
  }

  /// The white pixels in the corner of the date stamp, the lower right one:
  /// its text. No photo or background here is that bright.
  Set<int> text(Uint8List frame) => {
    for (var y = height * 3 ~/ 4; y < height; y++)
      for (var x = width ~/ 2; x < width; x++)
        if (at(frame, x, y).every((v) => v > 200)) y * width + x,
  };

  /// How much of the texts [a] and [b] is not in the other, from 0 to 1.
  double difference(Set<int> a, Set<int> b) =>
      1 - a.intersection(b).length / a.union(b).length;

  void expectStamps(List<Uint8List> frames) {
    final texts = [for (final f in frames) text(f)];
    final sizes = [for (final t in texts) t.length];
    final changes = [
      for (var i = 1; i < texts.length; i++) difference(texts[i - 1], texts[i]),
    ];
    // ignore: avoid_print
    print('[export] text pixels $sizes, changes $changes');
    expect(sizes, everyElement(greaterThan(500)), reason: 'text in each frame');
    expect(changes[0], lessThan(0.1), reason: 'the same day twice');
    expect(changes[1], greaterThan(0.2), reason: 'another day');
    expect(changes[2], greaterThan(0.2), reason: 'another day');
  }

  const backgrounds = <String, Map<String, String>>{
    'no background': {},
    'a blurred background': {
      'background_color': '#TRANSPARENT',
      'video_background': 'BLURRED',
    },
    'a solid background': {
      'background_color': '#TRANSPARENT',
      'video_background': '#102030',
    },
    'a transparent background': {
      'background_color': '#TRANSPARENT',
      'video_background': 'TRANSPARENT',
    },
  };

  for (final MapEntry(key: name, value: background) in backgrounds.entries) {
    final transparent = name == 'a transparent background';
    for (final codec
        in Platform.isLinux
            ? VideoCodec.availableCodecs(isTransparentVideo: transparent)
            : const <VideoCodec>[]) {
      testWidgets('${codec.displayName}, $name', (tester) async {
        await launchApp(tester);
        final id = await setUpProject({
          'video_codec': codec.name,
          ...background,
        }, margin: background.isNotEmpty);

        for (final (stamp, watermark) in [
          (false, false),
          (true, false),
          (false, true),
          (true, true),
        ]) {
          final frames = await export(
            id,
            codec,
            stamp: stamp,
            watermark: watermark,
          );
          for (var i = 0; i < frames.length; i++) {
            final what =
                'frame $i (date stamp: $stamp, watermark: $watermark): ';
            expectColour(at(frames[i], width ~/ 2, height ~/ 2), [
              ...photoColour(i),
              255,
            ], '$what the photo');
            final edge = at(frames[i], 50, height ~/ 2);
            if (transparent) {
              expect(edge[3], lessThan(4), reason: '$what the edge');
            } else {
              expectColour(
                edge,
                name == 'a solid background'
                    ? [16, 32, 48, 255]
                    : [...photoColour(i), 255],
                '$what the edge',
              );
            }
            // Lower left, 10 pixels from the edges.
            final mark = at(frames[i], 160, height - 40);
            if (watermark) {
              expectColour(mark, [255, 0, 255, 255], '$what the watermark');
            } else {
              final [r, g, b, _] = mark;
              expect(
                r > 200 && g < 50 && b > 200,
                isFalse,
                reason: '$what no watermark, but $mark',
              );
            }
          }
          if (stamp) {
            expectStamps(frames);
          } else {
            expect(text(frames.last), isEmpty, reason: 'no date stamp');
          }
        }
      }, timeout: const Timeout(Duration(minutes: 10)));
    }
  }

  for (final (codec, background) in [
    if (Platform.isLinux) ...[
      for (final codec in VideoCodec.availableCodecs(isTransparentVideo: false))
        (codec, backgrounds['no background']!),
      for (final codec in VideoCodec.availableCodecs(isTransparentVideo: true))
        (codec, backgrounds['a transparent background']!),
    ],
  ]) {
    testWidgets('${codec.displayName}, 16-bit frames', (tester) async {
      await launchApp(tester);
      final id = await setUpProject(
        {'video_codec': codec.name, ...background},
        margin: background.isNotEmpty,
        sixteenBit: true,
      );
      final frames = await export(
        id,
        codec,
        stamp: true,
        watermark: true,
        tenBit: codec == VideoCodec.hevc,
      );
      for (var i = 0; i < frames.length; i++) {
        expectColour(
          at(frames[i], width ~/ 2, height ~/ 2),
          photoColour(i),
          'frame $i',
        );
      }
      expectStamps(frames);
    }, timeout: const Timeout(Duration(minutes: 5)));

    testWidgets('${codec.displayName}, Display P3 frames', (tester) async {
      await launchApp(tester);
      final id = await setUpProject(
        {'video_codec': codec.name, ...background},
        margin: background.isNotEmpty,
        space: FrameColour.displayP3,
        colour: [200, 150, 120],
      );
      final frames = await export(id, codec, stamp: true);
      for (final frame in frames) {
        // The same colour in sRGB, by LittleCMS.
        expectColour(at(frame, width ~/ 2, height ~/ 2), [
          209,
          147,
          115,
        ], 'the photo');
      }
      expectStamps(frames);
    }, timeout: const Timeout(Duration(minutes: 5)));
  }
}
