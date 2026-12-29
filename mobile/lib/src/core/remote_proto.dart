// The text protocol of the ESP32 Bluetooth bridge's control service
// (esp32/meshbridge_ble, see docs/esp32-ble.md).
//
// The app writes one command line per write to the COMMAND characteristic;
// the bridge answers with one line per notification on OUTPUT. The same
// commands work on the bridge's USB serial console. Lines are plain words
// separated by spaces; "key=value" words carry details.
//
// Everything the bridge sends is treated as untrusted text: lines are
// cleaned of control characters, size-capped and parsed defensively, and
// anything unrecognised is kept only as a log line.

import 'dart:convert';
import 'dart:typed_data';

import 'bridge_core.dart';
import 'passthrough.dart';
import 'text.dart';
import 'wired_screen.dart';

class RemoteUuids {
  static const service = '6f6e7be0-4df4-4e8f-93a3-510a85320351';
  static const command = '6f6e7be1-4df4-4e8f-93a3-510a85320351'; // app -> bridge (write)
  static const output = '6f6e7be2-4df4-4e8f-93a3-510a85320351'; // bridge -> app (notify / read)
  static const ota = '6f6e7be3-4df4-4e8f-93a3-510a85320351'; // app -> bridge firmware chunks (write)
}

/// Protocol version this app understands (the bridge's "hello ... proto=N").
const int remoteProtocolVersion = 1;

/// Which radio slot a line or command is about. In Meshtastic-to-Meshtastic
/// mode the "mt" slot is Meshtastic radio A and the "mc" slot radio B (the
/// protocol keeps the slot names); see [labelIn].
enum RemoteRadioId {
  meshtastic('mt', 'Meshtastic'),
  meshcore('mc', 'MeshCore');

  final String tag;
  final String label;
  const RemoteRadioId(this.tag, this.label);

  /// The radio's name when the bridge runs in [mode].
  String labelIn(BridgeMode mode) => this == meshtastic ? mode.meshtasticName : mode.otherName;

  /// True if this slot holds a Meshtastic radio in [mode].
  bool isMeshtasticIn(BridgeMode mode) => this == meshtastic || mode.twoMeshtastic;

  static RemoteRadioId? parse(String s) => switch (s) {
    'mt' => meshtastic,
    'mc' => meshcore,
    _ => null,
  };
}

/// Connection state of one radio, as the bridge reports it.
enum RemoteRadioState {
  off('not set'),
  waiting('waiting to retry'),
  searching('searching'),
  connecting('connecting'),
  pairing('pairing'),
  setup('starting'),
  ready('connected'),
  unknown('unknown');

  final String label;
  const RemoteRadioState(this.label);

  static RemoteRadioState parse(String s) =>
      RemoteRadioState.values.firstWhere((v) => v.name == s, orElse: () => RemoteRadioState.unknown);
}

class RemoteRadioStatus {
  final RemoteRadioId radio;
  final RemoteRadioState state;
  final String? address; // null when not chosen
  final bool hasPin;
  final String? name;
  final bool waitingForPin;

  const RemoteRadioStatus({
    required this.radio,
    this.state = RemoteRadioState.unknown,
    this.address,
    this.hasPin = false,
    this.name,
    this.waitingForPin = false,
  });
}

/// A radio found by the bridge's "scan" command.
class RemoteFound {
  final String address;
  final RemoteRadioId? kind;
  final int rssi;
  final String name;
  const RemoteFound(this.address, this.kind, this.rssi, this.name);
}

sealed class RemoteLine {
  const RemoteLine();
}

class RemoteHello extends RemoteLine {
  final int protocol;
  final String firmware;

  /// Chip the bridge runs on (`esp32s3`, `nrf52840`, ...), or null for
  /// older firmware that does not say.
  final String? chip;

  /// Board name update packages are made for (`M5STACK_ATOMS3`,
  /// `NRF52840_S140V6`, ...), or null for firmware without updates.
  final String? board;

