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
//   User       { string id = 1; string long_name = 2; string short_name = 3;
//                bytes public_key = 8; }
//
// For encrypted passthrough (Meshtastic-to-Meshtastic, see passthrough.dart):
//   FromRadio  { Config config = 5; ModuleConfig moduleConfig = 9;
//                Channel channel = 10; MqttClientProxyMessage mqttClientProxyMessage = 14; }
//   MeshPacket { bytes encrypted = 5; bool via_mqtt = 14; }
//   NodeInfo   { bool via_mqtt = 8; }
//   Config     { LoRaConfig lora = 6; }
//   LoRaConfig { bool use_preset = 1; ModemPreset modem_preset = 2; bool ignore_mqtt = 104; }
//   ModuleConfig { MQTTConfig mqtt = 1; }
//   MQTTConfig { bool enabled = 1; string address = 2; bool encryption_enabled = 5;
//                bool json_enabled = 6; bool proxy_to_client_enabled = 9;
//                bool map_reporting_enabled = 10; }
//   Channel    { int32 index = 1; ChannelSettings settings = 2; Role role = 3; }
//   ChannelSettings { bytes psk = 2; string name = 3; bool uplink_enabled = 5;
//                bool downlink_enabled = 6; }
//   MqttClientProxyMessage { string topic = 1; bytes data = 2; }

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

  /// The node's 32-byte public key (for direct messages), if it has one.
  final Uint8List? publicKey;

  /// Known only through MQTT, not heard over the air.
  final bool viaMqtt;
  const MtNodeInfo(this.num, this.shortName, this.longName, {this.publicKey, this.viaMqtt = false});
}

class MtText extends MtEvent {
  final int from;
  final int to;
  final int channel;
  final int id;
  final int rxTime; // seconds since epoch per the radio's clock, 0 if unknown
  final String text;

  /// Came over MQTT (an MQTT gateway or a bridge's encrypted passthrough).
  final bool viaMqtt;
  const MtText({
    required this.from,
    required this.to,
    required this.channel,
    required this.id,
    required this.rxTime,
    required this.text,
    this.viaMqtt = false,
  });
}

/// One of the radio's channel slots (config download).
class MtChannel extends MtEvent {
  final int index;
  final int role;
  final String name;
  final Uint8List psk;
  final bool uplink;
  final bool downlink;
  final Uint8List settings; // the whole ChannelSettings
  const MtChannel(this.index, this.role, this.name, this.psk, this.uplink, this.downlink, this.settings);
}

/// The radio's LoRa settings (config download).
class MtLora extends MtEvent {
  final Uint8List raw;
  final bool usePreset;
  final int preset;
  final bool ignoreMqtt;
  const MtLora(this.raw, this.usePreset, this.preset, this.ignoreMqtt);
}

/// The radio's MQTT module settings (config download).
class MtMqtt extends MtEvent {
  final Uint8List raw;
  final bool enabled, proxy, encryption, json, mapReporting;
  final String address;
  const MtMqtt(this.raw, {
    required this.enabled,
    required this.proxy,
    required this.encryption,
    required this.json,
    required this.mapReporting,
    required this.address,
  });
}

/// An MQTT message the radio hands to us (encrypted passthrough).
class MtProxy extends MtEvent {
  final Uint8List raw; // the whole MqttClientProxyMessage
  final String topic;
  final Uint8List data;
  const MtProxy(this.raw, this.topic, this.data);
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
      case 5 when f.wireType == WireType.lengthDelimited:
        result = _decodeConfig(f.asBytes) ?? result;
      case 9 when f.wireType == WireType.lengthDelimited:
        result = _decodeModuleConfig(f.asBytes) ?? result;
      case 10 when f.wireType == WireType.lengthDelimited:
        result = _decodeChannel(f.asBytes);
      case 14 when f.wireType == WireType.lengthDelimited:
        result = _decodeProxy(f.asBytes);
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
  (String, String, Uint8List?) user = ('', '', null);
  var via = false;
  while (r.hasMore) {
    final f = r.next();
    if (f.number == 1 && f.wireType == WireType.varint) num = f.intValue & 0xFFFFFFFF;
    if (f.number == 2 && f.wireType == WireType.lengthDelimited) user = _decodeUser(f.asBytes);
    if (f.number == 8 && f.wireType == WireType.varint) via = f.intValue != 0;
  }
  return MtNodeInfo(num, user.$1, user.$2, publicKey: user.$3, viaMqtt: via);
}

