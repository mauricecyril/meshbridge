// Encrypted passthrough (Meshtastic-to-Meshtastic): the rules, independent
// of Bluetooth and Flutter. Same rules as the Linux bridge and the bridge
// board firmware (docs/relay-rules.md, section 10).
//
// The firmware does not let an app send a packet under another node's number
// (it fills in its own, and then the packet can no longer be decrypted). It
// does offer MQTT through the app ("client proxy"): a radio hands us every
// packet it hears on an "uplink" channel as the original encrypted packet
// (FromRadio.mqttClientProxyMessage), and puts an envelope we give it
// (ToRadio.mqttClientProxyMessage) onto its mesh unchanged, marked "via MQTT".
// So the bridge passes envelopes from one radio to the other. It never sees
// keys or message text.

import 'dart:typed_data';

import 'bridge_core.dart';
import 'filters.dart';
import 'proto.dart';

/// How much passes through encrypted.
enum Passthrough {
  /// Every channel pair crosses as tagged text.
  off('off'),

  /// Pairs whose two slots hold the same channel (name and key) cross as the
  /// original encrypted packets.
  channels('channels'),

  /// [channels], plus encrypted direct messages to people on the other mesh.
  all('all');

  /// The firmware's word ("passthrough all").
  final String word;
  const Passthrough(this.word);

  static Passthrough parse(Object? s) =>
      Passthrough.values.firstWhere((p) => p.word == s, orElse: () => Passthrough.off);
}

/// Never contacted. A private address makes the radio hand over every
/// packet (the "OK to MQTT" flag is only checked for public servers).
const ptMqttAddress = '127.0.0.1';

/// Channel id of encrypted direct messages in an envelope.
const ptDmChannel = 'PKI';

/// The name the firmware gives a primary channel with no name of its own:
/// the preset's display name. '' if unknown (then it is never matched).
String presetChannelName(bool usePreset, int preset) {
  const names = ['LongFast', 'LongSlow', '', 'MediumSlow', 'MediumFast', 'ShortSlow', 'ShortFast', 'LongMod', 'ShortTurbo', 'LongTurbo'];
  if (!usePreset) return 'Custom';
  return preset >= 0 && preset < names.length ? names[preset] : '';
}

/// One channel slot of a radio, as its config download described it.
class MtChannelCfg {
  final int index;
  final int role; // 0 disabled, 1 primary, 2 secondary
  final String name;
  final Uint8List psk;
  final bool uplink;
  final bool downlink;

  /// The whole ChannelSettings message, to write it back with changes.
  final Uint8List settings;

  const MtChannelCfg({
    required this.index,
    required this.role,
    required this.name,
    required this.psk,
    required this.uplink,
    required this.downlink,
    required this.settings,
  });
}

/// What passthrough needs to know about one radio.
class MtRadioCfg {
  final Map<int, MtChannelCfg> channels = {};
  Uint8List? lora; // the whole LoRaConfig
  bool usePreset = false;
  int preset = 0;
  bool ignoreMqtt = false;
  Uint8List? mqtt; // the whole MQTTConfig
  bool mqttEnabled = false, mqttProxy = false, mqttEncryption = false, mqttJson = false, mqttMap = false;
  String mqttAddress = '';

  /// "Club", or the preset name for an unnamed primary; null if the slot is
  /// off or unknown.
  String? channelId(int slot) {
    final c = channels[slot];
    if (c == null || c.role == 0) return null;
    final name = c.name.isNotEmpty ? c.name : (lora != null ? presetChannelName(usePreset, preset) : '');
    return name.isEmpty ? null : name;
  }
}

bool _sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// The id of the channel two slots share (same name and key), or null.
String? sameChannel(MtRadioCfg a, int slotA, MtRadioCfg b, int slotB) {
  final ia = a.channelId(slotA), ib = b.channelId(slotB);
  if (ia == null || ia != ib) return null;
  return _sameBytes(a.channels[slotA]!.psk, b.channels[slotB]!.psk) ? ia : null;
}

