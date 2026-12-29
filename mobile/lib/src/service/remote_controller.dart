// State and actions for the "ESP32 bridge" screen: the phone as a remote
// control for esp32/meshbridge_ble. The ESP32 keeps the radio connections
// and does the bridging, so it keeps working when the phone is away.

import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:universal_ble/universal_ble.dart';

import '../ble/ble_transport.dart';
import '../ble/radio_link.dart';
import '../ble/remote_bridge_link.dart';
import '../core/bridge_core.dart';
import '../core/passthrough.dart';
import '../core/remote_proto.dart';
import '../core/wired_screen.dart';
import '../firmware/esp_ota.dart' show OtaChannel;
import 'bridge_controller.dart' show LogEntry;
import 'settings_store.dart';

class RemoteController extends ChangeNotifier implements OtaChannel {
  final SettingsStore _store;
  late final RemoteBridgeLink link;

  /// Whether to ask for Bluetooth permissions (false in tests).
  final bool usePlatform;

  RemoteController({BleTransport? ble, SettingsStore? store, this.usePlatform = true})
    : _store = store ?? SettingsStore() {
    link = RemoteBridgeLink(ble: ble ?? UniversalBleTransport(), log: _log)
      ..onLine = _onLine
      ..onStateChanged = _onLinkState;
  }

  /// The ESP32 board this phone controls.
  SavedRadio? bridge;

  // What the bridge last reported.
  RemoteHello? hello;
  final Map<RemoteRadioId, RemoteRadioStatus> radios = {
    for (final r in RemoteRadioId.values) r: RemoteRadioStatus(radio: r),
  };
  List<ChannelPair> pairs = const [];
  RemoteStats? stats;

  /// Encrypted passthrough as the bridge last reported it, and which pairs
  /// cross encrypted ("B slot/A slot" keys).
  RemotePassthrough? passthrough;
  final Set<String> encryptedPairs = {};

  /// True if the bridge's firmware has encrypted passthrough.
  bool get supportsPassthrough => hello?.passthrough != null;

  /// Relay settings as the bridge last reported them, by name, in its order.
  Map<String, RemoteSetting> settings = const {};
  final Map<String, RemoteSetting> _incomingSettings = {};

  /// True if the bridge's firmware has the "set" command.
  bool get supportsSettings => hello?.hasSettings ?? false;

  /// The bridge's screen, or null for firmware that says nothing about it.
  RemoteScreen? screen;

  bool pairCrossesEncrypted(ChannelPair p) => encryptedPairs.contains('${p.meshcore}/${p.meshtastic}');

  /// Radios found by the last scan, by address. Bounded.
  final Map<String, RemoteFound> found = {};
  static const _maxFound = 50;
  bool scanning = false;

  /// Set when the bridge asks for a radio's PIN; the screen shows a prompt.
  RemoteRadioId? pinRequest;

  final Set<RemoteRadioId> _awaitingPin = {};

  /// True while [r] waits for its PIN. A radio that shows its PIN makes a new
  /// one for every try, so a PIN typed after this ends is useless.
  bool isAwaitingPin(RemoteRadioId r) => connected && _awaitingPin.contains(r);

  /// The last error the bridge reported, for a snackbar.
  String? lastError;

  /// Firmware update state the bridge last reported ("ota state=...").
  RemoteOtaStatus? otaStatus;

  /// The release key the bridge reported ("ota key"), null if none or not
  /// asked yet. See [otaKeyKnown].
  Uint8List? otaKey;
  bool otaKeyKnown = false;

  /// Set while a firmware update runs: the controller then does not log the
  /// transfer's acks and leaves "unconfirmed" to the update screen.
  bool updating = false;

  /// Text of the last automatic confirmation of a firmware update, for the screen.
  String? confirmedUpdate;

  final StreamController<RemoteLine> _lines = StreamController.broadcast();

  /// Every line from the bridge (for the firmware updater).
  @override
  Stream<RemoteLine> get lines => _lines.stream;

  @override
  Future<bool> sendLine(Uint8List line) => link.send(line);

