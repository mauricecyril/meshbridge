// Encrypted passthrough (Meshtastic-to-Meshtastic): decoding the radio's
// settings, the plan, the settings written back, envelopes and the rules.
// Same cases as the firmware host tests (esp32/tests/test_ble_bridge_logic.cpp)
// and the Python tests.

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshbridge_mobile/src/core/bridge_core.dart';
import 'package:meshbridge_mobile/src/core/meshtastic_proto.dart';
import 'package:meshbridge_mobile/src/core/passthrough.dart';
import 'package:meshbridge_mobile/src/core/proto.dart';
import 'package:meshbridge_mobile/src/core/remote_proto.dart';

final club = Uint8List.fromList(List.generate(32, (i) => i + 1));
final defaultKey = Uint8List.fromList([1]);
const a = 0x1111, b = 0x2222;

Uint8List channelMsg(int slot, String name, Uint8List psk, {bool up = false, bool down = false, int role = 2}) {
  final s = ProtoWriter()..bytes(2, psk);
  if (name.isNotEmpty) s.string(3, name);
  if (up) s.boolean(5, true);
  if (down) s.boolean(6, true);
  final c = ProtoWriter();
  if (slot != 0) c.varint(1, slot);
  c
    ..message(2, s)
    ..varint(3, role);
  return (ProtoWriter()..message(10, c)).toBytes();
}

Uint8List loraMsg(int preset, {bool ignoreMqtt = false}) {
  final l = ProtoWriter()..boolean(1, true);
  if (preset != 0) l.varint(2, preset);
  l.varint(7, 3);
  if (ignoreMqtt) l.boolean(104, true);
  return (ProtoWriter()..message(5, ProtoWriter()..message(6, l))).toBytes();
}

Uint8List mqttMsg({bool enabled = false, bool proxy = false, String address = ''}) {
  final m = ProtoWriter();
  if (enabled) m.boolean(1, true);
  if (address.isNotEmpty) m.string(2, address);
  m.string(3, 'user');
  if (proxy) m.boolean(9, true);
  return (ProtoWriter()..message(9, ProtoWriter()..message(1, m))).toBytes();
}

void feed(MtRadioCfg c, Uint8List fromRadio) {
  switch (decodeFromRadio(fromRadio)) {
    case MtChannel ch:
      c.channels[ch.index] = MtChannelCfg(
        index: ch.index,
        role: ch.role,
        name: ch.name,
        psk: ch.psk,
        uplink: ch.uplink,
        downlink: ch.downlink,
        settings: ch.settings,
      );
    case MtLora l:
      c
        ..lora = l.raw
        ..usePreset = l.usePreset
        ..preset = l.preset
        ..ignoreMqtt = l.ignoreMqtt;
    case MtMqtt m:
      c
        ..mqtt = m.raw
        ..mqttEnabled = m.enabled
        ..mqttProxy = m.proxy
        ..mqttEncryption = m.encryption
        ..mqttJson = m.json
        ..mqttMap = m.mapReporting
        ..mqttAddress = m.address;
    default:
      fail('unexpected event');
  }
}

/// Radio A on LongFast, B on LongTurbo; both have their default primary and
/// a private "Club" channel (A slot 1, B slot 2).
(MtRadioCfg, MtRadioCfg) radios({bool sameKey = true}) {
  final ra = MtRadioCfg(), rb = MtRadioCfg();
  feed(ra, loraMsg(0));
  feed(ra, mqttMsg());
  feed(ra, channelMsg(0, '', defaultKey, role: 1));
  feed(ra, channelMsg(1, 'Club', club));
  feed(rb, loraMsg(9, ignoreMqtt: true));
  feed(rb, mqttMsg());
  feed(rb, channelMsg(0, '', defaultKey, role: 1));
  final other = Uint8List.fromList(club);
  if (!sameKey) other[31] ^= 1;
  feed(rb, channelMsg(2, 'Club', other));
  return (ra, rb);
}

const pairs = [ChannelPair(meshcore: 0, meshtastic: 0), ChannelPair(meshcore: 2, meshtastic: 1)];