  /// How this bridge takes firmware updates over Bluetooth: [OtaMode.esp]
  /// (it writes them itself), [OtaMode.dfu] (its bootloader does) or
  /// [OtaMode.none] (older firmware, or a board without a spare app slot:
  /// update over USB once).
  final OtaMode otaMode;

  /// True if the bridge only installs firmware signed with its release key.
  final bool signedOnly;

  /// What the bridge connects, or null for older firmware that only does
  /// MeshCore-Meshtastic (and has no "mode" command).
  final BridgeMode? mode;

  /// Encrypted passthrough setting (Meshtastic-to-Meshtastic), or null for
  /// older firmware that does not have it.
  final Passthrough? passthrough;

  /// True if the firmware has the "set" command (relay settings).
  final bool hasSettings;

  const RemoteHello(
    this.protocol,
    this.firmware, [
    this.chip,
    this.board,
    this.otaMode = OtaMode.none,
    this.signedOnly = false,
    this.mode,
    this.passthrough,
    this.hasSettings = false,
  ]);

  /// [chip] the way people write it, e.g. "ESP32-S3" or "nRF52840".
  String? get chipLabel => switch (chip) {
    null => null,
    'nrf52840' => 'nRF52840',
    'esp32s3' => 'ESP32-S3',
    'esp32' => 'ESP32',
    final c when c.startsWith('esp32') => 'ESP32-${c.substring(5).toUpperCase()}',
    final c => c,
  };
}

enum OtaMode {
  esp,
  dfu,
  none;

  static OtaMode parse(String? s) => switch (s) {
    'esp' => esp,
    'dfu' => dfu,
    _ => none,
  };
}

/// `ota ack <offset>`: the bridge has stored everything before [offset].
class RemoteOtaAck extends RemoteLine {
  final int offset;
  const RemoteOtaAck(this.offset);
}

/// `ota nak <offset>`: a chunk went missing; send again from [offset].
class RemoteOtaNak extends RemoteLine {
  final int offset;
  const RemoteOtaNak(this.offset);
}

/// `ota state=... mode=... ...`: the update state.
class RemoteOtaStatus extends RemoteLine {
  /// idle, receiving or unconfirmed.
  final String state;
  final OtaMode mode;
  final bool signedOnly;
  final String? board;
  final int received, size, confirmInSeconds;
  const RemoteOtaStatus({
    required this.state,
    required this.mode,
    required this.signedOnly,
    this.board,
    this.received = 0,
    this.size = 0,
    this.confirmInSeconds = 0,
  });

  bool get unconfirmed => state == 'unconfirmed';
}

/// `ota key <130 hex digits | none>`: the release key built into the bridge.
class RemoteOtaKey extends RemoteLine {
  /// 65 bytes (uncompressed P-256 point), or null for none.
  final Uint8List? key;
  const RemoteOtaKey(this.key);
}

class RemoteRadioLine extends RemoteLine {
  final RemoteRadioStatus status;
  const RemoteRadioLine(this.status);
}

class RemoteChan extends RemoteLine {
  final ChannelPair pair;
  const RemoteChan(this.pair);
}

/// Ends a list of [RemoteChan] lines; [count] pairs were sent.
class RemoteChanEnd extends RemoteLine {
  final int count;
  const RemoteChanEnd(this.count);
}

/// `passthrough <off|channels|all> state=... why=... a2b=N b2a=N`.
class RemotePassthrough extends RemoteLine {
  final Passthrough setting;

  /// off, waiting, setting_up, on or error.
  final String state;

  /// Why (a firmware word such as `mqtt_own_network`), or null.
  final String? why;
  final int aToB, bToA;
  const RemotePassthrough(this.setting, this.state, this.why, this.aToB, this.bToA);

