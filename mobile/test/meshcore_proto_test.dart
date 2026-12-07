import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshbridge_mobile/src/core/meshcore_proto.dart';

String toHex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join(' ');

Uint8List selfInfoFrame(String name) {
  final b = Uint8List(58);
  b[0] = McCode.selfInfo;
  return Uint8List.fromList([...b, ...utf8.encode(name)]);
}

void main() {
  test('send channel text matches the protocol document example', () {
    // docs/companion_protocol.md: send "Hello" to channel 1 at 1234567890
    expect(toHex(mcSendChannelText(1, 1234567890, 'Hello')), '03 00 01 d2 02 96 49 48 65 6c 6c 6f');
  });

  test('other commands', () {
    expect(toHex(mcDeviceQuery()), '16 03');
    expect(toHex(mcSyncNextMessage()), '0a');
    expect(toHex(mcSetDeviceTime(1)), '06 01 00 00 00');
    expect(mcAppStart('mb').sublist(0, 8), [1, 0, 0, 0, 0, 0, 0, 0]);
  });

  test('parses V3 and legacy channel messages', () {
    final v3 = Uint8List.fromList([0x11, 0xF8, 0, 0, 2, 0xFF, 0, 0xD2, 0x02, 0x96, 0x49, ...utf8.encode('Alice: hi')]);
    final m = parseMcFrame(v3) as McChannelMessage;
    expect(m.channel, 2);
    expect(m.textType, 0);
    expect(m.timestamp, 1234567890);
    expect(m.text, 'Alice: hi');

    final legacy = Uint8List.fromList([0x08, 1, 3, 0, 0xD2, 0x02, 0x96, 0x49, ...utf8.encode('Bob: yo')]);
    final l = parseMcFrame(legacy) as McChannelMessage;
    expect(l.channel, 1);
    expect(l.text, 'Bob: yo');
  });

  test('parses self info, device info, errors and pushes', () {
    expect((parseMcFrame(selfInfoFrame('Base 1')) as McSelfInfo).name, 'Base 1');
    expect((parseMcFrame(Uint8List.fromList([0x0D, 9, 50, 40])) as McDeviceInfo).maxChannels, 40);
    expect((parseMcFrame(Uint8List.fromList([0x01, 6])) as McError).errorCode, 6);
    final push = parseMcFrame(Uint8List.fromList([0x83]));
    expect(push.isPush, isTrue);
    expect(push.code, McCode.msgWaiting);
  });

  test('short frames raise FormatException', () {
    for (final f in [
      <int>[],
      [0x05, 1, 2],
      [0x08, 1, 2],
      [0x11, 1, 2, 3, 4],
    ]) {
      expect(() => parseMcFrame(Uint8List.fromList(f)), throwsFormatException);
    }
  });

  test('random frames only ever raise FormatException', () {
    final rng = Random(7);
    for (var i = 0; i < 5000; i++) {
      final b = Uint8List.fromList(List.generate(rng.nextInt(80), (_) => rng.nextInt(256)));
      try {
        parseMcFrame(b);
      } on FormatException {
        // fine
      }
    }
  });
}
