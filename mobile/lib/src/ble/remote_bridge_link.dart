// BLE link to an ESP32 running esp32/meshbridge_ble: the phone is only the
// remote control here; the ESP32 holds the radio connections and bridges.
//
// On connect:
//  1. Pair with the bridge. The system asks for the bridge's 6-digit
//     passkey (shown on the bridge's USB serial console). Already-paired
//     phones skip this. The bridge accepts new phones only while its pairing
//     window is open (after power-on or a BOOT button press).
//  2. Subscribe to OUTPUT; every notification is one line of text.
//  3. Send "status"; the bridge answers with its full state.
//
// Pairing failures are not retried automatically (that would keep popping
// up the passkey prompt); the user retries from the screen.

import 'dart:async';
import 'dart:typed_data';

import '../core/remote_proto.dart';
import 'radio_link.dart';

class RemoteBridgeLink extends RadioLink {
  /// Called for every line the bridge sends.
  void Function(RemoteLine line)? onLine;

  /// Set when pairing failed; cleared on the next start().
  String? pairingError;

  RemoteBridgeLink({required super.ble, required super.log}) : super(label: 'Bridge board');

  @override
  String get serviceUuid => RemoteUuids.service;

  /// Someone is usually watching this link (setup), e.g. after restarting the
  /// bridge: don't make them wait a minute for the next try.
  @override
  int get maxRetrySeconds => 15;

  Future<void> _writes = Future.value();

  @override
  Future<void> start(String deviceId) {
    pairingError = null;
    return super.start(deviceId);
  }

  @override
  Future<void> onConnected(String id, int gen) async {
    try {
      await ble.pair(id, RemoteUuids.service, RemoteUuids.output, timeout: const Duration(seconds: 90));
    } catch (e) {
      pairingError =
          'Pairing with the bridge failed. Press its BOOT button for 1 second '
          '(opens pairing for 2 minutes), then try again and type the passkey from its USB console.';
      // Stop after this attempt fails instead of retrying (see top of file).
      scheduleMicrotask(() => stop());
      rethrow;
    }
    if (!isCurrent(gen)) return;
    addSubscription(
      ble.values(id, RemoteUuids.output).listen((bytes) {
        if (!isCurrent(gen)) return;
        final text = decodeRemoteLine(bytes);
        if (text.isNotEmpty) onLine?.call(parseRemoteLine(text));
      }),
    );
    await ble.subscribe(id, RemoteUuids.service, RemoteUuids.output);
    if (!isCurrent(gen)) return;
    await ble.write(id, RemoteUuids.service, RemoteUuids.command, RemoteCommand.status());
  }

  /// Sends one command line. Writes are serialised so lines never interleave.
  /// Returns false if not connected or the write failed (which also starts
  /// a reconnect).
  Future<bool> send(Uint8List line) {
    final id = deviceId;
    final gen = currentGen;
    if (id == null || !isReady) return Future.value(false);
    final result = _writes.then((_) async {
      if (!isCurrent(gen)) return false;
      try {
        await ble.write(id, RemoteUuids.service, RemoteUuids.command, line);
        return true;
      } catch (e) {
        connectionLost('write failed', gen);
        return false;
      }
    });
    _writes = result.then((_) {});
    return result;
  }

  /// Writes one firmware update chunk (with response, so the bridge has it
  /// before the next one goes). Serialised with commands.
  Future<bool> sendData(Uint8List packet) {
    final id = deviceId;
    final gen = currentGen;
    if (id == null || !isReady) return Future.value(false);
    final result = _writes.then((_) async {
      if (!isCurrent(gen)) return false;
      try {
        await ble.write(id, RemoteUuids.service, RemoteUuids.ota, packet);
        return true;
      } catch (e) {
        connectionLost('write failed', gen);
        return false;
      }
    });
    _writes = result.then((_) {});
    return result;
  }

  @override
  void onDisconnected() {
    _writes = Future.value();
  }
}