  /// [state] and [why] in plain words.
  String get stateText {
    final reason = switch (why) {
      null => '',
      'radios_not_ready' => ' (waiting for both radios)',
      'no_matching_channel' => ' (no channel pair has the same name and key on both radios)',
      'radios_restarting' => ' (the radios restart once with the new settings)',
      'mqtt_own_network' => ' (a radio\'s MQTT uses its own Wi-Fi; turn MQTT off on it in the Meshtastic app)',
      'settings_did_not_stick' => ' (a radio did not keep the settings; set it again to retry)',
      'write_failed' => ' (could not write the radio settings; set it again to retry)',
      final w => ' ($w)',
    };
    final word = switch (state) {
      'on' => 'on',
      'off' => 'off',
      'waiting' => 'waiting',
      'setting_up' => 'setting up the radios',
      'error' => 'not possible',
      final s => s,
    };
    return '$word$reason';
  }
}

/// `ptchan <B slot> <A slot> encrypted|text`: how a channel pair crosses.
class RemotePtChan extends RemoteLine {
  final int meshcore, meshtastic;
  final bool encrypted;
  const RemotePtChan(this.meshcore, this.meshtastic, this.encrypted);
}

class RemoteStats extends RemoteLine {
  final int toMeshtastic, toMeshcore, dropped, freeHeap, uptimeSeconds;
  final bool pairingOpen;

  /// Why the bridge last started (firmware word, e.g. `power_on`), or null
  /// for older firmware. See [bootReasonText].
  final String? bootReason;
  const RemoteStats(
    this.toMeshtastic,
    this.toMeshcore,
    this.dropped,
    this.freeHeap,
    this.uptimeSeconds,
    this.pairingOpen, [
    this.bootReason,
  ]);

  /// [bootReason] in plain words, or null when unknown.
  String? get bootReasonText => switch (bootReason) {
    null => null,
    'power_on' => 'switched on (or power came back)',
    'power_dip' => 'its power supply dipped',
    'watchdog' => 'it stopped responding and restarted itself',
    'crash' => 'a firmware error; it restarted itself',
    'restart' => 'a restart command',
    'recovery' => 'a radio was unreachable for a long time; it restarted its Bluetooth',
    'low_memory' => 'memory ran low; it restarted itself',
    'reset_button' => 'its reset button was pressed',
    'software_reset' => 'a firmware error or a firmware update',
    'update' => 'a firmware update',
    _ => 'an unknown reason',
  };
}

class RemoteFoundLine extends RemoteLine {
  final RemoteFound found;
  const RemoteFoundLine(this.found);
}

class RemoteScanStarted extends RemoteLine {
  const RemoteScanStarted();
}

class RemoteScanDone extends RemoteLine {
  const RemoteScanDone();
}

class RemotePinNeeded extends RemoteLine {
  final RemoteRadioId radio;
  const RemotePinNeeded(this.radio);
}

class RemoteOk extends RemoteLine {
  final String command;

  /// "key=value" details, e.g. for "ok test mt=sent mtch=0 mc=sent mcch=0".
  final Map<String, String> details;

  /// The word after the command, if it is not a detail: "begin" in
  /// "ok ota begin chunk=240".
  final String? sub;
  const RemoteOk(this.command, [this.details = const {}, this.sub]);
}

/// The bridge gave up on one attempt to reach a radio (it retries by itself).
class RemoteFailure extends RemoteLine {
  final RemoteRadioId radio;
  final String code; // see FailureHelp.forCode
  final String text; // the bridge's own short wording
  const RemoteFailure(this.radio, this.code, this.text);
}

class RemoteError extends RemoteLine {
  final String command;
  final String message;
  const RemoteError(this.command, this.message);
}

/// `setting <name> <value> min=.. max=.. rec=.. off=0|1` (a number) or
/// `setting <name> <tag> rec=<tag> tag=1` (a tag): one relay setting of the
/// bridge board, its allowed range and recommended value.
class RemoteSetting extends RemoteLine {
  final String key;

  /// The number, for a number setting (null for a tag).
  final int? number;

  /// The text, for a tag (null for a number).
  final String? tag;
  final int min, max;
  final String recommended;

