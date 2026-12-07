// The small subset of the Meshtastic phone API the bridge needs.
//
// Field numbers come from meshtastic/protobufs (mesh.proto, portnums.proto):
// https://github.com/meshtastic/protobufs (GPL-3.0). Only the numbers are
// used here; no generated code is copied.
//
//   ToRadio    { MeshPacket packet = 1; uint32 want_config_id = 3; }
//   FromRadio  { uint32 id = 1; MeshPacket packet = 2; MyNodeInfo my_info = 3;
//                NodeInfo node_info = 4; uint32 config_complete_id = 7;
//                bool rebooted = 8; }
//   MeshPacket { fixed32 from = 1; fixed32 to = 2; uint32 channel = 3;
//                Data decoded = 4; fixed32 id = 6; fixed32 rx_time = 7;
//                uint32 hop_limit = 9; bool want_ack = 10; }
//   Data       { PortNum portnum = 1; bytes payload = 2; }
//   MyNodeInfo { uint32 my_node_num = 1; }
//   NodeInfo   { uint32 num = 1; User user = 2; }
//   User       { string id = 1; string long_name = 2; string short_name = 3; }

import 'dart:convert';
import 'dart:typed_data';

import 'proto.dart';

/// BLE GATT identifiers of the Meshtastic phone API.
class MeshtasticUuids {
  static const service = '6ba1b218-15a8-461f-9fa8-5dcae273eafd';
  static const toRadio = 'f75c76d2-129e-4dad-a1dd-7866124401e7';
  static const fromRadio = '2c55e69e-4993-11ed-b878-0242ac120002';
  static const fromNum = 'ed9da18c-a800-4f66-a670-aa7547e34453';
}

class PortNum {
  static const textMessage = 1;
  static const nodeInfo = 4;
}

const int broadcastAddr = 0xFFFFFFFF;

/// Values of want_config_id with special meaning to the firmware (they skip
/// parts of the download). We never send them.
const Set<int> specialConfigNonces = {69420, 69421};

/// Asks the radio to send its config and node database, ending with
/// FromRadio.config_complete_id == [nonce].
Uint8List encodeWantConfig(int nonce) => (ProtoWriter()..varint(3, nonce)).toBytes();

/// A text message broadcast on channel slot [channel].
///
/// want_ack = true with hop_limit left at 0 makes the firmware apply the
/// node's configured hop limit (see Router::send in meshtastic/firmware),
/// which is also how the official apps send channel messages.
Uint8List encodeTextBroadcast({required int channel, required String text, required int packetId}) {
  final data = ProtoWriter()
    ..varint(1, PortNum.textMessage)
    ..bytes(2, utf8.encode(text));
  final packet = ProtoWriter()
    ..fixed32(2, broadcastAddr)
    ..varint(3, channel)
    ..message(4, data)
    ..fixed32(6, packetId)
    ..boolean(10, true);
  return (ProtoWriter()..message(1, packet)).toBytes();
}

/// Something the radio told us. Anything we do not need becomes [MtOther].
sealed class MtEvent {
  const MtEvent();
}

class MtMyInfo extends MtEvent {
  final int nodeNum;
  const MtMyInfo(this.nodeNum);
}

class MtNodeInfo extends MtEvent {
  final int num;
  final String shortName;
  final String longName;
  const MtNodeInfo(this.num, this.shortName, this.longName);
}

class MtText extends MtEvent {
  final int from;
  final int to;
  final int channel;
  final int id;
  final int rxTime; // seconds since epoch per the radio's clock, 0 if unknown
  final String text;
  const MtText({
    required this.from,
    required this.to,
    required this.channel,
    required this.id,
    required this.rxTime,
    required this.text,
  });
}

class MtConfigComplete extends MtEvent {
  final int nonce;
  const MtConfigComplete(this.nonce);
}

class MtRebooted extends MtEvent {
  const MtRebooted();
}

class MtOther extends MtEvent {
  const MtOther();
}