  @override
  Future<bool> sendData(Uint8List packet) => link.sendData(packet);

  /// Why the last attempt to reach each radio failed; cleared when the radio
  /// connects or a new pairing starts.
  final Map<RemoteRadioId, RemoteFailure> lastFailure = {};

  /// Result of the last "test" command: (Meshtastic sent, MeshCore sent).
  ({bool meshtastic, bool meshcore, int mtChannel, int mcChannel})? testResult;

  final List<ChannelPair> _incomingPairs = [];

  static const _maxLog = 200;
  final ListQueue<LogEntry> _logEntries = ListQueue();
  Iterable<LogEntry> get logNewestFirst => _logEntries.toList().reversed;

  bool _disposed = false;

  bool get connected => link.isReady;

  /// True if the link is off and won't try again by itself.
  bool get linkStopped => link.state == LinkState.idle;

  /// What the connected bridge connects (MeshCore-Meshtastic for older
  /// firmware that does not say).
  BridgeMode get mode => hello?.mode ?? BridgeMode.meshcoreMeshtastic;

  /// True if the bridge's firmware can switch modes (has the "mode" command).
  bool get supportsModes => hello?.mode != null;

  /// A radio slot's name in the bridge's current mode.
  String radioLabel(RemoteRadioId r) => r.labelIn(mode);

  /// True after [setMode] until the bridge is back with the new mode.
  bool switchingMode = false;

  /// Radios found by the bridge's scan that fit slot [r] in the current
  /// mode, strongest first. In Meshtastic-to-Meshtastic mode both slots take
  /// Meshtastic radios, so the one already chosen for the other slot is left
  /// out.
  List<RemoteFound> candidatesFor(RemoteRadioId r) {
    final kind = r.isMeshtasticIn(mode) ? RemoteRadioId.meshtastic : RemoteRadioId.meshcore;
    final other = radios[r == RemoteRadioId.meshtastic ? RemoteRadioId.meshcore : RemoteRadioId.meshtastic]?.address;
    return _strongestFirst(found.values.where((f) => f.kind == kind && f.address != other));
  }

  static List<RemoteFound> _strongestFirst(Iterable<RemoteFound> l) =>
      l.toList()..sort((a, b) => b.rssi.compareTo(a.rssi));

  /// True if the bridge speaks a newer protocol than this app knows.
  bool get protocolMismatch => hello != null && hello!.protocol != remoteProtocolVersion;

  Future<void> init() async {
    bridge = await _store.remoteBridge();
    notifyListeners();
  }

  Future<void> chooseBridge(SavedRadio b) async {
    await link.stop();
    bridge = b;
    await _store.saveRemoteBridge(b);
    _reset();
    notifyListeners();
  }

  /// Connects to the bridge. Returns an error message for the UI, or null.
  Future<String?> connect() async {
    final b = bridge;
    if (b == null) return 'Choose the bridge board first.';
    if (usePlatform) {
      try {
        await UniversalBle.requestPermissions();
        if (!await UniversalBle.hasPermissions()) {
          return 'Bluetooth permission was not granted.';
        }
        if (await UniversalBle.getBluetoothAvailabilityState() != AvailabilityState.poweredOn) {
          return 'Turn Bluetooth on first.';
        }
      } catch (e) {
        return 'Bluetooth is not available: $e';
      }
    }
    _reset();
    await link.start(b.id);
    return null;
  }

  Future<void> disconnect() async {
    await link.stop();
    scanning = false;
    notifyListeners();
  }

  void _reset() {
    hello = null;
    screen = null;
    stats = null;
    pairs = const [];
    found.clear();
    scanning = false;
    pinRequest = null;
    _awaitingPin.clear();
    lastFailure.clear();
    testResult = null;
    otaStatus = null;
    otaKey = null;
    otaKeyKnown = false;
    for (final r in RemoteRadioId.values) {
      radios[r] = RemoteRadioStatus(radio: r);
    }
  }

