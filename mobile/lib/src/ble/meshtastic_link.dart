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

import '../core/meshtastic_proto.dart';
import '../core/proto.dart';
import 'radio_link.dart';

class MeshtasticLink extends RadioLink {
  /// Called for each text packet heard. [backlog] is true for packets the
  /// radio stored while no phone was connected.
  void Function(MtText msg, bool backlog)? onText;

  MeshtasticLink({required super.ble, required super.log}) : super(label: 'Meshtastic');

  @override
  String get serviceUuid => MeshtasticUuids.service;

  /// Our radio's node number, known after the config download.
  int? myNodeNum;

  // Node number -> (short name, long name). Bounded; oldest entries go first.
  final LinkedHashMap<int, (String, String)> _names = LinkedHashMap();
  static const _maxNames = 3000;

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

  (String, String) namesOf(int node) => _names[node] ?? ('', '');

  @override
  Future<void> onConnected(String id, int gen) async {
    final done = _configDone = Completer<void>();
    done.future.ignore(); // see onDisconnected(): may fail before anyone waits
    addSubscription(ble.values(id, MeshtasticUuids.fromNum).listen((_) => _drain(id, gen)));
    await ble.subscribe(id, MeshtasticUuids.service, MeshtasticUuids.fromNum);
    if (!isCurrent(gen)) return;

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
      case MtNodeInfo(:final num, :final shortName, :final longName):
        _names.remove(num);
        _names[num] = (shortName, longName);
        while (_names.length > _maxNames) {
          _names.remove(_names.keys.first);
        }
      case MtConfigComplete(:final nonce):
        if (nonce == _nonce && !(_configDone?.isCompleted ?? true)) _configDone!.complete();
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
  Future<bool> send(int channel, String text) async {
    final id = deviceId;
    final gen = currentGen;
    if (id == null || !isReady) return false;
    try {
      await ble.write(
        id,
        MeshtasticUuids.service,
        MeshtasticUuids.toRadio,
        encodeTextBroadcast(channel: channel, text: text, packetId: _ids.nextInt(0x7FFFFFFF) + 1),
      );
      return true;
    } catch (e) {
      connectionLost('write failed', gen);
      return false;
    }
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
