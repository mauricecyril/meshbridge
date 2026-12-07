import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshbridge_mobile/src/core/meshtastic_proto.dart';
import 'package:meshbridge_mobile/src/core/proto.dart';

Uint8List hex(String s) =>
    Uint8List.fromList([for (var i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16)]);

String toHex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

// Vectors produced by the official Meshtastic Python protobufs
// (meshtastic.protobuf.mesh_pb2), so these tests check our hand-written
// encoder/decoder against the real schema.
const textVector = '122d0dd4c3b2a115ffffffff1802220e0801120a68c3a96c6c6f20e29c9335040302013d40c33369450000b0404803';
const myInfoVector = '08071a0808effdb6f50d4003';
const nodeVector = '222e08d487cb8d0a121c0a09216131623263336434120b416c70686120427261766f1a024142250000c03f2d7b000000';

void main() {
  group('ProtoWriter / ProtoReader', () {
    test('varint round trip, including multi-byte and 32-bit max', () {
      for (final v in [0, 1, 127, 128, 300, 0x7FFFFFFF, 0xFFFFFFFF]) {
        final r = ProtoReader((ProtoWriter()..varint(5, v)).toBytes());
        final f = r.next();
        expect(f.number, 5);
        expect(f.intValue, v);
        expect(r.hasMore, isFalse);
      }
    });

    test('negative varints are rejected', () {
      expect(() => ProtoWriter().varint(1, -1), throwsArgumentError);
    });

    test('truncated input throws FormatException, never RangeError', () {
      final good = hex(textVector);
      for (var n = 1; n < good.length; n++) {
        try {
          final r = ProtoReader(Uint8List.sublistView(good, 0, n));
          while (r.hasMore) {
            r.next();
          }
        } on FormatException {
          // expected for most prefixes
        }
      }
    });

    test('random garbage only ever raises FormatException', () {
      final rng = Random(42);
      for (var i = 0; i < 5000; i++) {
        final b = Uint8List.fromList(List.generate(rng.nextInt(64), (_) => rng.nextInt(256)));
        try {
          decodeFromRadio(b);
        } on FormatException {
          // fine
        }
      }
    });
  });

  group('Meshtastic messages vs official protobufs', () {
    test('want_config_id encodes like protobuf', () {
      expect(toHex(encodeWantConfig(123456)), '18c0c407');
    });

    test('decodes a text packet', () {
      final ev = decodeFromRadio(hex(textVector));
      expect(ev, isA<MtText>());
      final t = ev as MtText;
      expect(t.from, 0xA1B2C3D4);
      expect(t.to, 0xFFFFFFFF);
      expect(t.channel, 2);
      expect(t.id, 0x01020304);
      expect(t.rxTime, 1765000000);
      expect(t.text, 'héllo ✓');
    });

    test('decodes my_info and node_info', () {
      expect((decodeFromRadio(hex(myInfoVector)) as MtMyInfo).nodeNum, 0xDEADBEEF);
      final n = decodeFromRadio(hex(nodeVector)) as MtNodeInfo;
      expect(n.num, 0xA1B2C3D4);
      expect(n.shortName, 'AB');
      expect(n.longName, 'Alpha Bravo');
    });

    test('decodes config_complete, rebooted, and skips encrypted packets', () {
      expect((decodeFromRadio(hex('3886a43c')) as MtConfigComplete).nonce, 987654);
      expect(decodeFromRadio(hex('4001')), isA<MtRebooted>());
      expect(decodeFromRadio(hex('120a15ffffffff2a03010203')), isA<MtOther>());
    });

    test('text broadcast has the expected fields', () {
      final bytes = encodeTextBroadcast(channel: 3, text: 'hi ✓', packetId: 77);
      final outer = ProtoReader(bytes).next();
      expect(outer.number, 1); // ToRadio.packet
      final fields = <int, ProtoField>{};
      final r = ProtoReader(outer.asBytes);
      while (r.hasMore) {
        final f = r.next();
        fields[f.number] = f;
      }
      expect(fields[2]!.intValue, 0xFFFFFFFF); // to: broadcast
      expect(fields[3]!.intValue, 3); // channel
      expect(fields[6]!.intValue, 77); // id
      expect(fields[10]!.intValue, 1); // want_ack
      expect(fields.containsKey(9), isFalse); // hop_limit left to the radio
      final data = ProtoReader(fields[4]!.asBytes);
      expect(data.next().intValue, PortNum.textMessage);
      expect(data.next().asString, 'hi ✓');
    });
  });
}
