// Talks to the serial bootloader in an ESP32 chip's ROM (the one esptool
// uses), to install the bridge on a new board from an Android phone with a
// USB-OTG cable. Pure Dart over [SerialLink], so it is unit tested with a
// fake chip (test/esp_loader_test.dart).
//
// Protocol summary (Espressif's "serial protocol" documentation):
//   frames are SLIP-encoded: 0xC0 ... 0xC0, with 0xC0 -> DB DC, 0xDB -> DB DD
//   request:  00 | op | len u16 | checksum u32 | data
//   response: 01 | op | len u16 | value u32    | data (ends with status bytes;
//             status 0 = ok)
//
// Sequence: reset into download mode with the DTR/RTS lines, SYNC, find out
// the chip, attach the flash, then per part FLASH_BEGIN (erases), FLASH_DATA
// in 1 KB blocks, and SPI_FLASH_MD5 to verify what landed in flash. The ROM
// loader at 115200 baud is slow but needs nothing uploaded to the chip.

import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

/// A serial port (USB CDC or a USB-to-UART bridge chip).
abstract interface class SerialLink {
  Stream<Uint8List> get input;
  Future<void> write(Uint8List data);

  /// Sets the modem control lines (order matters for the reset sequences).
  Future<void> setDtr(bool on);
  Future<void> setRts(bool on);

  /// True for the ESP32-S3/C3/C6's built-in USB (USB-Serial-JTAG), which
  /// needs a different reset sequence than boards with a USB-UART chip.
  bool get isUsbJtagSerial;
}

class EspLoaderException implements Exception {
  final String message;
  const EspLoaderException(this.message);
  @override
  String toString() => message;
}

// Commands.
const int _opFlashBegin = 0x02, _opFlashData = 0x03, _opFlashEnd = 0x04;
const int _opSync = 0x08, _opReadReg = 0x0a, _opSpiSetParams = 0x0b, _opSpiAttach = 0x0d;
const int _opFlashMd5 = 0x13, _opSecurityInfo = 0x14;

/// Flash write block size the ROM loader accepts.
const int espFlashBlock = 0x400;

/// SLIP framing.
Uint8List slipEncode(Uint8List data) {
  final out = BytesBuilder(copy: false)..addByte(0xc0);
  for (final b in data) {
    if (b == 0xc0) {
      out
        ..addByte(0xdb)
        ..addByte(0xdc);
    } else if (b == 0xdb) {
      out
        ..addByte(0xdb)
        ..addByte(0xdd);
    } else {
      out.addByte(b);
    }
  }
  out.addByte(0xc0);
  return out.takeBytes();
}

/// Splits a byte stream into SLIP frames. Bytes outside frames (the chip's
/// boot messages) are ignored; frames longer than [maxFrame] are dropped.
class SlipDecoder {
  final int maxFrame;
  final BytesBuilder _buf = BytesBuilder(copy: false);
  bool _inFrame = false, _escape = false, _overflow = false;

  SlipDecoder({this.maxFrame = 4096});

  List<Uint8List> add(List<int> bytes) {
    final frames = <Uint8List>[];
    for (final b in bytes) {
      if (b == 0xc0) {
        if (_inFrame && _buf.length > 0 && !_overflow) frames.add(_buf.takeBytes());
        _buf.clear();
        _inFrame = true; // a 0xC0 both ends a frame and may start the next
        _escape = false;
        _overflow = false;
        continue;
      }
      if (!_inFrame) continue;
      if (_escape) {
        _escape = false;
        if (b == 0xdc) {
          _put(0xc0);
        } else if (b == 0xdd) {
          _put(0xdb);
        } else {
          _overflow = true; // invalid escape: drop this frame
        }
        continue;
      }
      if (b == 0xdb) {
        _escape = true;
        continue;
      }
      _put(b);
    }
    return frames;
  }

  void _put(int b) {
    if (_buf.length >= maxFrame) {
      _overflow = true;
      return;
    }
    _buf.addByte(b);
  }
}

class _Response {
  final int op;
  final int value;
  final Uint8List data;
  _Response(this.op, this.value, this.data);

