import 'package:flutter_test/flutter_test.dart';
import 'package:meshbridge_mobile/src/core/bridge_core.dart';
import 'package:meshbridge_mobile/src/core/text.dart';

void main() {
  BridgeCore core([BridgeConfig cfg = const BridgeConfig()]) => BridgeCore(cfg, clock: () => 0);

  List<(int, String)> texts(Decision d) => [for (final o in d.out) (o.channel, o.text)];

  Decision mt(
    BridgeCore c,
    String text, {
    int from = 0x1111,
    int to = 0xFFFFFFFF,
    int ch = 0,
    String short = 'ABCD',
    String long = 'Alpha Bravo',
  }) => c.fromMeshtastic(from: from, to: to, channel: ch, text: text, shortName: short, longName: long);

  test('MeshCore -> Meshtastic prefixes the sender', () {
    expect(texts(core().fromMeshCore(channel: 0, raw: 'Alice: hello mesh')), [(0, '[MC] Alice: hello mesh')]);
  });

  test('channel mapping and unmapped channels', () {
    final c = core(const BridgeConfig(channels: [ChannelPair(meshcore: 1, meshtastic: 2)]));
    expect(texts(c.fromMeshCore(channel: 1, raw: 'Bob: on one')), [(2, '[MC] Bob: on one')]);
    expect(c.fromMeshCore(channel: 0, raw: 'Bob: on zero').dropReason, 'channel not mapped');
  });

  test('ignores own radio and tagged text (loop prevention)', () {
    final c = core()..meshcoreSelfName = 'Bridge';
    expect(c.fromMeshCore(channel: 0, raw: 'Bridge: [MT] ABCD: hi').relayed, isFalse);
    expect(c.fromMeshCore(channel: 0, raw: 'Other: [MT] ABCD: hi').dropReason, 'carries bridge tag');
    c.meshtasticSelfNum = 0x2222;
    expect(mt(c, 'x', from: 0x2222).dropReason, 'own radio');
    expect(mt(c, '[MC] Alice: hello').dropReason, 'carries bridge tag');
  });

  test('dropped MeshCore messages still report a cleaned sender', () {
    final c = core(const BridgeConfig(channels: [ChannelPair(meshcore: 1, meshtastic: 2)]));
    final d = c.fromMeshCore(channel: 0, raw: 'Ev\u202Eil\u0007: hi');
    expect(d.dropReason, 'channel not mapped');
    expect(d.sender, 'Evil');
    expect(c.fromMeshCore(channel: 1, raw: 'Ev\u202Eil: hi', textType: 1).sender, 'Evil');
  });

  test('duplicates dropped per sender only', () {
    final c = core();
    final a = c.fromMeshCore(channel: 0, raw: 'Ann: same');
    final a2 = c.fromMeshCore(channel: 0, raw: 'Ann: same');
    final b = c.fromMeshCore(channel: 0, raw: 'Bob: same');
    expect(a.relayed, isTrue);
    expect(a2.dropReason, 'duplicate');
    expect(b.relayed, isTrue);
  });

  test('common words both ways are not blocked', () {
    final c = core();
    expect(texts(c.fromMeshCore(channel: 0, raw: 'Alice: ok')), [(0, '[MC] Alice: ok')]);
    expect(texts(mt(c, 'ok')), [(0, '[MT] ABCD: ok')]);
  });

  test('long messages are split within the target limit', () {
    final d = core().fromMeshCore(channel: 0, raw: 'Al: ${List.filled(100, 'word').join(' ')}');
    expect(d.out.length, greaterThan(1));
    expect(d.out.every((o) => utf8Length(o.text) <= 200), isTrue);
    final d2 = mt(core(), List.filled(100, 'word').join(' '));
    expect(d2.out.every((o) => utf8Length(o.text) <= 130), isTrue);
  });

  test('MeshCore budget leaves room for the radio name prefix', () {
    final c = core()..meshcoreSelfName = 'A Very Long Node Name 12345';
    final d = mt(c, List.filled(100, 'word').join(' '));
    // 160 - len('A Very Long Node Name 12345') - len(': ') = 131 -> capped at 130 anyway
    expect(d.out.every((o) => utf8Length(o.text) <= 130), isTrue);
    c.meshcoreSelfName = 'N' * 32;
    expect(c.meshcoreBudget, 160 - 32 - 2);
    final d2 = mt(c, List.filled(100, 'other').join(' '));
    expect(d2.out.every((o) => utf8Length(o.text) + 32 + 2 <= 160), isTrue);
  });

  test('per-sender flood limit', () {
    final c = core(const BridgeConfig(senderLimitPerMin: 2));
    final results = [for (var i = 0; i < 5; i++) c.fromMeshCore(channel: 0, raw: 'Spam: msg $i').relayed];
    expect(results.where((r) => r).length, 2);
  });

  test('Meshtastic -> MeshCore: names, sanitising, direction and DMs', () {
    final c = core(const BridgeConfig(meshtasticLongNames: true));
    expect(texts(mt(c, 'x\x1b[2Jy')), [(0, '[MT] Alpha Bravo: x[2Jy')]);
    expect(mt(c, 'private', to: 0x3333).dropReason, 'direct message');

    final oneWay = core(
      const BridgeConfig(channels: [ChannelPair(meshcore: 0, meshtastic: 0, direction: Direction.mcToMt)]),
    );
    expect(mt(oneWay, 'hi').dropReason, 'channel not mapped');
    expect(oneWay.fromMeshCore(channel: 0, raw: 'A: hi').relayed, isTrue);
  });

  test('missing names fall back to the node id', () {
    expect(texts(mt(core(), 'hi', from: 0xab, short: '', long: '')), [(0, '[MT] !000000ab: hi')]);
  });

  test('MeshCore text without a sender separator', () {
    expect(texts(core().fromMeshCore(channel: 0, raw: 'just text')), [(0, '[MC] ?: just text')]);
  });

  test('ignored prefixes and non-plain text types', () {
    final c = core(const BridgeConfig(ignorePrefixes: ['!']));
    expect(c.fromMeshCore(channel: 0, raw: 'A: !ping').dropReason, 'ignored prefix');
    expect(c.fromMeshCore(channel: 0, raw: 'A: data', textType: 1).dropReason, 'not plain text');
  });

  group('BridgeConfig.fromJson', () {
    test('clamps and validates', () {
      final c = BridgeConfig.fromJson({
        'tag_from_meshcore': '',
        'sender_limit_per_min': 100000,
        'dedupe_seconds': -5,
        'channels': [
          {'meshcore': 2, 'meshtastic': 1, 'direction': 'both'},
          {'meshcore': 99, 'meshtastic': 1},
          'junk',
        ],
      });
      expect(c.tagFromMeshcore, '[MC]'); // empty tag would disable loop prevention
      expect(c.senderLimitPerMin, 60);
      expect(c.dedupeSeconds, 0);
      expect(c.channels, [const ChannelPair(meshcore: 2, meshtastic: 1)]);
    });
    test('round trips', () {
      const c = BridgeConfig(
        tagFromMeshcore: '<<',
        relayBacklog: true,
        channels: [ChannelPair(meshcore: 3, meshtastic: 4, direction: Direction.mtToMc)],
      );
      final back = BridgeConfig.fromJson(c.toJson());
      expect(back.tagFromMeshcore, '<<');
      expect(back.relayBacklog, isTrue);
      expect(back.channels, c.channels);
    });
  });
}
