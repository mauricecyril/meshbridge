// The subset of the MeshCore companion-radio protocol the bridge needs.
//
// Reference: docs/companion_protocol.md and examples/companion_radio/MyMesh.cpp
// in https://github.com/meshcore-dev/MeshCore (MIT). Each BLE write or
// notification carries exactly one frame: [code (1 byte)] [payload]. All
// integers are little-endian.

import 'dart:convert';
import 'dart:typed_data';

/// Nordic UART Service, used by the MeshCore BLE companion firmware.
class MeshCoreUuids {
  static const service = '6e400001-b5a3-f393-e0a9-e50e24dcca9e';
  static const rx = '6e400002-b5a3-f393-e0a9-e50e24dcca9e'; // app -> radio (write)
  static const tx = '6e400003-b5a3-f393-e0a9-e50e24dcca9e'; // radio -> app (notify)
}

class McCmd {
  static const appStart = 1;
  static const sendChannelText = 3;
  static const setDeviceTime = 6;
  static const syncNextMessage = 10;
  static const deviceQuery = 22;
}

class McCode {
  static const ok = 0x00;
  static const error = 0x01;
  static const selfInfo = 0x05;
  static const msgSent = 0x06;
  static const contactMsg = 0x07;
  static const channelMsg = 0x08;
  static const noMoreMessages = 0x0A;
  static const deviceInfo = 0x0D;
  static const contactMsgV3 = 0x10;
  static const channelMsgV3 = 0x11;
  static const msgWaiting = 0x83; // push: messages queued, poll with syncNextMessage
}

/// Protocol version we ask for in DEVICE_QUERY. Version 3 enables the *_V3
/// message frames (with SNR); we parse both forms.
const int mcAppProtocolVersion = 3;

Uint8List _u32(int v) => (ByteData(4)..setUint32(0, v & 0xFFFFFFFF, Endian.little)).buffer.asUint8List();

Uint8List mcAppStart(String appName) =>
    Uint8List.fromList([McCmd.appStart, 0, 0, 0, 0, 0, 0, 0, ...utf8.encode(appName)]);

Uint8List mcDeviceQuery() => Uint8List.fromList([McCmd.deviceQuery, mcAppProtocolVersion]);

Uint8List mcSetDeviceTime(int epochSeconds) => Uint8List.fromList([McCmd.setDeviceTime, ..._u32(epochSeconds)]);

Uint8List mcSyncNextMessage() => Uint8List.fromList([McCmd.syncNextMessage]);

/// Sends [text] to channel slot [channel]. The firmware prefixes the radio's
/// own node name ("Name: text") when it transmits.
Uint8List mcSendChannelText(int channel, int epochSeconds, String text) => Uint8List.fromList([
  McCmd.sendChannelText,
  0 /* txt_type plain */,
  channel,
  ..._u32(epochSeconds),
  ...utf8.encode(text),
]);

/// A parsed frame from the radio.
sealed class McFrame {
  final int code;
  const McFrame(this.code);

  /// Codes >= 0x80 are unsolicited pushes; everything else answers the
  /// command currently in flight.
  bool get isPush => code >= 0x80;
}

class McOk extends McFrame {
  const McOk() : super(McCode.ok);
}

class McError extends McFrame {
  final int errorCode;
  const McError(this.errorCode) : super(McCode.error);
}

class McSelfInfo extends McFrame {
  final String name;
  const McSelfInfo(this.name) : super(McCode.selfInfo);
}

class McDeviceInfo extends McFrame {
  final int firmwareVersion;
  final int maxChannels; // 0 if not reported
  const McDeviceInfo(this.firmwareVersion, this.maxChannels) : super(McCode.deviceInfo);
}

class McChannelMessage extends McFrame {
  final int channel;
  final int textType; // 0 = plain text
  final int timestamp;
  final String text; // "SenderName: body" as sent over the air
  const McChannelMessage(super.code, this.channel, this.textType, this.timestamp, this.text);
}

class McOther extends McFrame {
  const McOther(super.code);
}

int _le32(Uint8List b, int off) => ByteData.sublistView(b, off, off + 4).getUint32(0, Endian.little);

/// Parses one frame. Short or malformed frames throw FormatException.
McFrame parseMcFrame(Uint8List f) {
  if (f.isEmpty) throw const FormatException('empty frame');
  final code = f[0];
  switch (code) {
    case McCode.ok:
      return const McOk();
    case McCode.error:
      return McError(f.length > 1 ? f[1] : 0);
    case McCode.selfInfo:
      // Fixed fields occupy bytes 1..57; the node name follows.
      if (f.length < 58) throw const FormatException('short SELF_INFO');
      final name = utf8.decode(f.sublist(58), allowMalformed: true);
      return McSelfInfo(name.replaceAll('\u0000', '').trim());
    case McCode.deviceInfo:
      if (f.length < 2) throw const FormatException('short DEVICE_INFO');
      return McDeviceInfo(f[1], f.length >= 4 ? f[3] : 0);
    case McCode.channelMsg:
      // [code][channel][path_len][txt_type][timestamp x4][text...]
      if (f.length < 8) throw const FormatException('short CHANNEL_MSG');
      return McChannelMessage(code, f[1], f[3], _le32(f, 4), utf8.decode(f.sublist(8), allowMalformed: true));
    case McCode.channelMsgV3:
      // [code][snr][reserved x2][channel][path_len][txt_type][timestamp x4][text...]
      if (f.length < 11) throw const FormatException('short CHANNEL_MSG_V3');
      return McChannelMessage(code, f[4], f[6], _le32(f, 7), utf8.decode(f.sublist(11), allowMalformed: true));
    default:
      return McOther(code);
  }
}