  // ------------------------------------------------------------- commands
  // Each returns false if the command could not be sent. The bridge's reply
  // ("ok" / "err") arrives as a line; errors end up in [lastError].

  Future<bool> _send(Uint8List line) => link.send(line);

  Future<bool> refresh() => _send(RemoteCommand.status());

  Future<bool> scan() async {
    found.clear();
    scanning = true;
    notifyListeners();
    final ok = await _send(RemoteCommand.scan(seconds: 10));
    if (!ok) {
      scanning = false;
      notifyListeners();
    }
    return ok;
  }

  Future<bool> chooseRadio(RemoteRadioId r, String address, {String? pin}) =>
      _send(RemoteCommand.setRadio(r, address, pin: pin));

  Future<bool> forgetRadio(RemoteRadioId r) {
    lastFailure.remove(r);
    return _send(RemoteCommand.forgetRadio(r));
  }

  /// Chooses a radio and makes the bridge pair with it right away, from
  /// scratch. Progress arrives as radio state changes, a PIN request
  /// ([pinRequest]) or a failure ([lastFailure]).
  ///
  /// Without a [pin] (the radio shows one on its screen, or has none), any PIN
  /// stored for it is removed: the bridge would use that one instead of asking.
  Future<bool> pairRadio(RemoteRadioId r, String address, {String? pin}) async {
    lastFailure.remove(r);
    notifyListeners();
    if (!await _send(RemoteCommand.setRadio(r, address, pin: pin))) {
      return false;
    }
    if (pin == null && !await _send(RemoteCommand.clearPin(r))) return false;
    return _send(RemoteCommand.pair(r));
  }

  /// Pairs again with the radio already chosen (e.g. "Try again").
  Future<bool> repair(RemoteRadioId r) {
    lastFailure.remove(r);
    notifyListeners();
    return _send(RemoteCommand.pair(r));
  }

  /// Asks the bridge to send a test message into both meshes.
  Future<bool> sendTest() {
    testResult = null;
    notifyListeners();
    return _send(RemoteCommand.test());
  }

  Future<bool> setPin(RemoteRadioId r, String pin) async {
    if (pinRequest == r) pinRequest = null;
    _awaitingPin.remove(r);
    return _send(RemoteCommand.setPin(r, pin));
  }

  /// Answers a PIN request, unless the radio stopped waiting in the meantime.
  Future<bool> answerPin(RemoteRadioId r, String pin) async {
    if (!isAwaitingPin(r)) {
      lastError = 'Too late: the radio stopped waiting for its PIN. It shows a new one on the next try.';
      notifyListeners();
      return false;
    }
    return setPin(r, pin);
  }

  Future<bool> clearPin(RemoteRadioId r) => _send(RemoteCommand.clearPin(r));

  Future<bool> addPair(ChannelPair p) => _send(RemoteCommand.addPair(p));

  Future<bool> removePair(ChannelPair p) => _send(RemoteCommand.removePair(p));

  Future<bool> reconnectRadios() => _send(RemoteCommand.reconnect());

  /// Encrypted passthrough (Meshtastic-to-Meshtastic): off, channels or all.
  Future<bool> setPassthrough(Passthrough p) async {
    if (!supportsPassthrough) return false;
    final ok = await _send(RemoteCommand.setPassthrough(p));
    if (ok) await refresh();
    return ok;
  }

  /// Changes one relay setting on the bridge. The bridge checks the value
  /// again, answers with the new "setting" line (or an error), and saves it.
  Future<bool> setSetting(String key, String value) async {
    if (!supportsSettings) return false;
    final Uint8List line;
    try {
      line = RemoteCommand.setSetting(key, value);
    } on ArgumentError {
      lastError = 'Not a valid value: $value';
      notifyListeners();
      return false;
    }
    return _send(line);
  }

  /// One relay setting back to its recommended value.
  Future<bool> resetSetting(String key) async => supportsSettings && await _send(RemoteCommand.resetSetting(key));

  /// Every relay setting and tag back to the recommended values.
  Future<bool> resetAllSettings() async => supportsSettings && await _send(RemoteCommand.resetAllSettings());

