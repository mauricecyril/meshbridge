// Wires the radio links, the bridge rules and the transmit queues together,
// and exposes state to the UI. Two of the three links are used: Meshtastic
// plus MeshCore, or (Meshtastic-to-Meshtastic mode) Meshtastic A plus
// Meshtastic B.

import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:universal_ble/universal_ble.dart';

import '../ble/ble_transport.dart';
import '../ble/meshcore_link.dart';
import '../ble/meshtastic_link.dart';
import '../ble/radio_link.dart';
import '../core/bridge_core.dart';
import '../core/filters.dart' show monotonicMs;
import '../core/meshcore_proto.dart';
import '../core/meshtastic_proto.dart';
import '../core/passthrough.dart';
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

  /// Meshtastic radio B, used in Meshtastic-to-Meshtastic mode only.
  late final MeshtasticLink meshtasticB;

  /// Whether to drive the native keep-alive service and BLE permissions.
  /// False in tests.
  final bool usePlatform;

  BridgeController({BleTransport? ble, SettingsStore? store, this.usePlatform = true})
    : _store = store ?? SettingsStore() {
    final transport = ble ?? UniversalBleTransport();
    meshtastic = MeshtasticLink(ble: transport, log: _log)
      ..onText = _onMeshtasticText
      ..onProxy = ((m) => _onProxy(m, heardByB: false))
      ..onStateChanged = _onLinkState;
    meshcore = MeshCoreLink(ble: transport, log: _log)
      ..onChannelMessage = _onMeshCoreMessage
      ..onStateChanged = _onLinkState;
    meshtasticB = MeshtasticLink(ble: transport, log: _log, label: 'Meshtastic B')
      ..onText = _onMeshtasticBText
      ..onProxy = ((m) => _onProxy(m, heardByB: true))
      ..onStateChanged = _onLinkState;
  }

  BridgeConfig config = const BridgeConfig();
  SavedRadio? meshtasticRadio;
  SavedRadio? meshcoreRadio;
  SavedRadio? meshtasticBRadio;

  BridgeMode get mode => config.mode;

  /// The radio that is not radio A / the Meshtastic radio, in this mode.
  SavedRadio? get otherRadio => mode.twoMeshtastic ? meshtasticBRadio : meshcoreRadio;
  RadioLink get otherLink => mode.twoMeshtastic ? meshtasticB : meshcore;
  bool running = false;

  /// True while start() or stop() is in progress; both are ignored then, so
  /// a double tap cannot create two sets of links and queues.
  bool busy = false;

  BridgeCore? _core;
  SendQueue? _toMeshtastic;
  SendQueue? _toMeshcore; // in Meshtastic-to-Meshtastic mode: to radio B

  // Encrypted passthrough (Meshtastic-to-Meshtastic), see passthrough.dart.
  PtPlan? _ptPlan;
  PtFilter? _ptFilter;
  (int, int) _ptGens = (0, 0); // config downloads the plan was made for
  final List<bool> _ptWrote = [false, false]; // settings written since the last request
  Timer? _ptSetupTimer;

  /// "off", "waiting", "setting_up", "on" or "error", with a reason word.
  String passthroughState = 'off';
  String passthroughDetail = '';
  int passedAtoB = 0;
  int passedBtoA = 0;

  /// Whether a channel pair currently crosses encrypted.
  bool pairPassesEncrypted(ChannelPair p) => _ptPlan?.pairPasses(p.meshtastic, p.meshcore) ?? false;

  int relayedToMeshtastic = 0;
  int relayedToMeshcore = 0; // in Meshtastic-to-Meshtastic mode: to radio B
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
    meshtasticBRadio = await _store.meshtasticB();
    if (usePlatform) BackgroundService.setStopHandler(() => unawaited(stop()));
    notifyListeners();
    // Resume after the system restarted the app while the bridge was on.
    if (await _store.wasRunning() && meshtasticRadio != null && otherRadio != null) {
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

  Future<void> setMeshtasticBRadio(SavedRadio r) async {
    meshtasticBRadio = r;
    await _store.saveMeshtasticB(r);
    notifyListeners();
  }

  /// Switches between MeshCore-Meshtastic and Meshtastic-Meshtastic. Only
  /// while stopped. Channel pairs start over with primary to primary.
  Future<void> setMode(BridgeMode m) async {
    if (running || busy || m == mode) return;
    await updateConfig(config.withMode(m));
  }

  Future<void> updateConfig(BridgeConfig c) async {
    final replan = c.passthrough != config.passthrough || c.channels != config.channels;
    final ptLimits =
        c.senderLimitPerMin != config.senderLimitPerMin ||
        c.passthroughPerMin != config.passthroughPerMin ||
        c.dedupeSeconds != config.dedupeSeconds;
    config = c;
    await _store.saveConfig(c);
    if (running) _buildCore(); // new rules take effect immediately
    // ...and so do the send pauses and the passthrough limits.
    _toMeshtastic?.gap = Duration(milliseconds: c.sendGapMeshtasticMs);
    _toMeshcore?.gap = Duration(milliseconds: c.mode.twoMeshtastic ? c.sendGapMeshtasticMs : c.sendGapMeshcoreMs);
    if (ptLimits && _ptFilter != null) _ptFilter = _newPtFilter();
    if (replan) _ptReset();
    _ptPoll();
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
    final mtRadio = meshtasticRadio, mcRadio = otherRadio;
    final twoMt = mode.twoMeshtastic;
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
      send: (m) => m.raw != null ? meshtastic.sendRaw(m.raw!) : meshtastic.send(m.channel, m.text),
      isReady: () => meshtastic.isReady,
      gap: Duration(milliseconds: config.sendGapMeshtasticMs),
      log: _log,
    );
    _toMeshcore = twoMt
        ? SendQueue(
            send: (m) => m.raw != null ? meshtasticB.sendRaw(m.raw!) : meshtasticB.send(m.channel, m.text),
            isReady: () => meshtasticB.isReady,
            gap: Duration(milliseconds: config.sendGapMeshtasticMs),
            log: _log,
          )
        : SendQueue(
            send: (m) => meshcore.send(m.channel, m.text),
            isReady: () => meshcore.isReady,
            gap: Duration(milliseconds: config.sendGapMeshcoreMs),
            log: _log,
          );
    running = true;
    await _store.setRunning(true);
    _log(twoMt ? 'Bridge started (Meshtastic A ⇄ Meshtastic B)' : 'Bridge started');
    await meshtastic.start(mtRadio.id);
    await (twoMt ? meshtasticB.start(mcRadio.id) : meshcore.start(mcRadio.id));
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
    await meshtasticB.stop();
    _toMeshtastic?.dispose();
    _toMeshcore?.dispose();
    _toMeshtastic = _toMeshcore = null;
    _core = null;
    _ptReset();
    passthroughState = 'off';
    passthroughDetail = '';
    await _store.setRunning(false);
    if (usePlatform) await BackgroundService.stop().catchError((_) {});
    _lastNotification = '';
    _log('Bridge stopped');
    notifyListeners();
  }

  void _buildCore() => _core = BridgeCore(config)..passthroughPlan = _ptPlan;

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
    _relayMeshtastic(m, heardByB: false);
  }

  void _onMeshtasticBText(MtText m, bool backlog) {
    if (_core == null || !mode.twoMeshtastic) return;
    if (backlog && !config.relayBacklog) return;
    _relayMeshtastic(m, heardByB: true);
  }

  void _relayMeshtastic(MtText m, {required bool heardByB}) {
    final core = _core!;
    core.meshtasticSelfNum = meshtastic.myNodeNum;
    core.meshtasticBSelfNum = meshtasticB.myNodeNum;
    core.meshcoreSelfName = meshcore.selfName; // sets the MeshCore text budget
    final link = heardByB ? meshtasticB : meshtastic; // each radio knows its own mesh's names
    final (short, long) = link.namesOf(m.from);
    core.passthroughPlan = _ptPlan;
    final d = core.fromMeshtastic(
      from: m.from,
      to: m.to,
      channel: m.channel,
      text: m.text,
      shortName: short,
      longName: long,
      heardByB: heardByB,
      viaMqtt: m.viaMqtt,
    );
    if (d.dropReason == 'direct message') return; // DMs to the bridge node are private: not even logged
    final source = mode.twoMeshtastic ? (heardByB ? 'Meshtastic B' : 'Meshtastic A') : 'Meshtastic';
    _record(
      '$source ch${m.channel}',
      d,
      (o) => (o.target == Mesh.meshtastic ? _toMeshtastic : _toMeshcore)?.add(o) ?? false,
    );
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
        '$source -> ${_meshName(d.out.first.target)} ch${d.out.first.channel}: ${d.out.first.text}'
        '${d.out.length > 1 ? ' (+${d.out.length - 1} parts)' : ''}',
      );
    }
    notifyListeners();
  }

  // ------------------------------------------------------------------ encrypted passthrough
  //
  // Once both radios are connected (and again after every reconnect) the
  // bridge compares their channels: each channel pair whose two slots hold
  // the same channel passes through. A radio that lacks a setting gets it
  // written once (it restarts); if it still lacks it afterwards, the bridge
  // gives up and keeps relaying text until passthrough or the channel pairs
  // are changed, so a radio that refuses never ends up in a restart loop.

  void _ptReset() {
    _ptPlan = null;
    _core?.passthroughPlan = null;
    _ptFilter = null;
    _ptGens = (0, 0);
    _ptWrote[0] = _ptWrote[1] = false;
    _ptSetupTimer?.cancel();
    _ptSetupTimer = null;
  }

  void _ptSetState(String state, [String detail = '']) {
    if (state == passthroughState && detail == passthroughDetail) return;
    passthroughState = state;
    passthroughDetail = detail;
    if (state != 'off') _log('Encrypted passthrough: $state${detail.isEmpty ? '' : ' ($detail)'}');
  }

  void _ptPoll() {
    if (!running || !mode.twoMeshtastic || config.passthrough == Passthrough.off) {
      if (_ptPlan != null) _ptReset();
      _ptSetState('off');
      return;
    }
    if (!meshtastic.isReady || !meshtasticB.isReady) {
      if (_ptPlan != null) {
        _ptPlan = null;
        _core?.passthroughPlan = null;
        _ptGens = (0, 0);
      }
      _ptSetState('waiting', 'radios not ready');
      return;
    }
    final gens = (meshtastic.configGen, meshtasticB.configGen);
    if (gens == _ptGens) return; // planned for these connections already
    _ptGens = gens;
    _ptSetupTimer?.cancel();
    _ptSetupTimer = null;
    final cfg = [meshtastic.radioConfig, meshtasticB.radioConfig];
    final plan = PtPlan.make(config.channels, cfg[0], cfg[1], dms: config.passthrough == Passthrough.all);
    _ptPlan = null;
    _core?.passthroughPlan = null;
    if (!plan.active) {
      _ptSetState('off', 'no channel pair has the same name and key on both radios');
      return;
    }
    final changes = [
      for (var r = 0; r < 2; r++) PtChanges.needed(cfg[r], plan.uplink[r], plan.downlink[r]),
    ];
    for (var r = 0; r < 2; r++) {
      if (changes[r].conflict case final why?) {
        _ptSetState('error', '${r == 0 ? 'Meshtastic A' : 'Meshtastic B'}: $why');
        return;
      }
      if (changes[r].any && _ptWrote[r]) {
        _ptSetState('error', 'settings did not stick on ${r == 0 ? 'Meshtastic A' : 'Meshtastic B'}');
        return;
      }
    }
    if (changes.any((c) => c.any)) {
      unawaited(_ptWriteSettings(cfg, changes, plan));
      return;
    }
    _ptPlan = plan;
    _core?.passthroughPlan = plan;
    _ptFilter = _newPtFilter();
    _ptSetState('on');
  }

  // At least 10 minutes of duplicate memory even with a shorter (or no)
  // dedupe window: where the meshes overlap a packet must cross once only.
  PtFilter _newPtFilter() => PtFilter(
    dedupeMs: (config.dedupeSeconds < 600 ? 600 : config.dedupeSeconds) * 1000,
    senderPerMin: config.senderLimitPerMin,
    perMin: config.passthroughPerMin,
  );

  /// Writes what each radio still lacks, in one settings transaction (the
  /// radio restarts once at the end).
  Future<void> _ptWriteSettings(List<MtRadioCfg> cfg, List<PtChanges> changes, PtPlan plan) async {
    _ptSetState('setting_up', 'the radios restart once');
    for (var r = 0; r < 2; r++) {
      final x = changes[r];
      if (!x.any) continue;
      _ptWrote[r] = true;
      final link = r == 0 ? meshtastic : meshtasticB;
      final c = cfg[r];
      var ok = await link.sendAdmin(adminBeginEdit());
      if (ok && x.mqtt) ok = await link.sendAdmin(adminSetMqtt(c));
      if (ok && x.lora) ok = await link.sendAdmin(adminSetLora(c));
      for (final s in x.channels) {
        if (ok) {
          ok = await link.sendAdmin(
            adminSetChannel(c, s, uplink: plan.uplink[r].contains(s), downlink: plan.downlink[r].contains(s)),
          );
        }
      }
      if (ok) ok = await link.sendAdmin(adminCommitEdit());
      if (!ok) {
        _ptSetState('error', 'could not write the settings');
        return;
      }
    }
    // A radio that did not restart by itself: reconnect both, which
    // downloads their settings again.
    _ptSetupTimer = Timer(const Duration(seconds: 45), () {
      _ptSetupTimer = null;
      if (!running) return;
      meshtastic.connectionLost('checking passthrough settings', meshtastic.currentGen);
      meshtasticB.connectionLost('checking passthrough settings', meshtasticB.currentGen);
    });
    notifyListeners();
  }

  void _onProxy(MtProxy m, {required bool heardByB}) {
    final plan = _ptPlan, filter = _ptFilter;
    if (plan == null || filter == null || !running || !mode.twoMeshtastic) return;
    final e = MtEnvelope.parse(m.topic, m.data);
    if (e == null) return;
    final here = heardByB ? meshtasticB : meshtastic;
    final there = heardByB ? meshtastic : meshtasticB;
    final side = heardByB ? 1 : 0;
    final why = filter.check(
      plan,
      side,
      e,
      PtContext(
        ownA: meshtastic.myNodeNum ?? 0,
        ownB: meshtasticB.myNodeNum ?? 0,
        source: here.myNodeNum ?? 0,
        recipientThere: e.isDm && there.isLocal(e.to),
        recipientHere: e.isDm && here.isLocal(e.to),
      ),
    );
    if (why != null) {
      if (why.contains('limit')) dropped++;
      return; // not logged: most are other channels' traffic
    }
    unawaited(_ptForward(e, m, here, there, heardByB));
  }

  Future<void> _ptForward(MtEnvelope e, MtProxy m, MeshtasticLink here, MeshtasticLink there, bool heardByB) async {
    if (e.isDm) {
      // The receiving radio takes a direct message only if it knows both
      // ends: give it the sender (with its public key) if it doesn't.
      final known = there.node(e.from);
      if (known?.publicKey == null) {
        final rec = here.node(e.from);
        if (rec?.publicKey == null) return; // key unknown: the radio would refuse it
        if (!await there.sendAdmin(adminAddContact(rec!))) return;
        there.markAdded(rec);
        _log('Encrypted passthrough: gave ${heardByB ? 'Meshtastic A' : 'Meshtastic B'} a node for direct messages');
      }
    }
    final target = heardByB ? Mesh.meshtastic : Mesh.meshtasticB;
    final what = e.isDm ? 'direct message' : 'channel ${e.channelId}';
    final o = Outgoing(target, 0, 'encrypted $what', monotonicMs(), raw: encodeProxy(m.raw));
    final queued = (heardByB ? _toMeshtastic : _toMeshcore)?.add(o) ?? false;
    if (!queued) {
      dropped++;
      return;
    }
    if (heardByB) {
      passedBtoA++;
    } else {
      passedAtoB++;
    }
    _log('${heardByB ? 'Meshtastic B' : 'Meshtastic A'} -> ${heardByB ? 'Meshtastic A' : 'Meshtastic B'}: encrypted $what');
    notifyListeners();
  }

  // ------------------------------------------------------------------ status

  String _meshName(Mesh m) => switch (m) {
    Mesh.meshcore => 'MeshCore',
    Mesh.meshtastic => mode.meshtasticName,
    Mesh.meshtasticB => 'Meshtastic B',
  };

  void _onLinkState() {
    _ptPoll();
    if (meshtastic.isReady) _toMeshtastic?.kick();
    if (otherLink.isReady) _toMeshcore?.kick();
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

  String get statusLine =>
      '${mode.meshtasticName} ${describe(meshtastic.state)} · ${mode.otherName} ${describe(otherLink.state)}';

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
    _ptSetupTimer?.cancel();
    meshtastic.onStateChanged = null;
    meshcore.onStateChanged = null;
    meshtasticB.onStateChanged = null;
    super.dispose();
  }
}
