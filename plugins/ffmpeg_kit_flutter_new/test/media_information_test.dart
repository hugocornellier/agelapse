import 'dart:convert';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new/media_information.dart';
import 'package:ffmpeg_kit_flutter_new/stream_information.dart';
import 'package:flutter_test/flutter_test.dart';

/// test/fixtures/media_information_<version>.json hold what getAllProperties()
/// returned on macOS for the same four files with FFmpegKit on FFmpeg 8.1.3
/// and 9.1 (`filename` rewritten to /media/<file>). The native layers parse
/// ffprobe's JSON; the Dart classes read that map.
Map<String, MediaInformation> load(String version) {
  final json =
      jsonDecode(
            File(
              'test/fixtures/media_information_$version.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;
  return json.map(
    (file, props) =>
        MapEntry(file, MediaInformation(props as Map<dynamic, dynamic>)),
  );
}

Map<String, Object?> formatGetters(MediaInformation m) => {
  'filename': m.getFilename(),
  'format': m.getFormat(),
  'longFormat': m.getLongFormat(),
  'duration': m.getDuration(),
  'startTime': m.getStartTime(),
  'size': m.getSize(),
  'bitrate': m.getBitrate(),
  'tags': m.getTags(),
  'streams': m.getStreams().length,
  'chapters': m.getChapters().length,
};

Map<String, Object?> streamGetters(StreamInformation s) => {
  'index': s.getIndex(),
  'type': s.getType(),
  'codec': s.getCodec(),
  'fullCodec': s.getFullCodec(),
  'format': s.getFormat(),
  'width': s.getWidth(),
  'height': s.getHeight(),
  'bitrate': s.getBitrate(),
  'sampleRate': s.getSampleRate(),
  'sampleFormat': s.getSampleFormat(),
  'channelLayout': s.getChannelLayout(),
  'sampleAspectRatio': s.getSampleAspectRatio(),
  'displayAspectRatio': s.getDisplayAspectRatio(),
  'averageFrameRate': s.getAverageFrameRate(),
  'realFrameRate': s.getRealFrameRate(),
  'timeBase': s.getTimeBase(),
  'codecTimeBase': s.getCodecTimeBase(),
  'tags': s.getTags(),
};

void main() {
  final v813 = load('8.1.3'), v91 = load('9.1');

  test('both versions describe the same four files', () {
    expect(v813.keys.toSet(), {
      'audio_30s.wav',
      'av1_1080p.mkv',
      'rotated_90.mp4',
      'cp1252.srt',
    });
    expect(v91.keys.toSet(), v813.keys.toSet());
  });

  group('the getters return the same values on FFmpeg 8.1.3 and 9.1', () {
    for (final file in [
      'audio_30s.wav',
      'av1_1080p.mkv',
      'rotated_90.mp4',
      'cp1252.srt',
    ]) {
      test(file, () {
        final a = v813[file]!, b = v91[file]!;
        expect(formatGetters(b), formatGetters(a));
        final sa = a.getStreams(), sb = b.getStreams();
        for (var i = 0; i < sa.length; i++) {
          expect(
            streamGetters(sb[i]),
            streamGetters(sa[i]),
            reason: '$file stream $i',
          );
        }
      });
    }
  });

  group('values', () {
    test('audio', () {
      final m = v91['audio_30s.wav']!;
      expect(m.getFilename(), '/media/audio_30s.wav');
      expect(m.getFormat(), 'wav');
      expect(m.getDuration(), '30.000000');
      expect(m.getSize(), '5760078');
      final s = m.getStreams().single;
      expect(s.getType(), 'audio');
      expect(s.getCodec(), 'pcm_s16le');
      expect(s.getSampleRate(), '48000');
      expect(s.getWidth(), isNull);
    });

    test('video', () {
      final video = v91['av1_1080p.mkv']!.getStreams().single;
      expect(video.getIndex(), 0);
      expect(video.getType(), 'video');
      expect(video.getCodec(), 'av1');
      expect(video.getWidth(), 1920);
      expect(video.getHeight(), 1080);
      expect(video.getAverageFrameRate(), '30/1');
      expect(video.getSampleRate(), isNull);
    });

    test('subtitles', () {
      final s = v91['cp1252.srt']!.getStreams().single;
      expect(s.getType(), 'subtitle');
      expect(s.getCodec(), 'subrip');
    });
  });

  test('getAllProperties keeps the fields FFmpeg 9 changed', () {
    // The migration note: streams no longer have refs; 9.1 adds
    // mime_codec_string and nb_stream_groups.
    final video813 = v813['av1_1080p.mkv']!
        .getStreams()
        .first
        .getAllProperties()!;
    final video91 = v91['av1_1080p.mkv']!
        .getStreams()
        .first
        .getAllProperties()!;
    expect(video813.containsKey('refs'), isTrue);
    expect(video91.containsKey('refs'), isFalse);
    expect(video91['mime_codec_string'], startsWith('av01.'));
    expect(v91['av1_1080p.mkv']!.getFormatProperties()!['nb_stream_groups'], 0);
  });

  test('a stream without some properties returns null for them', () {
    final s = StreamInformation({'index': 0, 'codec_type': 'data'});
    expect(s.getType(), 'data');
    expect(s.getCodec(), isNull);
    expect(s.getWidth(), isNull);
    expect(s.getTags(), isNull);
    expect(MediaInformation(null).getStreams(), isEmpty);
  });
}