  /// 0 is also allowed and means "off".
  final bool zeroOff;
  const RemoteSetting(
    this.key, {
    this.number,
    this.tag,
    this.min = 0,
    this.max = 0,
    required this.recommended,
    this.zeroOff = false,
  });

  bool get isTag => tag != null;
}

/// `setting-end <count>`: the end of a list of [RemoteSetting] lines.
class RemoteSettingEnd extends RemoteLine {
  final int count;
  const RemoteSettingEnd(this.count);
}

/// `screen builtin`, `screen none` or `screen <display> state=... sda=..`: the
/// bridge's own screen. Sent by ESP32 firmware that can use a wired screen.
class RemoteScreen extends RemoteLine {
  /// The screen is part of the board: nothing to set.
  final bool builtIn;

  /// The wired screen that is set, or null for none (or one that is newer
  /// than this app).
  final WiredScreen? wired;

  /// The display's name if [wired] is null although one is set.
  final String? unknownDisplay;

  /// ok, not_found, no_memory or crashed.
  final String state;
  const RemoteScreen({this.builtIn = false, this.wired, this.unknownDisplay, this.state = 'ok'});

  bool get working => state == 'ok';

  /// [state] in plain words.
  String get stateText => switch (state) {
    'ok' => wired != null && !wired!.isI2c ? 'on (this kind can\'t tell the bridge if it shows a picture)' : 'on',
    'not_found' => 'not found: no screen answers on these pins',
    'no_memory' => 'off: the board has too little memory for this size',
    'crashed' => 'off: the bridge crashed while starting it. Check the pins and save again',
    final s => s,
  };
}

/// Free text for the activity log (also used for anything unrecognised).
class RemoteLog extends RemoteLine {
  final String text;
  const RemoteLog(this.text);
}

class RemoteHelp extends RemoteLine {
  final String text;
  const RemoteHelp(this.text);
}

const int _maxLineChars = 240;

/// Decodes one notification into a clean line of text.
String decodeRemoteLine(Uint8List bytes) {
  final raw = utf8.decode(bytes.length > 512 ? bytes.sublist(0, 512) : bytes, allowMalformed: true);
  return cleanText(raw, _maxLineChars);
}

final RegExp _addressPattern = RegExp(r'^[0-9a-f]{2}(:[0-9a-f]{2}){5}$');
final RegExp _pinPattern = RegExp(r'^[0-9]{6}$');
final RegExp _boardPattern = RegExp(r'^[A-Za-z0-9_.-]{1,40}$');
final RegExp _versionPattern = RegExp(r'^[A-Za-z0-9.+_-]{1,31}$');
final RegExp _hexPattern = RegExp(r'^[0-9a-fA-F]*$');

/// True for a firmware version word the bridge accepts (e.g. 0.2.0+g1a2b3c4).
bool isValidFirmwareVersion(String s) => _versionPattern.hasMatch(s);

/// True for a board name as the bridge reports it (e.g. M5STACK_ATOMS3).
bool isValidBoardName(String s) => _boardPattern.hasMatch(s);

/// Lower-case hex of [bytes].
String hexOf(List<int> bytes) => bytes.map((b) => (b & 0xff).toRadixString(16).padLeft(2, '0')).join();

/// Bytes of an even-length hex string, or null if it is not one.
Uint8List? bytesOfHex(String s) {
  if (s.length.isOdd || !_hexPattern.hasMatch(s)) return null;
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(2 * i, 2 * i + 2), radix: 16);
  }
  return out;
}

/// True for a Bluetooth address such as "aa:bb:cc:dd:ee:ff" (either case).
bool isValidAddress(String s) => _addressPattern.hasMatch(s.toLowerCase()) && s != '00:00:00:00:00:00';

/// True for a six-digit pairing PIN.
bool isValidPin(String s) => _pinPattern.hasMatch(s);

Map<String, String> _keyValues(Iterable<String> words) => {
  for (final w in words)
    if (w.contains('=')) w.substring(0, w.indexOf('=')): w.substring(w.indexOf('=') + 1),
};

