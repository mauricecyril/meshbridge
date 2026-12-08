// BLE link to a Meshtastic radio.
//
// Protocol (https://meshtastic.org/docs/development/device/client-api/):
//  1. Subscribe to FromNum notifications.
//  2. Write ToRadio{want_config_id = nonce}.
//  3. Read FromRadio repeatedly until it returns an empty value. The radio
//     sends MyNodeInfo, NodeInfo records, config, and finally
//     config_complete_id == nonce.
//  4. Afterwards, every FromNum notification means "more FromRadio waiting":
//     read until empty again.
//  5. To transmit, write a ToRadio{packet} to the ToRadio characteristic.

import 'dart:async';
import 'dart:collection';
import 'dart:math' show Random;

import 'dart:typed_data';

import '../core/meshtastic_proto.dart';
import '../core/passthrough.dart';
import '../core/proto.dart';
import 'radio_link.dart';

class MeshtasticLink extends RadioLink {
  /// Called for each text packet heard. [backlog] is true for packets the
  /// radio stored while no phone was connected.
  void Function(MtText msg, bool backlog)? onText;

  /// Encrypted passthrough: an MQTT message the radio handed us.
  void Function(MtProxy msg)? onProxy;

  MeshtasticLink({required super.ble, required super.log, super.label = 'Meshtastic'});

  @override
  String get serviceUuid => MeshtasticUuids.service;

  /// Our radio's node number, known after the config download.
  int? myNodeNum;

  // Node number -> what we know of it. Bounded; oldest entries go first.
  final LinkedHashMap<int, PtNode> _nodes = LinkedHashMap();
  static const _maxNames = 3000;

  /// The radio's channels, LoRa and MQTT settings from the last config
  /// download (encrypted passthrough reads them).
  MtRadioCfg radioConfig = MtRadioCfg();
  MtRadioCfg _pendingConfig = MtRadioCfg();

  /// Counts finished config downloads, so the bridge notices a reconnect.
  int configGen = 0;

  // A nonce generator that cannot be predicted by other BLE clients.
  final Random _rng = Random.secure();

  Completer<void>? _configDone;
  int _nonce = 0;
  bool _draining = false;
  bool _drainAgain = false;
  Timer? _heartbeat;

  /// Max FromRadio reads per drain pass, so a misbehaving radio cannot keep
  /// us in a tight loop.
  static const _maxReadsPerDrain = 500;

  /// Packets older than this (by the radio's clock) are treated as backlog.
  static const _backlogAgeSeconds = 120;

  (String, String) namesOf(int node) {
    final n = _nodes[node];
    return n == null ? ('', '') : (n.shortName, n.longName);
  }

  PtNode? node(int num) => _nodes[num];

  /// Heard over the air on this radio's mesh (not only via MQTT, not added
  /// by us).
  bool isLocal(int num) {
    final n = _nodes[num];
    return n != null && !n.viaMqtt && !n.added;
  }

  /// Remembers that we gave the radio this node (add_contact).
  void markAdded(PtNode n) => _remember(PtNode(n.num, n.shortName, n.longName, n.publicKey, added: true));

  void _remember(PtNode n) {
    _nodes.remove(n.num);
    _nodes[n.num] = n;
    while (_nodes.length > _maxNames) {
      _nodes.remove(_nodes.keys.first);
    }
  }

  @override
  Future<void> onConnected(String id, int gen) async {
    final done = _configDone = Completer<void>();
    done.future.ignore(); // see onDisconnected(): may fail before anyone waits
    addSubscription(ble.values(id, MeshtasticUuids.fromNum).listen((_) => _drain(id, gen)));
    await ble.subscribe(id, MeshtasticUuids.service, MeshtasticUuids.fromNum);
    if (!isCurrent(gen)) return;

    _pendingConfig = MtRadioCfg();
    do {
      _nonce = _rng.nextInt(0x7FFFFFFF) + 1;
    } while (specialConfigNonces.contains(_nonce));
    await ble.write(id, MeshtasticUuids.service, MeshtasticUuids.toRadio, encodeWantConfig(_nonce));
    if (!isCurrent(gen)) return;
    unawaited(_drain(id, gen));
    // A large node database can take a while over BLE.
    await done.future.timeout(const Duration(seconds: 60));
    if (!isCurrent(gen)) return;

    // Writes keep the link exercised so a silently dead connection is noticed
    // (a failed write triggers a reconnect). ToRadio.heartbeat = field 7.
    _heartbeat = Timer.periodic(const Duration(minutes: 5), (_) async {
      try {
        await ble.write(
          id,
          MeshtasticUuids.service,
          MeshtasticUuids.toRadio,
          (ProtoWriter()..message(7, ProtoWriter())).toBytes(),
        );
      } catch (e) {
        connectionLost('heartbeat failed', gen);
      }
    });
  }

