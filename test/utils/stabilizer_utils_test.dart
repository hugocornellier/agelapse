import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:agelapse/services/cancellation_token.dart';
import 'package:agelapse/utils/stabilizer_utils/stabilizer_utils.dart';
import 'package:cat_detection/cat_detection.dart' as catdet;
import 'package:dog_detection/dog_detection.dart' as dogdet;
import 'package:face_detection_tflite/face_detection_tflite_native.dart' as fdl;

/// A face detector whose every call fails, standing in for one whose native
/// state has gone bad. Only readiness and disposal are implemented.
class _BrokenFaceDetector implements fdl.FaceDetector {
  int disposeCalls = 0;

  @override
  bool get isReady => disposeCalls == 0;

  @override
  Future<void> dispose() async {
    disposeCalls++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('broken detector: ${invocation.memberName}');
}

/// A face [width] pixels wide in a 1000 pixel wide photo.
class _FakeFace implements fdl.Face {
  _FakeFace(this.width);

  final double width;

  @override
  Size get originalSize => const Size(1000, 1000);

  @override
  fdl.BoundingBox get boundingBox => fdl.BoundingBox.ltrb(0, 0, width, width);

  @override
  fdl.FaceLandmarks get landmarks => const fdl.FaceLandmarks({});

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Finds [faces], and embeds each one as given.
class _FakeFaceDetector implements fdl.FaceDetector {
  _FakeFaceDetector(this.faces);

  final Map<fdl.Face, Float32List> faces;
  int embedCalls = 0;
  int disposeCalls = 0;
  void Function()? onDetect;

  @override
  bool get isReady => disposeCalls == 0;

  @override
  Future<void> dispose() async {
    disposeCalls++;
  }

  @override
  Future<List<fdl.Face>> detectFacesFromBytes(
    Uint8List imageBytes, {
    fdl.FaceDetectionMode mode = fdl.FaceDetectionMode.full,
  }) async {
    onDetect?.call();
    return faces.keys.toList();
  }

