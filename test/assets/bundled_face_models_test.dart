// Checks the face models AgeLapse bundles against face_detection_tflite's
// own SHA-256 manifest, so a wrong, truncated or stale file fails CI before
// it ships. Runs in the unit-tests job.

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:face_detection_tflite/face_detection_tflite_native.dart' as fdl;
import 'package:flutter_test/flutter_test.dart';

const _dir = 'assets/face_detection_tflite/models';

/// What AgeLapse loads: back camera detection in full mode (landmarks, iris,
/// blendshapes) plus the embedding model.
List<String> _needed() => fdl.FaceDetector.modelFilesFor(
  model: fdl.FaceDetectionModel.backCamera,
  mode: fdl.FaceDetectionMode.full,
  withEmbedding: true,
);

void main() {
  test('every face model AgeLapse loads is bundled, with the manifest '
      'size and SHA-256', () {
    final byName = {for (final f in fdl.FaceModels.files) f.name: f};
    final needed = _needed();
    expect(needed, isNotEmpty);
    for (final name in needed) {
      final entry = byName[name];
      expect(entry, isNotNull, reason: '$name is not in the manifest');
      final file = File('$_dir/$name');
      expect(file.existsSync(), isTrue, reason: '$name is not bundled');
      final bytes = file.readAsBytesSync();
      expect(bytes.length, entry!.sizeBytes, reason: '$name size');
      expect(
        sha256.convert(bytes).toString(),
        entry.sha256.toLowerCase(),
        reason: '$name SHA-256',
      );
    }
  });

  test('the folder holds nothing but the needed models and the NOTICE', () {
    final needed = _needed().toSet();
    final present = Directory(_dir)
        .listSync()
        .whereType<File>()
        .map((f) => f.uri.pathSegments.last)
        .where((n) => !n.startsWith('.'))
        .toSet();
    expect(present, {...needed, 'NOTICE'});
  });

  test('pubspec.yaml lists the folder as an asset', () {
    // Lines, not text: a Windows checkout ends them with \r\n.
    final pubspec = File('pubspec.yaml').readAsLinesSync();
    expect(pubspec, contains('    - $_dir/'));
  });

  test('the detection files are the ones of face_detection_tflite 6.10.1, '
      'so the detection cache key stays valid (see StabUtils)', () {
    // Pinned from the 6.10.1 bundle. If face_detection_tflite ever changes
    // one of these, the pinned face cache key in StabUtils must change too.
    const v6101 = {
      'face_detection_back.tflite':
          'e376cf6b168d5ece8a3cedb94acc4eb168a136aede125ccc3d903ef38f5beda8',
      'face_landmark.tflite':
          '2efcb4f4de43c7614b80a3cc3e8a37354b3b3b40f75cce20f6f38f0f25d65493',
      'iris_landmark.tflite':
          'd1744d2a09c25f501d39eba4faff47e53ecca8852c5ce19bce8eeac39357521f',
      'face_blendshapes.tflite':
          '4f36dded049db18d76048567439b2a7f58f1daabc00d78bfe8f3ad396a2d2082',
    };
    final byName = {for (final f in fdl.FaceModels.files) f.name: f};
    for (final e in v6101.entries) {
      expect(byName[e.key]!.sha256.toLowerCase(), e.value, reason: e.key);
    }
  });
}
