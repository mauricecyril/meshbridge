// The firmware catalog (firmware.json) that CI publishes with every firmware
// release, and the checks the app runs on downloaded files.
//
// firmware.json lists every board: its name, how it updates (ESP32 "esp" or
// nRF52840 "dfu"), and for each file its size, SHA-256 and, for update files,
// a release signature. It is made by tools/make-release.py. Everything in it
// comes from the network, so it is parsed defensively: unknown fields are
// ignored, bad entries are dropped, sizes are capped.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:pointycastle/export.dart' as pc;

import '../core/remote_proto.dart';

/// Largest file the app downloads or sends (an ESP32 app slot is 1.25 MB on
/// 4 MB boards; nRF52840 packages are smaller).
const int maxFirmwareBytes = 4 * 1024 * 1024;

/// Largest firmware.json the app accepts.
const int maxCatalogBytes = 256 * 1024;

final RegExp _fileNamePattern = RegExp(r'^[A-Za-z0-9._+-]{1,100}$');
final RegExp _slugPattern = RegExp(r'^[a-z0-9_-]{1,40}$');
final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

/// One file of a release.
class FirmwareFile {
  final String name;
  final int size;
  final String sha256;

  /// 64-byte r||s release signature, or null if unsigned.
  final Uint8List? signature;

  /// Where it goes in flash (first install over USB only).
  final int? offset;

  const FirmwareFile(this.name, this.size, this.sha256, {this.signature, this.offset});

  static FirmwareFile? fromJson(Object? j, {bool withOffset = false}) {
    if (j is! Map) return null;
    final name = j['file'], size = j['size'], sha = j['sha256'], sig = j['sig'], off = j['offset'];
    if (name is! String || !_fileNamePattern.hasMatch(name) || name.startsWith('.')) return null;
    if (size is! int || size <= 0 || size > maxFirmwareBytes) return null;
    if (sha is! String || !_sha256Pattern.hasMatch(sha)) return null;
    Uint8List? signature;
    if (sig != null) {
      if (sig is! String || sig.length != 128) return null;
      signature = bytesOfHex(sig);
      if (signature == null) return null;
    }
    int? offset;
    if (withOffset) {
      if (off is! int || off < 0 || off > 16 * 1024 * 1024 || off % 0x1000 != 0) return null;
      offset = off;
    }
    return FirmwareFile(name, size, sha, signature: signature, offset: offset);
  }
}

/// One board in the catalog.
class FirmwareBoard {
  final String slug;
  final String name;
  final String group;

  /// The name the bridge reports in "hello ... board=" (M5STACK_ATOMS3, ...).
  final String board;

  /// esp32, esp32s3, esp32c3, esp32c6 or nrf52840.
  final String chip;

  /// Drawing to show (see ui/board_picture.dart).
  final String picture;

  /// How to open the bridge's pairing window, and how to force the chip
  /// into its USB download mode, in plain words.
  final String pairHint;
  final String bootHint;

  final OtaMode update;

  /// ESP32: the app image (updates over Bluetooth, and the last flash part).
  final FirmwareFile? app;

  /// ESP32: every part for a first install over USB, in flash order.
  final List<FirmwareFile> flash;

  /// nRF52840: the Bluetooth update package and the drag-and-drop file.
  final FirmwareFile? dfu;
  final FirmwareFile? uf2;

  const FirmwareBoard({
    required this.slug,
    required this.name,
    required this.group,
    required this.board,
    required this.chip,
    required this.picture,
    required this.pairHint,
    required this.bootHint,
    required this.update,
    this.app,
    this.flash = const [],
    this.dfu,
    this.uf2,
  });

  /// The file the bridge (or its bootloader) installs over Bluetooth.
  FirmwareFile? get updateFile => update == OtaMode.esp ? app : dfu;

  bool get canFlashOverUsb => update == OtaMode.esp && flash.isNotEmpty;

  static String _text(Object? v, int max) {
    if (v is! String) return '';
    final t = v.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').trim();
    return t.length > max ? t.substring(0, max) : t;
  }

  static FirmwareBoard? fromJson(Object? j, String group) {
    if (j is! Map) return null;
    final slug = j['slug'], board = j['board'], chip = j['chip'];
    if (slug is! String || !_slugPattern.hasMatch(slug)) return null;
    if (board is! String || !isValidBoardName(board)) return null;
    if (chip is! String || !RegExp(r'^(esp32[a-z0-9]*|nrf52840)$').hasMatch(chip)) return null;
    final update = OtaMode.parse(j['update'] as String?);
    if (update == OtaMode.none) return null;
    final name = _text(j['name'], 120);
    if (name.isEmpty) return null;
    final flash = <FirmwareFile>[];
    final rawFlash = j['flash'];
    if (rawFlash is List && rawFlash.length <= 8) {
      for (final p in rawFlash) {
        final f = FirmwareFile.fromJson(p, withOffset: true);
        if (f == null) return null; // a broken part list is unusable as a whole
        flash.add(f);
      }
    }
    final b = FirmwareBoard(
      slug: slug,
      name: name,
      group: group,
      board: board,
      chip: chip,
      picture: _text(j['picture'], 20),
      pairHint: _text(j['pair'], 300),
      bootHint: _text(j['boot'], 300),
      update: update,
      app: FirmwareFile.fromJson(j['app']),
      flash: flash,
      dfu: FirmwareFile.fromJson(j['dfu']),
      uf2: FirmwareFile.fromJson(j['uf2']),
    );
    if (b.updateFile == null) return null;
    return b;
  }
}

