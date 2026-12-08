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

  group('Meshtastic-to-Meshtastic', () {
    const two = BridgeConfig(
      mode: BridgeMode.meshtasticMeshtastic,
      channels: [
        ChannelPair(meshcore: 0, meshtastic: 0),
        ChannelPair(meshcore: 3, meshtastic: 1, direction: Direction.mtToMc), // A ch1 -> B ch3 only
      ],
    );
    Decision b(BridgeCore c, String text, {int from = 0x4444, int ch = 0}) => c.fromMeshtastic(
      from: from,
      to: 0xFFFFFFFF,
      channel: ch,
      text: text,
      shortName: 'WXYZ',
      longName: 'Whiskey',
      heardByB: true,
    );

    test('A goes to B with [MTA], B goes to A with [MTB]', () {
      final c = core(two);
      final toB = mt(c, 'from A');
      expect(toB.out.single.target, Mesh.meshtasticB);
      expect(texts(toB), [(0, '[MTA] ABCD: from A')]);
      final toA = b(c, 'from B');
      expect(toA.out.single.target, Mesh.meshtastic);
      expect(texts(toA), [(0, '[MTB] WXYZ: from B')]);
      expect(texts(mt(c, 'one way', ch: 1)), [(3, '[MTA] ABCD: one way')]);
      expect(b(c, 'not back', ch: 3).dropReason, 'channel not mapped');
    });

    test('both radios count as our own, every bridge tag stops a loop', () {
      final c = core(two)
        ..meshtasticSelfNum = 0x2222
        ..meshtasticBSelfNum = 0x3333;
      expect(mt(c, 'x', from: 0x3333).dropReason, 'own radio');
      expect(b(c, 'x', from: 0x2222).dropReason, 'own radio');
      expect(b(c, '[MTA] ABCD: hi').dropReason, 'carries bridge tag');
      expect(mt(c, '[MTB] WXYZ: hi').dropReason, 'carries bridge tag');
      expect(mt(c, '[MC] Alice: hi').dropReason, 'carries bridge tag');
      expect(c.fromMeshCore(channel: 0, raw: 'Alice: hi').dropReason, 'no MeshCore radio in this mode');
    });

    test('the same node heard on both meshes is relayed once', () {
      final c = core(two);
      expect(mt(c, 'overlap', from: 0x1111).relayed, isTrue);
      expect(b(c, 'overlap', from: 0x1111).dropReason, 'duplicate');
    });

    test('radio B is ignored in MeshCore mode; config keeps the mode', () {
      expect(b(core(), 'x').dropReason, 'no radio B in this mode');
      final back = BridgeConfig.fromJson(two.toJson());
      expect(back.mode, BridgeMode.meshtasticMeshtastic);
      expect(back.channels, two.channels);
      // MeshCore slots above 7 don't exist on a Meshtastic radio B.
      final j = two.toJson()..['channels'] = [const ChannelPair(meshcore: 12, meshtastic: 0).toJson()];
      expect(BridgeConfig.fromJson(j).channels, isEmpty);
      expect(BridgeConfig.fromJson(const BridgeConfig().toJson()).mode, BridgeMode.meshcoreMeshtastic);
      expect(two.withMode(BridgeMode.meshcoreMeshtastic).channels, const [ChannelPair(meshcore: 0, meshtastic: 0)]);
    });
  });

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
      // Negative is a mistake, not "off": the default keeps duplicate protection on.
      expect(c.dedupeSeconds, 600);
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

    test('every setting is stored, and unsafe values never turn a protection off', () {
      const c = BridgeConfig(
        tagFromMeshtasticA: '<A>',
        tagFromMeshtasticB: '<B>',
        maxNameChars: 12,
        maxBytesMeshcore: 100,
        maxBytesMeshtastic: 150,
        sendGapMeshcoreMs: 5000,
        sendGapMeshtasticMs: 4000,
        senderLimitPerMin: 0,
        dedupeSeconds: 0,
        passthroughPerMin: 30,
      );
      final back = BridgeConfig.fromJson(c.toJson());
      expect(
        (back.tagFromMeshtasticA, back.tagFromMeshtasticB, back.maxNameChars, back.maxBytesMeshcore),
        ('<A>', '<B>', 12, 100),
      );
      expect((back.maxBytesMeshtastic, back.sendGapMeshcoreMs, back.sendGapMeshtasticMs), (150, 5000, 4000));
      expect((back.senderLimitPerMin, back.dedupeSeconds, back.passthroughPerMin), (0, 0, 30)); // 0 = off, on purpose

      final bad = BridgeConfig.fromJson({
        'send_gap_meshtastic_ms': 0, // no pause at all would flood the mesh
        'send_gap_meshcore_ms': -1,
        'max_bytes_meshtastic': 9999,
        'max_name_chars': 1,
        'passthrough_limit_per_min': 0,
        'sender_limit_per_min': -3,
        'tag_from_meshtastic_a': '[X]',
        'tag_from_meshtastic_b': '[X]', // the same tag twice could not tell the directions apart
        'tag_from_meshcore': '[Y]',
        'tag_from_meshtastic': '[Y]',
      });
      expect(bad.sendGapMeshtasticMs, 1000);
      expect(bad.sendGapMeshcoreMs, 3000);
      expect(bad.maxBytesMeshtastic, 228);
      expect(bad.maxNameChars, 4);
      expect(bad.passthroughPerMin, 1);
      expect(bad.senderLimitPerMin, 6);
      expect((bad.tagFromMeshtasticA, bad.tagFromMeshtasticB), ('[MTA]', '[MTB]'));
      expect((bad.tagFromMeshcore, bad.tagFromMeshtastic), ('[MC]', '[MT]'));
    });
  });
}
