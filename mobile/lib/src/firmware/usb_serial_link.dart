// SerialLink over the phone's USB port (Android with a USB-OTG cable), via
// the usb_serial plugin (BSD-3-Clause, https://github.com/altera2015/usbserial).
// It supports the USB chips found on ESP32 boards: CP210x, CH34x, FTDI and
// CDC-ACM (which includes the ESP32-S3/C3/C6 built-in USB).
//
// iPhones cannot do this: iOS gives apps no access to USB serial devices.

import 'dart:async';
import 'dart:typed_data';

import 'package:usb_serial/usb_serial.dart';

import 'esp_loader.dart';

/// Espressif's USB id for the built-in USB-Serial-JTAG of S3/C3/C6 chips.
const int espressifVid = 0x303a, espUsbJtagPid = 0x1001;

class UsbSerialLink implements SerialLink {
  final UsbPort _port;
  final UsbDevice device;
  UsbSerialLink._(this._port, this.device);

  /// ESP32 boards plugged in now (every USB serial device; the user picks).
  static Future<List<UsbDevice>> devices() async {
    final list = await UsbSerial.listDevices();
    return list.where((d) => d.vid != null).toList();
  }

  /// Opens [device] at 115200 baud, 8N1. Android asks the user for
  /// permission the first time. Throws [EspLoaderException] on failure.
  static Future<UsbSerialLink> open(UsbDevice device) async {
    final UsbPort? port;
    try {
      port = await device.create();
    } catch (_) {
      throw const EspLoaderException('Could not use the USB device. Allow access when Android asks.');
    }
    if (port == null) throw const EspLoaderException('This USB device is not a serial port.');
    if (!await port.open()) {
      throw const EspLoaderException('Could not open the USB port. Allow access when Android asks, then try again.');
    }
    await port.setPortParameters(115200, UsbPort.DATABITS_8, UsbPort.STOPBITS_1, UsbPort.PARITY_NONE);
    await port.setFlowControl(UsbPort.FLOW_CONTROL_OFF);
    return UsbSerialLink._(port, device);
  }

  @override
  bool get isUsbJtagSerial => device.vid == espressifVid && device.pid == espUsbJtagPid;

  @override
  Stream<Uint8List> get input => _port.inputStream ?? const Stream.empty();

  @override
  Future<void> write(Uint8List data) => _port.write(data);

  @override
  Future<void> setDtr(bool on) => _port.setDTR(on);

  @override
  Future<void> setRts(bool on) => _port.setRTS(on);

  Future<void> close() async {
    try {
      await _port.close();
    } catch (_) {}
  }
}
