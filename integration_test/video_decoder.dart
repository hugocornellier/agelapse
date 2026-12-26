import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// Decodes the videos of the app, so that tests can look at the pictures.
///
/// The bundled FFmpegs can only make videos, and a phone cannot start another
/// program. So this uses a full FFmpeg of the computer: directly on desktop,
/// through a small server for a phone:
///
/// `dart integration_test/video_decoder.dart` on the computer, then
/// `flutter test integration_test/mixed_frames_test.dart -d PHONE
/// --dart-define=VIDEO_DECODER=http://localhost:8421` (`http://10.0.2.2:8421`
/// in an Android emulator). `VIDEO_DECODER=none` leaves the pictures unchecked.
///
/// VIDEO_DECODER_FFMPEG says where the full FFmpeg is. It is not looked up on
/// the PATH except on Linux, where the app uses that one too: a test that
/// passes should not depend on what else is installed.
const String _server = String.fromEnvironment('VIDEO_DECODER');

/// The pictures of [video], one after the other, as 8 bit RGBA at a quarter of
/// their width and height. Null if there is no decoder, which must be on purpose
/// on a phone and is not allowed on CI.
Future<Uint8List?> decodeVideo(File video) => _ask(video, _decode);

/// The pixel format that the pictures of [video] are stored in, by FFmpeg's
/// name for it, like `yuv420p10le`. Null as for [decodeVideo].
Future<String?> videoPixelFormat(File video) async {
  final name = await _ask(video, _readPixelFormat, query: _formatQuery);
  return name == null ? null : String.fromCharCodes(name);
}

/// The brightness and the transparency of every pixel of [video], picture after
/// picture: first the Y values of one, then its alpha values. They have 16 bits,
/// so the steps of a 10 bit video are 64 apart. Null as for [decodeVideo].
Future<Uint16List?> decodeBrightness(File video) async {
  final values = await _ask(video, _decodeBrightness, query: _brightnessQuery);
  return values == null ? null : Uint16List.sublistView(values);
}

/// What the server is asked for instead of the pictures.
const String _formatQuery = 'pixel-format';
const String _brightnessQuery = 'brightness';

Future<Uint8List?> _ask(
  File video,
  Future<Uint8List> Function(String ffmpeg, File video) read, {
  String query = '',
}) async {
  if (Platform.isAndroid || Platform.isIOS) {
    if (_server.isEmpty) throw StateError('VIDEO_DECODER is not set');
    return _server == 'none' ? null : _askServer(video, query);
  }
  final ffmpeg = _ffmpeg;
  if (ffmpeg != null) return read(ffmpeg, video);
  if (Platform.environment['CI'] == 'true') {
    throw StateError('VIDEO_DECODER_FFMPEG is not set');
  }
  return null;
}

String? get _ffmpeg =>
    Platform.environment['VIDEO_DECODER_FFMPEG'] ??
    (Platform.isLinux ? 'ffmpeg' : null);

Future<Uint8List> _decode(String ffmpeg, File video) => _decodeWith(
  ffmpeg,
  video,
  'scale=iw/4:ih/4:flags=area:in_color_matrix=bt709:in_range=tv,format=rgba',
);

/// yuva444p16 keeps the values of every format the app makes, moved up to 16
/// bits. Its two colour planes are left out.
Future<Uint8List> _decodeBrightness(String ffmpeg, File video) => _decodeWith(
  ffmpeg,
  video,
  'format=yuva444p16le,split[a][b];[a]extractplanes=y[y];'
  '[b]extractplanes=a[t];[y][t]vstack',
);

Future<Uint8List> _decodeWith(String ffmpeg, File video, String filters) async {
  Future<ProcessResult> decode(String modeOption) => Process.run(ffmpeg, [
    '-v', 'error', //
    // FFmpeg's own VP9 decoder leaves the transparency out.
    if (video.path.endsWith('.webm')) ...['-c:v', 'libvpx-vp9'],
    '-i', video.path, modeOption, 'passthrough', //
    '-vf', filters, '-f', 'rawvideo', '-', //
  ], stdoutEncoding: null);

  var result = await decode('-fps_mode');
  // Before FFmpeg 5.1. After any other error the retry would hide the reason.
  if ('${result.stderr}'.contains('Unrecognized option')) {
    result = await decode('-vsync');
  }
  if (result.exitCode != 0) {
    throw StateError('FFmpeg could not decode the video: ${result.stderr}');
  }
  return Uint8List.fromList(result.stdout as List<int>);
}

/// Decodes the video too: FFmpeg's showinfo filter names the format of every
/// picture, which here must be the same one.
Future<Uint8List> _readPixelFormat(String ffmpeg, File video) async {
  final result = await Process.run(ffmpeg, [
    '-hide_banner', '-nostdin', //
    if (video.path.endsWith('.webm')) ...['-c:v', 'libvpx-vp9'],
    '-i', video.path, '-vf', 'showinfo', '-f', 'null', '-', //
  ]);
  final formats = {
    for (final match in RegExp(
      r'Parsed_showinfo.* fmt:(\w+) ',
    ).allMatches('${result.stderr}'))
      match.group(1)!,
  };
  if (result.exitCode != 0 || formats.length != 1) {
    throw StateError('No single pixel format $formats: ${result.stderr}');
  }
  return Uint8List.fromList(formats.single.codeUnits);
}

Future<Uint8List> _askServer(File video, String query) async {
  final client = HttpClient();
  try {
    final name = video.uri.pathSegments.last;
    final request = await client.postUrl(Uri.parse('$_server/$name?$query'));
    request.add(await video.readAsBytes());
    final response = await request.close();
    final body = await _read(response);
    if (response.statusCode != HttpStatus.ok) {
      throw StateError(String.fromCharCodes(body));
    }
    return body;
  } finally {
    client.close();
  }
}

Future<Uint8List> _read(Stream<List<int>> stream) async {
  final all = BytesBuilder(copy: false);
  await stream.forEach(all.add);
  return all.takeBytes();
}

/// The server. Only this computer, and the emulators on it, can reach it.
Future<void> main() async {
  final ffmpeg = _ffmpeg ?? 'ffmpeg';
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 8421);
  stdout.writeln('Decoding videos on port ${server.port} with $ffmpeg');
  await for (final request in server) {
    final dir = await Directory.systemTemp.createTemp('video_decoder_');
    final response = request.response;
    try {
      final name = request.uri.pathSegments.last;
      final video = File.fromUri(dir.uri.resolve(name));
      await video.writeAsBytes(await _read(request));
      final read = switch (request.uri.query) {
        _formatQuery => _readPixelFormat,
        _brightnessQuery => _decodeBrightness,
        _ => _decode,
      };
      response.add(await read(ffmpeg, video));
    } catch (e) {
      response.statusCode = HttpStatus.internalServerError;
      response.write(e);
    }
    await response.close();
    await dir.delete(recursive: true);
  }
}