/// What passes through, per side (0 = heard by radio A, going to B; 1 =
/// heard by B), and which slots need uplink / downlink on each radio.
class PtPlan {
  final List<Set<String>> ids = [{}, {}];
  final List<Set<int>> textSkip = [{}, {}]; // source slots that no longer relay text
  final List<Set<int>> uplink = [{}, {}];
  final List<Set<int>> downlink = [{}, {}];
  bool dms = false;

  bool get active => ids[0].isNotEmpty || ids[1].isNotEmpty || dms;

  /// Whether a pair (radio A's slot, radio B's slot) crosses encrypted.
  bool pairPasses(int slotA, int slotB) => textSkip[0].contains(slotA) || textSkip[1].contains(slotB);

  /// In Meshtastic-to-Meshtastic mode a [ChannelPair] keeps radio A's slot
  /// in `meshtastic` and radio B's in `meshcore`; mtToMc is A -> B.
  static PtPlan make(List<ChannelPair> pairs, MtRadioCfg a, MtRadioCfg b, {required bool dms}) {
    final p = PtPlan();
    for (final c in pairs) {
      final id = sameChannel(a, c.meshtastic, b, c.meshcore);
      if (id == null) continue;
      if (c.direction.mtToMcEnabled) {
        p.ids[0].add(id);
        p.textSkip[0].add(c.meshtastic);
        p.uplink[0].add(c.meshtastic);
        p.downlink[1].add(c.meshcore);
      }
      if (c.direction.mcToMtEnabled) {
        p.ids[1].add(id);
        p.textSkip[1].add(c.meshcore);
        p.uplink[1].add(c.meshcore);
        p.downlink[0].add(c.meshtastic);
      }
    }
    p.dms = dms;
    if (dms) {
      // The firmware hands over direct messages only if some channel has
      // uplink on, and takes them only if some channel has downlink on.
      for (var r = 0; r < 2; r++) {
        if (p.uplink[r].isEmpty) p.uplink[r].add(0);
        if (p.downlink[r].isEmpty) p.downlink[r].add(0);
      }
    }
    return p;
  }
}

/// What one radio still needs; [conflict] names why it can't be set up.
class PtChanges {
  final bool mqtt;
  final bool lora;
  final Set<int> channels;
  final String? conflict;
  const PtChanges({this.mqtt = false, this.lora = false, this.channels = const {}, this.conflict});
  bool get any => mqtt || lora || channels.isNotEmpty;

  static PtChanges needed(MtRadioCfg c, Set<int> uplink, Set<int> downlink) {
    if (c.mqtt == null) return const PtChanges(conflict: 'mqtt_unknown');
    if (c.mqttEnabled && !c.mqttProxy) return const PtChanges(conflict: 'mqtt_own_network');
    if (c.lora == null) return const PtChanges(conflict: 'lora_unknown');
    final chans = <int>{};
    for (final s in {...uplink, ...downlink}) {
      final ch = c.channels[s];
      if (ch == null) return const PtChanges(conflict: 'channel_unknown');
      if ((uplink.contains(s) && !ch.uplink) || (downlink.contains(s) && !ch.downlink)) chans.add(s);
    }
    return PtChanges(
      mqtt: !c.mqttEnabled || !c.mqttProxy || !c.mqttEncryption || c.mqttJson || c.mqttMap || c.mqttAddress != ptMqttAddress,
      lora: c.ignoreMqtt,
      channels: chans,
    );
  }
}

// ------------------------------------------------------------- admin messages
// Each copies the radio's own settings and appends the fields to change: in
// protobuf the last value of a field wins, so nothing else is touched.
//   AdminMessage: set_channel=33, set_config=34, set_module_config=35,
//                 begin_edit_settings=64, commit_edit_settings=65, add_contact=66

ProtoWriter _raw(Uint8List bytes) => ProtoWriter()..rawBytes(bytes);

