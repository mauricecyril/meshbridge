// The USB installer's ESP32 ROM bootloader protocol, against a fake chip
// that answers like the ROM: SLIP frames, SYNC (several answers), chip id,
// flash erase/write in 1 KB blocks with checksums, and MD5 of the flash.

import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:meshbridge_mobile/src/firmware/esp_loader.dart';

class FakeRom implements SerialLink {
  final _in = StreamController<Uint8List>.broadcast();
  final SlipDecoder _slip = SlipDecoder();

  /// Chip id from GET_SECURITY_INFO (null = old ROM without the command).
  final int? chipId;
  final int magic;
  final bool usbJtag;

  bool inDownloadMode = false;
  final Map<int, int> flash = {};
  int? _beginOffset;
  int corruptAt = -1; // flash address that reads back wrong (MD5 mismatch)
  int badChecksums = 0;
  final List<bool> _dtr = [], _rts = [];

  FakeRom({this.chipId = 9, this.magic = 9, this.usbJtag = true});

  @override
  bool get isUsbJtagSerial => usbJtag;

  @override
  Stream<Uint8List> get input => _in.stream;

  @override
  Future<void> setDtr(bool on) async => _lines(dtr: on);

  @override
  Future<void> setRts(bool on) async => _lines(rts: on);

  void _lines({bool? dtr, bool? rts}) {
    if (dtr != null) _dtr.add(dtr);
    if (rts != null) _rts.add(rts);
    // Any reset sequence ends with both lines released: the chip is then in
    // download mode, after printing its boot messages like a real one.
    if (!inDownloadMode && _dtr.length >= 3 && !_dtr.last && _rts.isNotEmpty && !_rts.last) {
      _in.add(Uint8List.fromList('ESP-ROM:esp32s3\r\nwaiting for download\r\n'.codeUnits));
      inDownloadMode = true;
    }
  }

  void _reply(int op, {int value = 0, List<int> data = const [], int status = 0}) {
    final body = [...data, status, status == 0 ? 0 : 5, 0, 0];
    final pkt = Uint8List(8 + body.length);
    pkt[0] = 1;
    pkt[1] = op;
    pkt[2] = body.length & 0xff;
    pkt[3] = body.length >> 8;
    ByteData.sublistView(pkt).setUint32(4, value, Endian.little);
    pkt.setRange(8, pkt.length, body);
    // Split the frame in two writes to test reassembly.
    final enc = slipEncode(pkt);
    _in.add(enc.sublist(0, enc.length ~/ 2));
    _in.add(enc.sublist(enc.length ~/ 2));
  }

  int _u32(Uint8List d, int i) => ByteData.sublistView(d).getUint32(i, Endian.little);

  @override
  Future<void> write(Uint8List data) async {
    for (final f in _slip.add(data)) {
      if (!inDownloadMode || f.length < 8 || f[0] != 0) continue;
      final op = f[1];
      final d = Uint8List.sublistView(f, 8);
      final checksum = _u32(f, 4);
      switch (op) {
        case 0x08: // SYNC: answered several times
          for (var i = 0; i < 3; i++) {
            _reply(op);
          }
        case 0x14:
          if (chipId == null) {
            _reply(op, status: 1);
          } else {
            _reply(op, data: [...List.filled(12, 0), chipId!, 0, 0, 0, 0, 0, 0, 0]);
          }
        case 0x0a:
          _reply(op, value: _u32(d, 0) == 0x40001000 ? magic : 0);
        case 0x0d || 0x0b || 0x04:
          _reply(op);
        case 0x02: // FLASH_BEGIN: erase
          final size = _u32(d, 0), offset = _u32(d, 12);
          for (var a = offset; a < offset + size; a++) {
            flash[a] = 0xff;
          }
          _beginOffset = offset;
          _reply(op);
        case 0x03: // FLASH_DATA
          final len = _u32(d, 0), seq = _u32(d, 4);
          final block = d.sublist(16, 16 + len);
          if (espChecksum(block) != checksum) {
            badChecksums++;
            _reply(op, status: 1);
            break;
          }
          for (var i = 0; i < len; i++) {
            flash[_beginOffset! + seq * len + i] = block[i];
          }
          _reply(op);
        case 0x13: // MD5
          final addr = _u32(d, 0), size = _u32(d, 4);
          final bytes = [for (var a = addr; a < addr + size; a++) a == corruptAt ? 0 : (flash[a] ?? 0xff)];
          _reply(op, data: crypto.md5.convert(bytes).toString().codeUnits);
        default:
          _reply(op, status: 1);
      }
    }
  }
}

