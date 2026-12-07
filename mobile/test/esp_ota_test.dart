// The phone's side of a firmware update, against a fake bridge that behaves
// like esp32/meshbridge_ble/ota.cpp (same ack/nak rules as ota_logic.h),
// including chunks lost in its event queue.

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshbridge_mobile/src/core/remote_proto.dart';
import 'package:meshbridge_mobile/src/firmware/esp_ota.dart';
import 'package:meshbridge_mobile/src/firmware/firmware_catalog.dart';

class FakeBridge implements OtaChannel {
  final _out = StreamController<RemoteLine>.broadcast();
  final Random rnd;

  /// Fraction of DATA writes the bridge "drops" (full event queue).
  final double dropRate;

  /// Reply to "ota end" with this error instead of ok.
  String? endError;

  /// Stop answering after this many bytes (to test the stall timeout).
  int? stallAfter;
  bool connected = true;

  FakeBridge({this.dropRate = 0, int seed = 1}) : rnd = Random(seed);

  int size = 0, next = 0, acked = 0, chunksSinceAck = 0;
  int nakedAt = -1, reackedAt = -1;
  String? sha;
  Uint8List? sig;
  final BytesBuilder written = BytesBuilder();
  bool aborted = false, active = false;
  final List<String> commands = [];

  @override
  Stream<RemoteLine> get lines => _out.stream;

  void _say(String line) => scheduleMicrotask(() => _out.add(parseRemoteLine(line)));

  @override
  Future<bool> sendLine(Uint8List line) async {
    if (!connected) return false;
    final words = String.fromCharCodes(line).split(' ');
    commands.add(words.take(2).join(' '));
    switch (words[1]) {
      case 'begin':
        size = int.parse(words[2]);
        sha = words[3];
        next = acked = chunksSinceAck = 0;
        active = true;
        _say('ok ota begin chunk=240 window=8');
      case 'sig':
        sig = bytesOfHex(words[2]);
        _say('ok ota sig');
      case 'end':
        if (endError != null) {
          _say('err ota $endError');
        } else if (next != size || sha256Hex(written.toBytes()) != sha) {
          _say('err ota image damaged (SHA-256 does not match)');
        } else {
          _say('ok ota end version=x');
        }
      case 'abort':
        aborted = true;
        active = false;
        _say('ok ota abort');
    }
    return true;
  }

  @override
  Future<bool> sendData(Uint8List p) async {
    if (!connected) return false;
    await Future<void>.delayed(Duration.zero);
    if (!active) return true;
    if (stallAfter != null && next >= stallAfter!) return true; // silently ignored
    if (rnd.nextDouble() < dropRate) return true; // lost in the queue
    final off = p[0] | p[1] << 8 | p[2] << 16 | p[3] << 24;
    final len = p.length - 4;
    if (len <= 0 || len > 240 || off + len > size) {
      active = false;
      _say('err ota data past the announced size');
      return true;
    }
    if (off == next) {
      written.add(p.sublist(4));
      next += len;
      if (++chunksSinceAck >= 4 || next == size) {
        acked = next;
        chunksSinceAck = 0;
        _say('ota ack $next');
      }
    } else if (off < next) {
      if (reackedAt != next) {
        reackedAt = next;
        acked = next;
        chunksSinceAck = 0;
        _say('ota ack $next');
      }
    } else {
      if (nakedAt != next) {
        nakedAt = next;
        _say('ota nak $next');
      }
    }
    return true;
  }
}

Uint8List _image(int n) => Uint8List.fromList(List.generate(n, (i) => (i * 7 + 3) & 0xff));

