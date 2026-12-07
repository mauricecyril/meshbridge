// A thin interface over the BLE library.
//
// The radio links talk to this interface instead of calling universal_ble
// directly, so their protocol logic can be unit tested with a fake radio.

import 'dart:typed_data';

import 'package:universal_ble/universal_ble.dart';

abstract interface class BleTransport {
  Future<void> connect(String deviceId, {Duration timeout});
  Future<void> disconnect(String deviceId);

  /// Emits false when the link drops.
  Stream<bool> connectionStream(String deviceId);

  /// Discovers services; returns their UUIDs in lower case.
  Future<List<String>> discoverServices(String deviceId);
  Future<int> requestMtu(String deviceId, int mtu);
  Future<void> subscribe(String deviceId, String service, String characteristic);
  Stream<Uint8List> values(String deviceId, String characteristic);
  Future<Uint8List> read(String deviceId, String service, String characteristic);
  Future<void> write(String deviceId, String service, String characteristic, Uint8List value);

  /// Pairs (bonds) with the device; the system shows its passkey prompt.
  /// [characteristic] must require encryption: on iOS, reading it is what
  /// triggers pairing. Throws if pairing fails or is cancelled.
  Future<void> pair(String deviceId, String service, String characteristic, {Duration timeout});
}

/// The real implementation, backed by universal_ble (BSD-3-Clause,
/// https://github.com/Navideck/universal_ble).
class UniversalBleTransport implements BleTransport {
  static const _opTimeout = Duration(seconds: 10);

  @override
  Future<void> connect(String deviceId, {Duration timeout = const Duration(seconds: 20)}) =>
      UniversalBle.connect(deviceId, timeout: timeout);

  @override
  Future<void> disconnect(String deviceId) => UniversalBle.disconnect(deviceId);

  @override
  Stream<bool> connectionStream(String deviceId) => UniversalBle.connectionStream(deviceId);

  @override
  Future<List<String>> discoverServices(String deviceId) async {
    final services = await UniversalBle.discoverServices(deviceId, timeout: _opTimeout);
    return [for (final s in services) s.uuid.toLowerCase()];
  }

  @override
  Future<int> requestMtu(String deviceId, int mtu) => UniversalBle.requestMtu(deviceId, mtu, timeout: _opTimeout);

  @override
  Future<void> subscribe(String deviceId, String service, String characteristic) =>
      UniversalBle.subscribeNotifications(deviceId, service, characteristic, timeout: _opTimeout);

  @override
  Stream<Uint8List> values(String deviceId, String characteristic) =>
      UniversalBle.characteristicValueStream(deviceId, characteristic);

  @override
  Future<Uint8List> read(String deviceId, String service, String characteristic) =>
      UniversalBle.read(deviceId, service, characteristic, timeout: _opTimeout);

  @override
  Future<void> write(String deviceId, String service, String characteristic, Uint8List value) =>
      UniversalBle.write(deviceId, service, characteristic, value, timeout: _opTimeout);

  @override
  Future<void> pair(
    String deviceId,
    String service,
    String characteristic, {
    Duration timeout = const Duration(seconds: 90),
  }) => UniversalBle.pair(
    deviceId,
    pairingCommand: BleCommand(service: service, characteristic: characteristic),
    timeout: timeout,
  );
}