Uint8List envelope({
  int from = 0xABCD,
  int id = 1,
  String channel = 'Club',
  int gateway = a,
  int to = 0xFFFFFFFF,
  bool viaMqtt = false,
  bool decoded = false,
}) {
  final p = ProtoWriter()
    ..fixed32(1, from)
    ..fixed32(2, to);
  if (decoded) {
    p.bytes(4, [1, 2]);
  } else {
    p.bytes(5, List.filled(20, 0x99));
  }
  p
    ..fixed32(6, id)
    ..varint(9, 3);
  if (viaMqtt) p.boolean(14, true);
  return (ProtoWriter()
        ..message(1, p)
        ..string(2, channel)
        ..string(3, '!${gateway.toRadixString(16).padLeft(8, '0')}'))
      .toBytes();
}

void main() {
  test('preset names match the firmware', () {
    expect(presetChannelName(true, 0), 'LongFast');
    expect(presetChannelName(true, 7), 'LongMod');
    expect(presetChannelName(true, 9), 'LongTurbo');
    expect(presetChannelName(false, 0), 'Custom');
    expect(presetChannelName(true, 2), '');
    expect(presetChannelName(true, 99), '');
  });

  test('only slots with the same name and key pass through', () {
    final (ra, rb) = radios();
    expect(ra.channelId(0), 'LongFast');
    expect(rb.channelId(0), 'LongTurbo');
    expect(sameChannel(ra, 0, rb, 0), isNull);
    expect(sameChannel(ra, 1, rb, 2), 'Club');
    final plan = PtPlan.make(pairs, ra, rb, dms: false);
    expect(plan.ids, [
      {'Club'},
      {'Club'},
    ]);
    expect(plan.textSkip, [
      {1},
      {2},
    ]);
    expect(plan.uplink, [
      {1},
      {2},
    ]);
    expect(plan.downlink, [
      {1},
      {2},
    ]);
    expect(plan.pairPasses(1, 2), isTrue);
    expect(plan.pairPasses(0, 0), isFalse);

    final oneWay = PtPlan.make(const [ChannelPair(meshcore: 2, meshtastic: 1, direction: Direction.mtToMc)], ra, rb, dms: false);
    expect(oneWay.ids[1], isEmpty);
    expect(oneWay.uplink, [
      {1},
      <int>{},
    ]);

    final dmsOnly = PtPlan.make(const [ChannelPair(meshcore: 0, meshtastic: 0)], ra, rb, dms: true);
    expect(dmsOnly.active, isTrue);
    expect(dmsOnly.uplink, [
      {0},
      {0},
    ]);
    expect(PtPlan.make(const [ChannelPair(meshcore: 0, meshtastic: 0)], ra, rb, dms: false).active, isFalse);

    final (xa, xb) = radios(sameKey: false);
    expect(PtPlan.make(pairs, xa, xb, dms: false).active, isFalse);
  });

  test('settings needed, written back without touching the rest', () {
    final (ra, rb) = radios();
    var x = PtChanges.needed(ra, {1}, {1});
    expect((x.conflict, x.mqtt, x.lora), (null, true, false));
    expect(x.channels, {1});
    x = PtChanges.needed(rb, {2}, {2});
    expect((x.mqtt, x.lora), (true, true));
    expect(x.channels, {2});
    expect(PtChanges.needed(ra, {7}, {}).conflict, 'channel_unknown');

    // Read the written MQTT settings back the way the radio would.
    final admin = ProtoReader(adminSetMqtt(ra)).next();
    expect(admin.number, 35);
    final back = MtRadioCfg();
    feed(back, (ProtoWriter()..bytes(9, admin.asBytes)).toBytes());
    expect([back.mqttEnabled, back.mqttProxy, back.mqttEncryption, back.mqttJson, back.mqttMap], [true, true, true, false, false]);
    expect(back.mqttAddress, ptMqttAddress);

    final lora = ProtoReader(adminSetLora(rb)).next();
    expect(lora.number, 34);
    final lb = MtRadioCfg();
    feed(lb, (ProtoWriter()..bytes(5, lora.asBytes)).toBytes());
    expect((lb.ignoreMqtt, lb.preset, lb.usePreset), (false, 9, true));

    final ch = ProtoReader(adminSetChannel(rb, 2, uplink: true, downlink: true)).next();
    expect(ch.number, 33);
    final cb = MtRadioCfg();
    feed(cb, (ProtoWriter()..bytes(10, ch.asBytes)).toBytes());
    expect((cb.channels[2]!.uplink, cb.channels[2]!.downlink, cb.channels[2]!.name, cb.channels[2]!.role), (true, true, 'Club', 2));
    expect(cb.channels[2]!.psk, club);

    // A radio whose MQTT uses its own network is left alone.
    feed(ra, mqttMsg(enabled: true, address: 'mqtt.example'));
    expect(PtChanges.needed(ra, {1}, {1}).conflict, 'mqtt_own_network');
  });

  test('envelopes and the rules', () {
    final (ra, rb) = radios();
    var plan = PtPlan.make(pairs, ra, rb, dms: true);
    var now = 0;
    final f = PtFilter(senderPerMin: 2, perMin: 3, clock: () => now);
    const fromA = PtContext(ownA: a, ownB: b, source: a);
    const fromB = PtContext(ownA: a, ownB: b, source: b);
    String? check(Uint8List env, int side, PtContext ctx, {String topic = 'msh/2/e/Club/!00001111'}) {
      final e = MtEnvelope.parse(topic, env);
      if (e == null) return 'unparsed';
      return f.check(plan, side, e, ctx);
    }

    expect(check(envelope(), 0, fromA), isNull);
    expect(check(envelope(), 0, fromA), 'duplicate');
    expect(check(envelope(gateway: b), 1, fromB), 'duplicate'); // where the meshes overlap
    expect(check(envelope(from: a, id: 2), 0, fromA), 'from one of the bridge radios');
    expect(check(envelope(from: b, id: 3), 0, fromA), 'from one of the bridge radios');
    expect(check(envelope(id: 4, viaMqtt: true), 0, fromA), 'came via MQTT');
    expect(check(envelope(id: 5, gateway: 0x9999), 0, fromA), 'not from the radio itself');
    expect(check(envelope(id: 6, channel: 'LongFast'), 0, fromA), 'channel is not passed through');
    expect(check(envelope(id: 7, decoded: true), 0, fromA), 'unparsed');
    expect(check(envelope(id: 8), 0, fromA, topic: 'msh/2/map/'), 'unparsed');
    expect(MtEnvelope.parse('msh/2/e/x', Uint8List.fromList([0xff, 0xff])), isNull);
    // Per sender 2 a minute (the first passed), per direction 3.
    expect(check(envelope(id: 10), 0, fromA), isNull);
    expect(check(envelope(id: 11), 0, fromA), 'sender rate limit');
    expect(check(envelope(from: 0xBEEF, id: 12), 0, fromA), isNull);
    expect(check(envelope(from: 0xCAFE, id: 13), 0, fromA), 'passthrough limit');
    expect(check(envelope(from: 0xCAFE, id: 14, gateway: b), 1, fromB), isNull); // the other way
    now = 70000;
    expect(check(envelope(from: 0xCAFE, id: 13), 0, fromA), isNull);

    // Direct messages: only towards a recipient heard over the air on the other mesh.
    const there = PtContext(ownA: a, ownB: b, source: a, recipientThere: true);
    expect(check(envelope(from: 0xD001, id: 20, channel: 'PKI', to: 0x7777), 0, there), isNull);
    expect(
      check(
        envelope(from: 0xD002, id: 21, channel: 'PKI', to: 0x7777),
        0,
        const PtContext(ownA: a, ownB: b, source: a, recipientThere: true, recipientHere: true),
      ),
      'recipient is not on the other mesh',
    );
    expect(check(envelope(from: 0xD003, id: 22, channel: 'PKI', to: 0x7777), 0, fromA), 'recipient is not on the other mesh');
    expect(check(envelope(from: 0xD004, id: 23, channel: 'PKI', to: b), 0, there), 'not a direct message to someone else');
    plan = PtPlan.make(pairs, ra, rb, dms: false);
    expect(check(envelope(from: 0xD005, id: 24, channel: 'PKI', to: 0x7777), 0, there), 'direct messages are not passed through');
  });

  test('the proxy message goes to the other radio unchanged', () {
    final proxy = (ProtoWriter()
          ..string(1, 'msh/2/e/Club/!00001111')
          ..bytes(2, envelope()))
        .toBytes();
    final ev = decodeFromRadio((ProtoWriter()..bytes(14, proxy)).toBytes()) as MtProxy;
    expect(ev.topic, 'msh/2/e/Club/!00001111');
    final out = ProtoReader(encodeProxy(ev.raw)).next();
    expect(out.number, 6);
    expect(out.asBytes, proxy);
  });

  test('node info carries the public key and the via-MQTT mark', () {
    final key = List.filled(32, 5);
    final user = ProtoWriter()
      ..string(2, 'Anna')
      ..string(3, 'ANNA')
      ..bytes(8, key);
    final node = ProtoWriter()
      ..varint(1, 0xABCD)
      ..message(2, user)
      ..boolean(8, true);
    final n = decodeFromRadio((ProtoWriter()..message(4, node)).toBytes()) as MtNodeInfo;
    expect((n.num, n.shortName, n.longName, n.viaMqtt), (0xABCD, 'ANNA', 'Anna', true));
    expect(n.publicKey, key);

    final contact = ProtoReader(adminAddContact(PtNode(0xABCD, 'ANNA', 'Anna', Uint8List.fromList(key)))).next();
    expect(contact.number, 66);
  });

  test('text relay skips passed-through channels and MQTT packets', () {
    final (ra, rb) = radios();
    final core = BridgeCore(const BridgeConfig(mode: BridgeMode.meshtasticMeshtastic, channels: pairs), clock: () => 0)
      ..meshtasticSelfNum = a
      ..meshtasticBSelfNum = b
      ..passthroughPlan = PtPlan.make(pairs, ra, rb, dms: false);
    Decision heard(int ch, String text, {bool viaMqtt = false}) => core.fromMeshtastic(
      from: 0xABCD,
      to: 0xFFFFFFFF,
      channel: ch,
      text: text,
      shortName: 'ANNA',
      longName: 'Anna',
      viaMqtt: viaMqtt,
    );
    expect(heard(0, 'primary').relayed, isTrue);
    expect(heard(1, 'club').dropReason, 'passed through encrypted');
    expect(heard(0, 'other', viaMqtt: true).dropReason, 'came via MQTT');
  });

  test('config keeps the passthrough setting', () {
    const c = BridgeConfig(mode: BridgeMode.meshtasticMeshtastic, passthrough: Passthrough.all);
    expect(BridgeConfig.fromJson(c.toJson()).passthrough, Passthrough.all);
    expect(BridgeConfig.fromJson({'passthrough': 'bogus'}).passthrough, Passthrough.off);
    expect(const BridgeConfig().passthrough, Passthrough.off);
  });

  test('bridge board passthrough lines and command', () {
    final h = parseRemoteLine('hello meshbridge-ble proto=1 fw=0.2.0 hw=esp32 mode=mt-mt pt=channels') as RemoteHello;
    expect(h.passthrough, Passthrough.channels);
    final old = parseRemoteLine('hello meshbridge-ble proto=1 fw=0.2.0 hw=esp32 mode=mt-mt') as RemoteHello;
    expect(old.passthrough, isNull);
    final p = parseRemoteLine('passthrough all state=error why=mqtt_own_network a2b=3 b2a=4') as RemotePassthrough;
    expect((p.setting, p.state, p.why, p.aToB, p.bToA), (Passthrough.all, 'error', 'mqtt_own_network', 3, 4));
    expect(p.stateText, contains('Wi-Fi'));
    final c = parseRemoteLine('ptchan 2 1 encrypted') as RemotePtChan;
    expect((c.meshcore, c.meshtastic, c.encrypted), (2, 1, true));
    expect(String.fromCharCodes(RemoteCommand.setPassthrough(Passthrough.all)), 'passthrough all');
  });
}