/// Returns (short_name, long_name, public_key).
(String, String, Uint8List?) _decodeUser(Uint8List bytes) {
  final r = ProtoReader(bytes);
  var short = '', long = '';
  Uint8List? key;
  while (r.hasMore) {
    final f = r.next();
    if (f.wireType != WireType.lengthDelimited) continue;
    if (f.number == 2) long = f.asString;
    if (f.number == 3) short = f.asString;
    if (f.number == 8 && f.asBytes.length == 32) key = Uint8List.fromList(f.asBytes);
  }
  return (short, long, key);
}

bool _flag(ProtoField f) => f.wireType == WireType.varint && f.intValue != 0;

MtEvent? _decodeConfig(Uint8List bytes) {
  final r = ProtoReader(bytes);
  MtEvent? result;
  while (r.hasMore) {
    final f = r.next();
    if (f.number != 6 || f.wireType != WireType.lengthDelimited) continue;
    final raw = Uint8List.fromList(f.asBytes);
    final l = ProtoReader(raw);
    var usePreset = false, ignoreMqtt = false;
    var preset = 0;
    while (l.hasMore) {
      final g = l.next();
      if (g.number == 1) usePreset = _flag(g);
      if (g.number == 2 && g.wireType == WireType.varint) preset = g.intValue;
      if (g.number == 104) ignoreMqtt = _flag(g);
    }
    result = MtLora(raw, usePreset, preset, ignoreMqtt);
  }
  return result;
}

MtEvent? _decodeModuleConfig(Uint8List bytes) {
  final r = ProtoReader(bytes);
  MtEvent? result;
  while (r.hasMore) {
    final f = r.next();
    if (f.number != 1 || f.wireType != WireType.lengthDelimited) continue;
    final raw = Uint8List.fromList(f.asBytes);
    final m = ProtoReader(raw);
    var enabled = false, proxy = false, encryption = false, json = false, map = false;
    var address = '';
    while (m.hasMore) {
      final g = m.next();
      switch (g.number) {
        case 1:
          enabled = _flag(g);
        case 2 when g.wireType == WireType.lengthDelimited:
          address = g.asString;
        case 5:
          encryption = _flag(g);
        case 6:
          json = _flag(g);
        case 9:
          proxy = _flag(g);
        case 10:
          map = _flag(g);
      }
    }
    result = MtMqtt(raw, enabled: enabled, proxy: proxy, encryption: encryption, json: json, mapReporting: map, address: address);
  }
  return result;
}

MtEvent _decodeChannel(Uint8List bytes) {
  final r = ProtoReader(bytes);
  var index = 0, role = 0;
  var name = '';
  var psk = Uint8List(0), settings = Uint8List(0);
  var up = false, down = false;
  while (r.hasMore) {
    final f = r.next();
    if (f.number == 1 && f.wireType == WireType.varint) index = f.intValue;
    if (f.number == 3 && f.wireType == WireType.varint) role = f.intValue;
    if (f.number == 2 && f.wireType == WireType.lengthDelimited) {
      settings = Uint8List.fromList(f.asBytes);
      final s = ProtoReader(settings);
      while (s.hasMore) {
        final g = s.next();
        if (g.number == 2 && g.wireType == WireType.lengthDelimited) psk = Uint8List.fromList(g.asBytes);
        if (g.number == 3 && g.wireType == WireType.lengthDelimited) name = g.asString;
        if (g.number == 5) up = _flag(g);
        if (g.number == 6) down = _flag(g);
      }
    }
  }
  return MtChannel(index, role, name, psk, up, down, settings);
}

MtEvent _decodeProxy(Uint8List bytes) {
  final raw = Uint8List.fromList(bytes);
  final r = ProtoReader(raw);
  var topic = '';
  var data = Uint8List(0);
  while (r.hasMore) {
    final f = r.next();
    if (f.number == 1 && f.wireType == WireType.lengthDelimited) topic = f.asString;
    if (f.number == 2 && f.wireType == WireType.lengthDelimited) data = f.asBytes;
  }
  return MtProxy(raw, topic, data);
}

MtEvent _decodePacket(Uint8List bytes) {
  final r = ProtoReader(bytes);
  var from = 0, to = 0, channel = 0, id = 0, rxTime = 0;
  var via = false;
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
      case 14 when f.wireType == WireType.varint:
        via = f.intValue != 0;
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
      viaMqtt: via,
    );
  }
  if (port == PortNum.nodeInfo) {
    // A node announcing its User record: keeps our name table fresh.
    final (short, long, key) = _decodeUser(payload);
    return MtNodeInfo(from, short, long, publicKey: key, viaMqtt: via);
  }
  return const MtOther();
}