  @override
  Future<Float32List> getFaceEmbedding(
    fdl.Face face,
    Uint8List imageBytes,
  ) async {
    embedCalls++;
    return faces[face]!;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A unit vector along [axis].
Float32List _axis(int axis, [int length = StabUtils.embeddingLength]) =>
    Float32List(length)..[axis] = 1;

void main() {
  group('FaceLike', () {
    test('creates instance with all properties', () {
      final face = FaceLike(
        boundingBox: const Rect.fromLTWH(10, 20, 100, 150),
        leftEye: const Point(50.0, 60.0),
        rightEye: const Point(80.0, 60.0),
      );

      expect(face.boundingBox, const Rect.fromLTWH(10, 20, 100, 150));
      expect(face.leftEye, const Point(50.0, 60.0));
      expect(face.rightEye, const Point(80.0, 60.0));
    });

    test('allows null eye positions', () {
      final face = FaceLike(
        boundingBox: const Rect.fromLTWH(0, 0, 50, 50),
        leftEye: null,
        rightEye: null,
      );

      expect(face.leftEye, isNull);
      expect(face.rightEye, isNull);
    });

    test('allows partial eye positions', () {
      final faceWithLeftOnly = FaceLike(
        boundingBox: const Rect.fromLTWH(0, 0, 50, 50),
        leftEye: const Point(25.0, 25.0),
        rightEye: null,
      );

      expect(faceWithLeftOnly.leftEye, isNotNull);
      expect(faceWithLeftOnly.rightEye, isNull);
    });

    group('serialization', () {
      test('toMap() serializes all properties', () {
        final face = FaceLike(
          boundingBox: const Rect.fromLTRB(10, 20, 110, 170),
          leftEye: const Point(50.0, 60.0),
          rightEye: const Point(80.0, 60.0),
        );

        final map = face.toMap();

        expect(map['bbox'], equals([10.0, 20.0, 110.0, 170.0]));
        expect(map['leftEye'], equals([50.0, 60.0]));
        expect(map['rightEye'], equals([80.0, 60.0]));
      });

      test('toMap() handles null eyes', () {
        final face = FaceLike(
          boundingBox: const Rect.fromLTRB(0, 0, 50, 50),
          leftEye: null,
          rightEye: null,
        );

        final map = face.toMap();

        expect(map['leftEye'], isNull);
        expect(map['rightEye'], isNull);
      });

      test('fromMap() deserializes all properties', () {
        final map = {
          'bbox': [10.0, 20.0, 110.0, 170.0],
          'leftEye': [50.0, 60.0],
          'rightEye': [80.0, 60.0],
        };

        final face = FaceLike.fromMap(map);

        expect(face.boundingBox, const Rect.fromLTRB(10, 20, 110, 170));
        expect(face.leftEye, const Point(50.0, 60.0));
        expect(face.rightEye, const Point(80.0, 60.0));
      });

      test('fromMap() handles null eyes', () {
        final map = {
          'bbox': [0.0, 0.0, 50.0, 50.0],
          'leftEye': null,
          'rightEye': null,
        };

        final face = FaceLike.fromMap(map);

        expect(face.leftEye, isNull);
        expect(face.rightEye, isNull);
      });

      test('fromMap() handles integer values', () {
        final map = {
          'bbox': [10, 20, 110, 170],
          'leftEye': [50, 60],
          'rightEye': [80, 60],
        };

        final face = FaceLike.fromMap(map);

        expect(face.boundingBox, const Rect.fromLTRB(10, 20, 110, 170));
        expect(face.leftEye, const Point(50.0, 60.0));
        expect(face.rightEye, const Point(80.0, 60.0));
      });

      test('roundtrip toMap/fromMap preserves data', () {
        final original = FaceLike(
          boundingBox: const Rect.fromLTRB(15.5, 25.5, 115.5, 175.5),
          leftEye: const Point(55.5, 65.5),
          rightEye: const Point(85.5, 65.5),
        );

        final restored = FaceLike.fromMap(original.toMap());

        expect(
          restored.boundingBox.left,
          closeTo(original.boundingBox.left, 0.001),
        );
        expect(
          restored.boundingBox.top,
          closeTo(original.boundingBox.top, 0.001),
        );
        expect(
          restored.boundingBox.right,
          closeTo(original.boundingBox.right, 0.001),
        );
        expect(
          restored.boundingBox.bottom,
          closeTo(original.boundingBox.bottom, 0.001),
        );
        expect(restored.leftEye!.x, closeTo(original.leftEye!.x, 0.001));
        expect(restored.leftEye!.y, closeTo(original.leftEye!.y, 0.001));
        expect(restored.rightEye!.x, closeTo(original.rightEye!.x, 0.001));
        expect(restored.rightEye!.y, closeTo(original.rightEye!.y, 0.001));
      });
    });
  });

  group('StabUtils', () {
    group('getShortSide()', () {
      test('returns 1080 for "1080p"', () {
        expect(StabUtils.getShortSide('1080p'), 1080);
      });

      test('returns 2304 for "4K"', () {
        expect(StabUtils.getShortSide('4K'), 2304);
      });

      test('returns 4320 for "8K"', () {
        expect(StabUtils.getShortSide('8K'), 4320);
      });

      test('returns 1152 for legacy "2K"', () {
        expect(StabUtils.getShortSide('2K'), 1152);
      });

      test('returns 1728 for legacy "3K"', () {
        expect(StabUtils.getShortSide('3K'), 1728);
      });

      test('parses custom numeric resolution strings', () {
        expect(StabUtils.getShortSide('1728'), 1728);
        expect(StabUtils.getShortSide('1440'), 1440);
        expect(StabUtils.getShortSide('2160'), 2160);
        expect(StabUtils.getShortSide('480'), 480);
        expect(StabUtils.getShortSide('5400'), 5400);
      });

      test('returns null for custom values outside valid range', () {
        expect(StabUtils.getShortSide('479'), isNull); // Below min
        expect(StabUtils.getShortSide('5401'), isNull); // Above max
        expect(StabUtils.getShortSide('100'), isNull); // Way below min
        expect(StabUtils.getShortSide('10000'), isNull); // Way above max
      });

      test('returns null for unknown resolution strings', () {
        expect(StabUtils.getShortSide('720p'), isNull);
        expect(StabUtils.getShortSide('unknown'), isNull);
        expect(StabUtils.getShortSide(''), isNull);
        expect(StabUtils.getShortSide('abc'), isNull);
      });

      test('is case sensitive for presets', () {
        expect(StabUtils.getShortSide('1080P'), isNull);
        expect(StabUtils.getShortSide('4k'), isNull);
        expect(StabUtils.getShortSide('8k'), isNull);
        expect(StabUtils.getShortSide('2k'), isNull);
        expect(StabUtils.getShortSide('3k'), isNull);
      });

      test('parses WIDTHxHEIGHT format and returns short side', () {
        expect(StabUtils.getShortSide('1920x1080'), 1080); // Landscape
        expect(StabUtils.getShortSide('1080x1920'), 1080); // Portrait
        expect(StabUtils.getShortSide('3840x2160'), 2160); // 4K landscape
        expect(StabUtils.getShortSide('2160x3840'), 2160); // 4K portrait
        expect(StabUtils.getShortSide('7680x4320'), 4320); // 8K
        expect(StabUtils.getShortSide('480x854'), 480); // Low res
      });

      test('returns null for invalid WIDTHxHEIGHT formats', () {
        expect(StabUtils.getShortSide('1920x'), isNull);
        expect(StabUtils.getShortSide('x1080'), isNull);
        expect(StabUtils.getShortSide('1920 x 1080'), isNull); // Spaces
        expect(StabUtils.getShortSide('1920X1080'), isNull); // Uppercase X
      });
    });

    group('getDimensions()', () {
      test('parses WIDTHxHEIGHT format correctly', () {
        expect(StabUtils.getDimensions('1920x1080'), (1920, 1080));
        expect(StabUtils.getDimensions('1080x1920'), (1080, 1920));
        expect(StabUtils.getDimensions('3840x2160'), (3840, 2160));
        expect(StabUtils.getDimensions('7680x4320'), (7680, 4320));
      });

      test('returns null for non-WIDTHxHEIGHT formats', () {
        expect(StabUtils.getDimensions('1080p'), isNull);
        expect(StabUtils.getDimensions('4K'), isNull);
        expect(StabUtils.getDimensions('1728'), isNull);
        expect(StabUtils.getDimensions(''), isNull);
        expect(StabUtils.getDimensions('invalid'), isNull);
      });
    });

    group('getOutputDimensions()', () {
      test('returns exact dimensions for custom WIDTHxHEIGHT format', () {
        // Custom square resolution; should return exact dimensions
        expect(
          StabUtils.getOutputDimensions('7000x7000', '16:9', 'landscape'),
          (7000, 7000),
        );
        expect(StabUtils.getOutputDimensions('7000x7000', '16:9', 'portrait'), (
          7000,
          7000,
        ));
        // Aspect ratio and orientation should be ignored for custom
        expect(StabUtils.getOutputDimensions('1920x1080', '4:3', 'portrait'), (
          1920,
          1080,
        ));
      });

      test(
        'calculates dimensions from preset + aspect ratio + orientation',
        () {
          // 1080p landscape 16:9 -> 1920x1080
          expect(StabUtils.getOutputDimensions('1080p', '16:9', 'landscape'), (
            1920,
            1080,
          ));
          // 1080p portrait 16:9 -> 1080x1920
          expect(StabUtils.getOutputDimensions('1080p', '16:9', 'portrait'), (
            1080,
            1920,
          ));
          // 4K landscape 16:9 -> 4096x2304
          expect(StabUtils.getOutputDimensions('4K', '16:9', 'landscape'), (
            4096,
            2304,
          ));
          // 1080p landscape 4:3 -> 1440x1080
          expect(StabUtils.getOutputDimensions('1080p', '4:3', 'landscape'), (
            1440,
            1080,
          ));
        },
      );

      test('handles case-insensitive orientation', () {
        expect(StabUtils.getOutputDimensions('1080p', '16:9', 'Landscape'), (
          1920,
          1080,
        ));
        expect(StabUtils.getOutputDimensions('1080p', '16:9', 'LANDSCAPE'), (
          1920,
          1080,
        ));
        expect(StabUtils.getOutputDimensions('1080p', '16:9', 'Portrait'), (
          1080,
          1920,
        ));
      });

      test('returns null for invalid resolution', () {
        expect(
          StabUtils.getOutputDimensions('invalid', '16:9', 'landscape'),
          isNull,
        );
        expect(StabUtils.getOutputDimensions('', '16:9', 'landscape'), isNull);
      });

      test('returns null for invalid aspect ratio', () {
        expect(
          StabUtils.getOutputDimensions('1080p', 'invalid', 'landscape'),
          isNull,
        );
      });
    });

    group('getAspectRatioAsDecimal()', () {
      test('parses "16:9" correctly', () {
        expect(
          StabUtils.getAspectRatioAsDecimal('16:9'),
          closeTo(1.778, 0.001),
        );
      });

      test('parses "4:3" correctly', () {
        expect(StabUtils.getAspectRatioAsDecimal('4:3'), closeTo(1.333, 0.001));
      });

      test('parses "1:1" correctly', () {
        expect(StabUtils.getAspectRatioAsDecimal('1:1'), 1.0);
      });

      test('parses "9:16" correctly (portrait)', () {
        expect(
          StabUtils.getAspectRatioAsDecimal('9:16'),
          closeTo(0.5625, 0.001),
        );
      });

      test('parses "21:9" ultrawide correctly', () {
        expect(
          StabUtils.getAspectRatioAsDecimal('21:9'),
          closeTo(2.333, 0.001),
        );
      });

      test('returns null for string without colon', () {
        expect(StabUtils.getAspectRatioAsDecimal('16x9'), isNull);
        expect(StabUtils.getAspectRatioAsDecimal('landscape'), isNull);
        expect(StabUtils.getAspectRatioAsDecimal(''), isNull);
      });

      test('returns null for invalid numbers', () {
        expect(StabUtils.getAspectRatioAsDecimal('abc:def'), isNull);
        expect(StabUtils.getAspectRatioAsDecimal(':9'), isNull);
        expect(StabUtils.getAspectRatioAsDecimal('16:'), isNull);
        expect(StabUtils.getAspectRatioAsDecimal(':'), isNull);
      });

      test('handles whitespace in numbers', () {
        // Implementation trims/handles whitespace
        expect(
          StabUtils.getAspectRatioAsDecimal(' 16:9'),
          closeTo(1.778, 0.001),
        );
        expect(
          StabUtils.getAspectRatioAsDecimal('16 :9'),
          closeTo(1.778, 0.001),
        );
      });
    });

    group('embeddingToBytes() and bytesToEmbedding()', () {
      test('roundtrip preserves data', () {
        final original = Float32List.fromList([1.0, 2.5, -3.7, 0.0, 100.123]);

        final bytes = StabUtils.embeddingToBytes(original);
        final restored = StabUtils.bytesToEmbedding(bytes);

        expect(restored.length, original.length);
        for (var i = 0; i < original.length; i++) {
          expect(restored[i], closeTo(original[i], 0.0001));
        }
      });

      test('embeddingToBytes returns correct byte length', () {
        final embedding = Float32List.fromList([1.0, 2.0, 3.0]);
        final bytes = StabUtils.embeddingToBytes(embedding);

        // Float32 is 4 bytes per element
        expect(bytes.length, 12);
      });

      test('handles empty embedding', () {
        final original = Float32List(0);
        final bytes = StabUtils.embeddingToBytes(original);
        final restored = StabUtils.bytesToEmbedding(bytes);

        expect(restored.length, 0);
      });

      test('handles typical 192-dim face embedding', () {
        // Typical face embedding size
        final embedding = Float32List(192);
        for (var i = 0; i < 192; i++) {
          embedding[i] = i * 0.01;
        }

        final bytes = StabUtils.embeddingToBytes(embedding);
        expect(bytes.length, 192 * 4);

        final restored = StabUtils.bytesToEmbedding(bytes);
        expect(restored.length, 192);
        expect(restored[100], closeTo(1.0, 0.0001));
      });

      test('bytesToEmbedding reads only the view, not its whole buffer', () {
        // sqflite can return a BLOB as a view into a larger buffer. The
        // embedding is 3 floats, but the buffer holds 17 extra bytes before
        // it and 20 after (a 4-byte aligned start).
        final embedding = Float32List.fromList([1.5, -2.0, 3.25]);
        final buffer = Uint8List(20 + embedding.lengthInBytes + 20);
        buffer.setAll(20, embedding.buffer.asUint8List());
        final view = Uint8List.sublistView(
          buffer,
          20,
          20 + embedding.lengthInBytes,
        );

        final restored = StabUtils.bytesToEmbedding(view);

        expect(restored.length, 3);
        expect(restored, [1.5, -2.0, 3.25]);
      });

      test('bytesToEmbedding handles a view that is not 4-byte aligned', () {
        final embedding = Float32List.fromList([4.0, 5.0]);
        final buffer = Uint8List(3 + embedding.lengthInBytes + 5);
        buffer.setAll(3, embedding.buffer.asUint8List());
        final view = Uint8List.sublistView(
          buffer,
          3,
          3 + embedding.lengthInBytes,
        );

        expect(StabUtils.bytesToEmbedding(view), [4.0, 5.0]);
      });

      test('embeddingToBytes writes only the view, not its whole buffer', () {
        final backing = Float32List.fromList([9.0, 1.0, 2.0, 3.0, 9.0]);
        final view = Float32List.sublistView(backing, 1, 4);

        final bytes = StabUtils.embeddingToBytes(view);

        expect(bytes.length, 12);
        expect(StabUtils.bytesToEmbedding(bytes), [1.0, 2.0, 3.0]);
      });

      test('preserves negative values', () {
        final original = Float32List.fromList([-1.0, -0.5, 0.0, 0.5, 1.0]);
        final bytes = StabUtils.embeddingToBytes(original);
        final restored = StabUtils.bytesToEmbedding(bytes);

        expect(restored[0], closeTo(-1.0, 0.0001));
        expect(restored[1], closeTo(-0.5, 0.0001));
        expect(restored[4], closeTo(1.0, 0.0001));
      });

      test('preserves very small values', () {
        final original = Float32List.fromList([0.0001, 0.00001, -0.0001]);
        final bytes = StabUtils.embeddingToBytes(original);
        final restored = StabUtils.bytesToEmbedding(bytes);

        expect(restored[0], closeTo(0.0001, 0.00001));
        expect(restored[1], closeTo(0.00001, 0.000001));
      });

      test('preserves large values', () {
        final original = Float32List.fromList([1000000.0, -1000000.0]);
        final bytes = StabUtils.embeddingToBytes(original);
        final restored = StabUtils.bytesToEmbedding(bytes);

        expect(restored[0], closeTo(1000000.0, 1.0));
        expect(restored[1], closeTo(-1000000.0, 1.0));
      });
    });

    group('getFacesFromBytesForProjectType()', () {
      // Note: These tests verify routing, not actual detection (which requires
      // native TFLite models). Actual detection is verified in integration tests.

      test('routes "face" to default face detector', () async {
        // Empty bytes won't detect any faces, but verifies no crash on routing
        final result = await StabUtils.getFacesFromBytesForProjectType(
          'face',
          Uint8List(0),
        );
        // Should return empty list or null (no valid image)
        expect(result == null || result.isEmpty, isTrue);
      });

      test('routes "cat" to cat detector', () async {
        final result = await StabUtils.getFacesFromBytesForProjectType(
          'cat',
          Uint8List(0),
        );
        expect(result == null || result.isEmpty, isTrue);
      });

      test('routes "dog" to dog detector', () async {
        final result = await StabUtils.getFacesFromBytesForProjectType(
          'dog',
          Uint8List(0),
        );
        expect(result == null || result.isEmpty, isTrue);
      });

      test('routes unknown type to default face detector', () async {
        final result = await StabUtils.getFacesFromBytesForProjectType(
          'unknown',
          Uint8List(0),
        );
        expect(result == null || result.isEmpty, isTrue);
      });
    });
  });

  group('StabUtils detector model versions', () {
    test(
      'returns detector-specific cache keys for supported project types',
      () {
        final face = StabUtils.detectorModelVersionForProjectType('face');
        final cat = StabUtils.detectorModelVersionForProjectType('cat');
        final dog = StabUtils.detectorModelVersionForProjectType('dog');
        final pose = StabUtils.detectorModelVersionForProjectType('pregnancy');

        expect(face, StabUtils.faceModelVersion);
        expect(cat, contains('cat_detection:'));
        expect(dog, contains('dog_detection:'));
        expect(pose, contains('pose_detection:'));

        expect({face, cat, dog, pose}.length, 4);
      },
    );

    test('keys are pinned to the strings AgeLapse 2.8.0 wrote, so cached '
        'detections and manual edits stay valid after the 2.9.0 upgrade', () {
      expect(StabUtils.detectorModelVersionForProjectType('face'), '1.1.1');
      expect(
        StabUtils.detectorModelVersionForProjectType('cat'),
        'cat_detection:3.0.0:mode=full:poseModel=rtmpose:landmarkModel=full:'
        'pipeline_v3',
      );
      expect(
        StabUtils.detectorModelVersionForProjectType('dog'),
        'dog_detection:3.0.0:mode=full:poseModel=rtmpose:landmarkModel=full:'
        'pipeline_v3',
      );
      expect(
        StabUtils.detectorModelVersionForProjectType('pregnancy'),
        'pose_detection:3.1.0:mode=boxesAndLandmarks:landmarkModel=heavy:'
        'pipeline_v2',
      );
      // Muscle projects used the face key in 2.8.0 ('muscle' never matched
      // the 'musc' project type) and keep it.
      expect(StabUtils.detectorModelVersionForProjectType('musc'), '1.1.1');
    });

    test('cat and dog pinned keys still match what the packages report', () {
      // If a package bump changes its key, this fails: decide then whether
      // the cache must really be invalidated, and update the pinned key.
      expect(
        StabUtils.catModelVersion,
        catdet.CatDetector.modelVersionFor(
          mode: catdet.CatDetectionMode.full,
          poseModel: catdet.AnimalPoseModel.rtmpose,
          landmarkModel: catdet.CatLandmarkModel.full,
        ),
      );
      expect(
        StabUtils.dogModelVersion,
        dogdet.DogDetector.modelVersionFor(
          mode: dogdet.DogDetectionMode.full,
          poseModel: dogdet.AnimalPoseModel.rtmpose,
          landmarkModel: dogdet.DogLandmarkModel.full,
        ),
      );
    });

    test('unknown project types fall back to face detector version', () {
      expect(
        StabUtils.detectorModelVersionForProjectType('unknown'),
        StabUtils.faceModelVersion,
      );
    });
  });

  group('StabUtils fingerprint', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('stab_fp_test_');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test('fingerprint is deterministic for the same file', () async {
      final file = File('${tempDir.path}/sample.jpg');
      await file.writeAsBytes([1, 2, 3, 4, 5]);

      final fp1 = await StabUtils.computeRawPhotoFingerprint(file.path);
      final fp2 = await StabUtils.computeRawPhotoFingerprint(file.path);

      expect(fp1, equals(fp2));
    });

    test('fingerprint changes when file content changes', () async {
      final fileA = File('${tempDir.path}/a.jpg');
      final fileB = File('${tempDir.path}/b.jpg');
      await fileA.writeAsBytes([1, 2, 3]);
      await fileB.writeAsBytes([4, 5, 6]);

      final fpA = await StabUtils.computeRawPhotoFingerprint(fileA.path);
      final fpB = await StabUtils.computeRawPhotoFingerprint(fileB.path);

      expect(fpA, isNot(equals(fpB)));
    });

    test('fingerprint format is {size}:{64-hex-chars}', () async {
      final file = File('${tempDir.path}/fmt.jpg');
      await file.writeAsBytes(List.generate(100, (i) => i));

      final fp = await StabUtils.computeRawPhotoFingerprint(file.path);
      final parts = fp.split(':');

      expect(parts.length, 2);
      expect(int.tryParse(parts[0]), isNotNull, reason: 'size is an int');
      expect(parts[1].length, 64);
      expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(parts[1]), isTrue);
    });

    test('fingerprint is stable across mtime changes (same bytes)', () async {
      // Content-only by design: legitimate operations like cloud-backup
      // restores and rsync change mtime without changing bytes, and must
      // not invalidate the fingerprint. If this test fails someone added
      // mtime back to the format; don't.
      final file = File('${tempDir.path}/mtime.jpg');
      await file.writeAsBytes([1, 2, 3, 4, 5]);
      final fp1 = await StabUtils.computeRawPhotoFingerprint(file.path);

      final later = DateTime.now().add(const Duration(seconds: 5));
      await file.setLastModified(later);
      final fp2 = await StabUtils.computeRawPhotoFingerprint(file.path);

      expect(fp1, equals(fp2));
    });

    test('fingerprint hashes bytes between matching head and tail', () async {
      const int chunkBytes = 4096;
      final bytes = List<int>.generate(chunkBytes * 3, (i) => 0);
      final fileA = File('${tempDir.path}/middleA.bin');
      final fileB = File('${tempDir.path}/middleB.bin');
      await fileA.writeAsBytes(bytes);
      final mutated = List<int>.from(bytes);
      mutated[chunkBytes + 10] = 99; // head and tail remain identical
      await fileB.writeAsBytes(mutated);
      // Align mtimes so the difference must come from bytes.
      final t = DateTime.now();
      await fileA.setLastModified(t);
      await fileB.setLastModified(t);

      final fpA = await StabUtils.computeRawPhotoFingerprint(fileA.path);
      final fpB = await StabUtils.computeRawPhotoFingerprint(fileB.path);

      expect(fpA, isNot(equals(fpB)));
    });

    test('throws ArgumentError for missing file', () async {
      expect(
        () => StabUtils.computeRawPhotoFingerprint(
          '${tempDir.path}/nonexistent.jpg',
        ),
        throwsArgumentError,
      );
    });
  });

