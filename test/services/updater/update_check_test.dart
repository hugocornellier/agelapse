import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agelapse/services/updater/install_kind.dart';
import 'package:agelapse/services/updater/update_check.dart';
import 'package:agelapse/services/updater/update_version.dart';
import 'package:flutter_test/flutter_test.dart';

const _sha = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

Map<String, Object?> releaseJson({
  String tag = 'agelapse-v2.9.0',
  bool draft = false,
  bool prerelease = false,
  String html =
      'https://github.com/hugocornellier/agelapse/releases/tag/agelapse-v2.9.0',
  List<Map<String, Object?>>? assets,
}) => {
  'tag_name': tag,
  'html_url': html,
  'draft': draft,
  'prerelease': prerelease,
  'assets':
      assets ??
      [
        {
          'name': 'agelapse-windows-2.9.0-x64.exe',
          'size': 1000,
          'digest': 'sha256:$_sha',
          'browser_download_url':
              'https://github.com/hugocornellier/agelapse/releases/download/agelapse-v2.9.0/agelapse-windows-2.9.0-x64.exe',
        },
        {
          'name': 'agelapse-linux-2.9.0-x64.deb',
          'size': 2000,
          'digest': 'sha256:${_sha.toUpperCase()}',
          'browser_download_url':
              'https://github.com/hugocornellier/agelapse/releases/download/agelapse-v2.9.0/agelapse-linux-2.9.0-x64.deb',
        },
        {
          // No digest: never usable for an in-place update.
          'name': 'agelapse-linux-2.9.0-x64-bundle.tar.gz',
          'size': 3000,
          'browser_download_url':
              'https://github.com/hugocornellier/agelapse/releases/download/agelapse-v2.9.0/agelapse-linux-2.9.0-x64-bundle.tar.gz',
        },
      ],
};

/// A local HTTP server whose handler decides each reply. Counts requests and
/// keeps the last request's headers.
class _Server {
  _Server._(this._server);

  final HttpServer _server;
  int requests = 0;
  HttpHeaders? lastHeaders;

  static Future<_Server> start(
    FutureOr<void> Function(HttpRequest r) handler,
  ) async {
    final s = _Server._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    s._server.listen((r) async {
      s.requests++;
      s.lastHeaders = r.headers;
      try {
        await handler(r);
      } catch (_) {}
    });
    return s;
  }

  UpdateEndpoint get endpoint =>
      UpdateEndpoint.fromOverride('http://127.0.0.1:${_server.port}');

  Future<void> close() => _server.close(force: true);
}

const _fast = CheckLimits(
  connectTimeout: Duration(seconds: 2),
  totalTimeout: Duration(seconds: 3),
  maxBodyBytes: 64 * 1024,
);

