import 'dart:io';

import 'package:agelapse/utils/video_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

/// An upgraded Windows install must run the ffmpeg of the new version. Up to
/// 2.8.0 the files were only extracted when none were there, so an upgrade
/// kept the old ffmpeg.
void main() {
  late Directory binDir;
  late List<String> loaded;

  Future<List<int>> load(String asset) async {
    loaded.add(asset);
    return 'new ${path.basename(asset)}'.codeUnits;
  }

  String read(String name) =>
      File(path.join(binDir.path, name)).readAsStringSync();
  void write(String name, String content) =>
      File(path.join(binDir.path, name)).writeAsStringSync(content);

  setUp(() {
    loaded = [];
    final temp = Directory.systemTemp.createTempSync('bundled_ffmpeg_test');
    addTearDown(() => temp.deleteSync(recursive: true));
    binDir = Directory(path.join(temp.path, 'bin'));
  });

  test('winFfmpegId matches the bundled files', () async {
    final bytes = [
      for (final asset in VideoUtils.winFfmpegAssets)
        ...File(asset).readAsBytesSync(),
    ];
    expect(
      VideoUtils.winFfmpegId,
      sha256.convert(bytes).toString().substring(0, 16),
      reason:
          'the files in assets/ffmpeg/windows changed: put the actual value '
          'in VideoUtils.winFfmpegId, or upgraded installs keep the old ffmpeg',
    );
  });

  test('a new install extracts every file once', () async {
    final exe = await VideoUtils.extractBundledFfmpeg(binDir, load);
    expect(exe, path.join(binDir.path, 'ffmpeg.exe'));
    expect(loaded, VideoUtils.winFfmpegAssets);
    expect(read('ffmpeg.exe'), 'new ffmpeg.exe');
    expect(read('libgcc_s_seh-1.dll'), 'new libgcc_s_seh-1.dll');
    expect(read('libwinpthread-1.dll'), 'new libwinpthread-1.dll');

    await VideoUtils.extractBundledFfmpeg(binDir, load);
    expect(
      loaded,
      VideoUtils.winFfmpegAssets,
      reason: 'nothing extracted again',
    );
  });

  test('an upgrade replaces the files 2.8.0 extracted', () async {
    binDir.createSync(recursive: true);
    write('ffmpeg.exe', 'old');
    write('libgcc_s_seh-1.dll', 'old');
    write('libwinpthread-1.dll', 'old');
    write('ffmpeg.version', '2');

    await VideoUtils.extractBundledFfmpeg(binDir, load);
    expect(read('ffmpeg.exe'), 'new ffmpeg.exe');
    expect(read('libgcc_s_seh-1.dll'), 'new libgcc_s_seh-1.dll');
    expect(read('libwinpthread-1.dll'), 'new libwinpthread-1.dll');
    expect(read('ffmpeg.version'), VideoUtils.winFfmpegId);
  });

  test('an interrupted extraction is done again', () async {
    await expectLater(
      VideoUtils.extractBundledFfmpeg(
        binDir,
        (asset) => throw const FileSystemException('disk full'),
      ),
      throwsA(isA<FileSystemException>()),
    );
    await VideoUtils.extractBundledFfmpeg(binDir, load);
    expect(read('ffmpeg.exe'), 'new ffmpeg.exe');
  });
}
