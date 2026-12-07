// Randomised ("fuzz") tests for every parser in the app that reads bytes
// or text from a radio or from the ESP32 bridge. Each test feeds many
// thousands of random and mutated inputs and checks that the parser either
// returns a value or throws FormatException (never RangeError, a crash, or
// output that breaks the cleaning rules). Seeds are fixed, so a failure
// reproduces; CI runs them with `flutter test`.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshbridge_mobile/src/core/bridge_core.dart';
import 'package:meshbridge_mobile/src/core/meshcore_proto.dart';
import 'package:meshbridge_mobile/src/core/meshtastic_proto.dart';
import 'package:meshbridge_mobile/src/core/proto.dart';
import 'package:meshbridge_mobile/src/core/remote_proto.dart';
import 'package:meshbridge_mobile/src/core/text.dart';

const _iterations = 20000;

// Code points that must never survive cleaning.
bool _forbidden(int r) =>
    (r < 0x20) ||
    (r >= 0x7F && r <= 0x9F && r != 0x85) ||
    r == 0x00AD ||
    r == 0x061C ||
    (r >= 0x200B && r <= 0x200F) ||
    (r >= 0x202A && r <= 0x202E) ||
    (r >= 0x2060 && r <= 0x206F) ||
    r == 0xFEFF;

Uint8List _randomBytes(Random rng, int maxLen) =>
    Uint8List.fromList(List.generate(rng.nextInt(maxLen + 1), (_) => rng.nextInt(256)));

// Random text weighted towards troublesome characters.
String _nastyText(Random rng, int maxLen) {
  const pieces = [
    'hello', ' ', '\u{E9}', '\u{1F600}', '\u{202E}', '\u{2066}', '\u{200B}', '\u{FEFF}', '\x1B[31m', '\u009B', '\u0085',
    '\u{2028}', '\n', '\t', '\x00', '[MC]', '[MT]', ': ', '\uD800', 'ok',
  ];
  final b = StringBuffer();
  final n = rng.nextInt(maxLen);
  while (b.length < n) {
    b.write(pieces[rng.nextInt(pieces.length)]);
  }
  return b.toString();
}

// A valid FromRadio packet, then randomly corrupted.
Uint8List _mutatedFromRadio(Random rng) {
  final data = ProtoWriter()
    ..varint(1, rng.nextBool() ? PortNum.textMessage : PortNum.nodeInfo)
    ..bytes(2, utf8.encode(_nastyText(rng, 80)));
  final packet = ProtoWriter()
    ..fixed32(1, rng.nextInt(1 << 32))
    ..fixed32(2, 0xFFFFFFFF)
    ..varint(3, rng.nextInt(8))
    ..message(4, data)
    ..fixed32(7, rng.nextInt(1 << 32));
  final bytes = (ProtoWriter()..message(rng.nextInt(9), packet)).toBytes().toList();
  for (var i = rng.nextInt(4); i > 0 && bytes.isNotEmpty; i--) {
    switch (rng.nextInt(3)) {
      case 0:
        bytes[rng.nextInt(bytes.length)] = rng.nextInt(256);
      case 1:
        bytes.removeRange(rng.nextInt(bytes.length), bytes.length);
      default:
        bytes.insert(rng.nextInt(bytes.length + 1), rng.nextInt(256));
    }
  }
  return Uint8List.fromList(bytes);
}

