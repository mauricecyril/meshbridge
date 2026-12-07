// Firmware catalog parsing, the signed descriptor text and release
// signatures. The signature vector was made with tools/sign-firmware.py and a
// fixed TEST-ONLY key, so this also checks Python, Dart (and, through the
// same descriptor text, the firmware) agree.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshbridge_mobile/src/core/remote_proto.dart';
import 'package:meshbridge_mobile/src/firmware/firmware_catalog.dart';

const _testKey =
    '04471c3e758c4904285bba7e53118ed0f524adeb0757d25bd2f8e7b0d76dfa714c'
    'dd520f7aca8a8b917acc37f51de8f0c9bbe3ad858382e702dc25a12d09f7a858';
const _sig =
    '888e4e11f36d8685bdecb549e875e16e876cbe27ff8d563f9b8d0120c93c04d9'
    'a3169d5571ed2de7efcfdc686353ddef7e8afe82c87bbd9912198ed83da40163';

Uint8List _image() => Uint8List.fromList([for (var r = 0; r < 4; r++) ...List.generate(256, (i) => i)]);

Map<String, Object?> _board({Map<String, Object?> override = const {}}) => {
  'slug': 'm5stack_atoms3',
  'name': 'M5Stack AtomS3',
  'picture': 'cube',
  'pair': 'Hold the button.',
  'boot': 'Hold reset.',
  'board': 'M5STACK_ATOMS3',
  'chip': 'esp32s3',
  'update': 'esp',
  'app': {'file': 'meshbridge_ble-m5stack_atoms3.bin', 'size': 1024, 'sha256': sha256Hex(_image()), 'sig': _sig},
  'flash': [
    {'file': 'b.bin', 'size': 100, 'sha256': '0' * 64, 'offset': 0},
    {'file': 'meshbridge_ble-m5stack_atoms3.bin', 'size': 1024, 'sha256': sha256Hex(_image()), 'offset': 0x10000},
  ],
  ...override,
};

List<int> _catalog(List<Object?> boards, {Object? version = '0.2.0+gtest'}) => utf8.encode(
  jsonEncode({
    'schema': 1,
    'version': version,
    'signed': true,
    'public_key': _testKey,
    'groups': [
      {'title': 'ESP32-S3', 'boards': boards},
    ],
  }),
);