  /// ROM loaders end the data with 4 status bytes: status, error, 0, 0.
  int get status => data.length >= 4 ? data[data.length - 4] : (data.isNotEmpty ? data[0] : 1);
  int get error => data.length >= 4 ? data[data.length - 3] : (data.length > 1 ? data[1] : 0);
}

Uint8List _u32s(List<int> words) {
  final b = ByteData(words.length * 4);
  for (var i = 0; i < words.length; i++) {
    b.setUint32(i * 4, words[i], Endian.little);
  }
  return b.buffer.asUint8List();
}

int espChecksum(List<int> data) {
  var c = 0xef;
  for (final b in data) {
    c ^= b;
  }
  return c;
}

/// Chip names as the firmware catalog uses them.
const Map<int, String> _chipByMagic = {
  0x00f01d83: 'esp32',
  0x000007c6: 'esp32s2',
  0x00000009: 'esp32s3',
  0x6921506f: 'esp32c3',
  0x1b31506f: 'esp32c3',
  0x4881606f: 'esp32c3',
  0x4361606f: 'esp32c3',
  0x2ce0806f: 'esp32c6',
  0xd7b73e80: 'esp32h2',
};
const Map<int, String> _chipById = {2: 'esp32s2', 5: 'esp32c3', 9: 'esp32s3', 13: 'esp32c6', 16: 'esp32h2'};

class EspRomLoader {
  final SerialLink link;
  final void Function(String)? log;

  /// Multiplier for every timeout and pause (tests use a small one).
  final double timeScale;

  EspRomLoader(this.link, {this.log, this.timeScale = 1});

  final SlipDecoder _slip = SlipDecoder();
  final ListQueue<_Response> _responses = ListQueue();
  StreamSubscription<Uint8List>? _sub;
  Completer<void>? _wake;
  String? _chip;

  String? get chip => _chip;

  Duration _ms(int ms) => Duration(microseconds: (ms * 1000 * timeScale).round());

  void _start() {
    _sub ??= link.input.listen((bytes) {
      for (final f in _slip.add(bytes)) {
        if (f.length < 8 || f[0] != 0x01) continue;
        final len = f[2] | (f[3] << 8);
        if (f.length < 8 + len) continue;
        final value = f[4] | (f[5] << 8) | (f[6] << 16) | (f[7] << 24);
        _responses.add(_Response(f[1], value, Uint8List.sublistView(f, 8, 8 + len)));
        while (_responses.length > 64) {
          _responses.removeFirst();
        }
        final w = _wake;
        if (w != null && !w.isCompleted) w.complete();
      }
    });
  }

  /// Stops listening to the port. Call when done, whatever happened.
  Future<void> dispose() async {
    await _sub?.cancel();
    _sub = null;
  }

  Future<void> _send(int op, Uint8List data, {int checksum = 0}) {
    final pkt = Uint8List(8 + data.length);
    final bd = ByteData.sublistView(pkt);
    pkt[0] = 0x00;
    pkt[1] = op;
    bd.setUint16(2, data.length, Endian.little);
    bd.setUint32(4, checksum, Endian.little);
    pkt.setRange(8, pkt.length, data);
    return link.write(slipEncode(pkt));
  }

