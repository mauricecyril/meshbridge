// Wires the two radio links, the bridge rules and the transmit queues
// together, and exposes state to the UI.

import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:universal_ble/universal_ble.dart';

import '../ble/ble_transport.dart';
import '../ble/meshcore_link.dart';
import '../ble/meshtastic_link.dart';
import '../ble/radio_link.dart';
import '../core/bridge_core.dart';
import '../core/meshcore_proto.dart';
import '../core/meshtastic_proto.dart';
import '../core/send_queue.dart';
import 'background_service.dart';
import 'settings_store.dart';

class LogEntry {
  final DateTime time;
  final String text;
  LogEntry(this.time, this.text);
}

class BridgeController extends ChangeNotifier {
  final SettingsStore _store;
  late final MeshtasticLink meshtastic;
  late final MeshCoreLink meshcore;

  /// Whether to drive the native keep-alive service and BLE permissions.
  /// False in tests.
  final bool usePlatform;

  BridgeController({BleTransport? ble, SettingsStore? store, this.usePlatform = true})
    : _store = store ?? SettingsStore() {
    final transport = ble ?? UniversalBleTransport();
    meshtastic = MeshtasticLink(ble: transport, log: _log)
      ..onText = _onMeshtasticText
      ..onStateChanged = _onLinkState;
    meshcore = MeshCoreLink(ble: transport, log: _log)
      ..onChannelMessage = _onMeshCoreMessage
      ..onStateChanged = _onLinkState;
  }

  BridgeConfig config = const BridgeConfig();
  SavedRadio? meshtasticRadio;
  SavedRadio? meshcoreRadio;
  bool running = false;

  /// True while start() or stop() is in progress; both are ignored then, so
  /// a double tap cannot create two sets of links and queues.
  bool busy = false;

  BridgeCore? _core;
  SendQueue? _toMeshtastic;
  SendQueue? _toMeshcore;

  int relayedToMeshtastic = 0;
  int relayedToMeshcore = 0;
  int dropped = 0;

  // In-memory only, bounded. Never written to disk.
  static const _maxLog = 300;
  final ListQueue<LogEntry> _logEntries = ListQueue();
  Iterable<LogEntry> get logNewestFirst => _logEntries.toList().reversed;

  bool _disposed = false;
  String _lastNotification = '';

  // ------------------------------------------------------------------ setup

  Future<void> init() async {
    config = await _store.config();
    meshtasticRadio = await _store.meshtastic();
    meshcoreRadio = await _store.meshcore();
    if (usePlatform) BackgroundService.setStopHandler(() => unawaited(stop()));
    notifyListeners();
    // Resume after the system restarted the app while the bridge was on.
    if (await _store.wasRunning() && meshtasticRadio != null && meshcoreRadio != null) {
      final err = await start();
      if (err != null) _log('Could not resume: $err');
    }
  }

  Future<void> setMeshtasticRadio(SavedRadio r) async {
    meshtasticRadio = r;
    await _store.saveMeshtastic(r);
    notifyListeners();
  }

  Future<void> setMeshcoreRadio(SavedRadio r) async {
    meshcoreRadio = r;
    await _store.saveMeshcore(r);
    notifyListeners();
  }

  Future<void> updateConfig(BridgeConfig c) async {
    config = c;
    await _store.saveConfig(c);
    if (running) _buildCore(); // new rules take effect immediately
    notifyListeners();
  }

  // ------------------------------------------------------------------ run

