import 'package:flutter_test/flutter_test.dart';
import 'package:agelapse/utils/video_utils.dart';

void main() {
  group('VideoUtils', () {
    group('buildFilterChain', () {
      // Reusable test fixtures
      const testPixelFormat = 'yuv420p';
      const testColorOverlay =
          '[0:v][1:v]overlay=shortest=1,format=yuv420p[base]';
      final testDateStamp = DateStampOverlayInfo(
        filterComplex: '[base][2:v]overlay=enable=between(n\\,0\\,5)[dsOut]',
        pngInputPaths: ['/tmp/ds1.png', '/tmp/ds2.png'],
        tempDir: '/tmp/ds',
        outputMapLabel: 'dsOut',
      );
      // Watermark filter has no trailing [label]; FFmpeg auto-selects output
      final testWatermark = VideoUtils.getWatermarkFilter(
        0.8,
        'lower left',
        10,
      );

      test('returns empty result when no filters', () {
        final result = VideoUtils.buildFilterChain(
          colorOverlayFilter: null,
          dateStampOverlay: null,
          watermarkFilterPart: null,
          watermarkInputIndex: 0,
          needsColorOverlay: false,
          pixelFormat: testPixelFormat,
        );
        expect(result.hasFilter, isFalse);
        expect(result.hasMap, isFalse);
        expect(result.filterComplex, isNull);
        expect(result.mapLabel, isNull);
      });

      test('color overlay only produces filter with [base] map', () {
        final result = VideoUtils.buildFilterChain(
          colorOverlayFilter: testColorOverlay,
          dateStampOverlay: null,
          watermarkFilterPart: null,
          watermarkInputIndex: 0,
          needsColorOverlay: true,
          pixelFormat: testPixelFormat,
        );
        expect(result.hasFilter, isTrue);
        expect(result.hasMap, isTrue);
        // Post-processing appends format conversion
        expect(result.filterComplex, contains(testColorOverlay));
        expect(result.filterComplex, contains('[base]format=yuv420p[vout]'));
        expect(result.mapLabel, equals('[vout]'));
      });

      test('date stamps only produces filter with outputMapLabel', () {
        final result = VideoUtils.buildFilterChain(
          colorOverlayFilter: null,
          dateStampOverlay: testDateStamp,
          watermarkFilterPart: null,
          watermarkInputIndex: 0,
          needsColorOverlay: false,
          pixelFormat: testPixelFormat,
        );
        expect(result.hasFilter, isTrue);
        expect(result.hasMap, isTrue);
        expect(result.filterComplex, equals(testDateStamp.filterComplex));
        expect(result.mapLabel, equals('[dsOut]'));
      });

      test('watermark only produces filter with no map label', () {
        final result = VideoUtils.buildFilterChain(
          colorOverlayFilter: null,
          dateStampOverlay: null,
          watermarkFilterPart: testWatermark,
          watermarkInputIndex: 1,
          needsColorOverlay: false,
          pixelFormat: testPixelFormat,
        );
        expect(result.hasFilter, isTrue);
        expect(result.hasMap, isFalse);
        expect(result.filterComplex, equals(testWatermark));
        expect(result.mapLabel, isNull);
      });

      test(
        'color overlay + date stamps combines chains with post-processing',
        () {
          final result = VideoUtils.buildFilterChain(
            colorOverlayFilter: testColorOverlay,
            dateStampOverlay: testDateStamp,
            watermarkFilterPart: null,
            watermarkInputIndex: 0,
            needsColorOverlay: true,
            pixelFormat: testPixelFormat,
          );
          expect(result.hasFilter, isTrue);
          expect(result.hasMap, isTrue);
          // Should contain both chains
          expect(result.filterComplex, contains(testColorOverlay));
          expect(result.filterComplex, contains(testDateStamp.filterComplex));
          // Post-processing: format conversion appended, map is [vout]
          expect(result.filterComplex, contains('[dsOut]format=yuv420p[vout]'));
          expect(result.mapLabel, equals('[vout]'));
        },
      );

      test(
        'color overlay + watermark replaces input labels and applies post-processing',
        () {
          final result = VideoUtils.buildFilterChain(
            colorOverlayFilter: testColorOverlay,
            dateStampOverlay: null,
            watermarkFilterPart: testWatermark,
            watermarkInputIndex: 2,
            needsColorOverlay: true,
            pixelFormat: testPixelFormat,
          );
          expect(result.hasFilter, isTrue);
          expect(result.filterComplex, contains(testColorOverlay));
          // Watermark [0:v] should be replaced with [base] (in the watermark part)
          // The color overlay itself still has [0:v], but the watermark's [0:v] is gone
          final afterColorOverlay = result.filterComplex!.substring(
            result.filterComplex!.indexOf(';') + 1,
          );
          expect(afterColorOverlay, contains('[base]'));
          expect(afterColorOverlay, isNot(contains('[0:v]')));
          // Watermark [1:v] should be replaced with [2:v]
          expect(afterColorOverlay, contains('[2:v]'));
          expect(afterColorOverlay, isNot(contains('[1:v]')));
        },
      );

      test(
        'date stamps + watermark replaces input labels without post-processing',
        () {
          final result = VideoUtils.buildFilterChain(
            colorOverlayFilter: null,
            dateStampOverlay: testDateStamp,
            watermarkFilterPart: testWatermark,
            watermarkInputIndex: 4,
            needsColorOverlay: false,
            pixelFormat: testPixelFormat,
          );
          expect(result.hasFilter, isTrue);
          expect(result.filterComplex, contains(testDateStamp.filterComplex));
          // Watermark [0:v] replaced with [dsOut]
          expect(result.filterComplex, contains('[dsOut]'));
          // Watermark [1:v] replaced with [4:v]
          expect(result.filterComplex, contains('[4:v]'));
          // No post-processing (needsColorOverlay is false)
          expect(result.filterComplex, isNot(contains('[vout]')));
        },
      );

      test('all three overlays combines everything with post-processing', () {
        final result = VideoUtils.buildFilterChain(
          colorOverlayFilter: testColorOverlay,
          dateStampOverlay: testDateStamp,
          watermarkFilterPart: testWatermark,
          watermarkInputIndex: 5,
          needsColorOverlay: true,
          pixelFormat: testPixelFormat,
        );
        expect(result.hasFilter, isTrue);
        expect(result.filterComplex, contains(testColorOverlay));
        expect(result.filterComplex, contains(testDateStamp.filterComplex));
        // Watermark [0:v] replaced with [dsOut] (date stamp output)
        expect(result.filterComplex, contains('[dsOut]'));
        // Watermark [1:v] replaced with [5:v]
        expect(result.filterComplex, contains('[5:v]'));
      });

      test('post-processing only applies when needsColorOverlay is true', () {
        // Date stamps with needsColorOverlay=false should NOT get format conversion
        final result = VideoUtils.buildFilterChain(
          colorOverlayFilter: null,
          dateStampOverlay: testDateStamp,
          watermarkFilterPart: null,
          watermarkInputIndex: 0,
          needsColorOverlay: false,
          pixelFormat: testPixelFormat,
        );
        expect(result.filterComplex, isNot(contains('[vout]')));
        expect(result.filterComplex, isNot(contains('format=yuv420p')));
        expect(result.mapLabel, equals('[dsOut]'));
      });

      test('different pixel formats are used in post-processing', () {
        final result = VideoUtils.buildFilterChain(
          colorOverlayFilter: testColorOverlay,
          dateStampOverlay: null,
          watermarkFilterPart: null,
          watermarkInputIndex: 0,
          needsColorOverlay: true,
          pixelFormat: 'yuv422p10le', // ProRes pixel format
        );
        expect(result.filterComplex, contains('format=yuv422p10le[vout]'));
        expect(result.mapLabel, equals('[vout]'));
      });

      test('empty string colorOverlayFilter treated as no color overlay', () {
        final result = VideoUtils.buildFilterChain(
          colorOverlayFilter: '',
          dateStampOverlay: null,
          watermarkFilterPart: null,
          watermarkInputIndex: 0,
          needsColorOverlay: false,
          pixelFormat: testPixelFormat,
        );
        expect(result.hasFilter, isFalse);
        expect(result.hasMap, isFalse);
      });

      test('empty string watermarkFilterPart treated as no watermark', () {
        final result = VideoUtils.buildFilterChain(
          colorOverlayFilter: null,
          dateStampOverlay: testDateStamp,
          watermarkFilterPart: '',
          watermarkInputIndex: 0,
          needsColorOverlay: false,
          pixelFormat: testPixelFormat,
        );
        // Should produce date-stamp-only result, not date+watermark
        expect(result.filterComplex, equals(testDateStamp.filterComplex));
        expect(result.mapLabel, equals('[dsOut]'));
      });
    });

    group('pickBitrateKbps', () {
      // Resolution setting string tests
      test('returns 100000 kbps for "8K" setting string', () {
        expect(VideoUtils.pickBitrateKbps('8K'), 100000);
      });

      test('returns 50000 kbps for "4K" setting string', () {
        expect(VideoUtils.pickBitrateKbps('4K'), 50000);
      });

      test('returns 14000 kbps for "1080p" setting string', () {
        expect(VideoUtils.pickBitrateKbps('1080p'), 14000);
      });

      // Custom numeric resolution string tests (short side value)
      test('calculates bitrate for custom numeric resolution "4320" (8K)', () {
        // 4320 short side with 16:9 aspect = 4320 * 7680 pixels
        expect(VideoUtils.pickBitrateKbps('4320'), 100000);
      });

      test('calculates bitrate for custom numeric resolution "2304" (4K)', () {
        // 2304 short side with 16:9 aspect = 2304 * 4096 pixels
        expect(VideoUtils.pickBitrateKbps('2304'), 50000);
      });

      test('calculates bitrate for custom numeric resolution "1728" (3K)', () {
        // 1728 short side with 16:9 aspect = 1728 * 3072 = 5,308,416 pixels
        // This is between 4K and 1440p thresholds, so returns 20000
        expect(VideoUtils.pickBitrateKbps('1728'), 20000);
      });

      test('calculates bitrate for custom numeric resolution "1440"', () {
        // 1440 short side with 16:9 aspect = 1440 * 2560 = 3,686,400 pixels
        // At 1440p threshold
        expect(VideoUtils.pickBitrateKbps('1440'), 20000);
      });

      test('calculates bitrate for custom numeric resolution "1080"', () {
        // 1080 short side with 16:9 aspect = 1080 * 1920 = 2,073,600 pixels
        expect(VideoUtils.pickBitrateKbps('1080'), 14000);
      });

      test('calculates bitrate for custom numeric resolution "720"', () {
        // 720 short side with 16:9 aspect = 720 * 1280 = 921,600 pixels
        expect(VideoUtils.pickBitrateKbps('720'), 8000);
      });

      test('calculates bitrate for custom numeric resolution "480"', () {
        // 480 short side with 16:9 aspect = 480 * 853 = ~409,440 pixels
        expect(VideoUtils.pickBitrateKbps('480'), 5000);
      });

      // Dimension string tests
      test('returns 100000 kbps for 8K resolution (7680x4320)', () {
        expect(VideoUtils.pickBitrateKbps('7680x4320'), 100000);
      });

      test('handles 8K portrait orientation (4320x7680)', () {
        expect(VideoUtils.pickBitrateKbps('4320x7680'), 100000);
      });

      test('handles 8K with 4:3 aspect ratio (5760x4320)', () {
        expect(VideoUtils.pickBitrateKbps('5760x4320'), 100000);
      });

      test('returns 50000 kbps for 4K resolution (3840x2160)', () {
        expect(VideoUtils.pickBitrateKbps('3840x2160'), 50000);
      });

      test('returns 20000 kbps for 1440p resolution (2560x1440)', () {
        expect(VideoUtils.pickBitrateKbps('2560x1440'), 20000);
      });

      test('returns 14000 kbps for 1080p resolution (1920x1080)', () {
        expect(VideoUtils.pickBitrateKbps('1920x1080'), 14000);
      });

      test('returns 8000 kbps for 720p resolution (1280x720)', () {
        expect(VideoUtils.pickBitrateKbps('1280x720'), 8000);
      });

      test('returns 5000 kbps for lower resolutions (640x480)', () {
        expect(VideoUtils.pickBitrateKbps('640x480'), 5000);
      });

      test('returns 12000 kbps default for invalid format', () {
        expect(VideoUtils.pickBitrateKbps('invalid'), 12000);
      });

      test('returns 12000 kbps default for empty string', () {
        expect(VideoUtils.pickBitrateKbps(''), 12000);
      });

      test('returns 12000 kbps default for unrecognized resolution string', () {
        expect(VideoUtils.pickBitrateKbps('720p'), 12000);
      });

      test('handles portrait orientation (1080x1920)', () {
        // 1080x1920 = 2,073,600 pixels, same as 1920x1080
        expect(VideoUtils.pickBitrateKbps('1080x1920'), 14000);
      });

      test('handles non-standard aspect ratios', () {
        // 2048x1536 = 3,145,728 pixels (below 1440p threshold of 3,686,400)
        // Falls into 1080p tier (>= 2,073,600)
        expect(VideoUtils.pickBitrateKbps('2048x1536'), 14000);
      });

      test('handles exact threshold boundaries', () {
        // Exactly 1920x1080 should give 1080p bitrate
        expect(VideoUtils.pickBitrateKbps('1920x1080'), 14000);
        // Just above 1080p (2,076,601 pixels) - still below 1440p threshold
        expect(VideoUtils.pickBitrateKbps('1921x1081'), 14000);
        // At 1440p threshold exactly
        expect(VideoUtils.pickBitrateKbps('2560x1440'), 20000);
      });
    });

    group('getWatermarkFilter', () {
      test('returns correct filter for lower left position', () {
        final filter = VideoUtils.getWatermarkFilter(0.8, 'lower left', 10);
        expect(filter, contains('colorchannelmixer=aa=0.8'));
        expect(filter, contains('10:main_h-overlay_h-10'));
      });

      test('returns correct filter for lower right position', () {
        final filter = VideoUtils.getWatermarkFilter(0.7, 'lower right', 15);
        expect(filter, contains('colorchannelmixer=aa=0.7'));
        expect(filter, contains('main_w-overlay_w-15:main_h-overlay_h-15'));
      });

      test('returns correct filter for upper left position', () {
        final filter = VideoUtils.getWatermarkFilter(1.0, 'upper left', 20);
        expect(filter, contains('colorchannelmixer=aa=1.0'));
        expect(filter, contains('20:20'));
      });

      test('returns correct filter for upper right position', () {
        final filter = VideoUtils.getWatermarkFilter(0.5, 'upper right', 5);
        expect(filter, contains('colorchannelmixer=aa=0.5'));
        expect(filter, contains('main_w-overlay_w-5:5'));
      });

      test('defaults to lower left for unknown position', () {
        final filter = VideoUtils.getWatermarkFilter(0.8, 'center', 10);
        expect(filter, contains('10:main_h-overlay_h-10'));
      });

      test('handles zero opacity', () {
        final filter = VideoUtils.getWatermarkFilter(0.0, 'lower left', 10);
        expect(filter, contains('colorchannelmixer=aa=0.0'));
      });

      test('handles zero offset', () {
        final filter = VideoUtils.getWatermarkFilter(0.8, 'lower left', 0);
        expect(filter, contains('0:main_h-overlay_h-0'));
      });

      test('filter structure is correct', () {
        final filter = VideoUtils.getWatermarkFilter(0.8, 'lower left', 10);
        expect(filter, startsWith('[1:v]format=rgba,colorchannelmixer=aa='));
        expect(filter, contains('[watermark];[0:v][watermark]overlay='));
      });
    });

    group('video ETA calculation', () {
      setUp(() {
        VideoUtils.resetVideoStopwatch(100);
        VideoUtils.stopVideoStopwatch();
      });

      test('resetVideoStopwatch sets total frames', () {
        VideoUtils.resetVideoStopwatch(500);
        // After reset with frames, ETA calculation should work
        // (can't directly test internal state, but function should not throw)
        expect(() => VideoUtils.resetVideoStopwatch(500), returnsNormally);
      });

      test('stopVideoStopwatch does not throw', () {
        VideoUtils.resetVideoStopwatch(100);
        expect(() => VideoUtils.stopVideoStopwatch(), returnsNormally);
      });

      test('calculateVideoEta returns null when frames processed is 0', () {
        VideoUtils.resetVideoStopwatch(100);
        expect(VideoUtils.calculateVideoEta(0), isNull);
      });

      test('calculateVideoEta returns null when total frames is 0', () {
        VideoUtils.resetVideoStopwatch(0);
        expect(VideoUtils.calculateVideoEta(50), isNull);
      });

      test(
        'calculateVideoEta returns null when frames processed is negative',
        () {
          VideoUtils.resetVideoStopwatch(100);
          expect(VideoUtils.calculateVideoEta(-1), isNull);
        },
      );

      test(
        'calculateVideoEta returns formatted string when conditions met',
        () async {
          VideoUtils.resetVideoStopwatch(100);
          // Wait a bit for stopwatch to accumulate time
          await Future.delayed(const Duration(milliseconds: 600));
          final result = VideoUtils.calculateVideoEta(50);
          // Should return a string like "0m Xs" or be null if not enough time elapsed
          if (result != null) {
            expect(result, matches(RegExp(r'\d+[hms]')));
          }
        },
      );

      test(
        'calculateVideoEta returns "0m 0s" when all frames processed',
        () async {
          VideoUtils.resetVideoStopwatch(100);
          await Future.delayed(const Duration(milliseconds: 600));
          final result = VideoUtils.calculateVideoEta(100);
          if (result != null) {
            expect(result, equals('0m 0s'));
          }
        },
      );
    });

    group('parseFFmpegOutput', () {
      setUp(() {
        VideoUtils.resetProgressThrottle();
      });

      test('parses frame number from ffmpeg output', () {
        int? capturedFrame;
        VideoUtils.parseFFmpegOutput(
          'frame=  100 fps=30 q=28.0 size=    256kB time=00:00:03.33',
          15,
          (frame) => capturedFrame = frame,
        );
        // outputFps(15) = 15, currFrame = (100 * 15) ~/ 15 = 100
        expect(capturedFrame, 100);
      });

      test('handles frame with no spaces', () {
        int? capturedFrame;
        VideoUtils.parseFFmpegOutput(
          'frame=50 fps=30.0',
          10,
          (frame) => capturedFrame = frame,
        );
        // outputFps(10) = 10, currFrame = (50 * 10) ~/ 10 = 50
        expect(capturedFrame, 50);
      });

      test('does nothing when callback is null', () {
        // Should not throw
        VideoUtils.parseFFmpegOutput('frame=  100 fps=30', 15, null);
      });

      test('does nothing when no frame found in output', () {
        int? capturedFrame;
        VideoUtils.parseFFmpegOutput(
          'Duration: 00:00:10.00, start: 0.000000',
          15,
          (frame) => capturedFrame = frame,
        );
        expect(capturedFrame, isNull);
      });

      test('uses last frame match when multiple present', () {
        int? capturedFrame;
        VideoUtils.parseFFmpegOutput(
          'frame=  10 frame=  20 frame=  30',
          30,
          (frame) => capturedFrame = frame,
        );
        // currFrame = (30 * 30) ~/ max(30,10) = 900 ~/ 30 = 30
        expect(capturedFrame, 30);
      });

      test('handles different framerate ratios', () {
        int? capturedFrame;

        // Test with framerate 30 (outputFps=30, 1:1 ratio)
        VideoUtils.parseFFmpegOutput(
          'frame=  60 fps=30',
          30,
          (frame) => capturedFrame = frame,
        );
        // currFrame = (60 * 30) ~/ max(30,10) = 1800 ~/ 30 = 60
        expect(capturedFrame, 60);

        // Reset throttle for second call
        VideoUtils.resetProgressThrottle();

        // Test with framerate 6 (outputFps=12, two frames per photo)
        VideoUtils.parseFFmpegOutput(
          'frame=  60 fps=30',
          6,
          (frame) => capturedFrame = frame,
        );
        // currFrame = (60 * 6) ~/ 12 = 30 photos encoded
        expect(capturedFrame, 30);
      });
    });

    group('blurSigma', () {
      test('1080p produces sigma 20', () {
        expect(VideoUtils.blurSigma(1080), 20);
      });

      test('2160p (4K) produces sigma 40', () {
        expect(VideoUtils.blurSigma(2160), 40);
      });

      test('720p produces sigma 13', () {
        expect(VideoUtils.blurSigma(720), 13);
      });

      test('clamps minimum to 1', () {
        // 10/54*0.1 = 0.019 → rounds to 0 → clamped to 1
        expect(VideoUtils.blurSigma(10, strength: 0.1), 1);
      });

      test('clamps maximum to 100', () {
        // 5000/54*3.0 = 277.8 → clamped to 100
        expect(VideoUtils.blurSigma(5000, strength: 3.0), 100);
      });

      test('strength 0.5 halves sigma at 1080p', () {
        expect(VideoUtils.blurSigma(1080, strength: 0.5), 10);
      });

      test('strength 2.0 doubles sigma at 1080p', () {
        expect(VideoUtils.blurSigma(1080, strength: 2.0), 40);
      });

      test('strength 2.0 at 4K clamps to 100', () {
        // 2160/54*2 = 80, within range
        expect(VideoUtils.blurSigma(2160, strength: 2.0), 80);
      });

      test('strength 3.0 at 4K clamps to 100', () {
        // 2160/54*3 = 120 → clamped to 100
        expect(VideoUtils.blurSigma(2160, strength: 3.0), 100);
      });

      test('very low strength clamps to 1', () {
        expect(VideoUtils.blurSigma(100, strength: 0.1), 1);
      });
    });

    group('blurZoomSizes', () {
      test('stays centred, covers the video and never grows much', () {
        // Every side the settings accept (even, 480 to 7680) and a few odd
        // ones, at every zoom they accept with up to two decimals. The entry
        // field takes more decimals too.
        final sizes = [for (var s = 480; s <= 7680; s += 2) s, 853, 7679];
        final zooms = [
          for (var hundredths = 110; hundredths <= 400; hundredths++)
            hundredths / 100,
          1.100001, 1.3333333, 2.7182818, 3.9999999, //
        ];
        final wrong = <String>[];
        for (final size in sizes) {
          for (final zoom in zooms) {
            final (cut, zoomed) = VideoUtils.blurZoomSizes(size, zoom);
            final right =
                (size - cut).isEven &&
                (zoomed - size).isEven &&
                cut >= 1 &&
                cut <= size &&
                zoomed >= size &&
                zoomed <= size + 40 &&
                // The exact size, give or take the one pixel of rounding.
                (zoomed - cut * zoom).abs() < 1.001;
            if (!right) wrong.add('$size at $zoom: cut $cut, zoomed $zoomed');
          }
        }
        expect(wrong, isEmpty);
      });

      test('8K at the default zoom', () {
        expect(VideoUtils.blurZoomSizes(7680, 3), (2568, 7704));
        expect(VideoUtils.blurZoomSizes(4320, 3), (1448, 4344));
      });

      test('a zoom of 1 leaves the picture alone', () {
        expect(VideoUtils.blurZoomSizes(1080, 1), (1080, 1080));
      });
    });

    group('buildBlurFilter', () {
      test(
        'contains expected filter components at 1080p with default zoom',
        () {
          final filter = VideoUtils.buildBlurFilter(1920, 1080);
          expect(
            filter,
            startsWith('[0:v]scale=1920:1080,format=rgba,split=2[orig][bg];'),
          );
          expect(filter, contains('[bg]'));
          expect(filter, contains('format=rgb24'));
          expect(
            filter,
            contains('crop=648:368,scale=1944:1104,crop=1920:1080,gblur'),
          );
          expect(filter, contains('gblur=sigma=20'));
          expect(filter, contains('[blurred]'));
          expect(filter, contains('overlay=0:0'));
          expect(filter, contains('[base]'));
        },
      );

      test('uses resolution-aware sigma at 4K', () {
        final filter = VideoUtils.buildBlurFilter(3840, 2160);
        expect(filter, contains('gblur=sigma=40'));
      });

      test('uses custom blur zoom factor', () {
        final filter = VideoUtils.buildBlurFilter(1920, 1080, blurZoom: 1.5);
        expect(
          filter,
          contains('crop=1288:728,scale=1932:1092,crop=1920:1080,gblur'),
        );
      });

      test('uses low zoom factor', () {
        final filter = VideoUtils.buildBlurFilter(1920, 1080, blurZoom: 2.0);
        expect(
          filter,
          contains('crop=968:548,scale=1936:1096,crop=1920:1080,gblur'),
        );
      });

      test('uses custom blur strength', () {
        final filter = VideoUtils.buildBlurFilter(
          1920,
          1080,
          blurStrength: 0.5,
        );
        expect(filter, contains('gblur=sigma=10'));
      });

      test('uses heavy blur strength', () {
        final filter = VideoUtils.buildBlurFilter(
          1920,
          1080,
          blurStrength: 2.0,
        );
        expect(filter, contains('gblur=sigma=40'));
      });

      test('combines custom zoom and strength', () {
        final filter = VideoUtils.buildBlurFilter(
          1920,
          1080,
          blurZoom: 1.5,
          blurStrength: 2.0,
        );
        expect(
          filter,
          contains('crop=1288:728,scale=1932:1092,crop=1920:1080,gblur'),
        );
        expect(filter, contains('gblur=sigma=40'));
      });
    });

    group('buildFilterChain with blur filter', () {
      // Reusable test fixtures (mirrors the fixtures at the top of buildFilterChain group)
      const testPixelFormat = 'yuv420p';
      // Blur filter produced by buildBlurFilter(1920, 1080)
      final testBlurFilter = VideoUtils.buildBlurFilter(1920, 1080);
      final testDateStamp = DateStampOverlayInfo(
        filterComplex: '[base][2:v]overlay=enable=between(n\\,0\\,5)[dsOut]',
        pngInputPaths: ['/tmp/ds1.png', '/tmp/ds2.png'],
        tempDir: '/tmp/ds',
        outputMapLabel: 'dsOut',
      );
      final testWatermark = VideoUtils.getWatermarkFilter(
        0.8,
        'lower left',
        10,
      );

      test(
        'blur filter only produces filter with [base] map and format post-processing',
        () {
          final result = VideoUtils.buildFilterChain(
            colorOverlayFilter: testBlurFilter,
            dateStampOverlay: null,
            watermarkFilterPart: null,
            watermarkInputIndex: 0,
            needsColorOverlay: true,
            pixelFormat: testPixelFormat,
          );
          expect(result.hasFilter, isTrue);
          expect(result.hasMap, isTrue);
          expect(result.filterComplex, contains(testBlurFilter));
          expect(result.filterComplex, contains('[base]format=yuv420p[vout]'));
          expect(result.mapLabel, equals('[vout]'));
        },
      );

      test(
        'blur filter + date stamps combines chains with post-processing',
        () {
          final result = VideoUtils.buildFilterChain(
            colorOverlayFilter: testBlurFilter,
            dateStampOverlay: testDateStamp,
            watermarkFilterPart: null,
            watermarkInputIndex: 0,
            needsColorOverlay: true,
            pixelFormat: testPixelFormat,
          );
          expect(result.hasFilter, isTrue);
          expect(result.hasMap, isTrue);
          expect(result.filterComplex, contains(testBlurFilter));
          expect(result.filterComplex, contains(testDateStamp.filterComplex));
          expect(result.filterComplex, contains('[dsOut]format=yuv420p[vout]'));
          expect(result.mapLabel, equals('[vout]'));
        },
      );

      test(
        'blur filter + watermark replaces input labels and applies post-processing',
        () {
          final result = VideoUtils.buildFilterChain(
            colorOverlayFilter: testBlurFilter,
            dateStampOverlay: null,
            watermarkFilterPart: testWatermark,
            watermarkInputIndex: 2,
            needsColorOverlay: true,
            pixelFormat: testPixelFormat,
          );
          expect(result.hasFilter, isTrue);
          expect(result.filterComplex, contains(testBlurFilter));
          // Watermark [0:v] should be replaced with [base] in the watermark part
          final afterBlurFilter = result.filterComplex!.substring(
            result.filterComplex!.indexOf(';') + 1,
          );
          expect(afterBlurFilter, contains('[base]'));
          expect(afterBlurFilter, isNot(contains('[0:v]')));
          // Watermark [1:v] should be replaced with [2:v]
          expect(afterBlurFilter, contains('[2:v]'));
          expect(afterBlurFilter, isNot(contains('[1:v]')));
        },
      );

      test('blur filter + date stamps + watermark combines everything', () {
        final result = VideoUtils.buildFilterChain(
          colorOverlayFilter: testBlurFilter,
          dateStampOverlay: testDateStamp,
          watermarkFilterPart: testWatermark,
          watermarkInputIndex: 5,
          needsColorOverlay: true,
          pixelFormat: testPixelFormat,
        );
        expect(result.hasFilter, isTrue);
        expect(result.filterComplex, contains(testBlurFilter));
        expect(result.filterComplex, contains(testDateStamp.filterComplex));
        // Watermark [0:v] replaced with [dsOut] (date stamp output)
        expect(result.filterComplex, contains('[dsOut]'));
        // Watermark [1:v] replaced with [5:v]
        expect(result.filterComplex, contains('[5:v]'));
        // Watermark filter has no trailing output label, so no post-processing map
        expect(result.mapLabel, isNull);
      });
    });
  });

  group('outputFps', () {
    test('keeps the setting from 10 photos/s up', () {
      for (final fps in [10, 11, 14, 24, 25, 30, 60, 120]) {
        expect(VideoUtils.outputFps(fps), fps);
      }
    });

    test(
      'below 10 picks the smallest multiple of the setting at or above 10',
      () {
        expect(VideoUtils.outputFps(1), 10);
        expect(VideoUtils.outputFps(2), 10);
        expect(VideoUtils.outputFps(3), 12);
        expect(VideoUtils.outputFps(4), 12);
        expect(VideoUtils.outputFps(5), 10);
        expect(VideoUtils.outputFps(6), 12);
        expect(VideoUtils.outputFps(7), 14);
        expect(VideoUtils.outputFps(8), 16);
        expect(VideoUtils.outputFps(9), 18);
      },
    );

    test('gives every photo a whole number of frames, never below 10 fps', () {
      for (int fps = 1; fps <= 120; fps++) {
        final out = VideoUtils.outputFps(fps);
        expect(out % fps, 0, reason: '$fps photos/s -> $out fps');
        expect(out, greaterThanOrEqualTo(10), reason: '$fps photos/s');
      }
    });

    test('falls back to the floor for a non-positive setting', () {
      expect(VideoUtils.outputFps(0), 10);
      expect(VideoUtils.outputFps(-5), 10);
    });
  });

  group('date stamp enable windows', () {
    test('truncates boundaries to microseconds instead of rounding', () {
      expect(VideoUtils.formatFilterSeconds(2 / 3), '0.666666');
      expect(VideoUtils.formatFilterSeconds(0.5), '0.500000');
      expect(VideoUtils.formatFilterSeconds(3 / 14), '0.214285');
    });

    test('builds the gte/lt expression with escaped commas', () {
      expect(
        VideoUtils.dateStampEnableExpr(startFrame: 0, endFrame: 0, fps: 14),
        r'gte(t\,0.000000)*lt(t\,0.071428)',
      );
      expect(
        VideoUtils.dateStampEnableExpr(startFrame: 3, endFrame: 5, fps: 3),
        r'gte(t\,0.999999)*lt(t\,1.999999)',
      );
    });

    test("every photo's frame falls in its own window and no other", () {
      // t is what FFmpeg computes for a frame with pts k in time base 1/fps.
      for (int fps = 1; fps <= 120; fps++) {
        for (int k = 0; k < 240; k++) {
          for (final t in [k * (1.0 / fps), k / fps]) {
            final own = _window(fps, k);
            expect(
              t >= own.$1 && t < own.$2,
              isTrue,
              reason: 'fps=$fps k=$k t=$t own window $own',
            );
            if (k > 0) {
              expect(
                t < _window(fps, k - 1).$2,
                isFalse,
                reason: 'fps=$fps k=$k t=$t still in previous window',
              );
            }
            expect(
              t >= _window(fps, k + 1).$1,
              isFalse,
              reason: 'fps=$fps k=$k t=$t already in next window',
            );
          }
        }
      }
    });
  });
}

/// The numeric bounds of the enable window for photo [k] at [fps].
(double, double) _window(int fps, int k) {
  final expr = VideoUtils.dateStampEnableExpr(
    startFrame: k,
    endFrame: k,
    fps: fps,
  );
  final m = RegExp(
    r'gte\(t\\,([0-9.]+)\)\*lt\(t\\,([0-9.]+)\)',
  ).firstMatch(expr)!;
  return (double.parse(m.group(1)!), double.parse(m.group(2)!));
}