class FirmwareCatalog {
  final String version;
  final bool signed;

  /// The release public key (65 bytes), when the release is signed. Only
  /// for display: the app trusts the key the bridge itself reports.
  final Uint8List? publicKey;
  final List<FirmwareBoard> boards;

  const FirmwareCatalog(this.version, this.signed, this.publicKey, this.boards);

  FirmwareBoard? forBoard(String board) {
    for (final b in boards) {
      if (b.board == board) return b;
    }
    return null;
  }

  /// Throws [FormatException] if [bytes] is not a usable catalog.
  static FirmwareCatalog parse(List<int> bytes) {
    if (bytes.length > maxCatalogBytes) throw const FormatException('firmware.json is too large');
    final Object? j;
    try {
      j = jsonDecode(utf8.decode(bytes));
    } catch (_) {
      throw const FormatException('firmware.json is not valid JSON');
    }
    if (j is! Map || j['schema'] != 1) throw const FormatException('firmware.json has an unknown format');
    final version = j['version'];
    if (version is! String || !isValidFirmwareVersion(version)) {
      throw const FormatException('firmware.json has no valid version');
    }
    Uint8List? key;
    final rawKey = j['public_key'];
    if (rawKey is String && rawKey.length == 130) key = bytesOfHex(rawKey);
    final boards = <FirmwareBoard>[];
    final groups = j['groups'];
    if (groups is List) {
      for (final g in groups.take(20)) {
        if (g is! Map) continue;
        final title = FirmwareBoard._text(g['title'], 80);
        final list = g['boards'];
        if (list is! List) continue;
        for (final raw in list.take(50)) {
          final b = FirmwareBoard.fromJson(raw, title);
          if (b != null) boards.add(b);
        }
      }
    }
    if (boards.isEmpty) throw const FormatException('firmware.json lists no boards');
    return FirmwareCatalog(version, j['signed'] == true, key, List.unmodifiable(boards));
  }
}

/// Lower-case hex SHA-256 of [bytes].
String sha256Hex(List<int> bytes) => crypto.sha256.convert(bytes).toString();

/// The text a release signature covers. Must match otaDescriptor() in
/// esp32/meshbridge_ble/ota_logic.h and descriptor() in tools/sign-firmware.py.
Uint8List otaDescriptor(String board, String version, int size, String sha256) {
  if (!isValidBoardName(board) || !isValidFirmwareVersion(version) || size <= 0 || !_sha256Pattern.hasMatch(sha256)) {
    throw ArgumentError('bad descriptor fields');
  }
  return Uint8List.fromList(
    ascii.encode('meshbridge-ota-v1\nboard=$board\nversion=$version\nsize=$size\nsha256=$sha256\n'),
  );
}

/// Checks an ECDSA P-256 / SHA-256 signature (64 bytes, r||s) over
/// [message] with a 65-byte uncompressed public key. Never throws.
bool verifyReleaseSignature(Uint8List publicKey, Uint8List message, Uint8List signature) {
  if (publicKey.length != 65 || publicKey[0] != 4 || signature.length != 64) return false;
  try {
    final domain = pc.ECCurve_secp256r1();
    final q = domain.curve.decodePoint(publicKey);
    if (q == null || q.isInfinity) return false;
    BigInt big(Uint8List b) => b.fold<BigInt>(BigInt.zero, (acc, x) => (acc << 8) | BigInt.from(x));
    final r = big(signature.sublist(0, 32)), s = big(signature.sublist(32));
    final signer = pc.ECDSASigner(pc.SHA256Digest())
      ..init(false, pc.PublicKeyParameter<pc.ECPublicKey>(pc.ECPublicKey(q, domain)));
    return signer.verifySignature(message, pc.ECSignature(r, s));
  } catch (_) {
    return false;
  }
}

/// Result of checking a downloaded or picked file before sending it.
class FirmwareCheck {
  final bool ok;
  final String message;
  const FirmwareCheck(this.ok, this.message);
}

/// Checks [bytes] against [file] (size and SHA-256), and the signature for
/// [board] and [version] if [bridgeKey] is given.
FirmwareCheck checkFirmware({
  required Uint8List bytes,
  required FirmwareFile file,
  required String board,
  required String version,
  Uint8List? bridgeKey,
}) {
  if (bytes.length != file.size) {
    return const FirmwareCheck(false, 'The download is incomplete (wrong size). Try again.');
  }
  final digest = sha256Hex(bytes);
  if (digest != file.sha256) {
    return const FirmwareCheck(false, 'The download is damaged (checksum does not match). Try again.');
  }
  if (bridgeKey != null) {
    final sig = file.signature;
    if (sig == null) {
      return const FirmwareCheck(false, 'This bridge only installs signed firmware, and this file is not signed.');
    }
    if (!verifyReleaseSignature(bridgeKey, otaDescriptor(board, version, bytes.length, digest), sig)) {
      return const FirmwareCheck(
        false,
        'The signature does not match the key built into your bridge. This firmware was not made for it.',
      );
    }
  }
  return FirmwareCheck(
    true,
    bridgeKey != null ? 'Checked: size, checksum and signature are right.' : 'Checked: size and checksum are right.',
  );
}