void main() {
  test('Meshtastic FromRadio decoder: random and mutated input', () {
    final rng = Random(1);
    for (var i = 0; i < _iterations; i++) {
      final input = i.isEven ? _randomBytes(rng, 300) : _mutatedFromRadio(rng);
      try {
        final ev = decodeFromRadio(input);
        if (ev is MtText) expect(ev.channel, lessThanOrEqualTo(0xFFFFFFFF));
      } on FormatException {
        // expected for malformed input
      }
    }
  });

  test('generic protobuf reader: only FormatException on bad input', () {
    final rng = Random(2);
    for (var i = 0; i < _iterations; i++) {
      final r = ProtoReader(_randomBytes(rng, 64));
      try {
        while (r.hasMore) {
          final f = r.next();
          if (f.wireType == WireType.lengthDelimited) f.asString;
        }
      } on FormatException {
        // expected
      }
    }
  });

  test('MeshCore frame parser: random input', () {
    final rng = Random(3);
    for (var i = 0; i < _iterations; i++) {
      final input = _randomBytes(rng, 200);
      if (input.isNotEmpty && rng.nextBool()) input[0] = [0x00, 0x01, 0x05, 0x08, 0x0D, 0x11][rng.nextInt(6)];
      try {
        parseMcFrame(input);
      } on FormatException {
        // expected
      }
    }
  });

  test('ESP32 bridge control lines: decode and parse never throw', () {
    final rng = Random(4);
    const words = ['radio', 'mt', 'mc', 'chan', 'found', 'stats', 'fail', 'ok', 'err', 'hello', 'pin-needed',
        'scan', 'chan-end', 'addr=aa:bb:cc:dd:ee:ff', 'pin=set', 'proto=1', '=', '==', '-1', '99999999999999999999'];
    for (var i = 0; i < _iterations; i++) {
      final Uint8List bytes;
      if (i.isEven) {
        bytes = _randomBytes(rng, 700);
      } else {
        final line = List.generate(rng.nextInt(8), (_) => words[rng.nextInt(words.length)]).join(' ');
        bytes = Uint8List.fromList(utf8.encode('$line ${_nastyText(rng, 40)}'));
      }
      final text = decodeRemoteLine(bytes);
      expect(text.runes.length, lessThanOrEqualTo(240));
      expect(text.runes.any(_forbidden), isFalse);
      parseRemoteLine(text); // must not throw
    }
  });

  test('cleanText and relayParts keep their promises', () {
    final rng = Random(5);
    for (var i = 0; i < _iterations; i++) {
      final s = _nastyText(rng, 400);
      final max = rng.nextBool() ? null : rng.nextInt(50);
      final c = cleanText(s, max);
      expect(c.runes.any(_forbidden), isFalse, reason: 'from ${jsonEncode(s)}');
      expect(c, c.trim());
      if (max != null) expect(c.runes.length, lessThanOrEqualTo(max));

      final limit = 40 + rng.nextInt(200);
      final parts = relayParts('[MC]', cleanText(_nastyText(rng, 60), 20), c.isEmpty ? 'x' : c, limit);
      expect(parts.length, inInclusiveRange(1, 9));
      for (final p in parts) {
        expect(utf8Length(p), lessThanOrEqualTo(limit));
        expect(p.startsWith('[MC] '), isTrue);
      }
    }
  });

  test('BridgeCore: anything from either mesh yields safe, tagged output', () {
    final rng = Random(6);
    final core = BridgeCore(
      const BridgeConfig(channels: [ChannelPair(meshcore: 0, meshtastic: 0)], dedupeSeconds: 0, senderLimitPerMin: 0),
      clock: () => 0,
    );
    for (var i = 0; i < _iterations; i++) {
      final d = rng.nextBool()
          ? core.fromMeshCore(channel: rng.nextInt(2), raw: _nastyText(rng, 300), textType: rng.nextInt(2))
          : core.fromMeshtastic(
              from: rng.nextInt(1 << 32),
              to: rng.nextBool() ? 0xFFFFFFFF : 5,
              channel: rng.nextInt(2),
              text: _nastyText(rng, 300),
              shortName: _nastyText(rng, 12),
              longName: _nastyText(rng, 40),
            );
      for (final o in d.out) {
        expect(o.text.runes.any(_forbidden), isFalse);
        expect(o.text.startsWith('[MC] ') || o.text.startsWith('[MT] '), isTrue);
        expect(utf8Length(o.text), lessThanOrEqualTo(o.target == Mesh.meshtastic ? 228 : 160));
      }
    }
  });
}