  group('StabUtils face detector recovery', () {
    late List<_BrokenFaceDetector> spawned;

    setUp(() async {
      spawned = [];
      await StabUtils.setFaceDetectorFactoryForTesting(() async {
        final detector = _BrokenFaceDetector();
        spawned.add(detector);
        return detector;
      });
    });

    tearDown(() async {
      await StabUtils.setFaceDetectorFactoryForTesting(null);
    });

    // Each failed call used to drop the detector without disposing it, so
    // its isolate and TFLite interpreters leaked (about 150 MB each on
    // Android) while a replacement was started: the #15 bulk-import crash.
    test(
      'a failing detector is disposed before a replacement starts',
      () async {
        final bytes = Uint8List(16);

        expect(await StabUtils.getFaceEmbeddingFromBytes(bytes), isNull);
        expect(spawned, hasLength(1));
        expect(spawned.single.disposeCalls, 1);

        expect(await StabUtils.getFacesFromBytes(bytes), isEmpty);
        expect(
          await StabUtils.getFacesFromRawMatBytes(bytes, 4, 4, 16),
          isNull,
        );
        expect(
          await StabUtils.pickFaceIndexByEmbedding(_axis(0), bytes),
          -1, // Not a face index: the caller takes the centermost face
        );
        expect(spawned, hasLength(4));
        for (final detector in spawned) {
          expect(detector.disposeCalls, 1);
        }
      },
    );
  });

