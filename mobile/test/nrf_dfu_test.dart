// Which AdaDFU device gets the update package. The bootloader installs
// whatever it is sent, so the app must never guess.
import 'package:flutter_test/flutter_test.dart';
import 'package:meshbridge_mobile/src/firmware/nrf_dfu.dart';
import 'package:universal_ble/universal_ble.dart';

BleDevice _dfu(String id, int rssi) => BleDevice(deviceId: id, name: adafruitDfuName, rssi: rssi);

void main() {
  test('the bootloader address is the bridge address plus one', () {
    expect(dfuAddressFor('d4:8a:fc:11:22:33'), 'D4:8A:FC:11:22:34');
    expect(dfuAddressFor('D4:8A:FC:11:22:FF'), 'D4:8A:FC:11:22:00');
    expect(dfuAddressFor('not-an-address'), isNull);
  });

  test('with a known address, only that device (never the strongest stranger)', () {
    final mine = _dfu('D4:8A:FC:11:22:34', -90);
    final other = _dfu('AA:BB:CC:DD:EE:FF', -30);
    expect(pickDfuDevice([other, mine], 'D4:8A:FC:11:22:34'), same(mine));
    expect(pickDfuDevice([other], 'D4:8A:FC:11:22:34'), isNull);
  });

  test('without an address (iOS), only when exactly one board is in update mode', () {
    final a = _dfu('uuid-a', -40);
    final b = _dfu('uuid-b', -70);
    expect(pickDfuDevice([a], null), same(a));
    expect(pickDfuDevice([a, b], null), isNull);
    expect(pickDfuDevice(const [], null), isNull);
  });
}
