// GitHub downloads: only GitHub hosts over HTTPS, the token never leaves
// api.github.com, size caps hold even when the server lies.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:meshbridge_mobile/src/firmware/firmware_source.dart';

void main() {
  test('public release: direct download URL', () async {
    final seen = <Uri>[];
    final client = MockClient((req) async {
      seen.add(req.url);
      expect(req.headers.containsKey('Authorization'), isFalse);
      return http.Response.bytes([1, 2, 3], 200);
    });
    final src = GitHubFirmwareSource(repo: 'me/fork', tag: 'firmware-test-build', client: client);
    expect(await src.download('meshbridge_ble-esp32.bin'), [1, 2, 3]);
    expect(
      seen.single.toString(),
      'https://github.com/me/fork/releases/download/firmware-test-build/meshbridge_ble-esp32.bin',
    );
  });

  test('redirects: GitHub storage is fine, anything else is refused', () async {
    final client = MockClient((req) async {
      if (req.url.host == 'github.com') {
        return http.Response('', 302, headers: {'location': 'https://objects.githubusercontent.com/x?sig=1'});
      }
      if (req.url.host == 'objects.githubusercontent.com') return http.Response.bytes([9], 200);
      fail('unexpected ${req.url}');
    });
    expect(await GitHubFirmwareSource(client: client).download('a.bin'), [9]);

    final evil = MockClient((req) async {
      if (req.url.host == 'github.com') {
        return http.Response('', 302, headers: {'location': 'https://evil.example/a.bin'});
      }
      fail('followed a redirect off GitHub: ${req.url}');
    });
    await expectLater(GitHubFirmwareSource(client: evil).download('a.bin'), throwsA(isA<FirmwareSourceException>()));

    final plain = MockClient((req) async {
      if (req.url.scheme == 'https') {
        return http.Response('', 302, headers: {'location': 'http://github.com/a.bin'});
      }
      fail('followed a redirect to plain HTTP');
    });
    await expectLater(GitHubFirmwareSource(client: plain).download('a.bin'), throwsA(isA<FirmwareSourceException>()));
  });

  test('private release: token goes to api.github.com only', () async {
    final authSentTo = <String>[];
    final client = MockClient((req) async {
      if (req.headers['Authorization'] != null) authSentTo.add(req.url.host);
      if (req.url.path == '/repos/me/private/releases/tags/firmware-test-build') {
        return http.Response(
          jsonEncode({
            'assets': [
              {'name': 'firmware.json', 'id': 11},
              {'name': 'a.bin', 'id': 12},
            ],
          }),
          200,
        );
      }
      if (req.url.path == '/repos/me/private/releases/assets/12') {
        expect(req.headers['Accept'], 'application/octet-stream');
        return http.Response('', 302, headers: {'location': 'https://release-assets.githubusercontent.com/f?token=t'});
      }
      if (req.url.host == 'release-assets.githubusercontent.com') return http.Response.bytes([7, 7], 200);
      fail('unexpected ${req.url}');
    });
    final src = GitHubFirmwareSource(
      repo: 'me/private',
      token: 'github_pat_abcdefghijklmnopqrstuvwxyz',
      client: client,
    );
    expect(await src.download('a.bin'), [7, 7]);
    expect(authSentTo.toSet(), {'api.github.com'});
    await expectLater(src.download('missing.bin'), throwsA(isA<FirmwareSourceException>()));
  });

  test('size caps: declared and actual', () async {
    final declared = MockClient((req) async => http.Response.bytes(List.filled(100, 0), 200));
    await expectLater(
      GitHubFirmwareSource(client: declared).download('a.bin', maxBytes: 10),
      throwsA(isA<FirmwareSourceException>()),
    );
    final streamed = MockClient.streaming((req, body) async {
      // No content-length: the cap must hold while streaming.
      return http.StreamedResponse(Stream.fromIterable(List.generate(50, (_) => List.filled(10, 0))), 200);
    });
    await expectLater(
      GitHubFirmwareSource(client: streamed).download('a.bin', maxBytes: 100),
      throwsA(isA<FirmwareSourceException>()),
    );
  });

  test('errors become plain messages', () async {
    final notFound = MockClient((req) async => http.Response('', 404));
    await expectLater(
      GitHubFirmwareSource(client: notFound).download('a.bin'),
      throwsA(isA<FirmwareSourceException>().having((e) => e.message, 'message', contains('private'))),
    );
    final loop = MockClient((req) async => http.Response('', 302, headers: {'location': 'https://github.com/again'}));
    await expectLater(GitHubFirmwareSource(client: loop).download('a.bin'), throwsA(isA<FirmwareSourceException>()));
  });

  test('settings are checked', () {
    expect(isValidRepo('mauricecyril/meshbridge'), isTrue);
    expect(isValidRepo('a/b/c'), isFalse);
    expect(isValidRepo('../x'), isFalse);
    expect(isValidRepo('a/..'), isFalse);
    expect(isValidTag('firmware-test-build'), isTrue);
    expect(isValidTag('a/b'), isFalse);
    expect(() => GitHubFirmwareSource(repo: 'bad repo'), throwsArgumentError);
    expect(() => GitHubFirmwareSource().download('../x'), throwsArgumentError);
    expect(isGitHubHost('objects.githubusercontent.com'), isTrue);
    expect(isGitHubHost('github.com.evil.example'), isFalse);
    expect(isGitHubHost('evilgithub.com'), isFalse);
  });
}