  group('StabUtils face embeddings', () {
    final bytes = Uint8List(16);
    late _FakeFaceDetector detector;

    Future<void> use(Map<fdl.Face, Float32List> faces) async {
      detector = _FakeFaceDetector(faces);
      await StabUtils.setFaceDetectorFactoryForTesting(() async => detector);
    }

    tearDown(() => StabUtils.setFaceDetectorFactoryForTesting(null));

    test('picks the most similar face', () async {
      await use({_FakeFace(300): _axis(0), _FakeFace(200): _axis(1)});
      expect(await StabUtils.pickFaceIndexByEmbedding(_axis(1), bytes), 1);
      expect(await StabUtils.pickFaceIndexByEmbedding(_axis(0), bytes), 0);
    });

    test('never compares a reference from the old model', () async {
      await use({_FakeFace(300): _axis(0), _FakeFace(200): _axis(1)});
      expect(
        await StabUtils.pickFaceIndexByEmbedding(_axis(1, 192), bytes),
        -1,
      );
      expect(detector.embedCalls, 0);
    });

    test('a face vector of another length is no match, not face 0', () async {
      await use({_FakeFace(300): _axis(0, 192), _FakeFace(200): _axis(1, 192)});
      expect(await StabUtils.pickFaceIndexByEmbedding(_axis(1), bytes), -1);
    });

    test('embedOnlyFace ignores small faces, as stabilization does', () async {
      await use({_FakeFace(50): _axis(0), _FakeFace(300): _axis(1)});
      expect(
        await StabUtils.embedOnlyFace(bytes, shouldStop: () => false),
        _axis(1),
      );
    });

    test('embedOnlyFace returns null for no face and for two', () async {
      await use({});
      expect(
        await StabUtils.embedOnlyFace(bytes, shouldStop: () => false),
        isNull,
      );
      await use({_FakeFace(300): _axis(0), _FakeFace(200): _axis(1)});
      expect(
        await StabUtils.embedOnlyFace(bytes, shouldStop: () => false),
        isNull,
      );
    });

    test('embedOnlyFace stops between detecting and embedding', () async {
      await use({_FakeFace(300): _axis(0)});
      var stop = false;
      detector.onDetect = () => stop = true;
      await expectLater(
        StabUtils.embedOnlyFace(bytes, shouldStop: () => stop),
        throwsA(isA<CancelledException>()),
      );
      expect(detector.embedCalls, 0);
      expect(detector.disposeCalls, 0);
    });

    test('embedOnlyFace throws on errors and drops the detector', () async {
      await use({_FakeFace(300): _axis(0, 192)});
      await expectLater(
        StabUtils.embedOnlyFace(bytes, shouldStop: () => false),
        throwsStateError,
      );
      expect(detector.disposeCalls, 1);
    });
  });
}