/// Decodes one FromRadio message. Throws FormatException on malformed input.
MtEvent decodeFromRadio(Uint8List bytes) {
  final r = ProtoReader(bytes);
  MtEvent result = const MtOther();
  while (r.hasMore) {
    final f = r.next();
    switch (f.number) {
      case 2 when f.wireType == WireType.lengthDelimited:
        result = _decodePacket(f.asBytes);
      case 3 when f.wireType == WireType.lengthDelimited:
        result = _decodeMyInfo(f.asBytes);
      case 4 when f.wireType == WireType.lengthDelimited:
        result = _decodeNodeInfo(f.asBytes);
      case 7 when f.wireType == WireType.varint:
        result = MtConfigComplete(f.intValue);
      case 8 when f.wireType == WireType.varint:
        if (f.intValue != 0) result = const MtRebooted();
    }
  }
  return result;
}

MtEvent _decodeMyInfo(Uint8List bytes) {
  final r = ProtoReader(bytes);
  var num = 0;
  while (r.hasMore) {
    final f = r.next();
    if (f.number == 1 && f.wireType == WireType.varint) num = f.intValue & 0xFFFFFFFF;
  }
  return MtMyInfo(num);
}

MtEvent _decodeNodeInfo(Uint8List bytes) {
  final r = ProtoReader(bytes);
  var num = 0;
  var names = ('', '');
  while (r.hasMore) {
    final f = r.next();
    if (f.number == 1 && f.wireType == WireType.varint) num = f.intValue & 0xFFFFFFFF;
    if (f.number == 2 && f.wireType == WireType.lengthDelimited) names = _decodeUser(f.asBytes);
  }
  return MtNodeInfo(num, names.$1, names.$2);
}

/// Returns (short_name, long_name).
(String, String) _decodeUser(Uint8List bytes) {
  final r = ProtoReader(bytes);
  var short = '', long = '';
  while (r.hasMore) {
    final f = r.next();
    if (f.wireType != WireType.lengthDelimited) continue;
    if (f.number == 2) long = f.asString;
    if (f.number == 3) short = f.asString;
  }
  return (short, long);
}

MtEvent _decodePacket(Uint8List bytes) {
  final r = ProtoReader(bytes);
  var from = 0, to = 0, channel = 0, id = 0, rxTime = 0;
  Uint8List? decoded;
  while (r.hasMore) {
    final f = r.next();
    switch (f.number) {
      case 1 when f.wireType == WireType.fixed32:
        from = f.intValue;
      case 2 when f.wireType == WireType.fixed32:
        to = f.intValue;
      case 3 when f.wireType == WireType.varint:
        channel = f.intValue & 0xFFFFFFFF;
      case 4 when f.wireType == WireType.lengthDelimited:
        decoded = f.asBytes;
      case 6 when f.wireType == WireType.fixed32:
        id = f.intValue;
      case 7 when f.wireType == WireType.fixed32:
        rxTime = f.intValue;
    }
  }
  // Packets the radio could not decrypt arrive with `encrypted` instead of
  // `decoded`; they are of no use to the bridge.
  if (decoded == null) return const MtOther();

  final d = ProtoReader(decoded);
  var port = 0;
  var payload = Uint8List(0);
  while (d.hasMore) {
    final f = d.next();
    if (f.number == 1 && f.wireType == WireType.varint) port = f.intValue;
    if (f.number == 2 && f.wireType == WireType.lengthDelimited) payload = f.asBytes;
  }
  if (port == PortNum.textMessage) {
    return MtText(
      from: from,
      to: to,
      channel: channel,
      id: id,
      rxTime: rxTime,
      text: utf8.decode(payload, allowMalformed: true),
    );
  }
  if (port == PortNum.nodeInfo) {
    // A node announcing its User record: keeps our name table fresh.
    final (short, long) = _decodeUser(payload);
    return MtNodeInfo(from, short, long);
  }
  return const MtOther();
}
