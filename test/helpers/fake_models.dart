// Small model files, their manifest and a scripted fetcher, so the model
// download code runs in tests without the network.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:agelapse/services/model_loading/model_service.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_litert/model_loading.dart';

const fakePrimary = 'https://primary.test/models';
const fakeBackup = 'https://backup.test/models';

/// One fake model file: [size] bytes of [fill].
class FakeModel {
  FakeModel(this.name, this.package, int size, int fill)
    : bytes = Uint8List(size)..fillRange(0, size, fill);

  final String name;
  final String package;
  final Uint8List bytes;

  ModelFile get entry => ModelFile(
    name: name,
    sizeBytes: bytes.length,
    sha256: sha256.convert(bytes).toString(),
    description: name,
    package: package,
    version: 'models-v1',
    nativeHosts: const [
      ModelHost(id: 'github', label: 'GitHub', base: fakePrimary),
      ModelHost(id: 'huggingface', label: 'Hugging Face', base: fakeBackup),
    ],
    webHosts: const [],
  );
}

/// The files of each pack. Cat and dog share `shared.tflite`, like the real
/// packs share the files of animal_detection.
final _shared = FakeModel('shared.tflite', 'animal_detection', 4000, 3);
final Map<ModelPack, List<FakeModel>> fakePacks = {
  ModelPack.pose: [
    FakeModel('pose_a.tflite', 'pose_detection', 3000, 1),
    FakeModel('pose_b.tflite', 'pose_detection', 7000, 2),
  ],
  ModelPack.cat: [FakeModel('cat.tflite', 'cat_detection', 2000, 4), _shared],
  ModelPack.dog: [FakeModel('dog.tflite', 'dog_detection', 2500, 5), _shared],
};

class _FakeException extends ModelException {
  const _FakeException({
    required super.reason,
    required super.file,
    required super.attempts,
    required super.message,
  });
}

class _FakeProvider extends ModelProvider {
  _FakeProvider(
    super.manifest, {
    super.fetcher,
    super.cacheDirectory,
    super.timeout,
  }) : super.download(attemptsPerHost: 1);

  @override
  ModelException createException({
    required ModelErrorReason reason,
    required String file,
    required List<ModelAttempt> attempts,
    required String message,
  }) => _FakeException(
    reason: reason,
    file: file,
    attempts: attempts,
    message: message,
  );
}

/// What the fake network does with one request.
typedef FakeAnswer =
    FutureOr<ModelFetchResponse> Function(Uri uri, int start, Uint8List bytes);

/// Sends the file in chunks of 500 bytes.
ModelFetchResponse sendAll(Uri uri, int start, Uint8List bytes) =>
    ModelFetchResponse(
      statusCode: start > 0 ? 206 : 200,
      rangeStart: start > 0 ? start : null,
      contentLength: bytes.length - start,
      body: Stream.fromIterable(_chunks(bytes, start)),
    );

ModelFetchResponse notFound(Uri uri, int start, Uint8List bytes) =>
    const ModelFetchResponse(statusCode: 404, body: Stream.empty());

ModelFetchResponse noNetwork(Uri uri, int start, Uint8List bytes) =>
    throw const SocketException('Failed host lookup');

ModelFetchResponse wrongBytes(Uri uri, int start, Uint8List bytes) =>
    sendAll(uri, 0, Uint8List(bytes.length));

List<List<int>> _chunks(Uint8List bytes, int start) => [
  for (var i = start; i < bytes.length; i += 500)
    bytes.sublist(i, i + 500 > bytes.length ? bytes.length : i + 500),
];

/// A fetcher that answers from [fakePacks] through [answer] and records
/// every request.
class FakeFetcher extends ModelFetcher implements ModelRangeFetcher {
  FakeFetcher([this.answer = sendAll]);

  FakeAnswer answer;
  final List<(Uri uri, int start)> requests = [];

  @override
  Future<ModelFetchResponse> get(Uri uri) => getFrom(uri, 0);

  @override
  Future<ModelFetchResponse> getFrom(Uri uri, int start) async {
    requests.add((uri, start));
    final name = uri.pathSegments.last;
    final model = fakePacks.values
        .expand((m) => m)
        .firstWhere((m) => m.name == name);
    return answer(uri, start, model.bytes);
  }
}

/// A [ModelService] over [fakePacks] that stores in [support].
ModelService fakeModelService(
  Directory support,
  FakeFetcher fetcher, {
  Duration timeout = const Duration(seconds: 5),
}) => ModelService(
  fetcher: fetcher,
  supportDirectory: () async => support,
  debugProvider: (pack, f, directory) => _FakeProvider(
    ModelManifest(
      package: fakePacks[pack]!.first.package,
      modelsClass: 'FakeModels',
      bundledDirectory: 'assets/none',
      files: [for (final m in fakePacks[pack]!) m.entry],
      usage: const ModelUsage(triggers: [], baseFiles: []),
    ),
    fetcher: f,
    cacheDirectory: directory,
    timeout: timeout,
  ),
);