int _int(String? s) => int.tryParse(s ?? '') ?? 0;

final _settingKey = RegExp(r'^[a-z][a-z0-9_]{0,23}$');
final _tagPattern = RegExp(r'^[!-~]{2,8}$');

String? _dash(String? s) => (s == null || s == '-' || s.isEmpty) ? null : s;

Direction? _direction(String s) => switch (s) {
  'both' => Direction.both,
  'mc2mt' => Direction.mcToMt,
  'mt2mc' => Direction.mtToMc,
  _ => null,
};

String directionWord(Direction d) => switch (d) {
  Direction.both => 'both',
  Direction.mcToMt => 'mc2mt',
  Direction.mtToMc => 'mt2mc',
};

/// Parses one line from the bridge. Never throws.
RemoteLine parseRemoteLine(String line) {
  final words = line.split(' ').where((w) => w.isNotEmpty).toList();
  if (words.isEmpty) return const RemoteLog('');
  final rest = words.skip(1).join(' ');
  switch (words[0]) {
    case 'hello':
      final kv = _keyValues(words.skip(1));
      final board = kv['board'];
      return RemoteHello(
        _int(kv['proto']),
        kv['fw'] ?? '?',
        kv['hw'],
        board != null && isValidBoardName(board) ? board : null,
        OtaMode.parse(kv['ota']),
        kv['signed'] == '1',
        BridgeMode.parse(kv['mode']),
        kv.containsKey('pt') ? Passthrough.parse(kv['pt']) : null,
        kv['set'] == '1',
      );
    case 'setting' when words.length >= 3 && _settingKey.hasMatch(words[1]):
      final kv = _keyValues(words.skip(3));
      if (kv['tag'] == '1') {
        final rec = kv['rec'] ?? '';
        if (_tagPattern.hasMatch(words[2])) return RemoteSetting(words[1], tag: words[2], recommended: rec);
      } else {
        final v = int.tryParse(words[2]), lo = int.tryParse(kv['min'] ?? ''), hi = int.tryParse(kv['max'] ?? '');
        if (v != null && lo != null && hi != null && v >= 0 && lo >= 0 && hi >= lo && hi <= 65535) {
          return RemoteSetting(
            words[1],
            number: v,
            min: lo,
            max: hi,
            recommended: kv['rec'] ?? '',
            zeroOff: kv['off'] == '1',
          );
        }
      }
    case 'setting-end':
      return RemoteSettingEnd(words.length > 1 ? _int(words[1]) : 0);
    case 'passthrough' when words.length >= 2:
      final kv = _keyValues(words.skip(2));
      return RemotePassthrough(
        Passthrough.parse(words[1]),
        kv['state'] ?? 'off',
        _dash(kv['why']),
        _int(kv['a2b']),
        _int(kv['b2a']),
      );
    case 'screen' when words.length >= 2:
      if (words[1] == 'builtin') return const RemoteScreen(builtIn: true);
      if (words[1] == 'none') return const RemoteScreen();
      final kv = _keyValues(words.skip(2));
      final wired = WiredScreen.parse(words[1], kv);
      return RemoteScreen(wired: wired, unknownDisplay: wired == null ? words[1] : null, state: kv['state'] ?? 'ok');
    case 'ptchan' when words.length >= 4:
      final mc = int.tryParse(words[1]), mt = int.tryParse(words[2]);
      if (mc != null && mt != null) return RemotePtChan(mc, mt, words[3] == 'encrypted');
    case 'ota' when words.length >= 2:
      switch (words[1]) {
        case 'ack' when words.length >= 3:
          final n = int.tryParse(words[2]);
          if (n != null && n >= 0) return RemoteOtaAck(n);
        case 'nak' when words.length >= 3:
          final n = int.tryParse(words[2]);
          if (n != null && n >= 0) return RemoteOtaNak(n);
        case 'key' when words.length >= 3:
          if (words[2] == 'none') return const RemoteOtaKey(null);
          final k = words[2].length == 130 ? bytesOfHex(words[2]) : null;
          if (k != null && k[0] == 4) return RemoteOtaKey(k);
        default:
          final kv = _keyValues(words.skip(1));
          if (kv.containsKey('state')) {
            final board = kv['board'];
            return RemoteOtaStatus(
              state: kv['state']!,
              mode: OtaMode.parse(kv['mode']),
              signedOnly: kv['signed'] == '1',
              board: board != null && isValidBoardName(board) ? board : null,
              received: _int(kv['got']),
              size: _int(kv['size']),
              confirmInSeconds: _int(kv['confirm_in']),
            );
          }
      }
    case 'radio' when words.length >= 3:
      final id = RemoteRadioId.parse(words[1]);
      if (id == null) break;
      final kv = _keyValues(words.skip(3));
      final addr = _dash(kv['addr']);
      return RemoteRadioLine(
        RemoteRadioStatus(
          radio: id,
          state: RemoteRadioState.parse(words[2]),
          address: addr != null && isValidAddress(addr) ? addr.toLowerCase() : null,
          hasPin: kv['pin'] == 'set',
          name: _dash(kv['name']),
          waitingForPin: kv['pin_wait'] == '1',
        ),
      );
    case 'chan' when words.length >= 4:
      final mc = int.tryParse(words[1]), mt = int.tryParse(words[2]);
      final dir = _direction(words[3]);
      if (mc == null || mt == null || dir == null) break;
      final pair = ChannelPair.fromJson({'meshcore': mc, 'meshtastic': mt, 'direction': dir.name});
      if (pair != null) return RemoteChan(pair);
    case 'chan-end':
      return RemoteChanEnd(words.length > 1 ? _int(words[1]) : 0);
    case 'stats':
      final kv = _keyValues(words.skip(1));
      return RemoteStats(
        _int(kv['tomt']),
        _int(kv['tomc']),
        _int(kv['dropped']),
        _int(kv['heap']),
        _int(kv['up']),
        kv['pairing'] == '1',
        kv['boot'],
      );
    case 'found' when words.length >= 5:
      final addr = words[1].toLowerCase();
      if (!isValidAddress(addr)) break;
      return RemoteFoundLine(
        RemoteFound(addr, RemoteRadioId.parse(words[2]), _int(words[3]), _dash(words.sublist(4).join(' ')) ?? ''),
      );
    case 'scan':
      if (words.length > 1 && words[1] == 'done') return const RemoteScanDone();
      if (words.length > 1 && words[1] == 'started') {
        return const RemoteScanStarted();
      }
    case 'pin-needed' when words.length >= 2:
      final id = RemoteRadioId.parse(words[1]);
      if (id != null) return RemotePinNeeded(id);
    case 'ok':
      return RemoteOk(
        words.length > 1 ? words[1] : '',
        _keyValues(words.skip(2)),
        words.length > 2 && !words[2].contains('=') ? words[2] : null,
      );
    case 'fail' when words.length >= 3:
      final id = RemoteRadioId.parse(words[1]);
      if (id != null) {
        return RemoteFailure(id, words[2], words.skip(3).join(' '));
      }
    case 'err':
      return RemoteError(words.length > 1 ? words[1] : '', words.length > 2 ? words.skip(2).join(' ') : 'failed');
    case 'log':
      return RemoteLog(rest);
    case 'help':
      return RemoteHelp(rest);
  }
  return RemoteLog(line);
}

