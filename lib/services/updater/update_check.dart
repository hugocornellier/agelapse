import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'install_kind.dart';
import 'update_version.dart';

/// Compile-time only test override for the GitHub endpoints. It is read with
/// `String.fromEnvironment`, so it exists only in a binary built with
/// `--dart-define=AGELAPSE_UPDATE_TEST_BASE_URL=...`. No environment
/// variable, file or setting can turn it on in a shipped build, and it only
/// accepts a plain-http origin on 127.0.0.1.
const String kUpdateTestBaseUrl = String.fromEnvironment(
  'AGELAPSE_UPDATE_TEST_BASE_URL',
);

const String kReleasesPageUrl =
    'https://github.com/hugocornellier/agelapse/releases/latest';
const String _repoPath = '/repos/hugocornellier/agelapse/releases/latest';
const String _releasePagePrefix =
    'https://github.com/hugocornellier/agelapse/releases/';

/// Hosts a release download may come from or redirect to.
const Set<String> kAllowedDownloadHosts = {
  'github.com',
  'objects.githubusercontent.com',
  'release-assets.githubusercontent.com',
  'github-releases.githubusercontent.com',
};

/// Where the check and the downloads go, and which URLs are acceptable.
class UpdateEndpoint {
  const UpdateEndpoint._(this.apiUri, this._testOrigin);

  final Uri apiUri;
  final Uri? _testOrigin;

  bool get isTestOverride => _testOrigin != null;

  /// The real GitHub endpoint, or the compile-time test origin when (and only
  /// when) it is a valid `http://127.0.0.1:<port>` origin.
  factory UpdateEndpoint.current() =>
      UpdateEndpoint.fromOverride(kUpdateTestBaseUrl);

  factory UpdateEndpoint.fromOverride(String override) {
    final origin = parseTestOrigin(override);
    if (origin != null) {
      return UpdateEndpoint._(origin.replace(path: _repoPath), origin);
    }
    return UpdateEndpoint._(
      Uri.parse('https://api.github.com$_repoPath'),
      null,
    );
  }

  /// Accepts only `http://127.0.0.1:<port>` (no path, no user info).
  static Uri? parseTestOrigin(String raw) {
    if (raw.isEmpty) return null;
    final uri = Uri.tryParse(raw);
    if (uri == null) return null;
    if (uri.scheme != 'http' || uri.host != '127.0.0.1') return null;
    if (!uri.hasPort || uri.userInfo.isNotEmpty) return null;
    if (uri.path.isNotEmpty && uri.path != '/') return null;
    if (uri.hasQuery || uri.hasFragment) return null;
    return Uri(scheme: 'http', host: '127.0.0.1', port: uri.port);
  }

  /// Whether a download (or any redirect hop of it) may fetch [uri].
  bool allowsDownload(Uri uri) {
    final test = _testOrigin;
    if (test != null) {
      return uri.scheme == 'http' &&
          uri.host == test.host &&
          uri.port == test.port &&
          uri.userInfo.isEmpty;
    }
    return uri.scheme == 'https' &&
        (uri.port == 443) &&
        uri.userInfo.isEmpty &&
        kAllowedDownloadHosts.contains(uri.host.toLowerCase());
  }

  /// The release page to open, falling back to the fixed "latest" page for
  /// anything that is not one of our GitHub release pages.
  String safeReleasePage(String? candidate) {
    if (candidate != null &&
        candidate.startsWith(_releasePagePrefix) &&
        !candidate.contains('..') &&
        Uri.tryParse(candidate) != null) {
      return candidate;
    }
    return kReleasesPageUrl;
  }
}

class ReleaseAsset {
  const ReleaseAsset({
    required this.name,
    required this.url,
    required this.size,
    required this.sha256,
  });

  final String name;
  final String url;
  final int size;

  /// Lower-case hex SHA-256 from the API's `digest` field.
  final String sha256;

  Map<String, Object> toJson() => {
    'name': name,
    'url': url,
    'size': size,
    'sha256': sha256,
  };

  static ReleaseAsset? fromJson(Object? json) {
    if (json is! Map) return null;
    final name = json['name'];
    final url = json['url'];
    final size = json['size'];
    final sha = json['sha256'];
    if (name is! String || url is! String || size is! int || sha is! String) {
      return null;
    }
    if (!_isSha256(sha) || size <= 0) return null;
    return ReleaseAsset(name: name, url: url, size: size, sha256: sha);
  }
}

class ReleaseInfo {
  const ReleaseInfo({
    required this.version,
    required this.pageUrl,
    required this.assets,
  });

  final AppVersion version;
  final String pageUrl;
  final List<ReleaseAsset> assets;

  /// The asset an in-place update of [kind] would install, or null when the
  /// release does not carry a usable one (then only "Download" is offered).
  ReleaseAsset? assetFor(InstallKind kind, UpdateEndpoint endpoint) {
    final name = expectedAssetName(kind, version);
    if (name == null) return null;
    for (final a in assets) {
      if (a.name != name) continue;
      final uri = Uri.tryParse(a.url);
      if (uri == null || !endpoint.allowsDownload(uri)) return null;
      return a;
    }
    return null;
  }

