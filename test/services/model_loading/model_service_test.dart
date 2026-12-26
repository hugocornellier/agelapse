import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/services/model_loading/model_hosts.dart';
import 'package:agelapse/services/model_loading/model_service.dart';
import 'package:flutter_litert/model_loading.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_models.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory support;
  late FakeFetcher net;
  late ModelService service;
  final realDelay = ModelProvider.debugRetryDelay;

  setUp(() {
    ModelProvider.debugRetryDelay = Duration.zero;
    support = Directory.systemTemp.createTempSync('model_service_test');
    net = FakeFetcher();
    service = fakeModelService(support, net);
  });

  tearDown(() {
    ModelProvider.debugRetryDelay = realDelay;
    support.deleteSync(recursive: true);
  });

  Directory folder() =>
      Directory('${support.path}/${ModelService.cacheFolderName}');
  File fileOf(String name) => File('${folder().path}/$name');

  Future<ModelDownloadFailure> failure(Future<void> download) =>
      download.then<ModelDownloadFailure>(
        (_) => fail('the download should not finish'),
        onError: (Object e) => e as ModelDownloadFailure,
      );

  group('project types', () {
    test('face projects need no download', () {
      expect(ModelService.packForProjectType('face'), isNull);
      expect(ModelService.packForProjectType(null), isNull);
      expect(ModelService.packForProjectType(''), isNull);
    });

    test('muscle, pregnancy, cat and dog projects do', () {
      expect(ModelService.packForProjectType('musc'), ModelPack.pose);
      expect(ModelService.packForProjectType('Pregnancy'), ModelPack.pose);
      expect(ModelService.packForProjectType('cat'), ModelPack.cat);
      expect(ModelService.packForProjectType('dog'), ModelPack.dog);
    });
  });

  group('the real packages', () {
    test('every pack names real files with a size', () {
      for (final pack in ModelPack.values) {
        final files = ModelService.filesFor(pack);
        expect(files, isNotEmpty);
        expect(files.every((f) => f.sizeBytes > 0), isTrue);
        expect(files.map((f) => f.name).toSet(), hasLength(files.length));
      }
    });

    test('no two packs use one name for different files', () {
      // All packs share one folder.
      final owners = <String, String>{};
      for (final pack in ModelPack.values) {
        for (final f in ModelService.filesFor(pack)) {
          final owner = '${f.package}/${f.version}/${f.sizeBytes}';
          expect(owners.putIfAbsent(f.name, () => owner), owner);
        }
      }
    });

    test('GitHub is tried first, then Hugging Face, over https', () {
      for (final hosts in [
        ModelHosts.forPose,
        ModelHosts.forCat,
        ModelHosts.forDog,
      ]) {
        expect(Uri.parse(hosts.first).host, 'github.com');
        expect(hosts.any((h) => Uri.parse(h).host == 'huggingface.co'), isTrue);
        expect(hosts.every((h) => h.startsWith('https://')), isTrue);
      }
    });

    test('ordered() sorts by host and drops duplicates', () {
      expect(
        ModelHosts.ordered(
          [
            'https://other.test/a',
            'https://huggingface.co/b',
            'https://github.com/c',
          ],
          ['https://github.com/c/', ' ', 'https://huggingface.co/d'],
        ),
        [
          'https://github.com/c',
          'https://huggingface.co/b',
          'https://other.test/a',
          'https://huggingface.co/d',
        ],
      );
    });
  });

  group('download', () {
    test(
      'stores every file and reports progress up to the full size',
      () async {
        expect(await service.missingBytes(ModelPack.pose), 10000);
        expect(await service.isReady(ModelPack.pose), isFalse);
        final seen = <ModelPackProgress>[];
        await service.download(ModelPack.pose, onProgress: seen.add);

        expect(await service.isReady(ModelPack.pose), isTrue);
        expect(await service.missingBytes(ModelPack.pose), 0);
        for (final m in fakePacks[ModelPack.pose]!) {
          expect(fileOf(m.name).readAsBytesSync(), m.bytes);
        }
        expect(seen.last.bytes, 10000);
        expect(seen.last.fraction, 1.0);
        expect(seen.every((p) => p.totalBytes == 10000), isTrue);
        for (var i = 1; i < seen.length; i++) {
          expect(seen[i].bytes, greaterThanOrEqualTo(seen[i - 1].bytes));
        }
      },
    );

    test('a finished pack is found again without the network', () async {
      await service.download(ModelPack.pose);
      final offline = FakeFetcher(noNetwork);
      final restarted = fakeModelService(support, offline);
      expect(await restarted.isReady(ModelPack.pose), isTrue);
      expect(
        await restarted.loadCached(ModelPack.pose, 'pose_a.tflite'),
        fakePacks[ModelPack.pose]!.first.bytes,
      );
      expect(offline.requests, isEmpty);
    });

    test('a shared file is downloaded once', () async {
      await service.download(ModelPack.cat);
      net.requests.clear();
      expect(await service.missingBytes(ModelPack.dog), 2500);
      await service.download(ModelPack.dog);
      expect(net.requests.map((r) => r.$1.pathSegments.last), ['dog.tflite']);
    });

    test('uses the backup host when the first one fails', () async {
      for (final broken in <FakeAnswer>[notFound, noNetwork, wrongBytes]) {
        final own = Directory.systemTemp.createTempSync('model_service_host');
        addTearDown(() => own.deleteSync(recursive: true));
        final fetcher = FakeFetcher(
          (uri, start, bytes) => uri.host == 'primary.test'
              ? broken(uri, start, bytes)
              : sendAll(uri, start, bytes),
        );
        final s = fakeModelService(own, fetcher);
        await s.download(ModelPack.cat);
        expect(await s.isReady(ModelPack.cat), isTrue);
        expect(fetcher.requests.first.$1.host, 'primary.test');
        expect(fetcher.requests.last.$1.host, 'backup.test');
      }
    });

    test('two callers share one download', () async {
      await Future.wait([
        service.download(ModelPack.pose),
        service.download(ModelPack.pose),
      ]);
      expect(net.requests, hasLength(2));
    });

    test('when that one fails, the waiters share the next one', () async {
      net.answer = (uri, start, bytes) => throw const SocketException('down');
      final first = failure(service.download(ModelPack.pose));
      final waiters = [
        service.download(ModelPack.pose),
        service.download(ModelPack.pose),
      ];
      await first;
      net.requests.clear();
      net.answer = sendAll;
      await Future.wait(waiters);
      expect(net.requests, hasLength(2));
    });

    test('tells listeners when a pack arrives', () async {
      final before = service.changes.value;
      await service.download(ModelPack.cat);
      expect(service.changes.value, before + 1);
    });
  });

  group('failures', () {
    Future<void> expectReason(
      FakeAnswer answer,
      ModelDownloadFailureReason reason,
    ) async {
      net.answer = answer;
      final e = await failure(service.download(ModelPack.pose));
      expect(e.reason, reason);
      expect(await service.isReady(ModelPack.pose), isFalse);
      expect(fileOf('pose_a.tflite').existsSync(), isFalse);

      // Retry works once the cause is gone.
      net.answer = sendAll;
      await service.download(ModelPack.pose);
      expect(await service.isReady(ModelPack.pose), isTrue);
    }

    test(
      'offline',
      () => expectReason(noNetwork, ModelDownloadFailureReason.offline),
    );

    test(
      'every host answers 404',
      () => expectReason(notFound, ModelDownloadFailureReason.unavailable),
    );

    test(
      'wrong bytes are never kept',
      () => expectReason(wrongBytes, ModelDownloadFailureReason.checksum),
    );

    test('a host that goes silent is a timeout', () async {
      service = fakeModelService(
        support,
        net,
        timeout: const Duration(milliseconds: 50),
      );
      final open = <StreamController<List<int>>>[];
      addTearDown(() {
        for (final c in open) {
          c.close();
        }
      });
      await expectReason((uri, start, bytes) {
        final c = StreamController<List<int>>();
        open.add(c);
        return ModelFetchResponse(statusCode: 200, body: c.stream);
      }, ModelDownloadFailureReason.timeout);
    });

    test('a folder that cannot be created is a storage failure', () async {
      // A file where the folder should be.
      File(folder().path).writeAsStringSync('in the way');
      final e = await failure(service.download(ModelPack.pose));
      expect(e.reason, ModelDownloadFailureReason.storage);
    });

    test('a file that finished is kept when a later one fails', () async {
      net.answer = (uri, start, bytes) =>
          uri.pathSegments.last == 'pose_b.tflite'
          ? notFound(uri, start, bytes)
          : sendAll(uri, start, bytes);
      await failure(service.download(ModelPack.pose));
      expect(await service.missingBytes(ModelPack.pose), 7000);
    });

    test('a cut download continues where it stopped', () async {
      net.answer = (uri, start, bytes) {
        if (uri.pathSegments.last != 'pose_b.tflite') {
          return sendAll(uri, start, bytes);
        }
        if (start > 0) return noNetwork(uri, start, bytes);
        return ModelFetchResponse(
          statusCode: 200,
          contentLength: bytes.length,
          body: Stream.multi((c) {
            c.add(Uint8List.sublistView(bytes, 0, 3000));
            c.addError(const SocketException('connection lost'));
            c.close();
          }),
        );
      };
      await failure(service.download(ModelPack.pose));
      expect(await service.isReady(ModelPack.pose), isFalse);

      // As after an app restart.
      final again = FakeFetcher();
      service = fakeModelService(support, again);
      await service.download(ModelPack.pose);
      expect(again.requests.single.$2, 3000);
      expect(
        fileOf('pose_b.tflite').readAsBytesSync(),
        fakePacks[ModelPack.pose]!.last.bytes,
      );
    });

    test('knows a full disk on every platform', () {
      for (final text in [
        'OS Error: No space left on device, errno = 28',
        'There is not enough space on the disk, errno = 112',
        'The disk is full. errno = 39: disk full',
      ]) {
        expect(ModelService.isDiskFull(text), isTrue, reason: text);
      }
      for (final text in [
        'Permission denied, errno = 13',
        'Access to the cloud file is denied.\n, errno = 395',
        'OS Error: unknown, errno = 1120',
        'OS Error: unknown, errno = 280',
      ]) {
        expect(ModelService.isDiskFull(text), isFalse, reason: text);
      }
    });
  });

  group('cancel', () {
    test('mid file: stops at once and leaves nothing half-written', () async {
      final body = StreamController<List<int>>();
      addTearDown(body.close);
      net.answer = (uri, start, bytes) {
        body.add(Uint8List.sublistView(bytes, 0, 1000));
        return ModelFetchResponse(statusCode: 200, body: body.stream);
      };
      final token = ModelDownloadCancelToken();
      final result = failure(
        service.download(ModelPack.pose, cancelToken: token),
      );
      while (!body.hasListener) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      token.cancel();
      final e = await result.timeout(const Duration(seconds: 2));
      expect(e.reason, ModelDownloadFailureReason.cancelled);
      expect(folder().listSync(), isEmpty);
      expect(net.requests, hasLength(1), reason: 'no retry, no backup host');
    });

    test('while waiting for the answer', () async {
      final never = Completer<ModelFetchResponse>();
      net.answer = (uri, start, bytes) => never.future;
      final token = ModelDownloadCancelToken();
      final result = failure(
        service.download(ModelPack.pose, cancelToken: token),
      );
      while (net.requests.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      token.cancel();
      final e = await result.timeout(const Duration(seconds: 2));
      expect(e.reason, ModelDownloadFailureReason.cancelled);
    });

    test('while waiting for another caller, whose download goes on', () async {
      final answer = Completer<void>();
      final normal = net.answer;
      net.answer = (uri, start, bytes) async {
        await answer.future;
        return normal(uri, start, bytes);
      };
      final first = service.download(ModelPack.pose);
      final token = ModelDownloadCancelToken();
      final second = failure(
        service.download(ModelPack.pose, cancelToken: token),
      );
      while (net.requests.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      token.cancel();
      final e = await second.timeout(const Duration(seconds: 2));
      expect(e.reason, ModelDownloadFailureReason.cancelled);
      answer.complete();
      await first;
      expect(await service.isReady(ModelPack.pose), isTrue);
    });

    test('before the start: no request', () async {
      final token = ModelDownloadCancelToken()..cancel();
      final e = await failure(
        service.download(ModelPack.pose, cancelToken: token),
      );
      expect(e.reason, ModelDownloadFailureReason.cancelled);
      expect(net.requests, isEmpty);
    });
  });

  group('the detector side', () {
    test('a missing file asks for the download, without the network', () async {
      await expectLater(
        service.loadCached(ModelPack.pose, 'pose_a.tflite'),
        throwsA(
          isA<ModelsNotReadyException>().having(
            (e) => e.pack,
            'pack',
            ModelPack.pose,
          ),
        ),
      );
      expect(net.requests, isEmpty);
    });

    test('a damaged file is never handed to a detector', () async {
      await service.download(ModelPack.pose);
      fileOf('pose_a.tflite').writeAsBytesSync(Uint8List(2999));
      await expectLater(
        service.loadCached(ModelPack.pose, 'pose_a.tflite'),
        throwsA(isA<ModelsNotReadyException>()),
      );
      expect(await service.isReady(ModelPack.pose), isFalse);
      await service.download(ModelPack.pose);
      expect(await service.isReady(ModelPack.pose), isTrue);
    });

    test('a request reaches the listener every time', () {
      final seen = <int>[];
      service.modelsNeeded.addListener(
        () => seen.add(service.modelsNeeded.value!.projectId),
      );
      service.requestModels(4, ModelPack.cat);
      service.requestModels(4, ModelPack.cat);
      expect(seen, [4, 4]);
    });
  });

  group('storage', () {
    test('lists each package and removes only the one asked for', () async {
      // The fake packs use the packages of the real ones.
      expect(ModelService.storagePackages.toSet(), {
        'pose_detection',
        'cat_detection',
        'dog_detection',
        'animal_detection',
      });
      await service.download(ModelPack.pose);
      await service.download(ModelPack.cat);
      await service.download(ModelPack.dog);
      Future<Map<String, int>> sizes() async => {
        for (final e in await service.storage()) e.package: e.bytes,
      };
      expect((await sizes())['pose_detection'], greaterThanOrEqualTo(10000));
      expect((await sizes())['animal_detection'], greaterThanOrEqualTo(4000));

      await service.removePackage('animal_detection');
      expect((await sizes())['animal_detection'], 0);
      expect((await sizes())['cat_detection'], greaterThanOrEqualTo(2000));
      expect(await service.isReady(ModelPack.cat), isFalse);
      expect(await service.isReady(ModelPack.dog), isFalse);
      expect(await service.isReady(ModelPack.pose), isTrue);
      expect(await service.missingBytes(ModelPack.cat), 4000);
    });

    test('what an interrupted download left is counted and removed', () async {
      folder().createSync();
      final part = fileOf('pose_a.tflite.part')
        ..writeAsBytesSync(Uint8List(100));
      expect((await service.storage()).first.bytes, 100);
      await service.removePackage('pose_detection');
      expect(part.existsSync(), isFalse);
    });

    test('refuses a package it does not own', () {
      expect(
        () => service.removePackage('face_detection_tflite'),
        throwsArgumentError,
      );
    });
  });
}