  /// Starts bridging. Returns an error message for the UI, or null.
  Future<String?> start() async {
    if (running || busy) return null;
    busy = true;
    notifyListeners();
    try {
      return await _start();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<String?> _start() async {
    final mtRadio = meshtasticRadio, mcRadio = meshcoreRadio;
    if (mtRadio == null || mcRadio == null) return 'Choose both radios first.';
    if (mtRadio.id == mcRadio.id) return 'The two radios must be different devices.';
    if (config.channels.isEmpty) return 'Add at least one channel pair.';

    if (usePlatform) {
      try {
        await UniversalBle.requestPermissions();
        if (!await UniversalBle.hasPermissions()) return 'Bluetooth permission was not granted.';
        if (await UniversalBle.getBluetoothAvailabilityState() != AvailabilityState.poweredOn) {
          return 'Turn Bluetooth on first.';
        }
        await BackgroundService.requestNotificationPermission().catchError((_) {});
        await BackgroundService.start('Starting…');
      } catch (e) {
        return 'Could not start: $e';
      }
    }

    _buildCore();
    _toMeshtastic = SendQueue(
      send: (m) => meshtastic.send(m.channel, m.text),
      isReady: () => meshtastic.isReady,
      gap: Duration(milliseconds: config.sendGapMeshtasticMs),
      log: _log,
    );
    _toMeshcore = SendQueue(
      send: (m) => meshcore.send(m.channel, m.text),
      isReady: () => meshcore.isReady,
      gap: Duration(milliseconds: config.sendGapMeshcoreMs),
      log: _log,
    );
    running = true;
    await _store.setRunning(true);
    _log('Bridge started');
    await meshtastic.start(mtRadio.id);
    await meshcore.start(mcRadio.id);
    notifyListeners();
    return null;
  }

  Future<void> stop() async {
    if (!running || busy) return;
    busy = true;
    try {
      await _stop();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> _stop() async {
    running = false;
    await meshtastic.stop();
    await meshcore.stop();
    _toMeshtastic?.dispose();
    _toMeshcore?.dispose();
    _toMeshtastic = _toMeshcore = null;
    _core = null;
    await _store.setRunning(false);
    if (usePlatform) await BackgroundService.stop().catchError((_) {});
    _lastNotification = '';
    _log('Bridge stopped');
    notifyListeners();
  }

  void _buildCore() => _core = BridgeCore(config);

  // ------------------------------------------------------------------ relay

  void _onMeshCoreMessage(McChannelMessage m, bool backlog) {
    final core = _core;
    if (core == null) return;
    if (backlog && !config.relayBacklog) return; // stale; see relay_backlog
    core.meshcoreSelfName = meshcore.selfName;
    final d = core.fromMeshCore(channel: m.channel, raw: m.text, textType: m.textType);
    _record('MeshCore ch${m.channel}', d, (o) => _toMeshtastic?.add(o) ?? false);
  }

  void _onMeshtasticText(MtText m, bool backlog) {
    final core = _core;
    if (core == null) return;
    if (backlog && !config.relayBacklog) return;
    core.meshtasticSelfNum = meshtastic.myNodeNum;
    core.meshcoreSelfName = meshcore.selfName; // sets the MeshCore text budget
    final (short, long) = meshtastic.namesOf(m.from);
    final d = core.fromMeshtastic(
      from: m.from,
      to: m.to,
      channel: m.channel,
      text: m.text,
      shortName: short,
      longName: long,
    );
    if (d.dropReason == 'direct message') return; // DMs to the bridge node are private: not even logged
    _record('Meshtastic ch${m.channel}', d, (o) => _toMeshcore?.add(o) ?? false);
  }

  void _record(String source, Decision d, bool Function(Outgoing) enqueue) {
    if (!d.relayed) {
      dropped++;
      _log('$source <${d.sender}> not relayed: ${d.dropReason}');
    } else {
      var queued = 0;
      for (final o in d.out) {
        if (enqueue(o)) queued++;
      }
      if (d.out.first.target == Mesh.meshtastic) {
        relayedToMeshtastic += queued > 0 ? 1 : 0;
      } else {
        relayedToMeshcore += queued > 0 ? 1 : 0;
      }
      if (queued < d.out.length) dropped++;
      _log(
        '$source -> ${d.out.first.target.name} ch${d.out.first.channel}: ${d.out.first.text}'
        '${d.out.length > 1 ? ' (+${d.out.length - 1} parts)' : ''}',
      );
    }
    notifyListeners();
  }

  // ------------------------------------------------------------------ status

  void _onLinkState() {
    if (meshtastic.isReady) _toMeshtastic?.kick();
    if (meshcore.isReady) _toMeshcore?.kick();
    if (running && usePlatform) {
      final text = statusLine;
      if (text != _lastNotification) {
        _lastNotification = text;
        unawaited(BackgroundService.update(text).catchError((_) {}));
      }
    }
    notifyListeners();
  }

  static String describe(LinkState s) => switch (s) {
    LinkState.idle => 'off',
    LinkState.connecting => 'connecting',
    LinkState.ready => 'connected',
    LinkState.retrying => 'reconnecting',
  };

  String get statusLine => 'Meshtastic ${describe(meshtastic.state)} · MeshCore ${describe(meshcore.state)}';

  void _log(String text) {
    final t = text.length > 300 ? '${text.substring(0, 300)}…' : text;
    _logEntries.addLast(LogEntry(DateTime.now(), t));
    while (_logEntries.length > _maxLog) {
      _logEntries.removeFirst();
    }
    if (kDebugMode) debugPrint('[meshbridge] $t');
    if (!_disposed) notifyListeners();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(stop());
    meshtastic.onStateChanged = null;
    meshcore.onStateChanged = null;
    super.dispose();
  }
}