void main() {
  final github = UpdateEndpoint.fromOverride('');

  group('parseLatestRelease', () {
    test('reads version, page and digested assets', () {
      final info = parseLatestRelease(jsonEncode(releaseJson()), github)!;
      expect(info.version, const AppVersion(2, 9, 0));
      expect(info.pageUrl, endsWith('/releases/tag/agelapse-v2.9.0'));
      expect(info.assets.map((a) => a.name), [
        'agelapse-windows-2.9.0-x64.exe',
        'agelapse-linux-2.9.0-x64.deb',
      ]);
      expect(info.assets[1].sha256, _sha);
    });

    test('drafts, pre-releases and odd tags are never updates', () {
      expect(
        parseLatestRelease(jsonEncode(releaseJson(draft: true)), github),
        isNull,
      );
      expect(
        parseLatestRelease(jsonEncode(releaseJson(prerelease: true)), github),
        isNull,
      );
      for (final tag in ['agelapse-v3.0.0-beta', 'nightly', '3.0']) {
        expect(
          parseLatestRelease(jsonEncode(releaseJson(tag: tag)), github),
          isNull,
          reason: tag,
        );
      }
    });

    test('junk is rejected', () {
      for (final body in ['', 'null', '[]', '{', '<html>', '{"tag_name": 5}']) {
        expect(parseLatestRelease(body, github), isNull, reason: body);
      }
    });

    test('a page outside our releases falls back to the fixed page', () {
      final info = parseLatestRelease(
        jsonEncode(releaseJson(html: 'https://evil.example/agelapse')),
        github,
      )!;
      expect(info.pageUrl, kReleasesPageUrl);
    });

    test('picks the asset for each install kind, only with a digest', () {
      final info = parseLatestRelease(jsonEncode(releaseJson()), github)!;
      expect(
        info.assetFor(InstallKind.windowsInstaller, github)?.name,
        'agelapse-windows-2.9.0-x64.exe',
      );
      expect(
        info.assetFor(InstallKind.linuxDeb, github)?.name,
        'agelapse-linux-2.9.0-x64.deb',
      );
      expect(info.assetFor(InstallKind.linuxBundle, github), isNull);
      expect(info.assetFor(InstallKind.releasePage, github), isNull);
    });

    test('an asset hosted elsewhere is not used', () {
      final info = parseLatestRelease(
        jsonEncode(
          releaseJson(
            assets: [
              {
                'name': 'agelapse-windows-2.9.0-x64.exe',
                'size': 1,
                'digest': 'sha256:$_sha',
                'browser_download_url': 'https://evil.example/a.exe',
              },
            ],
          ),
        ),
        github,
      )!;
      expect(info.assetFor(InstallKind.windowsInstaller, github), isNull);
    });

    test('round-trips through the stored JSON', () {
      final info = parseLatestRelease(jsonEncode(releaseJson()), github)!;
      final back = ReleaseInfo.fromJson(jsonDecode(jsonEncode(info.toJson())))!;
      expect(back.version, info.version);
      expect(back.pageUrl, info.pageUrl);
      expect(back.assets.length, 2);
      expect(ReleaseInfo.fromJson('junk'), isNull);
      expect(ReleaseInfo.fromJson({'version': 'x'}), isNull);
    });
  });

  group('UpdateEndpoint', () {
    test('the real endpoint is GitHub over HTTPS', () {
      expect(
        github.apiUri.toString(),
        'https://api.github.com/repos/hugocornellier/agelapse/releases/latest',
      );
      expect(github.isTestOverride, isFalse);
    });

    test('this test binary was not built with the override', () {
      expect(kUpdateTestBaseUrl, isEmpty);
      expect(UpdateEndpoint.current().isTestOverride, isFalse);
    });

    test('the override accepts only an http 127.0.0.1 origin', () {
      expect(
        UpdateEndpoint.parseTestOrigin('http://127.0.0.1:8080'),
        isNotNull,
      );
      expect(
        UpdateEndpoint.parseTestOrigin('http://127.0.0.1:8080/'),
        isNotNull,
      );
      for (final bad in [
        'https://127.0.0.1:8080',
        'http://localhost:8080',
        'http://10.0.0.1:8080',
        'http://127.0.0.1',
        'http://127.0.0.1:8080/x',
        'http://u:p@127.0.0.1:8080',
        'http://127.0.0.1:8080?q=1',
        'https://api.github.com',
        'garbage',
      ]) {
        expect(UpdateEndpoint.parseTestOrigin(bad), isNull, reason: bad);
        expect(UpdateEndpoint.fromOverride(bad).isTestOverride, isFalse);
      }
    });

    test('downloads are limited to GitHub release hosts over HTTPS', () {
      for (final ok in [
        'https://github.com/hugocornellier/agelapse/releases/download/x/y',
        'https://objects.githubusercontent.com/a',
        'https://release-assets.githubusercontent.com/a',
      ]) {
        expect(github.allowsDownload(Uri.parse(ok)), isTrue, reason: ok);
      }
      for (final bad in [
        'http://github.com/x',
        'https://github.com:8443/x',
        'https://evil.example/x',
        'https://github.com.evil.example/x',
        'https://user@github.com/x',
        'http://127.0.0.1:1/x',
      ]) {
        expect(github.allowsDownload(Uri.parse(bad)), isFalse, reason: bad);
      }
    });
  });

  group('fetchLatestRelease offline and hostile cases (all silent, null)', () {
    test('a valid reply is read, with only a generic User-Agent', () async {
      final s = await _Server.start((r) async {
        r.response.headers.contentType = ContentType.json;
        r.response.write(jsonEncode(releaseJson()));
        await r.response.close();
      });
      addTearDown(s.close);
      final info = await fetchLatestRelease(
        endpoint: s.endpoint,
        userAgent: 'AgeLapse/2.8.0',
        limits: _fast,
      );
      expect(info?.version, const AppVersion(2, 9, 0));
      expect(s.requests, 1);
      expect(
        s.lastHeaders!.value(HttpHeaders.userAgentHeader),
        'AgeLapse/2.8.0',
      );
      expect(s.lastHeaders!.value(HttpHeaders.cookieHeader), isNull);
      expect(s.lastHeaders!.value(HttpHeaders.authorizationHeader), isNull);
    });

    test('closed port', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();
      final sw = Stopwatch()..start();
      final info = await fetchLatestRelease(
        endpoint: UpdateEndpoint.fromOverride('http://127.0.0.1:$port'),
        userAgent: 'AgeLapse/2.8.0',
        limits: _fast,
      );
      expect(info, isNull);
      expect(sw.elapsed, lessThan(const Duration(seconds: 4)));
    });

    test(
      'a host that accepts but never answers hits the total timeout',
      () async {
        final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final held = <Socket>[];
        silent.listen(held.add);
        addTearDown(() async {
          for (final s in held) {
            s.destroy();
          }
          await silent.close();
        });
        final sw = Stopwatch()..start();
        final info = await fetchLatestRelease(
          endpoint: UpdateEndpoint.fromOverride(
            'http://127.0.0.1:${silent.port}',
          ),
          userAgent: 'AgeLapse/2.8.0',
          limits: _fast,
        );
        expect(info, isNull);
        expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
        expect(held.length, 1, reason: 'no retries');
      },
    );

    test('the real HTTPS endpoint with a server that never answers', () async {
      final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final held = <Socket>[];
      silent.listen(held.add);
      addTearDown(() async {
        for (final s in held) {
          s.destroy();
        }
        await silent.close();
      });
      final info = await fetchLatestRelease(
        endpoint: github,
        userAgent: 'AgeLapse/2.8.0',
        limits: _fast,
        clientFactory: () => HttpClient()
          ..connectionFactory = (uri, proxyHost, proxyPort) =>
              Socket.startConnect(InternetAddress.loopbackIPv4, silent.port),
      );
      expect(info, isNull);
      expect(held.length, 1);
    });

    test('DNS failure', () async {
      final sw = Stopwatch()..start();
      final info = await fetchLatestRelease(
        endpoint: github,
        userAgent: 'AgeLapse/2.8.0',
        limits: _fast,
        clientFactory: () =>
            HttpClient()
              ..connectionFactory = (uri, proxyHost, proxyPort) =>
                  Socket.startConnect('agelapse-update-check.invalid', 443),
      );
      expect(info, isNull);
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('junk bodies', () async {
      for (final body in [
        'not json',
        '{"tag_name":',
        '\u0000\u0001',
        '[1,2]',
      ]) {
        final s = await _Server.start((r) async {
          r.response.write(body);
          await r.response.close();
        });
        final info = await fetchLatestRelease(
          endpoint: s.endpoint,
          userAgent: 'AgeLapse/2.8.0',
          limits: _fast,
        );
        await s.close();
        expect(info, isNull, reason: body);
      }
    });

    test('invalid UTF-8 body', () async {
      final s = await _Server.start((r) async {
        r.response.add([0x7b, 0xff, 0xfe, 0x7d]);
        await r.response.close();
      });
      addTearDown(s.close);
      expect(
        await fetchLatestRelease(
          endpoint: s.endpoint,
          userAgent: 'AgeLapse/2.8.0',
          limits: _fast,
        ),
        isNull,
      );
    });

    test('oversize body, with and without a Content-Length', () async {
      for (final declared in [true, false]) {
        final s = await _Server.start((r) async {
          final big = List<int>.filled(200 * 1024, 0x20);
          if (declared) {
            r.response.contentLength = big.length;
          } else {
            r.response.bufferOutput = false;
          }
          r.response.add(big);
          await r.response.close();
        });
        final info = await fetchLatestRelease(
          endpoint: s.endpoint,
          userAgent: 'AgeLapse/2.8.0',
          limits: _fast,
        );
        await s.close();
        expect(info, isNull, reason: 'declared=$declared');
      }
    });

    test('a body that drips forever hits the total timeout', () async {
      final s = await _Server.start((r) async {
        r.response.bufferOutput = false;
        r.response.headers.chunkedTransferEncoding = true;
        for (var i = 0; i < 100; i++) {
          r.response.write(' ');
          await r.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        await r.response.close();
      });
      addTearDown(s.close);
      final sw = Stopwatch()..start();
      final info = await fetchLatestRelease(
        endpoint: s.endpoint,
        userAgent: 'AgeLapse/2.8.0',
        limits: _fast,
      );
      expect(info, isNull);
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('server errors and redirects are not followed or retried', () async {
      for (final status in [301, 302, 403, 404, 500, 503]) {
        final s = await _Server.start((r) async {
          r.response.statusCode = status;
          if (status < 400) {
            r.response.headers.set(
              HttpHeaders.locationHeader,
              'https://evil.example/',
            );
          }
          r.response.write(jsonEncode(releaseJson()));
          await r.response.close();
        });
        final info = await fetchLatestRelease(
          endpoint: s.endpoint,
          userAgent: 'AgeLapse/2.8.0',
          limits: _fast,
        );
        expect(info, isNull, reason: '$status');
        expect(s.requests, 1, reason: '$status');
        await s.close();
      }
    });

    test('a connection dropped mid-reply', () async {
      final raw = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      raw.listen((sock) {
        sock.write(
          'HTTP/1.1 200 OK\r\nContent-Length: 5000\r\n\r\n{"tag_name":"agelapse-v9',
        );
        sock.flush().then((_) => sock.destroy());
      });
      addTearDown(raw.close);
      expect(
        await fetchLatestRelease(
          endpoint: UpdateEndpoint.fromOverride('http://127.0.0.1:${raw.port}'),
          userAgent: 'AgeLapse/2.8.0',
          limits: _fast,
        ),
        isNull,
      );
    });
  });
}