void main() {
  test('descriptor text is exactly what the firmware and the signing tool build', () {
    final d = otaDescriptor(
      'M5STACK_ATOMS3',
      '0.2.0',
      1234,
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    );
    expect(
      ascii.decode(d),
      'meshbridge-ota-v1\nboard=M5STACK_ATOMS3\nversion=0.2.0\nsize=1234\n'
      'sha256=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\n',
    );
    expect(() => otaDescriptor('BAD BOARD', '1', 1, '0' * 64), throwsArgumentError);
    expect(() => otaDescriptor('B', '1 2', 1, '0' * 64), throwsArgumentError);
    expect(() => otaDescriptor('B', '1', 1, 'XYZ'), throwsArgumentError);
  });

  test('release signature from tools/sign-firmware.py verifies, and only for its own data', () {
    final key = bytesOfHex(_testKey)!;
    final sig = bytesOfHex(_sig)!;
    final img = _image();
    final good = otaDescriptor('M5STACK_ATOMS3', '0.2.0+gtest', img.length, sha256Hex(img));
    expect(verifyReleaseSignature(key, good, sig), isTrue);
    // Same file, other board / version: refused.
    expect(
      verifyReleaseSignature(key, otaDescriptor('ESP32S3_DEV', '0.2.0+gtest', img.length, sha256Hex(img)), sig),
      isFalse,
    );
    expect(
      verifyReleaseSignature(key, otaDescriptor('M5STACK_ATOMS3', '0.2.1', img.length, sha256Hex(img)), sig),
      isFalse,
    );
    // Tampered signature, wrong key, junk: refused without throwing.
    final bad = Uint8List.fromList(sig)..[10] ^= 1;
    expect(verifyReleaseSignature(key, good, bad), isFalse);
    final otherKey = Uint8List.fromList(key)..[5] ^= 1;
    expect(verifyReleaseSignature(otherKey, good, sig), isFalse);
    expect(verifyReleaseSignature(Uint8List(65), good, sig), isFalse);
    expect(verifyReleaseSignature(key, good, Uint8List(64)), isFalse);
    expect(verifyReleaseSignature(key, good, Uint8List(3)), isFalse);
  });

  test('catalog parses a good board and its files', () {
    final c = FirmwareCatalog.parse(_catalog([_board()]));
    expect(c.version, '0.2.0+gtest');
    expect(c.signed, isTrue);
    final b = c.forBoard('M5STACK_ATOMS3')!;
    expect(b.update, OtaMode.esp);
    expect(b.updateFile!.name, 'meshbridge_ble-m5stack_atoms3.bin');
    expect(b.updateFile!.signature!.length, 64);
    expect(b.flash.map((f) => f.offset), [0, 0x10000]);
    expect(b.canFlashOverUsb, isTrue);
    expect(c.forBoard('OTHER'), isNull);
  });

  test('catalog drops hostile or broken entries', () {
    final bad = [
      _board(override: {'slug': '../../etc'}),
      _board(override: {'board': 'has space'}),
      _board(override: {'chip': 'x86'}),
      _board(override: {'update': 'magic'}),
      _board(
        override: {
          'app': {'file': '../evil.bin', 'size': 10, 'sha256': '0' * 64},
        },
      ),
      _board(
        override: {
          'app': {'file': 'big.bin', 'size': maxFirmwareBytes + 1, 'sha256': '0' * 64},
        },
      ),
      _board(
        override: {
          'app': {'file': 'a.bin', 'size': 10, 'sha256': 'not-hex'},
        },
      ),
      _board(
        override: {
          'app': {'file': 'a.bin', 'size': 10, 'sha256': '0' * 64, 'sig': 'zz'},
        },
      ),
      _board(
        override: {
          'flash': [
            {'file': 'b.bin', 'size': 100, 'sha256': '0' * 64, 'offset': 123}, // not 4 KB aligned
          ],
        },
      ),
    ];
    for (final b in bad) {
      // The board is dropped, leaving no boards: FormatException.
      expect(() => FirmwareCatalog.parse(_catalog([b])), throwsFormatException, reason: jsonEncode(b));
    }
    // Control characters in names are cleaned, long text is cut.
    final c = FirmwareCatalog.parse(
      _catalog([
        _board(override: {'name': 'Atom\u0000\u001b[31m ${'x' * 500}'}),
      ]),
    );
    expect(c.boards.single.name.contains('\u0000'), isFalse);
    expect(c.boards.single.name.length, lessThanOrEqualTo(120));
  });

  test('catalog refuses junk', () {
    expect(() => FirmwareCatalog.parse(utf8.encode('not json')), throwsFormatException);
    expect(() => FirmwareCatalog.parse(utf8.encode('{"schema": 2}')), throwsFormatException);
    expect(() => FirmwareCatalog.parse(_catalog([_board()], version: 'bad version')), throwsFormatException);
    expect(() => FirmwareCatalog.parse(List.filled(maxCatalogBytes + 1, 32)), throwsFormatException);
  });

  test('checkFirmware: size, checksum, signature', () {
    final img = _image();
    final file = FirmwareFile('a.bin', img.length, sha256Hex(img), signature: bytesOfHex(_sig));
    final key = bytesOfHex(_testKey)!;
    expect(
      checkFirmware(bytes: img, file: file, board: 'M5STACK_ATOMS3', version: '0.2.0+gtest', bridgeKey: key).ok,
      isTrue,
    );
    expect(checkFirmware(bytes: img, file: file, board: 'M5STACK_ATOMS3', version: '0.2.0+gtest').ok, isTrue);
    // Damaged download.
    final broken = Uint8List.fromList(img)..[100] ^= 0xff;
    expect(checkFirmware(bytes: broken, file: file, board: 'M5STACK_ATOMS3', version: '0.2.0+gtest').ok, isFalse);
    // Short download.
    expect(
      checkFirmware(bytes: img.sublist(1), file: file, board: 'M5STACK_ATOMS3', version: '0.2.0+gtest').ok,
      isFalse,
    );
    // Wrong board for this signature.
    expect(
      checkFirmware(bytes: img, file: file, board: 'ESP32_DEV', version: '0.2.0+gtest', bridgeKey: key).ok,
      isFalse,
    );
    // A bridge with a key never takes an unsigned file.
    final unsigned = FirmwareFile('a.bin', img.length, sha256Hex(img));
    expect(
      checkFirmware(bytes: img, file: unsigned, board: 'M5STACK_ATOMS3', version: '0.2.0+gtest', bridgeKey: key).ok,
      isFalse,
    );
  });
}
