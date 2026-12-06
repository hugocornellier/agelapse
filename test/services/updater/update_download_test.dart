import 'dart:async';
import 'dart:io';

import 'package:agelapse/services/updater/update_check.dart';
import 'package:agelapse/services/updater/update_download.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// A small fake release host on 127.0.0.1.
class _Host {
  _Host._(this.server);

  final HttpServer server;
  FutureOr<void> Function(HttpRequest r)? handler;
  final paths = <String>[];

  static Future<_Host> start() async {
    final h = _Host._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    h.server.listen((r) async {
      h.paths.add(r.uri.path);
      try {
        await h.handler!(r);
      } catch (_) {}
    });
    return h;
  }

  String get origin => 'http://127.0.0.1:${server.port}';
  UpdateEndpoint get endpoint => UpdateEndpoint.fromOverride(origin);
}

final _payload = List<int>.generate(300 * 1024, (i) => (i * 31 + 7) & 0xff);
final _payloadSha = sha256.convert(_payload).toString();

void main() {
  late _Host host;
  late Directory dir;

  setUp(() async {
    host = await _Host.start();
    dir = await Directory.systemTemp.createTemp('agelapse-dl-test-');
  });

  tearDown(() async {
    await host.server.close(force: true);
    if (dir.existsSync()) await dir.delete(recursive: true);
  });

  ReleaseAsset asset({String? sha, int? size, String path = '/dl/a.exe'}) =>
      ReleaseAsset(
        name: 'agelapse-windows-9.9.9-x64.exe',
        url: '${host.origin}$path',
        size: size ?? _payload.length,
        sha256: sha ?? _payloadSha,
      );

  void servePayload({int? declared, List<int>? body}) {
    host.handler = (r) async {
      final b = body ?? _payload;
      r.response.contentLength = declared ?? b.length;
      r.response.add(b);
      await r.response.close();
    };
  }

  List<String> leftovers() =>
      dir.listSync().map((e) => e.uri.pathSegments.last).toList();

  Future<File> download(
    ReleaseAsset a, {
    CancelToken? cancel,
    void Function(int, int)? onProgress,
    Duration idle = const Duration(seconds: 5),
  }) => downloadVerifiedAsset(
    asset: a,
    endpoint: host.endpoint,
    dir: dir,
    userAgent: 'AgeLapse/2.8.0',
    cancel: cancel,
    onProgress: onProgress,
    connectTimeout: const Duration(seconds: 3),
    idleTimeout: idle,
  );

  Matcher failsWith(String text) => throwsA(
    isA<UpdateFailure>().having((f) => f.message, 'message', contains(text)),
  );

  test('a good download is verified and kept under its own name', () async {
    servePayload();
    var last = 0;
    final file = await download(
      asset(),
      onProgress: (got, total) => last = got,
    );
    expect(file.path, endsWith('agelapse-windows-9.9.9-x64.exe'));
    expect(await file.readAsBytes(), _payload);
    expect(last, _payload.length);
    expect(leftovers(), ['agelapse-windows-9.9.9-x64.exe']);
  });

  test('a wrong digest is refused and the file deleted', () async {
    servePayload();
    await expectLater(
      download(asset(sha: 'b' * 64)),
      failsWith('integrity check'),
    );
    expect(leftovers(), isEmpty);
  });

  test('a tampered body of the right size is refused', () async {
    final tampered = List<int>.of(_payload)..[1000] ^= 0xff;
    servePayload(body: tampered);
    await expectLater(download(asset()), failsWith('integrity check'));
    expect(leftovers(), isEmpty);
  });

  test('a declared size that differs from the release is refused', () async {
    servePayload(body: _payload.sublist(0, 1000));
    await expectLater(download(asset()), failsWith('size does not match'));
    expect(leftovers(), isEmpty);
  });

  test('a body longer than the release size is refused', () async {
    host.handler = (r) async {
      r.response.bufferOutput = false;
      r.response.headers.chunkedTransferEncoding = true;
      r.response.add(_payload);
      r.response.add(const [1, 2, 3]);
      await r.response.close();
    };
    await expectLater(download(asset()), failsWith('larger than expected'));
    expect(leftovers(), isEmpty);
  });

  test('the server dying mid-download leaves nothing behind', () async {
    final raw = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(raw.close);
    raw.listen((sock) {
      sock.write(
        'HTTP/1.1 200 OK\r\nContent-Length: ${_payload.length}\r\n\r\n',
      );
      sock.add(_payload.sublist(0, 50 * 1024));
      sock.flush().then((_) => sock.destroy());
    });
    final a = ReleaseAsset(
      name: 'agelapse-windows-9.9.9-x64.exe',
      url: 'http://127.0.0.1:${raw.port}/dl/a.exe',
      size: _payload.length,
      sha256: _payloadSha,
    );
    await expectLater(
      downloadVerifiedAsset(
        asset: a,
        endpoint: UpdateEndpoint.fromOverride('http://127.0.0.1:${raw.port}'),
        dir: dir,
        userAgent: 'AgeLapse/2.8.0',
        connectTimeout: const Duration(seconds: 3),
        idleTimeout: const Duration(seconds: 5),
      ),
      throwsA(isA<UpdateFailure>()),
    );
    expect(leftovers(), isEmpty);
  });

  test('a stalled download times out and leaves nothing behind', () async {
    host.handler = (r) async {
      r.response.contentLength = _payload.length;
      r.response.add(_payload.sublist(0, 1024));
      await r.response.flush();
      await Future<void>.delayed(const Duration(seconds: 10));
    };
    await expectLater(
      download(asset(), idle: const Duration(seconds: 1)),
      failsWith('stalled'),
    );
    expect(leftovers(), isEmpty);
  });

  test('redirects on the same origin are followed', () async {
    host.handler = (r) async {
      if (r.uri.path == '/dl/a.exe') {
        r.response.statusCode = 302;
        r.response.headers.set(HttpHeaders.locationHeader, '/blob/a');
        await r.response.close();
        return;
      }
      r.response.contentLength = _payload.length;
      r.response.add(_payload);
      await r.response.close();
    };
    final file = await download(asset());
    expect(await file.length(), _payload.length);
    expect(host.paths, ['/dl/a.exe', '/blob/a']);
  });

  test('a redirect to another host is refused without fetching it', () async {
    host.handler = (r) async {
      r.response.statusCode = 302;
      r.response.headers.set(
        HttpHeaders.locationHeader,
        'https://evil.example/a.exe',
      );
      await r.response.close();
    };
    await expectLater(download(asset()), failsWith('redirected somewhere'));
    expect(host.paths, ['/dl/a.exe']);
    expect(leftovers(), isEmpty);
  });

  test('a redirect loop stops', () async {
    host.handler = (r) async {
      r.response.statusCode = 302;
      r.response.headers.set(HttpHeaders.locationHeader, '/dl/a.exe');
      await r.response.close();
    };
    await expectLater(download(asset()), failsWith('too many times'));
    expect(host.paths.length, 6);
  });

  test('a URL outside the allowed hosts is never requested', () async {
    final a = ReleaseAsset(
      name: 'agelapse-windows-9.9.9-x64.exe',
      url: 'http://127.0.0.2:${host.server.port}/dl/a.exe',
      size: _payload.length,
      sha256: _payloadSha,
    );
    await expectLater(
      downloadVerifiedAsset(
        asset: a,
        endpoint: host.endpoint,
        dir: dir,
        userAgent: 'AgeLapse/2.8.0',
      ),
      throwsA(isA<UpdateFailure>()),
    );
    expect(host.paths, isEmpty);
  });

  test('an asset name with a path in it is refused', () async {
    servePayload();
    for (final name in ['../x.exe', r'..\x.exe', 'a/b.exe', '.hidden']) {
      final a = ReleaseAsset(
        name: name,
        url: '${host.origin}/dl/a.exe',
        size: _payload.length,
        sha256: _payloadSha,
      );
      await expectLater(
        downloadVerifiedAsset(
          asset: a,
          endpoint: host.endpoint,
          dir: dir,
          userAgent: 'AgeLapse/2.8.0',
        ),
        throwsA(isA<UpdateFailure>()),
        reason: name,
      );
    }
    expect(host.paths, isEmpty);
  });

  test('server errors are reported plainly', () async {
    host.handler = (r) async {
      r.response.statusCode = 404;
      await r.response.close();
    };
    await expectLater(download(asset()), failsWith('server said 404'));
    expect(leftovers(), isEmpty);
  });

  test('cancel stops the download and leaves nothing behind', () async {
    final token = CancelToken();
    host.handler = (r) async {
      r.response.bufferOutput = false;
      r.response.contentLength = _payload.length;
      r.response.add(_payload.sublist(0, 4096));
      await r.response.flush();
      await Future<void>.delayed(const Duration(seconds: 10));
    };
    final future = download(
      asset(),
      cancel: token,
      onProgress: (got, _) {
        if (got > 0) token.cancel();
      },
    );
    final sw = Stopwatch()..start();
    await expectLater(future, throwsA(isA<UpdateCancelled>()));
    expect(sw.elapsed, lessThan(const Duration(seconds: 4)), reason: 'prompt');
    expect(leftovers(), isEmpty);
  });

  test('df output parsing', () {
    const out =
        'Filesystem     1024-blocks      Used Available Capacity Mounted on\n'
        '/dev/disk3s1     971350180 900000000  50000000    95% /\n';
    expect(parseDfAvailableBytes(out), 50000000 * 1024);
    const spaced =
        'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
        'map auto_home 0 0 0 100% /System/Volumes/Data/home\n';
    expect(parseDfAvailableBytes(spaced), 0);
    expect(parseDfAvailableBytes(''), isNull);
    expect(parseDfAvailableBytes('header only'), isNull);
  });

  test('free space is readable for the temp folder', () async {
    final free = await freeBytesAt(Directory.systemTemp.path);
    expect(free, isNotNull);
    expect(free, greaterThan(0));
  });

  test('ensureFreeSpace refuses when the disk is too small', () async {
    await ensureFreeSpace(Directory.systemTemp.path, 1);
    await expectLater(
      ensureFreeSpace(Directory.systemTemp.path, 1 << 62),
      throwsA(isA<UpdateFailure>()),
    );
  });
}