  Map<String, Object> toJson() => {
    'version': version.toString(),
    'page': pageUrl,
    'assets': [for (final a in assets) a.toJson()],
  };

  static ReleaseInfo? fromJson(Object? json) {
    if (json is! Map) return null;
    final v = AppVersion.tryParse(json['version'] as String?);
    final page = json['page'];
    final rawAssets = json['assets'];
    if (v == null || page is! String || rawAssets is! List) return null;
    return ReleaseInfo(
      version: v,
      pageUrl: page,
      assets: [for (final a in rawAssets) ?ReleaseAsset.fromJson(a)],
    );
  }
}

/// The asset names desktop-release.yml publishes.
String? expectedAssetName(InstallKind kind, AppVersion v) {
  switch (kind) {
    case InstallKind.windowsInstaller:
      return 'agelapse-windows-$v-x64.exe';
    case InstallKind.linuxDeb:
      return 'agelapse-linux-$v-x64.deb';
    case InstallKind.linuxBundle:
      return 'agelapse-linux-$v-x64-bundle.tar.gz';
    case InstallKind.releasePage:
    case InstallKind.unsupported:
      return null;
  }
}

bool _isSha256(String s) => RegExp(r'^[0-9a-f]{64}$').hasMatch(s);

/// Parses the GitHub "latest release" JSON. Returns null for anything that is
/// not a published, non-pre-release release with a major.minor.patch tag.
ReleaseInfo? parseLatestRelease(String body, UpdateEndpoint endpoint) {
  final Object? decoded;
  try {
    decoded = jsonDecode(body);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;
  if (decoded['draft'] == true || decoded['prerelease'] == true) return null;
  final tag = decoded['tag_name'];
  if (tag is! String) return null;
  final version = AppVersion.tryParse(tag);
  if (version == null) return null;
  final html = decoded['html_url'];
  final page = endpoint.isTestOverride
      ? kReleasesPageUrl
      : endpoint.safeReleasePage(html is String ? html : null);
  final assets = <ReleaseAsset>[];
  final rawAssets = decoded['assets'];
  if (rawAssets is List) {
    for (final a in rawAssets) {
      if (a is! Map) continue;
      final name = a['name'];
      final url = a['browser_download_url'];
      final size = a['size'];
      final digest = a['digest'];
      if (name is! String || url is! String || size is! int) continue;
      if (digest is! String || !digest.startsWith('sha256:')) continue;
      final hex = digest.substring('sha256:'.length).toLowerCase();
      if (!_isSha256(hex) || size <= 0) continue;
      assets.add(ReleaseAsset(name: name, url: url, size: size, sha256: hex));
    }
  }
  return ReleaseInfo(version: version, pageUrl: page, assets: assets);
}

/// Limits for the single startup request.
class CheckLimits {
  const CheckLimits({
    this.connectTimeout = const Duration(seconds: 5),
    this.totalTimeout = const Duration(seconds: 10),
    this.maxBodyBytes = 256 * 1024,
  });

  final Duration connectTimeout;
  final Duration totalTimeout;
  final int maxBodyBytes;
}

/// One HTTPS GET for the latest release. Never throws and never retries:
/// offline, DNS failure, timeouts, redirects, errors and junk all give null.
Future<ReleaseInfo?> fetchLatestRelease({
  required UpdateEndpoint endpoint,
  required String userAgent,
  CheckLimits limits = const CheckLimits(),
  HttpClient Function()? clientFactory,
  void Function(String message)? log,
}) async {
  final client = (clientFactory ?? HttpClient.new)();
  client.connectionTimeout = limits.connectTimeout;
  client.idleTimeout = const Duration(seconds: 1);
  client.userAgent = userAgent;
  // The system proxy is honoured only through the environment; nothing about
  // the user is ever sent.
  try {
    final body = await _get(
      client,
      endpoint.apiUri,
      limits.maxBodyBytes,
    ).timeout(limits.totalTimeout);
    if (body == null) return null;
    return parseLatestRelease(body, endpoint);
  } catch (e) {
    log?.call('Update check skipped: ${_short(e)}');
    return null;
  } finally {
    client.close(force: true);
  }
}

Future<String?> _get(HttpClient client, Uri uri, int maxBytes) async {
  final request = await client.getUrl(uri);
  request.followRedirects = false;
  request.persistentConnection = false;
  request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
  request.headers.set('X-GitHub-Api-Version', '2022-11-28');
  final response = await request.close();
  if (response.statusCode != HttpStatus.ok) {
    await response.drain<void>().catchError((_) {});
    throw HttpException('HTTP ${response.statusCode}');
  }
  if (response.contentLength > maxBytes) {
    throw const HttpException('response too large');
  }
  final bytes = <int>[];
  await for (final chunk in response) {
    bytes.addAll(chunk);
    if (bytes.length > maxBytes) {
      throw const HttpException('response too large');
    }
  }
  return utf8.decode(bytes, allowMalformed: false);
}

String _short(Object e) {
  final s = e.toString().split('\n').first;
  return s.length > 120 ? '${s.substring(0, 120)}...' : s;
}