Uint8List _data(int n, int seed) => Uint8List.fromList(List.generate(n, (i) => (i * 31 + seed) & 0xff));

void main() {
  test('SLIP round trip, escapes, noise between frames, oversized frames dropped', () {
    final payload = Uint8List.fromList([1, 0xc0, 2, 0xdb, 3, 0xdb, 0xdc]);
    final enc = slipEncode(payload);
    expect(enc.first, 0xc0);
    expect(enc.last, 0xc0);
    expect(enc.where((b) => b == 0xc0).length, 2);
    final dec = SlipDecoder(maxFrame: 64);
    final frames = dec.add([...'boot noise'.codeUnits, ...enc, ...enc.sublist(0, 3)]);
    expect(frames.single, payload);
    expect(dec.add(enc.sublist(3)).single, payload); // a frame split across two reads
    final big = slipEncode(Uint8List(100));
    expect(dec.add(big), isEmpty);
    expect(dec.add(enc).single, payload); // still works afterwards
  });

  test('installs on an ESP32-S3 with its built-in USB, verifies, restarts', () async {
    final rom = FakeRom(chipId: 9);
    final parts = [FlashPart(0x0, _data(3000, 1)), FlashPart(0x10000, _data(5000, 2))];
    final steps = <String>[];
    final progress = <double>[];
    await flashEsp32(
      link: rom,
      expectedChip: 'esp32s3',
      parts: parts,
      onStep: steps.add,
      onProgress: progress.add,
      timeScale: 0.01,
    );
    for (final p in parts) {
      for (var i = 0; i < p.data.length; i++) {
        expect(rom.flash[p.offset + i], p.data[i]);
      }
    }
    expect(progress.last, 1.0);
    expect(steps.last, contains('Restarting'));
  });

  test('original ESP32 (no chip id command) is found by its magic register', () async {
    final rom = FakeRom(chipId: null, magic: 0x00f01d83, usbJtag: false);
    await flashEsp32(link: rom, expectedChip: 'esp32', parts: [FlashPart(0x1000, _data(100, 3))], timeScale: 0.01);
    expect(rom.flash[0x1000], _data(100, 3)[0]);
  });

  test('refuses firmware for another chip', () async {
    final rom = FakeRom(chipId: 5); // ESP32-C3
    await expectLater(
      flashEsp32(link: rom, expectedChip: 'esp32s3', parts: [FlashPart(0, _data(10, 1))], timeScale: 0.01),
      throwsA(isA<EspLoaderException>().having((e) => e.message, 'message', contains('ESP32-C3'))),
    );
    expect(rom.flash, isEmpty); // nothing was erased
  });

  test('a flash that reads back wrong fails the check', () async {
    final rom = FakeRom()..corruptAt = 0x10010;
    await expectLater(
      flashEsp32(link: rom, expectedChip: 'esp32s3', parts: [FlashPart(0x10000, _data(2000, 1))], timeScale: 0.01),
      throwsA(isA<EspLoaderException>().having((e) => e.message, 'message', contains('does not match'))),
    );
  });

  test('a board that never enters download mode gives the BOOT button advice', () async {
    final rom = FakeRom()..inDownloadMode = false;
    // Never switches: swallow the reset sequences.
    final silent = _Silent(rom);
    await expectLater(
      flashEsp32(link: silent, expectedChip: 'esp32s3', parts: [FlashPart(0, _data(10, 1))], timeScale: 0.01),
      throwsA(isA<EspLoaderException>().having((e) => e.message, 'message', contains('BOOT'))),
    );
  });

  test('checksum of a data block', () {
    expect(espChecksum([]), 0xef);
    expect(espChecksum([0xef]), 0);
    expect(espChecksum([1, 2, 3]), 0xef ^ 1 ^ 2 ^ 3);
  });
}

/// A port whose chip never answers.
class _Silent implements SerialLink {
  final FakeRom inner;
  _Silent(this.inner);
  @override
  Stream<Uint8List> get input => const Stream.empty();
  @override
  bool get isUsbJtagSerial => true;
  @override
  Future<void> setDtr(bool on) async {}
  @override
  Future<void> setRts(bool on) async {}
  @override
  Future<void> write(Uint8List data) async {}
}
