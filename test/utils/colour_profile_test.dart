import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:agelapse/utils/colour_profile.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import '../../integration_test/display_p3_avif.dart';
import '../full_disk.dart';

const _fixtures = 'assets/test_fixtures';

Uint8List _load(String path) => File(path).readAsBytesSync();

/// Converts RGB triples and returns them as one flat list.
List<int> _convert(List<int> rgb, ColourProfile from, FrameColour to) {
  final bgr = Uint8List.fromList([
    for (var i = 0; i < rgb.length; i += 3) ...[rgb[i + 2], rgb[i + 1], rgb[i]],
  ]);
  convertPixels(bgr, channels: 3, is16Bit: false, from: from, to: to);
  return [
    for (var i = 0; i < bgr.length; i += 3) ...[bgr[i + 2], bgr[i + 1], bgr[i]],
  ];
}

Matcher _within(List<int> expected, int distance) => predicate<List<int>>((v) {
  for (var i = 0; i < expected.length; i++) {
    if ((v[i] - expected[i]).abs() > distance) return false;
  }
  return v.length == expected.length;
}, 'within $distance of $expected');

void main() {
  const colours = [200, 150, 120, 30, 60, 90, 240, 240, 240, 90, 200, 60];

  group('reading', () {
    test('recognises the profiles that photos come with', () {
      final p3 = {
        '$_fixtures/sample_cats/day4.jpg',
        '$_fixtures/sample_cats/day3.jpg',
        '$_fixtures/sample-heic.HEIC',
        'assets/images/create_proj_tut1.png',
      };
      for (final path in p3) {
        expect(
          readColourProfile(_load(path)).isDisplayP3,
          isTrue,
          reason: path,
        );
      }
      final srgb = {
        // A compact sRGB profile, and no profile at all.
        '$_fixtures/sample_poses/pregnancy1.jpg',
        '$_fixtures/sample_cats/day1.jpg',
        '$_fixtures/format_samples/webp/day1.webp',
        '$_fixtures/sample-avif.avif',
      };
      for (final path in srgb) {
        expect(readColourProfile(_load(path)).isSrgb, isTrue, reason: path);
      }
      final other = readColourProfile(_load('$_fixtures/sample_cats/day2.jpg'));
      expect(other.isSrgb || other.isDisplayP3, isFalse);
    });

    test('recognises Display P3 in an AVIF', () {
      for (final MapEntry(key: how, value: avif) in displayP3Avifs.entries) {
        expect(readColourProfile(avif).isDisplayP3, isTrue, reason: how);
        for (var n = 0; n < avif.length; n++) {
          readColourProfile(Uint8List.sublistView(avif, 0, n));
        }
      }
    });

    test('takes only the curve of sRGB for Display P3', () {
      final avif = displayP3Avifs['colour numbers']!;
      final at = String.fromCharCodes(avif).indexOf('nclx');
      expect(avif.sublist(at + 4, at + 8), [0, 12, 0, 13]);
      // BT.709, PQ and HLG.
      for (final curve in [1, 16, 18]) {
        final other = Uint8List.fromList(avif)..[at + 7] = curve;
        expect(readColourProfile(other).isSrgb, isTrue, reason: '$curve');
      }
    });

    test('an ICC profile counts more than colour numbers', () {
      List<int> box(String type, List<int> body) => [
        ...(ByteData(4)..setUint32(0, body.length + 8)).buffer.asUint8List(),
        ...type.codeUnits,
        ...body,
      ];
      final icc = readColourProfile(
        _load('$_fixtures/sample_cats/day2.jpg'),
      ).icc!;
      final numbers = box('colr', [...'nclx'.codeUnits, 0, 12, 0, 13, 0, 0, 0]);
      final profile = box('colr', [...'prof'.codeUnits, ...icc]);
      for (final properties in [
        [...numbers, ...profile],
        [...profile, ...numbers],
      ]) {
        final heic = Uint8List.fromList([
          ...box('ftyp', 'heic0000'.codeUnits),
          ...box('meta', [0, 0, 0, 0, ...box('iprp', box('ipco', properties))]),
          ...box('mdat', Uint8List(16)),
        ]);
        expect(readColourProfile(heic).icc, icc);
      }
    });

    group('of a HEIF image are those of the primary item:', () {
      List<int> u16(int v) => [v >> 8, v & 255];
      List<int> u32(int v) => [...u16(v >> 16), ...u16(v & 0xFFFF)];
      List<int> box(String type, List<int> body) => [
        ...u32(body.length + 8),
        ...type.codeUnits,
        ...body,
      ];
      List<int> numbers(int primaries, int transfer) => box('colr', [
        ...'nclx'.codeUnits,
        ...[0, primaries, 0, transfer, 0, 1, 128],
      ]);
      final p3 = numbers(12, 13), srgb = numbers(1, 13);
      final p3Icc = box('colr', [...'prof'.codeUnits, ...displayP3Icc]);
      final size = box('ispe', Uint8List(12));
      final other = readColourProfile(
        _load('$_fixtures/sample_cats/day2.jpg'),
      ).icc!;

      /// [items] are the numbers of the properties of each item, from 1, and
      /// [parts] the images that an item is made of.
      ColourProfile read(
        List<List<int>> properties,
        Map<int, List<int>> items, {
        int? primary = 1,
        Map<int, List<int>> parts = const {},
        String partType = 'dimg',
        bool longIds = false,
        bool longIndexes = false,
        int extraItems = 0,
      }) {
        List<int> id(int v) => longIds ? u32(v) : u16(v);
        final version = longIds ? 1 : 0;
        return readColourProfile(
          Uint8List.fromList([
            ...box('ftyp', 'heic0000'.codeUnits),
            ...box('meta', [
              ...u32(0),
              if (primary != null)
                ...box('pitm', [version, 0, 0, 0, ...id(primary)]),
              ...box('iref', [
                ...[version, 0, 0, 0],
                // The thumbnail of the primary item, which is not a part.
                ...box('thmb', [...id(9), ...u16(1), ...id(primary ?? 1)]),
                for (final MapEntry(key: item, value: of) in parts.entries)
                  ...box(partType, [
                    ...id(item),
                    ...u16(of.length),
                    for (final part in of) ...id(part),
                  ]),
              ]),
              ...box('iprp', [
                ...box('ipco', [for (final p in properties) ...p]),
                ...box('ipma', [
                  ...[version, 0, 0, longIndexes ? 1 : 0],
                  ...u32(items.length + extraItems),
                  for (final MapEntry(key: item, value: of)
                      in items.entries) ...[
                    ...id(item),
                    of.length,
                    // Every property is marked as essential.
                    for (final index in of)
                      if (longIndexes) ...u16(index | 0x8000) else index | 0x80,
                  ],
                ]),
              ]),
            ]),
            ...box('mdat', Uint8List(16)),
          ]),
        );
      }

      test('another item with other colours does not count', () {
        for (final longIds in [false, true]) {
          for (final longIndexes in [false, true]) {
            ColourProfile of(int primary) => read(
              [size, srgb, p3],
              {
                1: [1, 2],
                2: [1, 3],
              },
              primary: primary,
              longIds: longIds,
              longIndexes: longIndexes,
            );
            expect(of(1).isSrgb, isTrue);
            expect(of(2).isDisplayP3, isTrue);
          }
        }
      });

      test('an iPhone photo of tiles, with a thumbnail and a gain map', () {
        // The tiles, the image made of them, the thumbnail and the gain map,
        // which has a profile of its own.
        final properties = [
          p3Icc,
          size,
          box('colr', [...'prof'.codeUnits, ...other]),
          srgb,
        ];
        ColourProfile of(List<int> grid, List<int> tile) => read(
          properties,
          {
            2: tile,
            3: tile,
            1: grid,
            9: [4, 2],
            12: [3, 2],
          },
          parts: {
            12: [9],
            1: [2, 3],
          },
        );
        expect(of([1, 2], [1, 2]).isDisplayP3, isTrue);
        // The colours can be on the image only, or on the tiles only.
        expect(of([1, 2], [2]).isDisplayP3, isTrue);
        expect(of([2], [1, 2]).isDisplayP3, isTrue);
        // When they differ, the image counts.
        expect(of([4, 2], [1, 2]).isSrgb, isTrue);
      });

      test('an image made of another image, such as a cropped one', () {
        ColourProfile of(
          int first, {
          String type = 'dimg',
          bool long = false,
        }) => read(
          [size, srgb, p3],
          {
            1: [1],
            2: [1],
            3: [2],
            4: [3],
          },
          parts: {
            1: [2],
            2: [first, 7 - first],
          },
          partType: type,
          longIds: long,
        );
        for (final long in [false, true]) {
          expect(of(3, long: long).isSrgb, isTrue);
          expect(of(4, long: long).isDisplayP3, isTrue);
        }
        // What it only belongs to does not count, so nothing is known.
        expect(of(3, type: 'auxl').isDisplayP3, isTrue);
      });

      test('an image made of itself ends', () {
        expect(
          read(
            [size, srgb],
            {
              1: [1],
            },
            parts: {
              1: [1],
            },
          ).isSrgb,
          isTrue,
        );
      });

      test('a depth map with a profile that is unknown is no answer', () {
        final grey = box('colr', [...'prof'.codeUnits, ...Uint8List(200)]);
        expect(
          read(
            [grey, p3],
            {
              1: [1, 2],
            },
          ).isDisplayP3,
          isTrue,
        );
      });

      test('without a link to a property any item counts', () {
        final properties = [size, p3];
        // No primary item (an image sequence), no properties for it, only
        // properties that are not there, and a list that is cut off.
        expect(read(properties, {}, primary: null).isDisplayP3, isTrue);
        expect(
          read(properties, {
            2: [2],
          }).isDisplayP3,
          isTrue,
        );
        expect(
          read(properties, {
            1: [0, 9],
          }).isDisplayP3,
          isTrue,
        );
        expect(
          read(properties, {
            1: [1],
          }, extraItems: 5).isDisplayP3,
          isTrue,
        );
      });
    });

    test('puts the parts of a profile in a JPEG in order', () {
      List<int> part(int number, List<int> icc) {
        final length = icc.length + 16;
        return [
          ...[0xFF, 0xE2, length >> 8, length & 255],
          ...'ICC_PROFILE\u0000'.codeUnits,
          ...[number, 2],
          ...icc,
        ];
      }

      final jpeg = Uint8List.fromList([
        ...[0xFF, 0xD8],
        ...part(2, displayP3Icc.sublist(200)),
        ...part(1, displayP3Icc.sublist(0, 200)),
        // The start of the pixels.
        ...[0xFF, 0xDA, 0, 2],
      ]);
      expect(readColourProfile(jpeg).isDisplayP3, isTrue);
    });

    test('reads the profile of a WebP', () {
      List<int> chunk(String type, List<int> body) => [
        ...type.codeUnits,
        ...(ByteData(
          4,
        )..setUint32(0, body.length, Endian.little)).buffer.asUint8List(),
        ...body,
        if (body.length.isOdd) 0,
      ];
      final chunks = [
        ...chunk('VP8X', [0x20, ...Uint8List(9)]),
        ...chunk('ICCP', displayP3Icc),
        ...chunk('VP8 ', Uint8List(16)),
      ];
      final webp = Uint8List.fromList(
        chunk('RIFF', [...'WEBP'.codeUnits, ...chunks]),
      );
      expect(readColourProfile(webp).isDisplayP3, isTrue);
    });

    test('reads a file the same way', () async {
      for (final name in ['sample_cats/day4.jpg', 'sample-heic.HEIC']) {
        final profile = await readFileColourProfile('$_fixtures/$name');
        expect(profile.isDisplayP3, isTrue, reason: name);
      }
      final plain = '$_fixtures/sample_cats/day1.jpg';
      expect((await readFileColourProfile(plain)).isSrgb, isTrue);
    });

    test('does not unpack more of a PNG than a profile can be', () {
      Uint8List png(int length) {
        final icc = Uint8List(length)..setAll(0, displayP3Icc);
        final image = img.Image(width: 4, height: 4)
          ..iccProfile = img.IccProfile(
            'x',
            img.IccProfileCompression.none,
            icc,
          );
        return img.encodePng(image);
      }

      expect(readColourProfile(png(1 << 22)).isDisplayP3, isTrue);
      expect(readColourProfile(png(1 + (1 << 22))).isSrgb, isTrue);
      expect(hasColourProfile(png(1 + (1 << 22))), isFalse);
    });

    test('takes damaged images as sRGB', () {
      final jpeg = _load('$_fixtures/sample_cats/day4.jpg');
      final heic = _load('$_fixtures/sample-heic.HEIC');
      final png = _load('assets/images/create_proj_tut1.png');
      for (final whole in [jpeg, heic, png]) {
        for (var n = 0; n < 400; n++) {
          readColourProfile(Uint8List.sublistView(whole, 0, n));
        }
      }
      final icc = Uint8List.fromList(displayP3Icc);
      for (var i = 0; i < icc.length; i++) {
        final broken = Uint8List.fromList(icc)..[i] ^= 0xFF;
        ColourProfile.fromIcc(broken);
      }
      expect(readColourProfile(Uint8List(0)).isSrgb, isTrue);

      // A box in the `meta` box with a size of 64 bits.
      final avif = displayP3Avifs.values.first;
      final at = String.fromCharCodes(avif).indexOf('iprp') - 4;
      for (final size in [
        [0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF],
        [0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0],
        [0x80, 0, 0, 0, 0, 0, 0, 0],
        [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF],
      ]) {
        for (final start in [0, at]) {
          final broken = Uint8List.fromList(avif)
            ..setAll(start, [0, 0, 0, 1])
            ..setAll(start + 8, size);
          expect(readColourProfile(broken).isSrgb, isTrue, reason: '$size');
        }
      }
      // One that ends inside its own size.
      for (final type in ['pitm', 'ipma', 'colr']) {
        final start = String.fromCharCodes(avif).indexOf(type) - 4;
        for (var size = 0; size < 16; size++) {
          final broken = Uint8List.fromList(avif)
            ..setAll(start, [0, 0, 0, 1])
            ..setAll(start + 8, [0, 0, 0, 0, 0, 0, 0, size]);
          expect(
            () => readColourProfile(broken),
            returnsNormally,
            reason: '$type $size',
          );
        }
      }

      final random = math.Random(1);
      for (final whole in [jpeg, heic, png, ...displayP3Avifs.values]) {
        final head = Uint8List.sublistView(
          whole,
          0,
          math.min(whole.length, 6000),
        );
        for (var n = 0; n < 1000; n++) {
          final broken = Uint8List.fromList(head);
          for (var i = 0; i <= n % 8; i++) {
            broken[random.nextInt(head.length)] = random.nextInt(256);
          }
          readColourProfile(broken);
        }
      }
    });
  });

  group('writing', () {
    final small = img.Image(width: 4, height: 4);

    test('the built-in Display P3 profile reads back as Display P3', () {
      expect(ColourProfile.fromIcc(displayP3Icc)!.isDisplayP3, isTrue);
    });

    test('tags a frame, and tags it again', () {
      final png = img.encodePng(small);
      expect(readFrameColour(png), isNull);
      final p3 = tagFrame(png, FrameColour.displayP3);
      expect(readFrameColour(p3), FrameColour.displayP3);
      final srgb = tagFrame(p3, FrameColour.srgb);
      expect(readFrameColour(srgb), FrameColour.srgb);
      expect(tagFrame(srgb, FrameColour.displayP3), p3);
      expect(img.decodePng(p3)!.width, 4);
      expect(String.fromCharCodes(srgb), isNot(contains('iCCP')));
      // What a reader sees that does not know cICP, which is at 33 to 49.
      final unknown = Uint8List.fromList([
        ...p3.sublist(0, 33),
        ...p3.sublist(49),
      ]);
      expect(readFrameColour(unknown), isNull);
      expect(readColourProfile(unknown).isDisplayP3, isTrue);
    });

    test('carries a profile between files, unless there is one', () async {
      final dir = Directory.systemTemp.createTempSync('colour_profile');
      addTearDown(() => dir.deleteSync(recursive: true));
      final out = File('${dir.path}/out.jpg')
        ..writeAsBytesSync(img.encodeJpg(small));
      await carryFileColourProfile('$_fixtures/sample_cats/day4.jpg', out.path);
      final once = out.readAsBytesSync();
      expect(readColourProfile(once).isDisplayP3, isTrue);
      await carryFileColourProfile('$_fixtures/sample_cats/day2.jpg', out.path);
      expect(out.readAsBytesSync(), once);
    });

    test('a full disk leaves a file without a profile whole', () async {
      final dir = Directory.systemTemp.createTempSync('colour_profile');
      addTearDown(() => dir.deleteSync(recursive: true));
      final before = img.encodeJpg(small);
      final out = File('${dir.path}/out.jpg')..writeAsBytesSync(before);
      Future<void> carry() =>
          carryFileColourProfile('$_fixtures/sample_cats/day4.jpg', out.path);
      await expectLater(
        withFullDisk((path) => path.startsWith(out.path), carry),
        throwsA(isA<FileSystemException>()),
      );
      expect(out.readAsBytesSync(), before);
      expect(dir.listSync(), hasLength(1));
      await killedWhileWriting(carry);
      expect(out.readAsBytesSync(), before);
    });

    test('reads the pixels of a frame, tagged or not', () {
      for (final channels in [3, 4]) {
        for (final format in [img.Format.uint8, img.Format.uint16]) {
          final png = img.encodePng(
            img.Image(
              width: 4,
              height: 4,
              format: format,
              numChannels: channels,
            ),
          );
          final expected = (
            hasAlpha: channels == 4,
            highBitDepth: format == img.Format.uint16,
          );
          expect(readFrameFormat(png), expected);
          final tagged = tagFrame(png, FrameColour.displayP3);
          expect(readFrameFormat(tagged), expected);
        }
      }
      expect(readFrameFormat(Uint8List(0)), isNull);
      expect(readFrameFormat(Uint8List(64)), isNull);
      expect(readFrameFormat(img.encodeJpg(small)), isNull);
    });

    test('carries a profile from a photo to a JPEG and a PNG', () {
      final photo = _load('$_fixtures/sample_cats/day4.jpg');
      for (final encoded in [img.encodeJpg(small), img.encodePng(small)]) {
        final out = carryColourProfile(photo, encoded);
        final profile = readColourProfile(out);
        expect(profile.isDisplayP3, isTrue);
        expect(profile.icc, readColourProfile(photo).icc);
        expect(img.decodeImage(out)!.width, 4);
      }
      final plain = img.encodeJpg(small);
      expect(
        carryColourProfile(_load('$_fixtures/sample_cats/day1.jpg'), plain),
        same(plain),
      );
    });
  });

  // The expected values come from LittleCMS.
  group('converting', () {
    test('Display P3 to sRGB', () {
      expect(
        _convert(colours, ColourProfile.displayP3, FrameColour.srgb),
        _within([209, 147, 115, 17, 61, 93, 240, 240, 240, 0, 203, 7], 1),
      );
    });

    test('a monitor profile to sRGB', () {
      final profile = readColourProfile(
        _load('$_fixtures/sample_cats/day2.jpg'),
      );
      expect(
        _convert(colours, profile, FrameColour.srgb),
        _within([217, 159, 127, 10, 69, 103, 242, 242, 242, 32, 211, 36], 1),
      );
    });

    test('leaves pixels alone when nothing has to change', () {
      for (final colour in FrameColour.values) {
        final same = _convert(colours, ColourProfile.ofFrame(colour), colour);
        expect(same, colours);
      }
    });

    test('keeps every grey', () {
      final greys = [for (var v = 0; v < 256; v++) ...List.filled(3, v)];
      expect(_convert(greys, ColourProfile.displayP3, FrameColour.srgb), greys);
    });

    test('16 bit, with and without alpha, agrees with 8 bit', () {
      final eight = _convert(
        colours,
        ColourProfile.displayP3,
        FrameColour.srgb,
      );
      for (final channels in [3, 4]) {
        final px = Uint16List.fromList([
          for (var i = 0; i < colours.length; i += 3) ...[
            colours[i + 2] * 257,
            colours[i + 1] * 257,
            colours[i] * 257,
            if (channels == 4) 1234,
          ],
        ]);
        convertPixels(
          px.buffer.asUint8List(),
          channels: channels,
          is16Bit: true,
          from: ColourProfile.displayP3,
          to: FrameColour.srgb,
        );
        final back = [
          for (var i = 0; i < px.length; i += channels)
            for (var c = 2; c >= 0; c--) (px[i + c] / 257).round(),
        ];
        expect(back, _within(eight, 1));
        if (channels == 4) expect(px[3], 1234);
      }
    });

    test('a background colour survives the way through the photo', () {
      const bgr = [40, 90, 200];
      for (final path in ['day4.jpg', 'day2.jpg', 'day1.jpg']) {
        final profile = readColourProfile(
          _load('$_fixtures/sample_cats/$path'),
        );
        final data = Uint8List.fromList([
          for (final v in backgroundInProfile(bgr, profile)) (v * 255).round(),
        ]);
        convertPixels(
          data,
          channels: 3,
          is16Bit: false,
          from: profile,
          to: FrameColour.srgb,
        );
        expect(data, _within(bgr, 1), reason: path);
      }
    });
  });

  test('frames are Display P3 only where the export can read it', () {
    final p3 = ColourProfile.displayP3;
    expect(frameColourFor(p3, systemFfmpeg: false), FrameColour.displayP3);
    expect(frameColourFor(p3, systemFfmpeg: true), FrameColour.srgb);
    expect(
      frameColourFor(ColourProfile.srgb, systemFfmpeg: false),
      FrameColour.srgb,
    );
  });
}