Uint8List adminBeginEdit() => (ProtoWriter()..boolean(64, true)).toBytes();
Uint8List adminCommitEdit() => (ProtoWriter()..boolean(65, true)).toBytes();

Uint8List adminSetMqtt(MtRadioCfg c) {
  final mqtt = _raw(c.mqtt ?? Uint8List(0))
    ..boolean(1, true) // enabled
    ..string(2, ptMqttAddress) // address
    ..boolean(5, true) // encryption_enabled
    ..boolean(6, false) // json_enabled
    ..boolean(9, true) // proxy_to_client_enabled
    ..boolean(10, false); // map_reporting_enabled
  return (ProtoWriter()..message(35, ProtoWriter()..message(1, mqtt))).toBytes();
}

Uint8List adminSetLora(MtRadioCfg c) {
  final lora = _raw(c.lora ?? Uint8List(0))..boolean(104, false); // ignore_mqtt off
  return (ProtoWriter()..message(34, ProtoWriter()..message(6, lora))).toBytes();
}

Uint8List adminSetChannel(MtRadioCfg c, int slot, {required bool uplink, required bool downlink}) {
  final ch = c.channels[slot]!;
  final settings = _raw(ch.settings);
  if (uplink || ch.uplink) settings.boolean(5, true);
  if (downlink || ch.downlink) settings.boolean(6, true);
  final channel = ProtoWriter()
    ..varint(1, slot)
    ..message(2, settings)
    ..varint(3, ch.role);
  return (ProtoWriter()..message(33, channel)).toBytes();
}

/// Tells a radio about a node from the other mesh (with its public key), so
/// it accepts direct messages between that node and its own mesh.
Uint8List adminAddContact(PtNode n) {
  final user = ProtoWriter()
    ..string(1, '!${n.num.toRadixString(16).padLeft(8, '0')}')
    ..string(2, n.longName.isNotEmpty ? n.longName : n.shortName)
    ..string(3, n.shortName)
    ..bytes(8, n.publicKey!);
  return (ProtoWriter()..message(66, ProtoWriter()
    ..varint(1, n.num)
    ..message(2, user))).toBytes();
}

/// ToRadio{packet{to = our node, decoded{ADMIN_APP, admin}}}.
Uint8List encodeAdmin({required int myNum, required int packetId, required Uint8List admin}) {
  final data = ProtoWriter()
    ..varint(1, 6) // ADMIN_APP
    ..bytes(2, admin);
  final packet = ProtoWriter()
    ..fixed32(2, myNum)
    ..message(4, data)
    ..fixed32(6, packetId);
  return (ProtoWriter()..message(1, packet)).toBytes();
}

/// ToRadio{mqttClientProxyMessage}: what one radio handed us, unchanged.
Uint8List encodeProxy(Uint8List proxyMessage) => (ProtoWriter()..bytes(6, proxyMessage)).toBytes();

// ------------------------------------------------------------- envelopes

/// The parts of an MQTT envelope the rules look at.
class MtEnvelope {
  final int from, to, id;
  final bool viaMqtt;
  final String channelId;
  final String gatewayId;
  const MtEnvelope({
    required this.from,
    required this.to,
    required this.id,
    required this.viaMqtt,
    required this.channelId,
    required this.gatewayId,
  });

  bool get isDm => channelId == ptDmChannel;