  /// Sets the screen wired to the board, or none. Returns what the bridge has
  /// against it, or null if it saved it; it then restarts, and the app
  /// reconnects by itself.
  Future<String?> setScreen(WiredScreen? wired) async {
    final reply = lines
        .where((l) => (l is RemoteOk && l.command == 'screen') || (l is RemoteError && l.command == 'screen'))
        .map((l) => l is RemoteError ? l.message : null)
        .first
        .timeout(const Duration(seconds: 8), onTimeout: () => 'The bridge did not answer. Try again.')
        // The connection was closed for good in the meantime.
        .onError<StateError>((_, _) => 'Not connected to the bridge.');
    final sent = await _send(wired == null ? RemoteCommand.screenOff() : RemoteCommand.setScreen(wired));
    return sent ? reply : 'Not connected to the bridge.';
  }

  /// Switches the bridge to [m]. The bridge restarts (the app reconnects by
  /// itself) with the second radio forgotten and channel pairs reset.
  Future<bool> setMode(BridgeMode m) async {
    if (m == mode || !supportsModes) return true;
    switchingMode = true;
    notifyListeners();
    final ok = await _send(RemoteCommand.setMode(m));
    if (!ok) {
      switchingMode = false;
      notifyListeners();
    }
    return ok;
  }

  Future<bool> openPairingWindow() => _send(RemoteCommand.openPairing());

  /// The screen calls this once it has shown [pinRequest] (or the user
  /// dismissed it), so the prompt is not shown twice.
  void clearPinRequest() {
    pinRequest = null;
    notifyListeners();
  }

  void clearError() => lastError = null;

  // ------------------------------------------------------------- lines in