  Future<void> _drain(String id, int gen) async {
    if (_draining) {
      _drainAgain = true; // a read loop is running; it will go round again
      return;
    }
    _draining = true;
    try {
      do {
        _drainAgain = false;
        for (var i = 0; i < _maxReadsPerDrain; i++) {
          final bytes = await ble.read(id, MeshtasticUuids.service, MeshtasticUuids.fromRadio);
          if (!isCurrent(gen)) return;
          if (bytes.isEmpty) break;
          MtEvent ev;
          try {
            ev = decodeFromRadio(bytes);
          } on FormatException catch (e) {
            log('Meshtastic: ignored malformed packet (${e.message})');
            continue;
          }
          _handle(ev, gen);
          if (!isCurrent(gen)) return;
        }
      } while (_drainAgain && isCurrent(gen));
    } catch (e) {
      connectionLost('read failed', gen);
    } finally {
      // Only reset if this connection still owns the flag.
      if (isCurrent(gen)) _draining = false;
    }
  }

  void _handle(MtEvent ev, int gen) {
    switch (ev) {
      case MtMyInfo(:final nodeNum):
        myNodeNum = nodeNum;
      case MtNodeInfo(:final num, :final shortName, :final longName, :final publicKey, :final viaMqtt):
        if (num == 0) return;
        _remember(PtNode(num, shortName, longName, publicKey ?? _nodes[num]?.publicKey, viaMqtt: viaMqtt));
      case MtChannel():
        if (ev.index >= 0 && ev.index <= 7) {
          _pendingConfig.channels[ev.index] = MtChannelCfg(
            index: ev.index,
            role: ev.role,
            name: ev.name,
            psk: ev.psk,
            uplink: ev.uplink,
            downlink: ev.downlink,
            settings: ev.settings,
          );
        }
      case MtLora():
        _pendingConfig
          ..lora = ev.raw
          ..usePreset = ev.usePreset
          ..preset = ev.preset
          ..ignoreMqtt = ev.ignoreMqtt;
      case MtMqtt():
        _pendingConfig
          ..mqtt = ev.raw
          ..mqttEnabled = ev.enabled
          ..mqttProxy = ev.proxy
          ..mqttEncryption = ev.encryption
          ..mqttJson = ev.json
          ..mqttMap = ev.mapReporting
          ..mqttAddress = ev.address;
      case MtProxy():
        if (_configDone?.isCompleted ?? false) onProxy?.call(ev);
      case MtConfigComplete(:final nonce):
        if (nonce == _nonce && !(_configDone?.isCompleted ?? true)) {
          radioConfig = _pendingConfig;
          configGen++;
          _configDone!.complete();
        }
      case MtText():
        if (!(_configDone?.isCompleted ?? false)) return; // not set up yet
        final nowS = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        // rx_time is only meaningful once the radio has a real clock.
        final backlog = ev.rxTime > 1600000000 && nowS - ev.rxTime > _backlogAgeSeconds;
        onText?.call(ev, backlog);
      case MtRebooted():
        connectionLost('radio rebooted', gen);
      case MtOther():
        break;
    }
  }

  final Random _ids = Random.secure();

  /// Broadcasts [text] on channel slot [channel]. Returns false on failure.
  Future<bool> send(int channel, String text) =>
      sendRaw(encodeTextBroadcast(channel: channel, text: text, packetId: _ids.nextInt(0x7FFFFFFF) + 1));

  /// Writes one ready-made ToRadio message. Returns false on failure.
  Future<bool> sendRaw(Uint8List toRadio) async {
    final id = deviceId;
    final gen = currentGen;
    if (id == null || !isReady) return false;
    try {
      await ble.write(id, MeshtasticUuids.service, MeshtasticUuids.toRadio, toRadio);
      return true;
    } catch (e) {
      connectionLost('write failed', gen);
      return false;
    }
  }

  /// Sends an AdminMessage to the radio itself (settings, add_contact).
  Future<bool> sendAdmin(Uint8List admin) async {
    final me = myNodeNum;
    if (me == null || me == 0) return false;
    return sendRaw(encodeAdmin(myNum: me, packetId: _ids.nextInt(0x7FFFFFFF) + 1, admin: admin));
  }

  @override
  void onDisconnected() {
    _heartbeat?.cancel();
    _heartbeat = null;
    final c = _configDone;
    if (c != null && !c.isCompleted) c.completeError(StateError('disconnected'));
    _configDone = null;
    _draining = false;
    _drainAgain = false;
  }
}