  /// Only `<root>/2/e/<channel>/<gateway>` topics carry encrypted packets.
  /// Null for anything else: map reports, JSON, plaintext, malformed data.
  static MtEnvelope? parse(String topic, Uint8List data) {
    if (!topic.contains('/2/e/')) return null;
    try {
      final r = ProtoReader(data);
      int? from, to, id;
      var via = false, encrypted = false, decoded = false;
      String? channel, gateway;
      while (r.hasMore) {
        final f = r.next();
        if (f.number == 1 && f.wireType == WireType.lengthDelimited) {
          final p = ProtoReader(f.asBytes);
          from = to = id = 0;
          while (p.hasMore) {
            final g = p.next();
            switch (g.number) {
              case 1 when g.wireType == WireType.fixed32:
                from = g.intValue;
              case 2 when g.wireType == WireType.fixed32:
                to = g.intValue;
              case 6 when g.wireType == WireType.fixed32:
                id = g.intValue;
              case 4 when g.wireType == WireType.lengthDelimited:
                decoded = true;
              case 5 when g.wireType == WireType.lengthDelimited:
                encrypted = true;
              case 14 when g.wireType == WireType.varint:
                via = g.intValue != 0;
            }
          }
        } else if (f.number == 2 && f.wireType == WireType.lengthDelimited) {
          channel = f.asString;
        } else if (f.number == 3 && f.wireType == WireType.lengthDelimited) {
          gateway = f.asString;
        }
      }
      if (from == null || channel == null || gateway == null || !encrypted || decoded) return null;
      if (channel.length > 12 || gateway.length > 11) return null;
      return MtEnvelope(from: from, to: to!, id: id!, viaMqtt: via, channelId: channel, gatewayId: gateway);
    } on FormatException {
      return null;
    }
  }
}

/// A node a radio knows, for direct messages.
class PtNode {
  final int num;
  final String shortName;
  final String longName;
  final Uint8List? publicKey;
  final bool viaMqtt; // known only from MQTT, not heard over the air
  final bool added; // we gave it to the radio (add_contact)
  const PtNode(this.num, this.shortName, this.longName, this.publicKey, {this.viaMqtt = false, this.added = false});
}

/// Why an envelope is not passed on (null = pass it).
class PtContext {
  final int ownA, ownB;
  final int source; // node number of the radio that handed us the envelope
  final bool recipientThere; // DM: recipient heard over the air on the other mesh
  final bool recipientHere; // DM: recipient heard over the air on this mesh
  const PtContext({
    required this.ownA,
    required this.ownB,
    required this.source,
    this.recipientThere = false,
    this.recipientHere = false,
  });
}

/// Remembers what passed (sender + packet id) and counts packets per sender
/// and per direction. Bounded.
class PtFilter {
  final int dedupeMs;
  final int senderPerMin;
  final int perMin;
  final Clock _now;
  final Deduper _seen;
  final RateLimiter _senders;
  final RateLimiter _directions;

  PtFilter({this.dedupeMs = 600000, this.senderPerMin = 6, this.perMin = 20, Clock? clock})
      : _now = clock ?? monotonicMs,
        _seen = Deduper(ttlMs: dedupeMs, clock: clock),
        _senders = RateLimiter(perMinute: senderPerMin, clock: clock),
        _directions = RateLimiter(perMinute: perMin < 1 ? 1 : perMin, clock: clock);

  int get now => _now();

  String? check(PtPlan plan, int side, MtEnvelope e, PtContext ctx) {
    if (e.from == 0 || e.from == ctx.ownA || e.from == ctx.ownB) return 'from one of the bridge radios';
    if (e.viaMqtt) return 'came via MQTT';
    if (ctx.source == 0 || e.gatewayId != '!${ctx.source.toRadixString(16).padLeft(8, '0')}') {
      return 'not from the radio itself';
    }
    final key = '${e.from}:${e.id}';
    if (_seen.contains(key)) return 'duplicate';
    if (e.isDm) {
      if (!plan.dms) return 'direct messages are not passed through';
      if (e.to == 0xFFFFFFFF || e.to == 0 || e.to == ctx.ownA || e.to == ctx.ownB) return 'not a direct message to someone else';
      if (!ctx.recipientThere || ctx.recipientHere) return 'recipient is not on the other mesh';
    } else if (!plan.ids[side].contains(e.channelId)) {
      return 'channel is not passed through';
    }
    if (!_senders.allow('pt:${e.from}')) return 'sender rate limit';
    if (!_directions.allow('side$side')) return 'passthrough limit';
    _seen.add(key);
    return null;
  }
}
