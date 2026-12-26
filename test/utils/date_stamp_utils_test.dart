import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:agelapse/utils/date_stamp_utils.dart';
import 'package:agelapse/services/custom_font_manager.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DateStampUtils Constants', () {
    test('gallery format constants are correct', () {
      expect(DateStampUtils.galleryFormatMMYY, equals('MM/yy'));
      expect(DateStampUtils.galleryFormatMMMDD, equals('MMM dd'));
      expect(DateStampUtils.galleryFormatMMMDDYY, equals("MMM dd ''yy"));
      expect(DateStampUtils.galleryFormatDDMMM, equals('dd MMM'));
      expect(DateStampUtils.galleryFormatMMMYYYY, equals('MMM yyyy'));
      expect(DateStampUtils.galleryFormatCustom, equals('_custom_gallery'));
    });

    test('export format constants are correct', () {
      expect(DateStampUtils.exportFormatISO, equals('yyyy-MM-dd'));
      expect(DateStampUtils.exportFormatUS, equals('MM/dd/yyyy'));
      expect(DateStampUtils.exportFormatEU, equals('dd/MM/yyyy'));
      expect(DateStampUtils.exportFormatLong, equals('MMM dd, yyyy'));
      expect(DateStampUtils.exportFormatShort, equals('dd MMM yyyy'));
      expect(DateStampUtils.exportFormatCustom, equals('_custom_export'));
    });

    test('character limits are correct', () {
      expect(DateStampUtils.galleryFormatMaxLength, equals(15));
      expect(DateStampUtils.exportFormatMaxLength, equals(40));
    });

    test('position constants are correct', () {
      expect(DateStampUtils.positionLowerRight, equals('lower right'));
      expect(DateStampUtils.positionLowerLeft, equals('lower left'));
      expect(DateStampUtils.positionUpperRight, equals('upper right'));
      expect(DateStampUtils.positionUpperLeft, equals('upper left'));
    });

    test('default values are correct', () {
      expect(DateStampUtils.defaultGalleryFormat, equals('MM/yy'));
      expect(DateStampUtils.defaultExportFormat, equals('MMM dd, yyyy'));
      expect(DateStampUtils.defaultPosition, equals('lower right'));
      expect(DateStampUtils.defaultOpacity, equals(1.0));
      expect(DateStampUtils.defaultSizePercent, equals(3));
    });

    test('gallery size constants are correct', () {
      expect(DateStampUtils.defaultGallerySizeLevel, equals(4));
      expect(DateStampUtils.sizeSameAsGallery, equals(0));
      expect(
        DateStampUtils.gallerySizePx,
        equals([8.0, 10.0, 12.0, 14.0, 16.0, 18.0]),
      );
      expect(
        DateStampUtils.exportSizeApproxPx,
        equals([10, 20, 30, 40, 55, 65]),
      );
    });

    test('font constants are correct', () {
      expect(DateStampUtils.fontInter, equals('Inter'));
      expect(DateStampUtils.fontRoboto, equals('Roboto'));
      expect(DateStampUtils.fontSourceSans, equals('SourceSans3'));
      expect(DateStampUtils.fontNunito, equals('Nunito'));
      expect(DateStampUtils.fontJetBrainsMono, equals('JetBrainsMono'));
      expect(DateStampUtils.fontSameAsGallery, equals('_same_as_gallery'));
      expect(DateStampUtils.fontCustomMarker, equals('_custom_font'));
      expect(DateStampUtils.defaultFont, equals('Inter'));
    });

    test('bundledFonts contains all bundled fonts', () {
      expect(DateStampUtils.bundledFonts, contains('Inter'));
      expect(DateStampUtils.bundledFonts, contains('Roboto'));
      expect(DateStampUtils.bundledFonts, contains('SourceSans3'));
      expect(DateStampUtils.bundledFonts, contains('Nunito'));
      expect(DateStampUtils.bundledFonts, contains('JetBrainsMono'));
      expect(DateStampUtils.bundledFonts.length, equals(5));
    });

    test('availableFonts is alias for bundledFonts', () {
      expect(
        DateStampUtils.availableFonts,
        equals(DateStampUtils.bundledFonts),
      );
    });

    test('galleryPresets contains all gallery formats', () {
      expect(DateStampUtils.galleryPresets, contains('MM/yy'));
      expect(DateStampUtils.galleryPresets, contains('MMM dd'));
      expect(DateStampUtils.galleryPresets.length, equals(5));
    });

    test('exportPresets contains all export formats', () {
      expect(DateStampUtils.exportPresets, contains('yyyy-MM-dd'));
      expect(DateStampUtils.exportPresets, contains('MM/dd/yyyy'));
      expect(DateStampUtils.exportPresets.length, equals(5));
    });
  });

  group('getFontDisplayName', () {
    test('returns correct display name for Inter', () {
      expect(DateStampUtils.getFontDisplayName('Inter'), equals('Inter'));
    });

    test('returns correct display name for Roboto', () {
      expect(DateStampUtils.getFontDisplayName('Roboto'), equals('Roboto'));
    });

    test('returns correct display name for SourceSans3', () {
      expect(
        DateStampUtils.getFontDisplayName('SourceSans3'),
        equals('Source Sans'),
      );
    });

    test('returns correct display name for Nunito', () {
      expect(DateStampUtils.getFontDisplayName('Nunito'), equals('Nunito'));
    });

    test('returns correct display name for JetBrainsMono', () {
      expect(
        DateStampUtils.getFontDisplayName('JetBrainsMono'),
        equals('JetBrains Mono'),
      );
    });

    test('returns correct display name for fontSameAsGallery', () {
      expect(
        DateStampUtils.getFontDisplayName('_same_as_gallery'),
        equals('Same as thumbnail'),
      );
    });

    test('returns correct display name for fontCustomMarker', () {
      expect(
        DateStampUtils.getFontDisplayName('_custom_font'),
        equals('Custom (TTF/OTF)'),
      );
    });

    test('returns Custom Font for custom font family', () {
      expect(
        DateStampUtils.getFontDisplayName(
          '${CustomFontManager.customFontPrefix}test',
        ),
        equals('Custom Font'),
      );
    });

    test('returns Inter for unknown font', () {
      expect(DateStampUtils.getFontDisplayName('UnknownFont'), equals('Inter'));
    });
  });

  group('isCustomFont', () {
    test('returns true for custom font prefix', () {
      expect(
        DateStampUtils.isCustomFont(
          '${CustomFontManager.customFontPrefix}MyFont',
        ),
        isTrue,
      );
    });

    test('returns false for bundled font', () {
      expect(DateStampUtils.isCustomFont('Inter'), isFalse);
      expect(DateStampUtils.isCustomFont('Roboto'), isFalse);
    });
  });

  group('isBundledFont', () {
    test('returns true for all bundled fonts', () {
      expect(DateStampUtils.isBundledFont('Inter'), isTrue);
      expect(DateStampUtils.isBundledFont('Roboto'), isTrue);
      expect(DateStampUtils.isBundledFont('SourceSans3'), isTrue);
      expect(DateStampUtils.isBundledFont('Nunito'), isTrue);
      expect(DateStampUtils.isBundledFont('JetBrainsMono'), isTrue);
    });

    test('returns false for custom or unknown fonts', () {
      expect(DateStampUtils.isBundledFont('CustomFont'), isFalse);
      expect(DateStampUtils.isBundledFont('Arial'), isFalse);
    });
  });

  group('resolveExportFont', () {
    test('returns gallery font when export font is same as gallery marker', () {
      expect(
        DateStampUtils.resolveExportFont('_same_as_gallery', 'Inter'),
        equals('Inter'),
      );
      expect(
        DateStampUtils.resolveExportFont('_same_as_gallery', 'Roboto'),
        equals('Roboto'),
      );
    });

    test('returns export font when not same as gallery marker', () {
      expect(
        DateStampUtils.resolveExportFont('Roboto', 'Inter'),
        equals('Roboto'),
      );
      expect(
        DateStampUtils.resolveExportFont('Nunito', 'JetBrainsMono'),
        equals('Nunito'),
      );
    });
  });

  group('formatTimestamp', () {
    test('formats timestamp with ISO format', () {
      // Jan 15, 2024 12:00:00 UTC
      final timestamp = DateTime.utc(
        2024,
        1,
        15,
        12,
        0,
        0,
      ).millisecondsSinceEpoch;
      final result = DateStampUtils.formatTimestamp(timestamp, 'yyyy-MM-dd');
      expect(result, contains('2024'));
      expect(result, contains('01'));
      expect(result, contains('15'));
    });

    test('formats timestamp with US format', () {
      final timestamp = DateTime.utc(
        2024,
        1,
        15,
        12,
        0,
        0,
      ).millisecondsSinceEpoch;
      final result = DateStampUtils.formatTimestamp(timestamp, 'MM/dd/yyyy');
      expect(result, equals('01/15/2024'));
    });

    test('handles invalid format gracefully', () {
      final timestamp = DateTime.utc(
        2024,
        1,
        15,
        12,
        0,
        0,
      ).millisecondsSinceEpoch;
      // Invalid format should fall back to ISO
      final result = DateStampUtils.formatTimestamp(
        timestamp,
        'INVALID_FORMAT_XXXXX',
      );
      // Should not throw, may return ISO format or original
      expect(result, isA<String>());
    });
  });

  group('calculatePosition', () {
    test('calculates lower right position correctly', () {
      final offset = DateStampUtils.calculatePosition(
        imageWidth: 1000,
        imageHeight: 500,
        textWidth: 100,
        textHeight: 20,
        position: 'lower right',
        marginPercentH: 2.0,
        marginPercentV: 2.0,
      );
      // margin = 1000 * 0.02 = 20 (x), 500 * 0.02 = 10 (y)
      // x = 1000 - 100 - 20 = 880
      // y = 500 - 20 - 10 = 470
      expect(offset.dx, equals(880));
      expect(offset.dy, equals(470));
    });

    test('calculates lower left position correctly', () {
      final offset = DateStampUtils.calculatePosition(
        imageWidth: 1000,
        imageHeight: 500,
        textWidth: 100,
        textHeight: 20,
        position: 'lower left',
        marginPercentH: 2.0,
        marginPercentV: 2.0,
      );
      // x = margin = 20
      // y = 500 - 20 - 10 = 470
      expect(offset.dx, equals(20));
      expect(offset.dy, equals(470));
    });

    test('calculates upper right position correctly', () {
      final offset = DateStampUtils.calculatePosition(
        imageWidth: 1000,
        imageHeight: 500,
        textWidth: 100,
        textHeight: 20,
        position: 'upper right',
        marginPercentH: 2.0,
        marginPercentV: 2.0,
      );
      // x = 1000 - 100 - 20 = 880
      // y = margin = 10
      expect(offset.dx, equals(880));
      expect(offset.dy, equals(10));
    });

    test('calculates upper left position correctly', () {
      final offset = DateStampUtils.calculatePosition(
        imageWidth: 1000,
        imageHeight: 500,
        textWidth: 100,
        textHeight: 20,
        position: 'upper left',
        marginPercentH: 2.0,
        marginPercentV: 2.0,
      );
      // x = margin = 20
      // y = margin = 10
      expect(offset.dx, equals(20));
      expect(offset.dy, equals(10));
    });

    test('defaults to lower right for unknown position', () {
      final offset = DateStampUtils.calculatePosition(
        imageWidth: 1000,
        imageHeight: 500,
        textWidth: 100,
        textHeight: 20,
        position: 'invalid',
        marginPercentH: 2.0,
        marginPercentV: 2.0,
      );
      expect(offset.dx, equals(880));
      expect(offset.dy, equals(470));
    });

    test('handles case insensitive position', () {
      final offset = DateStampUtils.calculatePosition(
        imageWidth: 1000,
        imageHeight: 500,
        textWidth: 100,
        textHeight: 20,
        position: 'UPPER LEFT',
        marginPercentH: 2.0,
        marginPercentV: 2.0,
      );
      expect(offset.dx, equals(20));
      expect(offset.dy, equals(10));
    });

    test('applies custom margin percentage', () {
      final offset = DateStampUtils.calculatePosition(
        imageWidth: 1000,
        imageHeight: 500,
        textWidth: 100,
        textHeight: 20,
        position: 'lower right',
        marginPercentH: 5.0,
        marginPercentV: 5.0,
      );
      // margin = 1000 * 0.05 = 50 (x), 500 * 0.05 = 25 (y)
      // x = 1000 - 100 - 50 = 850
      // y = 500 - 20 - 25 = 455
      expect(offset.dx, equals(850));
      expect(offset.dy, equals(455));
    });

    test('applies 1% margin (minimum setting)', () {
      final offset = DateStampUtils.calculatePosition(
        imageWidth: 1920,
        imageHeight: 1080,
        textWidth: 200,
        textHeight: 30,
        position: 'lower right',
        marginPercentH: 1.0,
        marginPercentV: 1.0,
      );
      // marginX = 1920 * 0.01 = 19.2, marginY = 1080 * 0.01 = 10.8
      // x = 1920 - 200 - 19.2 = 1700.8
      // y = 1080 - 30 - 10.8 = 1039.2
      expect(offset.dx, closeTo(1700.8, 0.01));
      expect(offset.dy, closeTo(1039.2, 0.01));
    });

    test('applies 6% margin (maximum setting)', () {
      final offset = DateStampUtils.calculatePosition(
        imageWidth: 1920,
        imageHeight: 1080,
        textWidth: 200,
        textHeight: 30,
        position: 'upper left',
        marginPercentH: 6.0,
        marginPercentV: 6.0,
      );
      // marginX = 1920 * 0.06 = 115.2, marginY = 1080 * 0.06 = 64.8
      // x = 115.2
      // y = 64.8
      expect(offset.dx, closeTo(115.2, 0.01));
      expect(offset.dy, closeTo(64.8, 0.01));
    });

    test('uses default 2% margin when not specified', () {
      final offset = DateStampUtils.calculatePosition(
        imageWidth: 1000,
        imageHeight: 500,
        textWidth: 100,
        textHeight: 20,
        position: 'lower right',
      );
      // Same as 2% explicit: margin = 20 (x), 10 (y)
      // x = 1000 - 100 - 20 = 880, y = 500 - 20 - 10 = 470
      expect(offset.dx, equals(880));
      expect(offset.dy, equals(470));
    });

    test('applies different H and V margins', () {
      final offset = DateStampUtils.calculatePosition(
        imageWidth: 1920,
        imageHeight: 1080,
        textWidth: 200,
        textHeight: 30,
        position: 'lower right',
        marginPercentH: 3.0,
        marginPercentV: 7.0,
      );
      // marginX = 1920 * 0.03 = 57.6
      // marginY = 1080 * 0.07 = 75.6
      // x = 1920 - 200 - 57.6 = 1662.4
      // y = 1080 - 30 - 75.6 = 974.4
      expect(offset.dx, closeTo(1662.4, 0.01));
      expect(offset.dy, closeTo(974.4, 0.01));
    });

    test('H margin affects only X, V margin affects only Y', () {
      final offsetA = DateStampUtils.calculatePosition(
        imageWidth: 1000,
        imageHeight: 1000,
        textWidth: 100,
        textHeight: 20,
        position: 'upper left',
        marginPercentH: 5.0,
        marginPercentV: 2.0,
      );
      final offsetB = DateStampUtils.calculatePosition(
        imageWidth: 1000,
        imageHeight: 1000,
        textWidth: 100,
        textHeight: 20,
        position: 'upper left',
        marginPercentH: 2.0,
        marginPercentV: 5.0,
      );
      // A: marginX=50, marginY=20 → x=50, y=20
      // B: marginX=20, marginY=50 → x=20, y=50
      expect(offsetA.dx, equals(50));
      expect(offsetA.dy, equals(20));
      expect(offsetB.dx, equals(20));
      expect(offsetB.dy, equals(50));
    });
  });

  group('calculateFontSize', () {
    test('calculates font size based on percentage', () {
      expect(DateStampUtils.calculateFontSize(1000, 3), equals(30));
      expect(DateStampUtils.calculateFontSize(500, 5), equals(25));
      expect(DateStampUtils.calculateFontSize(2000, 2), equals(40));
    });

    test('clamps percentage to 1-6 range', () {
      expect(
        DateStampUtils.calculateFontSize(1000, 0),
        equals(10),
      ); // clamped to 1%
      expect(
        DateStampUtils.calculateFontSize(1000, 10),
        equals(60),
      ); // clamped to 6%
    });
  });

  group('getExportTextStyle', () {
    test('returns TextStyle with correct properties', () {
      final style = DateStampUtils.getExportTextStyle(20.0, 1.0);
      expect(style.fontFamily, equals('Inter'));
      expect(style.fontSize, equals(20.0));
      expect(style.fontWeight, equals(FontWeight.w600));
      expect(style.shadows, isNotNull);
      expect(style.shadows!.length, equals(2));
    });

    test('applies opacity to color', () {
      final style = DateStampUtils.getExportTextStyle(20.0, 0.5);
      expect(style.color?.a, closeTo(0.5, 0.01));
    });

    test('uses custom font family when provided', () {
      final style = DateStampUtils.getExportTextStyle(
        20.0,
        1.0,
        fontFamily: 'Nunito',
      );
      expect(style.fontFamily, equals('Nunito'));
    });
  });

  group('getGalleryFormatExample', () {
    test('returns formatted date string', () {
      final result = DateStampUtils.getGalleryFormatExample('MM/yy');
      expect(result, isA<String>());
      expect(result.length, greaterThan(0));
    });

    test('handles invalid format gracefully', () {
      final result = DateStampUtils.getGalleryFormatExample('INVALID');
      // DateFormat parses many characters, so it returns a string
      expect(result, isA<String>());
    });
  });

  group('getExportFormatExample', () {
    test('returns formatted date string', () {
      final result = DateStampUtils.getExportFormatExample('yyyy-MM-dd');
      expect(result, isA<String>());
      // Should match pattern YYYY-MM-DD
      expect(result, matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')));
    });

    test('handles invalid format gracefully', () {
      final result = DateStampUtils.getExportFormatExample('INVALID');
      // DateFormat parses many characters, so it returns a string
      expect(result, isA<String>());
    });
  });

  group('validateGalleryFormat', () {
    test('returns null for valid formats', () {
      expect(DateStampUtils.validateGalleryFormat('MM/yy'), isNull);
      expect(DateStampUtils.validateGalleryFormat('MMM dd'), isNull);
      expect(DateStampUtils.validateGalleryFormat('yyyy'), isNull);
    });

    test('returns error for empty format', () {
      expect(
        DateStampUtils.validateGalleryFormat(''),
        equals('Format cannot be empty'),
      );
    });

    test('returns error for format exceeding max length', () {
      final longFormat = 'M' * 20;
      expect(
        DateStampUtils.validateGalleryFormat(longFormat),
        equals('Maximum 15 characters'),
      );
    });

    test('returns error for format without date token', () {
      expect(
        DateStampUtils.validateGalleryFormat('text'),
        equals('Must include at least one date token'),
      );
    });

    test('returns error for format with time tokens', () {
      // HH:mm has no date tokens so it fails that check first
      // Use a format that has both date and time tokens
      expect(
        DateStampUtils.validateGalleryFormat('MM/dd HH:mm'),
        equals('Time tokens not available for thumbnails'),
      );
    });
  });

  group('validateExportFormat', () {
    test('returns null for valid formats', () {
      expect(DateStampUtils.validateExportFormat('yyyy-MM-dd'), isNull);
      expect(DateStampUtils.validateExportFormat('MM/dd/yyyy HH:mm'), isNull);
    });

    test('returns error for empty format', () {
      expect(
        DateStampUtils.validateExportFormat(''),
        equals('Format cannot be empty'),
      );
    });

    test('returns error for format exceeding max length', () {
      final longFormat = 'M' * 50;
      expect(
        DateStampUtils.validateExportFormat(longFormat),
        equals('Maximum 40 characters'),
      );
    });

    test('returns error for format without date token', () {
      expect(
        DateStampUtils.validateExportFormat('HH:mm:ss'),
        equals('Must include at least one date token'),
      );
    });

    test('allows time tokens in export format', () {
      // Export format allows time tokens unlike gallery format
      expect(DateStampUtils.validateExportFormat('yyyy-MM-dd HH:mm'), isNull);
    });
  });

  group('isGalleryPreset', () {
    test('returns true for gallery presets', () {
      expect(DateStampUtils.isGalleryPreset('MM/yy'), isTrue);
      expect(DateStampUtils.isGalleryPreset('MMM dd'), isTrue);
    });

    test('returns false for non-presets', () {
      expect(DateStampUtils.isGalleryPreset('custom'), isFalse);
      expect(DateStampUtils.isGalleryPreset('yyyy-MM-dd'), isFalse);
    });
  });

  group('isExportPreset', () {
    test('returns true for export presets', () {
      expect(DateStampUtils.isExportPreset('yyyy-MM-dd'), isTrue);
      expect(DateStampUtils.isExportPreset('MMM dd, yyyy'), isTrue);
    });

    test('returns false for non-presets', () {
      expect(DateStampUtils.isExportPreset('custom'), isFalse);
      expect(DateStampUtils.isExportPreset('MM/yy'), isFalse);
    });
  });

  group('getFormatPreview', () {
    test('returns formatted date for valid format', () {
      final result = DateStampUtils.getFormatPreview('yyyy-MM-dd');
      expect(result, matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')));
    });

    test('returns valid string for any format', () {
      // DateFormat parses almost any pattern, so we just verify it returns a string
      final result = DateStampUtils.getFormatPreview('yyyy-MM-dd');
      expect(result, isA<String>());
      expect(result.length, greaterThan(0));
    });
  });

  group('parseTimestampFromFilename', () {
    test('parses valid timestamp from filename', () {
      expect(
        DateStampUtils.parseTimestampFromFilename('1705315200000.jpg'),
        equals(1705315200000),
      );
      expect(
        DateStampUtils.parseTimestampFromFilename('/path/to/1705315200000.png'),
        equals(1705315200000),
      );
    });

    test("parses a path built with the system's own separator", () {
      expect(
        DateStampUtils.parseTimestampFromFilename(
          p.join('path', 'to', '1705315200000.png'),
        ),
        equals(1705315200000),
      );
    });

    test('returns null for invalid timestamp', () {
      expect(DateStampUtils.parseTimestampFromFilename('invalid.jpg'), isNull);
      expect(
        DateStampUtils.parseTimestampFromFilename('not_a_number.png'),
        isNull,
      );
    });
  });

  group('processBatchWithDateStamps', () {
    testWidgets('stamps photos listed from a folder, as the export does', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final tmp = await Directory.systemTemp.createTemp('date_stamp_batch_');
        try {
          final recorder = ui.PictureRecorder();
          ui.Canvas(
            recorder,
          ).drawColor(const ui.Color(0xFF336699), ui.BlendMode.src);
          final image = await recorder.endRecording().toImage(320, 240);
          final png = await image.toByteData(format: ui.ImageByteFormat.png);
          image.dispose();
          final photos = Directory(p.join(tmp.path, 'stabilized', 'portrait'));
          await photos.create(recursive: true);
          await File(
            p.join(photos.path, '1705315200000.png'),
          ).writeAsBytes(png!.buffer.asUint8List());

          final listed = [await for (final e in photos.list()) e.path];
          final outDir = p.join(tmp.path, 'out');
          final stamped = await DateStampUtils.processBatchWithDateStamps(
            inputPaths: listed,
            tempDir: outDir,
            format: DateStampUtils.exportFormatISO,
            position: DateStampUtils.positionLowerRight,
            sizePercent: 5,
            opacity: 1,
          );

          expect(stamped.keys, listed);
          final output = File(p.join(outDir, '1705315200000.png'));
          expect(p.equals(stamped[listed.single]!, output.path), isTrue);
          final codec = await ui.instantiateImageCodec(
            await output.readAsBytes(),
          );
          final result = (await codec.getNextFrame()).image;
          final rgba = (await result.toByteData())!.buffer.asUint32List();
          expect((result.width, result.height), (320, 240));
          expect(
            rgba.toSet().length,
            greaterThan(1),
            reason: 'the photo was one flat colour, so the date must show',
          );
          result.dispose();
          codec.dispose();
        } finally {
          await tmp.delete(recursive: true);
        }
      });
    });
  });

  group('Help text constants', () {
    test('galleryFormatHelpText is not empty', () {
      expect(DateStampUtils.galleryFormatHelpText.isNotEmpty, isTrue);
      expect(DateStampUtils.galleryFormatHelpText, contains('FORMAT TOKENS'));
    });

    test('exportFormatHelpText is not empty', () {
      expect(DateStampUtils.exportFormatHelpText.isNotEmpty, isTrue);
      expect(DateStampUtils.exportFormatHelpText, contains('FORMAT TOKENS'));
      expect(
        DateStampUtils.exportFormatHelpText,
        contains('Time'),
      ); // Export includes time section
    });
  });

  group('calculateGalleryFontSize', () {
    test('each level maps to correct fixed pixel size', () {
      // Levels 1-6 map to: 8, 10, 12, 14, 16, 18
      expect(DateStampUtils.calculateGalleryFontSize(100.0, 1), equals(8.0));
      expect(DateStampUtils.calculateGalleryFontSize(100.0, 2), equals(10.0));
      expect(DateStampUtils.calculateGalleryFontSize(100.0, 3), equals(12.0));
      expect(DateStampUtils.calculateGalleryFontSize(100.0, 4), equals(14.0));
      expect(DateStampUtils.calculateGalleryFontSize(100.0, 5), equals(16.0));
      expect(DateStampUtils.calculateGalleryFontSize(100.0, 6), equals(18.0));
    });

    test('size is independent of thumbnail height', () {
      expect(DateStampUtils.calculateGalleryFontSize(50.0, 4), equals(14.0));
      expect(DateStampUtils.calculateGalleryFontSize(200.0, 4), equals(14.0));
      expect(DateStampUtils.calculateGalleryFontSize(500.0, 4), equals(14.0));
    });

    test('clamps invalid sizeLevel below range', () {
      // sizeLevel 0 clamped to 1 → 8px
      expect(DateStampUtils.calculateGalleryFontSize(100.0, 0), equals(8.0));
    });

    test('clamps invalid sizeLevel above range', () {
      // sizeLevel 10 clamped to 6 → 18px
      expect(
        DateStampUtils.calculateGalleryFontSize(100.0, 10),
        equals(DateStampUtils.calculateGalleryFontSize(100.0, 6)),
      );
    });
  });

  group('resolveExportSize', () {
    test('returns export size when not sentinel', () {
      expect(DateStampUtils.resolveExportSize(3, 4), equals(3));
      expect(DateStampUtils.resolveExportSize(5, 2), equals(5));
    });

    test('returns gallery size when export is sentinel', () {
      expect(DateStampUtils.resolveExportSize(0, 4), equals(4));
      expect(DateStampUtils.resolveExportSize(0, 2), equals(2));
      expect(
        DateStampUtils.resolveExportSize(DateStampUtils.sizeSameAsGallery, 6),
        equals(6),
      );
    });
  });

  group('buildGalleryDateLabel', () {
    testWidgets('creates widget with correct structure', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DateStampUtils.buildGalleryDateLabel('Jan 24', 100.0),
          ),
        ),
      );

      expect(find.text('Jan 24'), findsOneWidget);
      expect(find.byType(Container), findsWidgets);
    });

    testWidgets('uses custom font family when provided', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DateStampUtils.buildGalleryDateLabel(
              'Jan 24',
              100.0,
              fontFamily: 'Roboto',
            ),
          ),
        ),
      );

      final textWidget = tester.widget<Text>(find.text('Jan 24'));
      expect(textWidget.style?.fontFamily, equals('Roboto'));
    });

    testWidgets('scales font size based on thumbnail height', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DateStampUtils.buildGalleryDateLabel('Jan 24', 200.0),
          ),
        ),
      );

      final textWidget = tester.widget<Text>(find.text('Jan 24'));
      // fontSize = (200 * 0.12).clamp(8.0, 14.0) = 14.0
      expect(textWidget.style?.fontSize, equals(14.0));
    });

    testWidgets('uses sizeLevel when provided', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DateStampUtils.buildGalleryDateLabel(
              'Jan 24',
              100.0,
              sizeLevel: 4,
            ),
          ),
        ),
      );

      final textWidget = tester.widget<Text>(find.text('Jan 24'));
      // fontSize = calculateGalleryFontSize(100.0, 4) = gallerySizePx[3] = 14.0
      expect(textWidget.style?.fontSize, equals(14.0));
    });

    testWidgets('sizeLevel 6 produces larger font', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DateStampUtils.buildGalleryDateLabel(
              'Jan 24',
              100.0,
              sizeLevel: 6,
            ),
          ),
        ),
      );

      final textWidget = tester.widget<Text>(find.text('Jan 24'));
      // fontSize = calculateGalleryFontSize(100.0, 6) = (100 * 0.12 * 1.5).clamp(8.0, 18.0) = 18.0
      expect(textWidget.style?.fontSize, equals(18.0));
    });
  });
}