  Future<_Response?> _receive(int op, Duration timeout) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      while (_responses.isNotEmpty) {
        final r = _responses.removeFirst();
        if (r.op == op) return r;
      }
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) return null;
      _wake = Completer<void>();
      await _wake!.future.timeout(left, onTimeout: () {});
    }
  }

  Future<_Response> _command(int op, Uint8List data, {int checksum = 0, int timeoutMs = 3000, String? what}) async {
    _responses.clear();
    await _send(op, data, checksum: checksum);
    final r = await _receive(op, _ms(timeoutMs));
    if (r == null) throw EspLoaderException('The board stopped answering (${what ?? 'command $op'}).');
    if (r.status != 0) {
      throw EspLoaderException('The board refused ${what ?? 'command $op'} (error ${r.error}).');
    }
    return r;
  }

  Future<void> _resetIntoBootloader({required bool usbJtag}) async {
    if (usbJtag) {
      // esptool's USB-Serial-JTAG sequence (the order of the calls matters).
      await link.setRts(false);
      await link.setDtr(false);
      await Future<void>.delayed(_ms(100));
      await link.setDtr(true);
      await link.setRts(false);
      await Future<void>.delayed(_ms(100));
      await link.setRts(true);
      await link.setDtr(false);
      await link.setRts(true);
      await Future<void>.delayed(_ms(100));
      await link.setDtr(false);
      await link.setRts(false);
    } else {
      // Classic auto-reset circuit: EN low, then IO0 low while EN rises.
      await link.setDtr(false);
      await link.setRts(true);
      await Future<void>.delayed(_ms(100));
      await link.setDtr(true);
      await link.setRts(false);
      await Future<void>.delayed(_ms(50));
      await link.setDtr(false);
    }
  }

  Future<bool> _sync() async {
    final data = Uint8List.fromList([0x07, 0x07, 0x12, 0x20, ...List.filled(32, 0x55)]);
    for (var i = 0; i < 5; i++) {
      _responses.clear();
      await _send(_opSync, data);
      final r = await _receive(_opSync, _ms(150));
      if (r != null && r.status == 0) {
        // The ROM answers a SYNC several times: let the rest arrive, then drop them.
        await Future<void>.delayed(_ms(100));
        _responses.clear();
        return true;
      }
    }
    return false;
  }

  /// Resets the chip into download mode and syncs with it. Tries both reset
  /// styles a few times; if none works, the person has to hold BOOT.
  Future<void> connect() async {
    _start();
    for (var attempt = 0; attempt < 6; attempt++) {
      final jtag = attempt.isEven ? link.isUsbJtagSerial : !link.isUsbJtagSerial;
      log?.call('Resetting the board into download mode (try ${attempt + 1})');
      await _resetIntoBootloader(usbJtag: jtag);
      await Future<void>.delayed(_ms(100));
      if (await _sync()) return;
    }
    throw const EspLoaderException(
      'The board did not enter download mode. Hold its BOOT button, press and release RESET, '
      'release BOOT, then try again.',
    );
  }

  /// Finds out which ESP32 this is: esp32, esp32s3, esp32c3, esp32c6, ...
  Future<String> detectChip() async {
    // Newer ROMs report a chip id; the original ESP32 does not know the command.
    _responses.clear();
    await _send(_opSecurityInfo, Uint8List(0));
    final info = await _receive(_opSecurityInfo, _ms(1000));
    if (info != null && info.status == 0 && info.data.length >= 20) {
      final id = ByteData.sublistView(info.data).getUint32(12, Endian.little);
      final name = _chipById[id];
      if (name != null) return _chip = name;
    }
    final r = await _command(_opReadReg, _u32s([0x40001000]), what: 'reading the chip type');
    final name = _chipByMagic[r.value];
    if (name == null) throw EspLoaderException('Unknown chip (magic 0x${r.value.toRadixString(16)}).');
    return _chip = name;
  }

  /// Gets the flash chip ready. Call once after [detectChip].
  Future<void> attachFlash({int flashSize = 4 * 1024 * 1024}) async {
    await _command(_opSpiAttach, Uint8List(8), what: 'attaching the flash');
    await _command(
      _opSpiSetParams,
      _u32s([0, flashSize, 64 * 1024, 4 * 1024, 256, 0xffff]),
      what: 'setting the flash size',
    );
  }

  bool get _beginTakesEncryptFlag => _chip != null && _chip != 'esp32';

  /// Erases and writes [data] at [offset]. [onProgress] gets bytes written.
  Future<void> writeFlash(int offset, Uint8List data, {void Function(int written)? onProgress}) async {
    if (offset % 0x1000 != 0) throw ArgumentError('offset must be 4 KB aligned');
    final blocks = (data.length + espFlashBlock - 1) ~/ espFlashBlock;
    final eraseSize = blocks * espFlashBlock;
    final begin = [eraseSize, blocks, espFlashBlock, offset, if (_beginTakesEncryptFlag) 0];
    // Erasing takes up to ~40 s per MB on slow flash chips.
    final eraseMs = 10000 + (40000 * eraseSize / (1024 * 1024)).round();
    await _command(_opFlashBegin, _u32s(begin), timeoutMs: eraseMs, what: 'erasing the flash');
    for (var seq = 0; seq < blocks; seq++) {
      final start = seq * espFlashBlock;
      final block = Uint8List(espFlashBlock)..fillRange(0, espFlashBlock, 0xff);
      block.setRange(0, min(espFlashBlock, data.length - start), data, start);
      final payload = Uint8List(16 + espFlashBlock);
      payload.setRange(0, 16, _u32s([espFlashBlock, seq, 0, 0]));
      payload.setRange(16, payload.length, block);
      var tries = 0;
      while (true) {
        try {
          await _command(_opFlashData, payload, checksum: espChecksum(block), timeoutMs: 5000, what: 'writing');
          break;
        } on EspLoaderException {
          if (++tries >= 3) rethrow;
        }
      }
      onProgress?.call(min(data.length, start + espFlashBlock));
    }
  }

  /// Reads back the MD5 of what is in flash and compares it with [data].
  Future<void> verify(int offset, Uint8List data) async {
    final ms = 5000 + (10000 * data.length / (1024 * 1024)).round();
    final r = await _command(_opFlashMd5, _u32s([offset, data.length, 0, 0]), timeoutMs: ms, what: 'checking');
    // ROM loaders answer with 32 hex characters (stub loaders with 16 bytes).
    final String got;
    if (r.data.length >= 32 + 4) {
      got = String.fromCharCodes(r.data.sublist(0, 32)).toLowerCase();
    } else if (r.data.length >= 16) {
      got = r.data.sublist(0, 16).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    } else {
      throw const EspLoaderException('The board sent an unexpected check result.');
    }
    final want = crypto.md5.convert(data).toString();
    if (got != want) {
      throw const EspLoaderException('What was written does not match the file. Try again with another cable.');
    }
  }

  /// Leaves download mode and starts the new firmware.
  Future<void> finishAndReset() async {
    try {
      // An empty FLASH_BEGIN + FLASH_END(stay) leaves the flash in a clean state.
      await _command(_opFlashBegin, _u32s([0, 0, espFlashBlock, 0, if (_beginTakesEncryptFlag) 0]), what: 'finishing');
      await _command(_opFlashEnd, _u32s([1]), what: 'finishing');
    } on EspLoaderException {
      // Not fatal: the reset below starts the firmware anyway.
    }
    await link.setRts(true);
    await Future<void>.delayed(_ms(200));
    await link.setRts(false);
  }
}