void main() {
  test('window logic', () {
    final w = OtaWindow(1000, chunk: 100, window: 3);
    expect(w.next(), 0);
    w.onSent(0, 100);
    w.onSent(100, 100);
    w.onSent(200, 100);
    expect(w.next(), isNull); // window full
    w.onAck(200);
    expect(w.next(), 300);
    w.onNak(150); // below the ack: ignored
    expect(w.acked, 200);
    w.onNak(200);
    expect(w.sent, 200);
    w.onAck(5000); // nonsense: ignored
    expect(w.acked, 200);
    w.onTimeout();
    expect(w.sent, w.acked);
    expect(w.lengthAt(950), 50);
    expect(() => OtaWindow(0), throwsArgumentError);
  });

  test('packet layout: little-endian offset then data', () {
    final img = _image(1000);
    final p = otaPacket(0x0102, img, 10);
    expect(p.sublist(0, 4), [0x02, 0x01, 0, 0]);
    expect(p.sublist(4), img.sublist(0x102, 0x10c));
  });

  test('sends a whole image in order, with signature, and reports progress', () async {
    final bridge = FakeBridge();
    final img = _image(10 * 1024 + 17);
    final progress = <double>[];
    final sig = Uint8List(64)..[0] = 1;
    await EspOtaUpdater(bridge)
        .run(image: img, sha256: sha256Hex(img), version: '0.2.0', signature: sig, onProgress: progress.add);
    expect(bridge.written.toBytes(), img);
    expect(bridge.sig, sig);
    expect(bridge.commands, ['ota begin', 'ota sig', 'ota end']);
    expect(progress.last, 1.0);
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i], greaterThanOrEqualTo(progress[i - 1]));
    }
  });

  test('recovers from chunks the bridge drops', () async {
    for (final seed in [1, 2, 3]) {
      final bridge = FakeBridge(dropRate: 0.15, seed: seed);
      final img = _image(8000);
      await EspOtaUpdater(
        bridge,
        ackTimeout: const Duration(milliseconds: 30),
        maxStalls: 200,
      ).run(image: img, sha256: sha256Hex(img), version: '0.2.0');
      expect(bridge.written.toBytes(), img, reason: 'seed $seed');
    }
  });

  test('a bridge error ends the update with its message', () async {
    final bridge = FakeBridge()..endError = 'signature is not valid for this board';
    final img = _image(1000);
    await expectLater(
      EspOtaUpdater(bridge).run(image: img, sha256: sha256Hex(img), version: '0.2.0'),
      throwsA(
        isA<OtaException>()
            .having((e) => e.message, 'message', contains('signature is not valid'))
            .having((e) => e.bridgeMessage, 'bridgeMessage', 'signature is not valid for this board'),
      ),
    );
  });

  test('a bridge that stops answering times out and is told to abort', () async {
    final bridge = FakeBridge()..stallAfter = 2000;
    final img = _image(5000);
    await expectLater(
      EspOtaUpdater(
        bridge,
        ackTimeout: const Duration(milliseconds: 20),
        maxStalls: 3,
      ).run(image: img, sha256: sha256Hex(img), version: '0.2.0'),
      throwsA(isA<OtaException>()),
    );
    await Future<void>.delayed(Duration.zero);
    expect(bridge.aborted, isTrue);
  });

  test('a dropped link ends the update', () async {
    // The bridge stops answering partway, so the transfer can't finish
    // before the link drops, however fast the machine is.
    final bridge = FakeBridge()..stallAfter = 1000;
    final img = _image(5000);
    final run = EspOtaUpdater(
      bridge,
      ackTimeout: const Duration(milliseconds: 20),
    ).run(image: img, sha256: sha256Hex(img), version: '0.2.0');
    await Future<void>.delayed(const Duration(milliseconds: 5));
    bridge.connected = false;
    await expectLater(run, throwsA(isA<OtaException>()));
  });

  test('cancel stops it', () async {
    final bridge = FakeBridge()..stallAfter = 1000;
    final img = _image(5000);
    final up = EspOtaUpdater(bridge, ackTimeout: const Duration(seconds: 5));
    final run = up.run(image: img, sha256: sha256Hex(img), version: '0.2.0');
    await Future<void>.delayed(const Duration(milliseconds: 5));
    up.cancel();
    await expectLater(run, throwsA(isA<OtaException>().having((e) => e.message, 'message', 'Update cancelled.')));
  });

  test('commands refuse bad arguments', () {
    expect(() => RemoteCommand.otaBegin(0, '0' * 64, '1'), throwsArgumentError);
    expect(() => RemoteCommand.otaBegin(10, '0' * 63, '1'), throwsArgumentError);
    expect(() => RemoteCommand.otaBegin(10, '0' * 64, 'a b'), throwsArgumentError);
    expect(() => RemoteCommand.otaSig(Uint8List(10)), throwsArgumentError);
    expect(String.fromCharCodes(RemoteCommand.otaBegin(10, 'A' * 64, '0.2.0')), 'ota begin 10 ${'a' * 64} 0.2.0');
  });

  test('parses the bridge\'s update lines', () {
    final hello = parseRemoteLine(
      'hello meshbridge-ble proto=1 fw=0.2.0 hw=esp32s3 board=M5STACK_ATOMS3 ota=esp signed=1',
    );
    expect(hello, isA<RemoteHello>());
    hello as RemoteHello;
    expect(hello.board, 'M5STACK_ATOMS3');
    expect(hello.otaMode, OtaMode.esp);
    expect(hello.signedOnly, isTrue);
    final old = parseRemoteLine('hello meshbridge-ble proto=1 fw=0.1.0 hw=esp32s3') as RemoteHello;
    expect(old.otaMode, OtaMode.none);
    expect(old.board, isNull);
    expect((parseRemoteLine('ota ack 480') as RemoteOtaAck).offset, 480);
    expect((parseRemoteLine('ota nak 240') as RemoteOtaNak).offset, 240);
    expect(parseRemoteLine('ota ack -5'), isA<RemoteLog>());
    expect(parseRemoteLine('ota ack x'), isA<RemoteLog>());
    final st = parseRemoteLine(
      'ota state=unconfirmed mode=esp signed=1 board=ESP32_DEV got=0 size=0 confirm_in=540',
    ) as RemoteOtaStatus;
    expect(st.unconfirmed, isTrue);
    expect(st.confirmInSeconds, 540);
    expect((parseRemoteLine('ota key none') as RemoteOtaKey).key, isNull);
    expect((parseRemoteLine('ota key ${'04${'ab' * 64}'}') as RemoteOtaKey).key!.length, 65);
    expect(parseRemoteLine('ota key 0011'), isA<RemoteLog>());
    final ok = parseRemoteLine('ok ota begin chunk=240 window=8') as RemoteOk;
    expect(ok.sub, 'begin');
    expect(ok.details['chunk'], '240');
    expect(parseRemoteLine('hello x board=bad|name ota=esp'), isA<RemoteHello>());
    expect((parseRemoteLine('hello x board=bad|name') as RemoteHello).board, isNull);
  });
}
