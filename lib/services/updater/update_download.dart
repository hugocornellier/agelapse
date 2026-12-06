import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'update_check.dart';

/// A failure the banner can show as is: short, plain, and safe to log.
class UpdateFailure implements Exception {
  const UpdateFailure(
    this.message, {
    this.offerReleasePage = true,
    this.openReleasePageNow = false,
  });

  final String message;
  final bool offerReleasePage;

  /// Open the release page at once (this install cannot update itself here).
  final bool openReleasePageNow;

  @override
  String toString() => message;
}

/// Thrown when the user pressed Cancel.
class UpdateCancelled implements Exception {
  const UpdateCancelled();

  @override
  String toString() => 'Update cancelled';
}

class CancelToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final l in List.of(_listeners)) {
      try {
        l();
      } catch (_) {}
    }
  }

  void onCancel(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }

  void throwIfCancelled() {
    if (_cancelled) throw const UpdateCancelled();
  }
}

/// Downloads [asset] into [dir], streaming to disk, and keeps it only when
/// its size and SHA-256 match what the release API published. On any problem
/// the partial file is deleted and an [UpdateFailure] or [UpdateCancelled] is
/// thrown, so a file that is returned is always the verified one.
Future<File> downloadVerifiedAsset({
  required ReleaseAsset asset,
  required UpdateEndpoint endpoint,
  required Directory dir,
  required String userAgent,
  void Function(int received, int total)? onProgress,
  CancelToken? cancel,
  HttpClient Function()? clientFactory,
  Duration connectTimeout = const Duration(seconds: 15),
  Duration idleTimeout = const Duration(seconds: 30),
  int maxRedirects = 5,
}) async {
  if (asset.name.contains('/') ||
      asset.name.contains(r'\') ||
      asset.name.startsWith('.')) {
    throw const UpdateFailure('The update file name is not valid.');
  }
  var uri = Uri.tryParse(asset.url);
  if (uri == null || !endpoint.allowsDownload(uri)) {
    throw const UpdateFailure('The update is not hosted where expected.');
  }

  await dir.create(recursive: true);
  final part = File(p.join(dir.path, '${asset.name}.part'));
  final done = File(p.join(dir.path, asset.name));
  final client = (clientFactory ?? HttpClient.new)();
  client.connectionTimeout = connectTimeout;
  client.userAgent = userAgent;
  cancel?.onCancel(() => client.close(force: true));

  IOSink? sink;
  try {
    cancel?.throwIfCancelled();
    HttpClientResponse? response;
    for (var hop = 0; hop <= maxRedirects; hop++) {
      final request = await client.getUrl(uri!).timeout(idleTimeout);
      request.followRedirects = false;
      final r = await request.close().timeout(idleTimeout);
      if (r.isRedirect || (r.statusCode >= 300 && r.statusCode < 400)) {
        final location = r.headers.value(HttpHeaders.locationHeader);
        await r.drain<void>().catchError((_) {});
        if (location == null) {
          throw const UpdateFailure('The download server sent a bad reply.');
        }
        final next = uri.resolve(location);
        if (!endpoint.allowsDownload(next)) {
          throw const UpdateFailure(
            'The download was redirected somewhere unexpected.',
          );
        }
        uri = next;
        continue;
      }
      response = r;
      break;
    }
    if (response == null) {
      throw const UpdateFailure('The download was redirected too many times.');
    }
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>().catchError((_) {});
      throw UpdateFailure(
        'The download failed (server said ${response.statusCode}).',
      );
    }
    if (response.contentLength >= 0 && response.contentLength != asset.size) {
      await response.drain<void>().catchError((_) {});
      throw const UpdateFailure('The download size does not match.');
    }

    final digestSink = _DigestSink();
    final hasher = sha256.startChunkedConversion(digestSink);
    sink = part.openWrite();
    var received = 0;
    onProgress?.call(0, asset.size);
    await for (final chunk in response.timeout(idleTimeout)) {
      cancel?.throwIfCancelled();
      received += chunk.length;
      if (received > asset.size) {
        throw const UpdateFailure('The download is larger than expected.');
      }
      hasher.add(chunk);
      sink.add(chunk);
      onProgress?.call(received, asset.size);
    }
    await sink.flush();
    await sink.close();
    sink = null;
    hasher.close();
    cancel?.throwIfCancelled();
    if (received != asset.size) {
      throw const UpdateFailure('The download ended early.');
    }
    if (digestSink.value?.toString() != asset.sha256) {
      throw const UpdateFailure(
        'The downloaded update failed its integrity check and was deleted.',
      );
    }
    if (done.existsSync()) await done.delete();
    return await part.rename(done.path);
  } catch (e) {
    await _discard(sink, part);
    // A cancel closes the connection, which can surface as any error.
    if (cancel?.isCancelled ?? false) throw const UpdateCancelled();
    if (e is UpdateFailure || e is UpdateCancelled) rethrow;
    if (e is TimeoutException) {
      throw const UpdateFailure('The download stalled. Check your connection.');
    }
    throw const UpdateFailure(
      'The download failed. Check your connection and try again.',
    );
  } finally {
    client.close(force: true);
  }
}

