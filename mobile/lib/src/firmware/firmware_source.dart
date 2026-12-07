// Where firmware comes from: a GitHub release (the default), or a file the
// user picks on the phone.
//
// GitHub downloads:
//   public repository   https://github.com/<owner>/<repo>/releases/download/<tag>/<file>
//   private repository  the REST API with a read-only access token the user
//                       typed in (stored in the system keystore, see
//                       FirmwareSettings), asset by asset
// Every request is HTTPS to a GitHub host; redirects are followed by hand
// (at most 5, HTTPS, GitHub hosts only) so the token is never sent anywhere
// but api.github.com. Responses are size-capped while they stream in.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'firmware_catalog.dart';

final RegExp _namePattern = RegExp(r'^[A-Za-z0-9_.-]{1,100}$');

/// Release tag the project's CI refreshes on every push to main.
const String defaultFirmwareTag = 'firmware-test-build';

/// Repository the app downloads from unless the user changes it.
const String defaultFirmwareRepo = 'mauricecyril/meshbridge';

class FirmwareSourceException implements Exception {
  final String message;
  const FirmwareSourceException(this.message);
  @override
  String toString() => message;
}

/// "owner/name" is plausible for a GitHub repository.
bool isValidRepo(String s) {
  final parts = s.split('/');
  return parts.length == 2 && parts.every((p) => _namePattern.hasMatch(p) && p != '.' && p != '..');
}

bool isValidTag(String s) => _namePattern.hasMatch(s) && s != '.' && s != '..';

/// Hosts a download may come from (the API, the website and GitHub's file
/// storage for release assets).
bool isGitHubHost(String host) =>
    host == 'github.com' ||
    host == 'api.github.com' ||
    host == 'objects.githubusercontent.com' ||
    host == 'release-assets.githubusercontent.com';

class GitHubFirmwareSource {
  final String repo;
  final String tag;

  /// Read-only token for a private repository, or null.
  final String? token;
  final http.Client _client;
  final Duration timeout;

  GitHubFirmwareSource({
    this.repo = defaultFirmwareRepo,
    this.tag = defaultFirmwareTag,
    this.token,
    http.Client? client,
    this.timeout = const Duration(seconds: 60),
  }) : _client = client ?? http.Client() {
    if (!isValidRepo(repo)) throw ArgumentError.value(repo, 'repo');
    if (!isValidTag(tag)) throw ArgumentError.value(tag, 'tag');
  }

  /// Asset id by name, for the API path (private repositories).
  Map<String, int>? _assets;

  void close() => _client.close();

  Future<FirmwareCatalog> catalog() async {
    final bytes = await download('firmware.json', maxBytes: maxCatalogBytes);
    try {
      return FirmwareCatalog.parse(bytes);
    } on FormatException catch (e) {
      throw FirmwareSourceException('The firmware list on GitHub could not be read: ${e.message}');
    }
  }

  /// Downloads one release file, at most [maxBytes].
  Future<Uint8List> download(String name, {int maxBytes = maxFirmwareBytes, void Function(int got)? onProgress}) async {
    if (!_namePattern.hasMatch(name)) throw ArgumentError.value(name, 'name');
    final t = token;
    if (t == null || t.isEmpty) {
      final url = Uri.https('github.com', '/$repo/releases/download/$tag/$name');
      return _get(url, const {}, maxBytes, onProgress);
    }
    final ids = _assets ??= await _listAssets(t);
    final id = ids[name];
    if (id == null) throw FirmwareSourceException('The release has no file named $name.');
    final url = Uri.https('api.github.com', '/repos/$repo/releases/assets/$id');
    return _get(url, {'Accept': 'application/octet-stream', 'Authorization': 'Bearer $t'}, maxBytes, onProgress);
  }

  Future<Map<String, int>> _listAssets(String t) async {
    final url = Uri.https('api.github.com', '/repos/$repo/releases/tags/$tag');
    final body = await _get(
      url,
      {'Accept': 'application/vnd.github+json', 'Authorization': 'Bearer $t'},
      1024 * 1024,
      null,
    );
    final Object? j;
    try {
      j = jsonDecode(utf8.decode(body));
    } catch (_) {
      throw const FirmwareSourceException('GitHub sent an unexpected answer.');
    }
    final out = <String, int>{};
    if (j is Map && j['assets'] is List) {
      for (final a in (j['assets'] as List).take(500)) {
        if (a is Map && a['name'] is String && a['id'] is int) out[a['name'] as String] = a['id'] as int;
      }
    }
    return out;
  }

  Future<Uint8List> _get(Uri url, Map<String, String> headers, int maxBytes, void Function(int)? onProgress) async {
    var current = url;
    var sendHeaders = headers;
    for (var hop = 0; hop < 6; hop++) {
      if (current.scheme != 'https' || !isGitHubHost(current.host)) {
        throw const FirmwareSourceException('Refused a download from outside GitHub.');
      }
      final req = http.Request('GET', current)
        ..followRedirects = false
        ..headers.addAll(sendHeaders)
        ..headers['User-Agent'] = 'meshbridge-mobile';
      final http.StreamedResponse resp;
      try {
        resp = await _client.send(req).timeout(timeout);
      } on TimeoutException {
        throw const FirmwareSourceException('GitHub did not answer in time. Check the internet connection.');
      } catch (_) {
        throw const FirmwareSourceException('Could not reach GitHub. Check the internet connection.');
      }
      if (resp.isRedirect || (resp.statusCode >= 300 && resp.statusCode < 400)) {
        final loc = resp.headers['location'];
        await resp.stream.drain<void>().catchError((_) {});
        if (loc == null) break;
        current = current.resolve(loc);
        // The token is only for api.github.com; storage links are pre-signed.
        if (current.host != 'api.github.com') {
          sendHeaders = {
            for (final e in sendHeaders.entries)
              if (e.key != 'Authorization') e.key: e.value,
          };
        }
        continue;
      }
      if (resp.statusCode == 404) {
        await resp.stream.drain<void>().catchError((_) {});
        throw FirmwareSourceException(
          token == null
              ? 'Not found on GitHub. If the repository is private, add an access token in the firmware settings.'
              : 'Not found on GitHub. Check the repository name and that the token can read it.',
        );
      }
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        await resp.stream.drain<void>().catchError((_) {});
        throw const FirmwareSourceException('GitHub refused the request. Check the access token.');
      }
      if (resp.statusCode != 200) {
        await resp.stream.drain<void>().catchError((_) {});
        throw FirmwareSourceException('GitHub answered with error ${resp.statusCode}.');
      }
      final declared = resp.contentLength;
      if (declared != null && declared > maxBytes) {
        await resp.stream.drain<void>().catchError((_) {});
        throw const FirmwareSourceException('The file is larger than any firmware should be.');
      }
      final out = BytesBuilder(copy: false);
      try {
        await for (final chunk in resp.stream.timeout(timeout)) {
          out.add(chunk);
          if (out.length > maxBytes) {
            throw const FirmwareSourceException('The file is larger than any firmware should be.');
          }
          onProgress?.call(out.length);
        }
      } on TimeoutException {
        throw const FirmwareSourceException('The download stalled. Try again.');
      }
      return out.takeBytes();
    }
    throw const FirmwareSourceException('Too many redirects from GitHub.');
  }
}