/// Builds command lines. Every argument is checked, so text from the UI can
/// never smuggle extra words into a command. Throws [ArgumentError] on bad
/// input.
class RemoteCommand {
  static Uint8List _line(String s) => Uint8List.fromList(utf8.encode(s));

  static Uint8List status() => _line('status');

  static Uint8List scan({int seconds = 10}) {
    if (seconds < 1 || seconds > 30) {
      throw ArgumentError.value(seconds, 'seconds', '1-30');
    }
    return _line('scan $seconds');
  }

  static Uint8List setRadio(RemoteRadioId r, String address, {String? pin}) {
    if (!isValidAddress(address)) throw ArgumentError.value(address, 'address');
    if (pin != null && !isValidPin(pin)) {
      throw ArgumentError('PIN must be 6 digits');
    }
    return _line('radio ${r.tag} ${address.toLowerCase()}${pin != null ? ' $pin' : ''}');
  }

  static Uint8List forgetRadio(RemoteRadioId r) => _line('radio ${r.tag} none');

  static Uint8List setPin(RemoteRadioId r, String pin) {
    if (!isValidPin(pin)) throw ArgumentError('PIN must be 6 digits');
    return _line('pin ${r.tag} $pin');
  }

  static Uint8List clearPin(RemoteRadioId r) => _line('pin ${r.tag} none');