Future<void> _discard(IOSink? sink, File part) async {
  try {
    await sink?.close();
  } catch (_) {}
  try {
    if (part.existsSync()) await part.delete();
  } catch (_) {}
}

class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

/// Free bytes on the volume holding [path], or null when unknown.
Future<int?> freeBytesAt(String path) async {
  try {
    if (Platform.isWindows) return _windowsFreeBytes(path);
    final result = await Process.run('df', [
      '-Pk',
      path,
    ]).timeout(const Duration(seconds: 5));
    if (result.exitCode != 0) return null;
    return parseDfAvailableBytes(result.stdout.toString());
  } catch (_) {
    return null;
  }
}

/// Parses `df -Pk` output into available bytes.
int? parseDfAvailableBytes(String output) {
  final lines = output.trim().split('\n');
  if (lines.length < 2) return null;
  // `df -P` prints one line per file system; the field before the
  // "Capacity" percentage is the available KiB (a file system name may hold
  // spaces, so count from the percentage, not from the left).
  final cols = lines.last.trim().split(RegExp(r'\s+'));
  final pct = cols.indexWhere((c) => RegExp(r'^\d+%$').hasMatch(c));
  if (pct < 1) return null;
  final kib = int.tryParse(cols[pct - 1]);
  return kib == null ? null : kib * 1024;
}

typedef _GetDiskFreeSpaceExNative =
    Int32 Function(
      Pointer<Utf16> dir,
      Pointer<Uint64> freeToCaller,
      Pointer<Uint64> total,
      Pointer<Uint64> totalFree,
    );
typedef _GetDiskFreeSpaceExDart =
    int Function(
      Pointer<Utf16> dir,
      Pointer<Uint64> freeToCaller,
      Pointer<Uint64> total,
      Pointer<Uint64> totalFree,
    );

int? _windowsFreeBytes(String path) {
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final fn = kernel32
      .lookupFunction<_GetDiskFreeSpaceExNative, _GetDiskFreeSpaceExDart>(
        'GetDiskFreeSpaceExW',
      );
  final dir = path.toNativeUtf16();
  final free = calloc<Uint64>();
  try {
    final ok = fn(dir, free, nullptr, nullptr);
    return ok == 0 ? null : free.value;
  } finally {
    calloc.free(dir);
    calloc.free(free);
  }
}

/// Throws when [path]'s volume is known to have less than [needed] bytes free.
/// An unknown amount is allowed through: the write itself will then fail
/// cleanly if the disk fills.
Future<void> ensureFreeSpace(String path, int needed) async {
  final free = await freeBytesAt(path);
  if (free != null && free < needed) {
    final mb = (needed / (1024 * 1024)).ceil();
    throw UpdateFailure('Not enough free disk space. The update needs $mb MB.');
  }
}

/// Checks [file]'s SHA-256 again, from what is on disk now, right before it
/// is used. Throws an [UpdateFailure] when it no longer matches.
Future<void> verifyFileSha256(File file, String expected) async {
  String? actual;
  try {
    actual = (await sha256.bind(file.openRead()).first).toString();
  } catch (_) {}
  if (actual == null || actual != expected.toLowerCase()) {
    throw const UpdateFailure(
      'The downloaded update changed on disk before it could be used. '
      'AgeLapse was not changed.',
    );
  }
}
