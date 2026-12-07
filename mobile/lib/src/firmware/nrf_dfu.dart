// Updates an nRF52840 bridge through its bootloader's Bluetooth update mode.
//
//   1. The app sends "ota dfu" to the bridge (only works over the paired,
//      passkey-protected link). The bridge restarts into the Adafruit
//      bootloader's "OTA DFU" mode, which advertises as "AdaDFU".
//   2. The app finds AdaDFU (on Android its address is the bridge's address
//      plus one in the last byte; iOS hides addresses, so the app takes the
//      AdaDFU that appears right after the restart).
//   3. Nordic's DFU library (via the nordic_dfu plugin) sends the package.
//      The bootloader checks it (CRC) and starts the new firmware.
//
// The bootloader cannot check the release signature, so the app checks it
// (against the key the bridge itself reported) before step 1. If the
// transfer fails, the bootloader stays in update mode while it has power:
// retry from the app. After a power cut it comes back as a USB drive
// (double-tap reset if not): copy the .uf2 file onto it. See
// docs/firmware-updates.md.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:nordic_dfu/nordic_dfu.dart';
import 'package:path_provider/path_provider.dart';
import 'package:universal_ble/universal_ble.dart';

import 'esp_ota.dart' show OtaException;

/// Name the Adafruit bootloader advertises in Bluetooth update mode.
const String adafruitDfuName = 'AdaDFU';

/// The address the bootloader uses on Android: the app's address with its
/// lowest byte plus one (Android shows addresses most significant byte first).
String? dfuAddressFor(String bridgeAddress) {
  final parts = bridgeAddress.split(':');
  if (parts.length != 6) return null;
  final last = int.tryParse(parts[5], radix: 16);
  if (last == null) return null;
  parts[5] = ((last + 1) & 0xff).toRadixString(16).padLeft(2, '0').toUpperCase();
  return parts.map((p) => p.toUpperCase()).join(':');
}

/// Picks our bridge's bootloader among AdaDFU devices. With the expected
/// address (Android) only that one. Without it (iOS hides addresses) only if
/// exactly one is in update mode nearby: never a guess, because the
/// bootloader installs whatever it is sent, so a neighbour's board (or a fake
/// one) must not get our package. Null if there is no safe choice.
BleDevice? pickDfuDevice(Iterable<BleDevice> found, String? expectedId) {
  if (expectedId != null) {
    for (final d in found) {
      if (d.deviceId.toUpperCase() == expectedId) return d;
    }
    return null;
  }
  return found.length == 1 ? found.first : null;
}

class NrfDfuUpdater {
  /// Finds the bootloader after the bridge restarted into update mode.
  Future<String> findBootloader({required String bridgeId, Duration timeout = const Duration(seconds: 30)}) async {
    final expected = Platform.isAndroid ? dfuAddressFor(bridgeId) : null;
    final found = <String, BleDevice>{};
    final done = Completer<void>();
    final sub = UniversalBle.scanStream.listen((d) {
      if ((d.name ?? '') != adafruitDfuName) return;
      found[d.deviceId] = d;
      if (expected != null && d.deviceId.toUpperCase() == expected && !done.isCompleted) done.complete();
    });
    try {
      await UniversalBle.startScan(scanFilter: ScanFilter(withNamePrefix: const [adafruitDfuName]));
      // Without an expected address, collect for a few seconds and take the
      // strongest; with one, stop as soon as it shows up.
      await done.future.timeout(expected != null ? timeout : const Duration(seconds: 6), onTimeout: () {});
      if (found.isEmpty && expected == null) {
        await Future<void>.delayed(timeout - const Duration(seconds: 6));
      }
    } finally {
      await sub.cancel();
      await UniversalBle.stopScan().catchError((_) {});
    }
    final d = pickDfuDevice(found.values, expected);
    if (d == null && expected == null && found.length > 1) {
      throw const OtaException(
        'More than one board is in update mode nearby, so the app can\'t tell which one is yours. Switch the '
        'others off (or move away from them) and tap "Send again".',
      );
    }
    if (d == null) {
      throw const OtaException('The bridge did not show up in update mode. Switch it off and on, then try again.');
    }
    return d.deviceId;
  }

  /// Sends the DFU package [zip] to the bootloader at [deviceId].
  Future<void> send(String deviceId, Uint8List zip, {void Function(double fraction)? onProgress}) async {
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/meshbridge-dfu-${DateTime.now().microsecondsSinceEpoch}.zip');
    await file.writeAsBytes(zip, flush: true);
    final result = Completer<void>();
    try {
      await NordicDfu().startDfu(
        deviceId,
        file.path,
        // The device is already in its bootloader (we put it there).
        forceDfu: true,
        androidParameters: const AndroidParameters(
          startAsForegroundService: false,
          packetReceiptNotificationsEnabled: true,
          disableNotification: true,
        ),
        darwinParameters: const DarwinParameters(),
        dfuEventHandler: DfuEventHandler(
          onProgressChanged: (address, percent, speed, avgSpeed, currentPart, partsTotal) =>
              onProgress?.call(percent.clamp(0, 100) / 100),
          onDfuCompleted: (_) {
            if (!result.isCompleted) result.complete();
          },
          onDfuAborted: (_) {
            if (!result.isCompleted) result.completeError(const OtaException('Update cancelled.'));
          },
          onError: (address, error, errorType, message) {
            if (!result.isCompleted) {
              result.completeError(
                OtaException(
                  'The board\'s bootloader reported an error: ${message.isNotEmpty ? message : 'code $error'}',
                ),
              );
            }
          },
        ),
      );
      await result.future.timeout(
        const Duration(minutes: 10),
        onTimeout: () async {
          // Stop the library's transfer so a retry does not run alongside it.
          await abort();
          throw const OtaException('The update took too long.');
        },
      );
    } on OtaException {
      rethrow;
    } catch (e) {
      throw OtaException('The update could not start: $e');
    } finally {
      try {
        await file.delete();
      } catch (_) {}
    }
  }

  Future<void> abort() async {
    try {
      await NordicDfu().abortDfu();
    } catch (_) {}
  }
}
