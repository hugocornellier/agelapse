@TestOn('linux')
library;

import 'dart:io';

import 'package:agelapse/utils/bundled_ffmpeg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

void main() {
  late Directory bundle;

  setUp(() {
    bundle = Directory.systemTemp.createTempSync('bundled_linux_ffmpeg_test');
    addTearDown(() => bundle.deleteSync(recursive: true));
  });

  const works = '#!/bin/sh\necho "ffmpeg version 9.1 Copyright"\n';

  File addFfmpeg(String content, {String mode = '755'}) {
    final ffmpeg = File(path.join(bundle.path, 'data', 'ffmpeg', 'ffmpeg'))
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
    expect(Process.runSync('chmod', [mode, ffmpeg.path]).exitCode, 0);
    return ffmpeg;
  }

  String? found() => findBundledLinuxFfmpeg(path.join(bundle.path, 'agelapse'));

  test('the FFmpeg next to the app is used', () {
    final ffmpeg = addFfmpeg(works);
    expect(found(), ffmpeg.path);
  });

  test('without one the system FFmpeg is used', () {
    expect(found(), isNull);
    // The program that runs the tests has none next to it either.
    expect(usesSystemFfmpeg(), isTrue);
  });

  for (final (what, content, mode) in [
    ('may not be run', works, '644'),
    ('is empty', '', '755'),
    ('is damaged', '\x7fELF\x02\x01\x01', '755'),
    ('is for another processor or crashes', '#!/bin/sh\nkill -ILL \$\$', '755'),
    ('needs what the system lacks', '#!/no/such/loader\n', '755'),
  ]) {
    test('the system FFmpeg is used when the one next to the app $what', () {
      addFfmpeg(content, mode: mode);
      expect(found(), isNull);
    });
  }
}