  static Uint8List addPair(ChannelPair p) =>
      _line('chan add ${p.meshcore} ${p.meshtastic} ${directionWord(p.direction)}');

  static Uint8List removePair(ChannelPair p) => _line('chan del ${p.meshcore} ${p.meshtastic}');

  static Uint8List clearPairs() => _line('chan clear');

  /// Switch what the bridge connects. If it changes, the bridge forgets the
  /// second radio, resets the channel pairs to primary <-> primary and
  /// restarts.
  static Uint8List setMode(BridgeMode m) => _line('mode ${m.word}');

  /// Encrypted passthrough (Meshtastic-to-Meshtastic): off, channels or all.
  static Uint8List setPassthrough(Passthrough p) => _line('passthrough ${p.word}');

  /// List the relay settings ("setting" lines, then "setting-end").
  static Uint8List listSettings() => _line('set');

  /// Change one relay setting. [value] is a whole number (or "off" where 0
  /// means off) or, for a tag, 2-8 printable characters without spaces.
  static Uint8List setSetting(String key, String value) {
    if (!_settingKey.hasMatch(key)) throw ArgumentError.value(key, 'key');
    if (!RegExp(r'^(\d{1,5}|off)$').hasMatch(value) && !_tagPattern.hasMatch(value)) {
      throw ArgumentError.value(value, 'value');
    }
    return _line('set $key $value');
  }

  /// One relay setting back to the recommended value.
  static Uint8List resetSetting(String key) {
    if (!_settingKey.hasMatch(key)) throw ArgumentError.value(key, 'key');
    return _line('set $key default');
  }

  /// Every relay setting and tag back to the recommended values.
  static Uint8List resetAllSettings() => _line('set defaults');

  /// Use a screen wired to the board. The bridge checks the pins, saves them
  /// and restarts.
  static Uint8List setScreen(WiredScreen screen) => _line('screen set ${screen.command}');

  /// No screen. The bridge restarts.
  static Uint8List screenOff() => _line('screen off');

  /// Pair with the radio again from scratch, right now.
  static Uint8List pair(RemoteRadioId r) => _line('pair ${r.tag}');

  /// Send a tagged test message into both meshes on the first channel pair.
  static Uint8List test() => _line('test');

  static Uint8List reconnect([RemoteRadioId? r]) => _line(r == null ? 'reconnect' : 'reconnect ${r.tag}');

  static Uint8List openPairing() => _line('pairing');

  // Firmware updates (see docs/firmware-updates.md).

  static Uint8List otaStatus() => _line('ota status');
  static Uint8List otaKey() => _line('ota key');
  static Uint8List otaConfirm() => _line('ota confirm');
  static Uint8List otaAbort() => _line('ota abort');
  static Uint8List otaEnd() => _line('ota end');

  /// nRF52840: restart into the bootloader's Bluetooth update mode.
  static Uint8List otaDfu() => _line('ota dfu');

  static Uint8List otaBegin(int size, String sha256Hex, String version) {
    if (size <= 0 || size > 16 * 1024 * 1024) {
      throw ArgumentError.value(size, 'size');
    }
    if (sha256Hex.length != 64 || bytesOfHex(sha256Hex) == null) {
      throw ArgumentError.value(sha256Hex, 'sha256Hex');
    }
    if (!isValidFirmwareVersion(version)) {
      throw ArgumentError.value(version, 'version');
    }
    return _line('ota begin $size ${sha256Hex.toLowerCase()} $version');
  }

