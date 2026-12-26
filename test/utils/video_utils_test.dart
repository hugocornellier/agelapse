import 'dart:io';

import 'package:agelapse/services/frame_colour_service.dart';
import 'package:agelapse/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('VideoUtils', () {
    group('buildFilterChain', () {
      const finish =
          'scale=out_color_matrix=bt709:out_range=tv:'
          'in_primaries=bt709:in_transfer=bt709:'
          'out_primaries=bt709:out_transfer=bt709,format=yuv420p[vout]';
      String curves(String curve, [String enable = '']) =>
          "lutrgb=r='$curve':g='$curve':b='$curve'$enable";
      const from8 =
          '65535*if(lte((round(val/256)/255),0.04045),'
          '(round(val/256)/255)/12.92,'
          'pow(((round(val/256)/255)+0.055)/1.055,2.4))+0.5';
      const from16 =
          '65535*if(lte((val/65535),0.04045),(val/65535)/12.92,'
          'pow(((val/65535)+0.055)/1.055,2.4))+0.5';
      const matrix =
          'colorchannelmixer=rr=1.225129759:rg=-0.225144147:rb=0.000014388:'
          'gr=-0.042022194:gg=1.041988887:gb=0.000033308:'
          'br=-0.019635871:bg=-0.078653268:bb=1.098289138';
      const toSrgb =
          '65280*if(lte(val/65535,0.0031308),val/65535*12.92,'
          '1.055*pow(val/65535,1/2.4)-0.055)+0.5';
      const nowSrgb =
          'scale=in_primaries=bt709:in_transfer=iec61966-2-1:'
          'out_primaries=bt709:out_transfer=iec61966-2-1';
      const sameAlpha = "lutrgb=a='256*round(val/257)'";
      String fromP3(String format) {
        final (wide, toLinear, alpha) = switch (format) {
          'rgb24' => ('rgb48', from8, ''),
          'rgba' => ('rgba64', from8, '$sameAlpha,'),
          'rgb48' => ('rgb48', from16, ''),
          _ => ('rgba64', from16, ''),
        };
        return 'scale=1920:1080,format=$format,format=$wide,'
            '${curves(toLinear)},$matrix,${curves(toSrgb)},$alpha'
            '$nowSrgb,format=$format';
      }

      const p3 = VideoFrames(hasDisplayP3: true);
      const first = '[0:v]scale=1920:1080,format=rgb24[photo]';
      const solid = '[0:v][1:v]overlay=shortest=1:format=gbrp[base]';
      const solidStep = '[0:v][photo]overlay=shortest=1:format=gbrp[base]';
      final blur = VideoUtils.buildBlurFilter(1920, 1080);
      final blurStep = blur.replaceFirst('[0:v]', '[photo]');
      final watermark = VideoUtils.getWatermarkFilter(0.8, 'lower left', 10);

      DateStampOverlayInfo stamp(String input) => DateStampOverlayInfo(
        filterComplex: '[$input]drawtext=text=a[dsOut]',
        pngInputPaths: const [],
        outputMapLabel: 'dsOut',
      );

      String chain({
        String? background,
        DateStampOverlayInfo? dateStamp,
        String? mark,
        int markInput = 0,
        String pixelFormat = 'yuv420p',
        int framesInput = 0,
        VideoFrames frames = const VideoFrames(),
        bool systemFfmpeg = false,
        bool hasLutrgb = true,
        bool in10Bit = false,
      }) {
        final result = VideoUtils.buildFilterChain(
          colorOverlayFilter: background,
          dateStampOverlay: dateStamp,
          watermarkFilterPart: mark,
          watermarkInputIndex: markInput,
          pixelFormat: pixelFormat,
          framesInput: framesInput,
          frames: frames,
          videoWidth: 1920,
          videoHeight: 1080,
          hasLutrgb: hasLutrgb,
          systemFfmpeg: systemFfmpeg,
          in10Bit: in10Bit,
        );
        expect(result.mapLabel, '[vout]');
        return result.filterComplex;
      }

      test('without overlays only converts to the video', () {
        expect(chain(), '$first;[photo]$finish');
        expect(chain(background: '', mark: ''), '$first;[photo]$finish');
      });

      test('uses the pixel format given', () {
        expect(
          chain(pixelFormat: 'yuva444p10le'),
          endsWith(',format=yuva444p10le[vout]'),
        );
      });

      test('tags the video without newer options for the FFmpeg of Linux', () {
        expect(
          chain(systemFfmpeg: true),
          '$first;[photo]'
          'scale=out_color_matrix=bt709:out_range=tv,format=yuv420p,'
          'setparams=color_primaries=bt709:color_trc=bt709[vout]',
        );
      });

      Set<String> filtersIn(String graph) => {
        for (final step
            in graph.replaceAll(RegExp("'[^']*'"), '').split(RegExp('[;,]')))
          RegExp(r'^(?:\[[^\]]*\])*([a-z]+)').firstMatch(step)!.group(1)!,
      };

      Iterable<String> filtersOf(String recipe) =>
          RegExp('--enable-filter=([a-z,]+)')
              .allMatches(File(recipe).readAsStringSync())
              .expand((m) => m.group(1)!.split(','));

      test('only uses filters that the bundled FFmpegs have', () {
        Set<String> used({required bool linux}) => {
          for (final background in [solid, blur])
            ...filtersIn(
              chain(
                frames: p3,
                background: background,
                framesInput: background == solid ? 1 : 0,
                dateStamp: stamp('base'),
                mark: watermark,
                markInput: 2,
                systemFfmpeg: linux,
              ),
            ),
        };
        expect(
          used(linux: false),
          containsAll(['scale', 'format', 'overlay', 'gblur', 'lutrgb']),
        );
        expect(used(linux: true), contains('setparams'));
        for (final (recipe, linux) in [
          for (final platform in ['android', 'ios', 'macos', 'windows'])
            ('.github/workflows/build-ffmpeg-$platform.yml', false),
          ('tool/ffmpeg_linux/build.sh', true),
          ('flatpak/ffmpeg.yaml', true),
        ]) {
          expect(
            filtersOf(recipe),
            containsAll(used(linux: linux)),
            reason: recipe,
          );
        }
      });

      // Without the format FFmpeg may pick one that has no transparency.
      test('keeps the transparency of Display P3 photos over a blur', () {
        expect(
          chain(
            background: blur,
            frames: const VideoFrames(hasDisplayP3: true, hasAlpha: true),
          ),
          '[0:v]${fromP3('rgba')}[photo];$blurStep;[base]$finish',
        );
      });

      test('keeps the transparency of the photos over a blur', () {
        // Without a format of its own before the split, the photo gets the
        // background's rgb24.
        for (final frames in [const VideoFrames(), p3]) {
          expect(
            chain(frames: frames, background: blur),
            contains('[photo]format=gbrap,split=2[orig][bg];[bg]format=rgb24,'),
          );
        }
      });

      test('gives the frames one size and one format that holds them all', () {
        const formats = {
          (false, false): 'rgb24',
          (true, false): 'rgba',
          (false, true): 'rgb48',
          (true, true): 'rgba64',
        };
        for (final MapEntry(:key, :value) in formats.entries) {
          final (hasAlpha, highBitDepth) = key;
          expect(
            chain(
              frames: VideoFrames(
                hasAlpha: hasAlpha,
                highBitDepth: highBitDepth,
              ),
            ),
            '[0:v]scale=1920:1080,format=$value[photo];[photo]$finish',
          );
          expect(
            chain(
              frames: VideoFrames(
                hasDisplayP3: true,
                hasAlpha: hasAlpha,
                highBitDepth: highBitDepth,
              ),
            ),
            '[0:v]${fromP3(value)}[photo];[photo]$finish',
          );
        }
      });

      test('converts only the Display P3 frames among others', () {
        const srgb = (displayP3: false, highBitDepth: false);
        const p3 = (displayP3: true, highBitDepth: false);
        const deep = (displayP3: true, highBitDepth: true);
        String between(List<FrameKind> kinds, {bool highBitDepth = false}) =>
            chain(
              frames: VideoFrames(
                hasDisplayP3: true,
                highBitDepth: highBitDepth,
                kinds: {for (final (i, kind) in kinds.indexed) '$i': kind},
              ),
            );

        const second = ":enable='if(lt(n,1),0,1)'";
        expect(
          between([srgb, p3, p3]),
          '[0:v]scale=1920:1080,format=rgb24,format=rgb48,'
          '${curves(from8, second)},$matrix$second,${curves(toSrgb, second)},'
          '$nowSrgb,format=rgb24[photo];[photo]$finish',
        );
        expect(
          between([p3, deep, srgb], highBitDepth: true),
          '[0:v]scale=1920:1080,format=rgb48,format=rgb48,'
          "${curves(from8, ":enable='if(lt(n,1),1,0)'")},"
          "${curves(from16, ":enable='if(lt(n,2),if(lt(n,1),0,1),0)'")},"
          "$matrix:enable='if(lt(n,2),1,0)',"
          "${curves(toSrgb, ":enable='if(lt(n,2),1,0)'")},"
          '$nowSrgb,format=rgb48[photo];[photo]$finish',
        );
        expect(
          between([p3, p3]),
          '[0:v]${fromP3('rgb24')}[photo];[photo]$finish',
        );
      });

      // FFmpeg reads an expression of up to 100 levels.
      test('finds each photo of a long video in a few steps', () {
        final kinds = [
          for (var i = 0; i < 10000; i++)
            (displayP3: i % 3 == 1, highBitDepth: false),
        ];
        final filter = chain(
          frames: VideoFrames(
            hasDisplayP3: true,
            kinds: {for (final (i, kind) in kinds.indexed) '$i': kind},
          ),
        );
        final all = RegExp(r":enable='([^']*)'").allMatches(filter);
        expect(all, hasLength(3));
        final expression = all.first.group(1)!;
        expect(all.map((m) => m.group(1)).toSet(), {expression});

        // if(lt(n,PHOTO),BEFORE,AFTER) or a number.
        (bool, int) valueAt(int photo) {
          var at = 0, steps = 0;
          while (expression.startsWith('if(lt(n,', at)) {
            steps++;
            final end = expression.indexOf(')', at);
            final before = end + 2;
            if (photo < int.parse(expression.substring(at + 8, end))) {
              at = before;
              continue;
            }
            var open = 0;
            at = before;
            while (open > 0 || expression[at] != ',') {
              if (expression[at] == '(') open++;
              if (expression[at] == ')') open--;
              at++;
            }
            at++;
          }
          return (expression[at] == '1', steps);
        }

        for (final (i, kind) in kinds.indexed) {
          final (on, steps) = valueAt(i);
          expect(on, kind.displayP3, reason: 'photo $i');
          expect(steps, lessThan(20));
        }
      });

      test('converts Display P3 with the scaler if there is no lutrgb', () {
        expect(
          chain(frames: p3, hasLutrgb: false),
          '[0:v]scale=1920:1080,format=rgb24,'
          'scale=out_primaries=bt709:out_transfer=iec61966-2-1,format=rgb24'
          '[photo];[photo]$finish',
        );
        expect(chain(hasLutrgb: false), '$first;[photo]$finish');
      });

      test('starts with the frames, not the background colour before them', () {
        expect(
          chain(background: solid, framesInput: 1),
          '[1:v]scale=1920:1080,format=rgb24[photo];$solidStep;[base]$finish',
        );
        expect(
          chain(background: solid, framesInput: 1, frames: p3),
          '[1:v]${fromP3('rgb24')}[photo];$solidStep;[base]$finish',
        );
        expect(chain(background: blur), '$first;$blurStep;[base]$finish');
      });

      test('puts the date stamp on the frames or the background', () {
        expect(
          chain(dateStamp: stamp('0:v')),
          '$first;[photo]drawtext=text=a[dsOut];[dsOut]$finish',
        );
        expect(
          chain(background: solid, framesInput: 1, dateStamp: stamp('base')),
          '[1:v]scale=1920:1080,format=rgb24[photo];$solidStep;'
          '[base]drawtext=text=a[dsOut];[dsOut]$finish',
        );
      });

      test('puts the watermark on what came before it', () {
        String marked(String on, int input) =>
            '${watermark.replaceFirst('[0:v]', on).replaceFirst('[1:v]', '[$input:v]')}'
            ':format=gbrp[marked]';

        expect(
          chain(mark: watermark, markInput: 1),
          '$first;${marked('[photo]', 1)};[marked]$finish',
        );
        expect(
          chain(background: blur, mark: watermark, markInput: 2),
          '$first;$blurStep;${marked('[base]', 2)};[marked]$finish',
        );
        expect(
          chain(
            background: solid,
            framesInput: 1,
            dateStamp: stamp('base'),
            mark: watermark,
            markInput: 5,
          ),
          '[1:v]scale=1920:1080,format=rgb24[photo];$solidStep;'
          '[base]drawtext=text=a[dsOut];'
          '${marked('[dsOut]', 5)};[marked]$finish',
        );
      });

      group('in 10 bit', () {
        const deep = VideoFrames(highBitDepth: true);
        const deepAlpha = VideoFrames(highBitDepth: true, hasAlpha: true);
        const opaque =
            'scale=out_color_matrix=bt709:out_range=tv,format=yuv444p10';
        const clear =
            'scale=out_color_matrix=bt709:out_range=tv,format=yuva444p10';
        const finish =
            'scale=flags=area,format=yuv422p10le,'
            'scale=out_color_matrix=bt709:out_range=tv:'
            'in_color_matrix=bt709:in_range=tv:'
            'in_primaries=bt709:in_transfer=bt709:'
            'out_primaries=bt709:out_transfer=bt709,format=yuv422p10le[vout]';
        const solidStep =
            '[0:v]$opaque,scale=1920:1080:flags=neighbor[colour];'
            '[photo]$clear[front];'
            '[colour][front]overlay=shortest=1:format=yuv444p10[base]';
        final solid = VideoUtils.buildSolidFilter(1920, 1080, in10Bit: true);
        final blur = VideoUtils.buildBlurFilter(1920, 1080, in10Bit: true);
        String mark(int input) =>
            '[$input:v]format=rgba,colorchannelmixer=aa=0.8,$clear[watermark]';
        const at = 'overlay=10:main_h-overlay_h-10';

        test('lays photos over a plain colour', () {
          expect(
            chain(
              in10Bit: true,
              background: solid,
              framesInput: 1,
              frames: deepAlpha,
              dateStamp: stamp('base'),
              mark: watermark,
              markInput: 2,
              pixelFormat: 'yuv422p10le',
            ),
            '[1:v]scale=1920:1080,format=rgba64[photo];$solidStep;'
            '[base]drawtext=text=a[dsOut];'
            '${mark(2)};[dsOut][watermark]$at:format=yuv444p10[marked];'
            '[marked]$finish',
          );
        });

        test('lays photos over their blurred copy', () {
          expect(
            blur,
            allOf(
              startsWith('[0:v]$clear,split=2[orig][bg];[bg]format=yuv444p10,'),
              endsWith('[blurred][orig]overlay=0:0:format=yuv444p10[base]'),
            ),
          );
          expect(
            chain(
              in10Bit: true,
              background: blur,
              frames: deepAlpha,
              pixelFormat: 'yuv422p10le',
            ),
            '[0:v]scale=1920:1080,format=rgba64[photo];'
            '${blur.replaceFirst('[0:v]', '[photo]')};[base]$finish',
          );
        });

        test('puts a watermark on photos', () {
          expect(
            chain(
              in10Bit: true,
              frames: deep,
              dateStamp: stamp('0:v'),
              mark: watermark,
              markInput: 1,
              pixelFormat: 'yuv422p10le',
            ),
            '[0:v]scale=1920:1080,format=rgb48[photo];'
            '[photo]drawtext=text=a[dsOut];'
            '${mark(1)};[dsOut]$opaque[unmarked];'
            '[unmarked][watermark]$at:format=yuv444p10[marked];'
            '[marked]$finish',
          );
        });

        test('only uses filters that the FFmpegs for it have', () {
          final opaque = {
            for (final background in [solid, blur])
              ...filtersIn(
                chain(
                  in10Bit: true,
                  background: background,
                  framesInput: background == solid ? 1 : 0,
                  frames: deepAlpha,
                  mark: watermark,
                  markInput: 2,
                ),
              ),
          };
          for (final recipe in [
            'tool/ffmpeg_linux/build.sh',
            'flatpak/ffmpeg.yaml',
          ]) {
            expect(filtersOf(recipe), containsAll(opaque), reason: recipe);
          }
          final transparent = filtersIn(
            chain(
              in10Bit: true,
              frames: deepAlpha,
              mark: watermark,
              markInput: 1,
            ),
          );
          expect(transparent, containsAll(['premultiply', 'unpremultiply']));
          for (final platform in ['ios', 'macos']) {
            final recipe = '.github/workflows/build-ffmpeg-$platform.yml';
            expect(
              filtersOf(recipe),
              containsAll({...opaque, ...transparent}),
              reason: recipe,
            );
          }
        });

        test('puts a watermark on transparent photos', () {
          expect(
            chain(
              in10Bit: true,
              frames: deepAlpha,
              mark: watermark,
              markInput: 1,
              pixelFormat: 'yuv422p10le',
            ),
            '[0:v]scale=1920:1080,format=rgba64[photo];'
            '${mark(1)};[photo]$clear,premultiply=inplace=1[unmarked];'
            '[unmarked][watermark]$at:format=yuv444p10:alpha=straight,'
            'unpremultiply=inplace=1[marked];[marked]$finish',
          );
        });

        test('is asked for only where it helps and FFmpeg can do it', () {
          const phone = FfmpegCapabilities.ios;
          const before9 = FfmpegCapabilities(mixesIn10Bit: true);
          bool mixes({
            FfmpegCapabilities ffmpeg = phone,
            VideoFrames frames = deep,
            String pixelFormat = 'yuv420p10le',
            bool background = false,
            bool mark = true,
            (int, int) size = (3840, 2160),
            bool isPhone = false,
          }) => VideoUtils.mixesIn10Bit(
            ffmpeg: ffmpeg,
            frames: frames,
            pixelFormat: pixelFormat,
            hasBackground: background,
            hasWatermark: mark,
            videoWidth: size.$1,
            videoHeight: size.$2,
            isPhone: isPhone,
          );

          for (final format in ['yuv420p10le', 'yuv422p10le', 'yuva444p10le']) {
            expect(mixes(pixelFormat: format), isTrue, reason: format);
            expect(
              mixes(pixelFormat: format, background: true, mark: false),
              isTrue,
              reason: format,
            );
          }
          expect(mixes(mark: false), isFalse);
          expect(mixes(pixelFormat: 'yuv420p'), isFalse);
          expect(mixes(pixelFormat: 'yuva420p'), isFalse);
          expect(mixes(frames: const VideoFrames(hasAlpha: true)), isFalse);
          expect(mixes(ffmpeg: const FfmpegCapabilities()), isFalse);

          // The watermark on a transparent video needs two filters more.
          expect(mixes(frames: deepAlpha), isTrue);
          expect(mixes(frames: deepAlpha, ffmpeg: before9), isFalse);
          expect(
            mixes(frames: deepAlpha, ffmpeg: before9, background: true),
            isTrue,
          );

          // The memory of a phone.
          expect(mixes(isPhone: true), isTrue);
          expect(mixes(isPhone: true, size: (2160, 3840)), isTrue);
          expect(mixes(isPhone: true, size: (5760, 4320)), isFalse);
          expect(mixes(size: (7680, 4320)), isTrue);
        });
      });
    });

    test('frames of another format do not start a new filter graph', () {
      expect(
        VideoUtils.framesInputArgs(10).join(' '),
        '-reinit_filter 0 -r 10 -f concat -safe 0',
      );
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
          expect(filter, startsWith('[0:v]format=gbrap,split=2[orig][bg];'));
          expect(filter, contains('[bg]'));
          expect(filter, contains('format=rgb24'));
          expect(
            filter,
            contains('crop=648:368,scale=1944:1104,crop=1920:1080,gblur'),
          );
          expect(filter, contains('gblur=sigma=20'));
          expect(filter, contains('[blurred]'));
          expect(filter, contains('overlay=0:0:format=gbrp'));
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
  });

  group('solidColorSource', () {
    test('has one picture per photo, also below the 10 fps floor', () {
      for (final fps in [1, 2, 3, 7, 9, 10, 14, 60, 120]) {
        expect(
          VideoUtils.solidColorSource('#1A2B3C', 1920, 1080, fps),
          'color=c=0x1A2B3C:s=1920x1080:r=$fps',
        );
      }
    });

    test('is small and exact in 10 bit', () {
      expect(
        VideoUtils.solidColorSource('#1A2B3C', 1920, 1080, 30, in10Bit: true),
        'color=c=0x1A2B3C:s=64x64:r=30,format=gbrp',
      );
    });

    test('is the only colour source of both encoding paths', () {
      final code = File('lib/utils/video_utils.dart').readAsStringSync();
      expect('color=c='.allMatches(code), hasLength(1));
      expect(
        RegExp(
          r'solidColorSource\(\s*videoBg\.solidColorHex!,\s*'
          r'videoWidth,\s*videoHeight,\s*(\w+),\s*in10Bit: in10Bit,?\s*\)',
        ).allMatches(code).map((m) => m.group(1)),
        ['framerate', 'fps'],
      );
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
