// The on-demand models against the real hosts, on a real device: what works
// with no network, what a missing model does, and the backup host.
//
// The cat, dog and pose suites download from the normal hosts and check the
// detections; this file covers the cases around that.

import 'dart:io';

import 'package:agelapse/services/model_loading/model_hosts.dart';
import 'package:agelapse/services/model_loading/model_service.dart';
import 'package:agelapse/utils/stabilizer_utils/stabilizer_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:face_detection_tflite/face_detection_tflite.dart'
    show FaceDetector;
import 'package:flutter_test/flutter_test.dart';
import 'package:pose_detection/pose_detection.dart';

import 'test_utils.dart';

/// Refuses every request and remembers it.
class _NoNetwork implements ModelFetcher {
  final List<Uri> requests = [];

  @override
  Future<ModelFetchResponse> get(Uri uri) {
    requests.add(uri);
    throw const SocketException('no network in this test');
  }
}

/// Refuses every HttpClient, so a download that does not go through
/// [ModelService] fails the test as well.
class _NoHttp extends HttpOverrides {
  int clients = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    clients++;
    throw const SocketException('no network in this test');
  }
}

void main() {
  test_config.isTestMode = true;

  Future<bool> fixtures(WidgetTester tester) async {
    await launchApp(tester);
    await preloadFixtures();
    if (fixturesUnavailable) {
      markTestSkipped('Test fixtures not available on this platform');
      return false;
    }
    return true;
  }

  tearDownAll(cleanupFixtures);

  group('On-demand models', () {
    late Directory support;

    setUp(() {
      support = Directory.systemTemp.createTempSync('model_download_test');
    });

    tearDown(() async {
      ModelService.debugInstance = null;
      await deleteQuietly(support);
    });

    testWidgets('a face project works with no network and no download', (
      tester,
    ) async {
      if (!await fixtures(tester)) return;
      final network = _NoNetwork();
      ModelService.debugInstance = ModelService(
        fetcher: network,
        supportDirectory: () async => support,
      );
      final bytes = await File(await getSampleFacePathAsync(1)).readAsBytes();

      final http = _NoHttp();
      final before = HttpOverrides.current;
      HttpOverrides.global = http;
      try {
        // Drop detectors an earlier suite may have left, so this loads.
        await StabUtils.setFaceDetectorFactoryForTesting(null);
        final faces = await StabUtils.getFacesFromBytes(bytes);
        expect(faces, isNotEmpty);
        expect(faces!.first.leftEye, isNotNull);
        expect(faces.first.rightEye, isNotNull);

        // The face embedding model is bundled too, and makes the vectors the
        // database expects from it.
        final embedding = await StabUtils.embedOnlyFace(
          bytes,
          shouldStop: () => false,
        );
        expect(embedding, hasLength(StabUtils.embeddingLength));
        final again = await StabUtils.embedOnlyFace(
          bytes,
          shouldStop: () => false,
        );
        expect(
          FaceDetector.compareFaces(embedding!, again!),
          closeTo(1, 0.0001),
        );
        // Fast detection has no iris points to align the face with, so its
        // vector is close to the full mode one, not equal (0.983 on desktop).
        final fast = await StabUtils.getFaceEmbeddingFromBytes(bytes);
        expect(FaceDetector.compareFaces(embedding, fast!), greaterThan(0.9));
        expect(await StabUtils.pickFaceIndexByEmbedding(embedding, bytes), 0);
      } finally {
        HttpOverrides.global = before;
      }
      expect(network.requests, isEmpty);
      expect(http.clients, 0);
    });

    testWidgets('a cat photo without the models asks for them', (tester) async {
      if (!await fixtures(tester)) return;
      final network = _NoNetwork();
      ModelService.debugInstance = ModelService(
        fetcher: network,
        supportDirectory: () async => support,
      );
      final bytes = await File(await getSampleCatPathAsync(1)).readAsBytes();
      await StabUtils.disposeCatDetector();
      await expectLater(
        StabUtils.getCatFacesFromBytes(bytes),
        throwsA(isA<ModelsNotReadyException>()),
      );
      expect(network.requests, isEmpty);
    });

    testWidgets('a dead first host falls back to Hugging Face, and the '
        'models from there detect a person', (tester) async {
      if (!await fixtures(tester)) return;
      final service = ModelService(
        supportDirectory: () async => support,
        attemptsPerHost: 1,
        hostsOverride: {
          ModelPack.pose: [
            'https://github.com/hugocornellier/pose_detection/releases/'
                'download/no-such-release',
            ...ModelHosts.forPose.where((h) => h.contains('huggingface.co')),
          ],
        },
      );
      final seen = <int>[];
      await service.download(
        ModelPack.pose,
        onProgress: (p) => seen.add(p.bytes),
      );
      expect(await service.isReady(ModelPack.pose), isTrue);
      expect(
        seen.last,
        ModelService.filesFor(
          ModelPack.pose,
        ).fold<int>(0, (sum, f) => sum + f.sizeBytes),
      );

      final detector = PoseDetector();
      await detector.initialize(
        mode: PoseMode.boxesAndLandmarks,
        landmarkModel: PoseLandmarkModel.heavy,
        models: service.poseModels(),
      );
      try {
        final path = await getSamplePosePathAsync('muscle2.jpg');
        final poses = await detector.detect(await File(path).readAsBytes());
        expect(poses, isNotEmpty);
        expect(poses.first.getLandmark(PoseLandmarkType.leftHip), isNotNull);
      } finally {
        await detector.dispose();
      }
    });
  });
}