/// One file to write.
class FlashPart {
  final int offset;
  final Uint8List data;
  const FlashPart(this.offset, this.data);
}

/// Whole first-install sequence: connect, check the chip, write and verify
/// every part, restart. [onProgress] gets 0..1 over all parts.
Future<void> flashEsp32({
  required SerialLink link,
  required String expectedChip,
  required List<FlashPart> parts,
  void Function(String step)? onStep,
  void Function(double fraction)? onProgress,
  double timeScale = 1,
}) async {
  final loader = EspRomLoader(link, log: onStep, timeScale: timeScale);
  try {
    onStep?.call('Connecting to the board…');
    await loader.connect();
    final chip = await loader.detectChip();
    if (chip != expectedChip) {
      throw EspLoaderException(
        'This board has an ${_label(chip)} chip, but the firmware you picked is for ${_label(expectedChip)}. '
        'Go back and pick your board again.',
      );
    }
    await loader.attachFlash();
    final total = parts.fold<int>(0, (n, p) => n + p.data.length);
    var before = 0;
    for (final p in parts) {
      onStep?.call('Writing… (keep the cable connected)');
      await loader.writeFlash(p.offset, p.data, onProgress: (w) => onProgress?.call((before + w) / total));
      onStep?.call('Checking what was written…');
      await loader.verify(p.offset, p.data);
      before += p.data.length;
    }
    onProgress?.call(1);
    onStep?.call('Restarting the board…');
    await loader.finishAndReset();
  } finally {
    await loader.dispose();
  }
}

String _label(String chip) => switch (chip) {
  'esp32' => 'ESP32',
  final c when c.startsWith('esp32') => 'ESP32-${c.substring(5).toUpperCase()}',
  final c => c,
};