  void _onLine(RemoteLine line) {
    if (!_lines.isClosed) _lines.add(line);
    switch (line) {
      case RemoteOtaAck() || RemoteOtaNak():
        return; // transfer bookkeeping: only the updater cares
      case RemoteOtaKey(:final key):
        otaKey = key;
        otaKeyKnown = true;
      case RemoteOtaStatus():
        otaStatus = line;
        if (line.unconfirmed && !updating) {
          // A firmware update is waiting to be confirmed, and this app just
          // talked to it over the passkey-protected link: that is the proof
          // it works. Confirm it so the bridge keeps it.
          unawaited(_send(RemoteCommand.otaConfirm()));
          confirmedUpdate = 'The bridge was running new firmware on probation; the app confirmed it.';
          _log('Confirmed the bridge\'s new firmware (${hello?.firmware ?? '?'})');
        }
      case RemoteHello():
        if (hello?.mode != null && line.mode != null && hello!.mode != line.mode) {
          _log('Bridge now bridges ${line.mode!.meshtasticName} with ${line.mode!.otherName}');
        }
        hello = line;
        switchingMode = false;
        if (line.otaMode != OtaMode.none && !otaKeyKnown) {
          unawaited(_send(RemoteCommand.otaKey()));
        }
        // Older firmware can lose the end of its long status, where it says
        // that an update needs confirming: ask for that line by itself.
        if (line.otaMode == OtaMode.esp && !updating) {
          unawaited(_send(RemoteCommand.otaStatus()));
        }
        if (protocolMismatch) {
          _log(
            'Bridge firmware uses control protocol ${line.protocol}; this app knows $remoteProtocolVersion. '
            'Update the app or the firmware.',
          );
        }
      case RemoteRadioLine(:final status):
        final before = radios[status.radio];
        radios[status.radio] = status;
        if (before?.state != status.state) {
          _log('${radioLabel(status.radio)}: ${status.state.label}');
        }
        if (status.state == RemoteRadioState.ready || status.address == null) {
          lastFailure.remove(status.radio);
        }
        if (status.waitingForPin) {
          pinRequest = status.radio;
          _awaitingPin.add(status.radio);
        } else if (status.state != RemoteRadioState.pairing) {
          _awaitingPin.remove(status.radio);
          if (pinRequest == status.radio) pinRequest = null;
        }
      case RemoteChan(:final pair):
        if (_incomingPairs.length < 64) _incomingPairs.add(pair);
      case RemoteChanEnd():
        pairs = List.unmodifiable(_incomingPairs);
        _incomingPairs.clear();
      case RemoteStats():
        stats = line;
      case RemotePassthrough():
        if (passthrough?.state != line.state) _log('Encrypted passthrough: ${line.stateText}');
        passthrough = line;
        encryptedPairs.clear();
      case RemoteSetting():
        if (_incomingSettings.length < 64 || _incomingSettings.containsKey(line.key)) {
          _incomingSettings[line.key] = line;
        }
        // A single changed setting (after "set <name> <value>") updates the
        // list straight away; a full list replaces it at "setting-end".
        if (settings.containsKey(line.key)) {
          final old = settings[line.key];
          settings = Map.unmodifiable({...settings, line.key: line});
          if (old != null && (old.number != line.number || old.tag != line.tag)) {
            _log('Relay setting ${line.key} is now ${line.tag ?? line.number}');
          }
        }
      case RemoteScreen():
        if (line.state != screen?.state && !line.working) _log('Screen: ${line.stateText}');
        screen = line;
      case RemoteSettingEnd():
        if (_incomingSettings.isNotEmpty) settings = Map.unmodifiable(Map.of(_incomingSettings));
        _incomingSettings.clear();
      case RemotePtChan():
        if (encryptedPairs.length < 64 && line.encrypted) encryptedPairs.add('${line.meshcore}/${line.meshtastic}');
      case RemoteFoundLine(found: final f):
        if (found.length < _maxFound || found.containsKey(f.address)) {
          found[f.address] = f;
        }
      case RemoteScanStarted():
        scanning = true;
      case RemoteScanDone():
        scanning = false;
      case RemotePinNeeded(:final radio):
        pinRequest = radio;
        _awaitingPin.add(radio);
        _log('${radioLabel(radio)} radio asks for its pairing PIN');
      case RemoteOk(:final command, :final details):
        if (command == 'ota' && updating) return;
        if (command == 'test') {
          testResult = (
            meshtastic: details['mt'] == 'sent',
            meshcore: details['mc'] == 'sent',
            mtChannel: int.tryParse(details['mtch'] ?? '') ?? 0,
            mcChannel: int.tryParse(details['mcch'] ?? '') ?? 0,
          );
        }
      case RemoteFailure(:final radio):
        lastFailure[radio] = line;
        if (pinRequest == radio) pinRequest = null; // the attempt is over
        _awaitingPin.remove(radio);
        _log('${radioLabel(radio)}: ${FailureHelp.forCode(line.code, radio, mode).title}');
      case RemoteError(:final command, :final message):
        // Whoever changed the screen shows this itself.
        if (command != 'screen') lastError = message;
        if (command == 'mode') switchingMode = false;
        _log('Bridge refused "$command": $message');
      case RemoteLog(:final text):
        if (text.isNotEmpty) _log(text);
      case RemoteHelp():
        break;
    }
    notifyListeners();
  }

  void _onLinkState() {
    if (link.state != LinkState.ready) scanning = false;
    notifyListeners();
  }

  String get statusLine => switch (link.state) {
    LinkState.ready => 'Connected',
    LinkState.connecting => 'Connecting…',
    LinkState.retrying => 'Reconnecting (next try in ~${link.retryInSeconds}s)',
    LinkState.idle => link.pairingError != null ? 'Not paired' : 'Not connected',
  };

  void _log(String text) {
    final t = text.length > 300 ? '${text.substring(0, 300)}…' : text;
    _logEntries.addLast(LogEntry(DateTime.now(), t));
    while (_logEntries.length > _maxLog) {
      _logEntries.removeFirst();
    }
    if (!_disposed) notifyListeners();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_lines.close());
    unawaited(link.stop());
    link.onStateChanged = null;
    link.onLine = null;
    super.dispose();
  }
}