  static Uint8List otaSig(Uint8List signature) {
    if (signature.length != 64) throw ArgumentError('signature must be 64 bytes');
    return _line('ota sig ${hexOf(signature)}');
  }
}

/// Plain-language explanation of a [RemoteFailure], for people setting the
/// bridge up for the first time.
class FailureHelp {
  final String title;
  final String advice;

  /// True if a wrong or missing PIN is the likely cause.
  final bool aboutPin;

  /// True if the radio probably isn't reachable (off, busy, far away).
  final bool aboutReach;

  const FailureHelp(this.title, this.advice, {this.aboutPin = false, this.aboutReach = false});

  static FailureHelp forCode(String code, RemoteRadioId radio, [BridgeMode mode = BridgeMode.meshcoreMeshtastic]) {
    final name = radio.labelIn(mode);
    final isMt = radio.isMeshtasticIn(mode);
    final otherApp = isMt ? 'the Meshtastic app' : 'the MeshCore app';
    return switch (code) {
      'not_found' => FailureHelp(
        'The bridge can\'t see the $name radio',
        'Make sure the radio is switched on and its Bluetooth is on'
            '${isMt ? ' (and Wi-Fi is off: it turns Bluetooth off)' : ''}. '
            'Disconnect it from $otherApp or switch your phone\'s Bluetooth off for a moment: a radio '
            'talks to only one device at a time. Move it closer to the bridge.',
        aboutReach: true,
      ),
      'connect_failed' || 'timeout' => FailureHelp(
        'Couldn\'t connect to the $name radio',
        'The radio was found but didn\'t accept the connection. Check that no phone is connected to it, '
            'then try again. Restarting the radio often helps.',
        aboutReach: true,
      ),
      'wrong_pin' || 'pair_failed' => FailureHelp(
        'The $name radio refused to pair',
        'Usually the PIN is wrong. Check it in $otherApp '
            '${isMt ? '(Settings › Bluetooth › Pairing mode; Fixed PIN default 123456)' : '(BLE PIN, default 123456)'}'
            ', or pick "PIN on screen" and type what the radio shows. If the radio was reset since it last '
            'paired with the bridge, tap Try again: it pairs from scratch.',
        aboutPin: true,
      ),
      'not_secure' => FailureHelp(
        'The $name radio paired without its PIN',
        'The bridge has a PIN for this radio, but the device at its address paired without asking '
            'for one, so the bridge refused it: it may not be your radio. If your radio is set to '
            '"No PIN", pair it again and choose "No PIN" as how it pairs.',
        aboutPin: true,
      ),
      'pin_timeout' => FailureHelp(
        'No PIN was entered in time',
        'The radio waits about 30 seconds for its PIN. Keep this app open on the screen, tap Try again, and '
            'type the PIN the radio shows as soon as the prompt appears. Each try shows a new PIN.',
        aboutPin: true,
      ),
      'wrong_firmware' => FailureHelp(
        'That device isn\'t a $name radio the bridge can use',
        !isMt
            ? 'The MeshCore radio needs the "Companion – BLE" firmware (not USB-serial or repeater). '
                  'Flash it with the MeshCore web flasher, or choose another device.'
            : 'Choose a radio running Meshtastic firmware with Bluetooth enabled.',
      ),
      'rebooted' => FailureHelp('The $name radio restarted', 'The bridge reconnects by itself in a few seconds.'),
      'link_lost' || 'silent' => FailureHelp(
        'Lost the connection to the $name radio',
        'It may have been switched off or moved out of range. The bridge keeps retrying by itself.',
        aboutReach: true,
      ),
      _ => FailureHelp('Something went wrong with the $name radio', 'The bridge keeps retrying by itself.'),
    };
  }
}
