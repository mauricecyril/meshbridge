// The bridge's decision logic, independent of Bluetooth and Flutter.
//
// Given a message heard on one mesh, BridgeCore decides whether to relay it
// and produces the text to send on the other mesh. The rules match the Linux
// bridge (bridge/meshbridge.py) so both variants behave the same. Two modes
// (BridgeMode): MeshCore <-> Meshtastic, or two Meshtastic radios "A" and "B"
// on meshes that cannot hear each other (e.g. LongFast and LongTurbo).
//
//  * Loop prevention: never relay our own radios' messages, and never relay
//    text that already carries a bridge tag ("[MC]", "[MT]", "[MTA]",
//    "[MTB]"), which is what another bridge (or this one) would have produced.
//  * Duplicates: the same sender saying the same thing is relayed once per
//    dedupe window (default 10 minutes). Different senders saying "ok" are
//    both relayed.
//  * Flood control: each sender may be relayed at most N times per minute.
//  * Hygiene: control and bidi characters are stripped, names are cut to a
//    maximum length, long messages are split into numbered parts.

import 'dart:typed_data';

import 'filters.dart';
import 'passthrough.dart';
import 'text.dart';

enum Mesh { meshcore, meshtastic, meshtasticB }

/// What the bridge connects. In [meshtasticMeshtastic] the second radio
/// (stored where the MeshCore radio is in the other mode, and in
/// [ChannelPair.meshcore]) is Meshtastic radio B; radio A takes the
/// Meshtastic place. The ESP32 / nRF52840 firmware does the same.
enum BridgeMode {
  meshcoreMeshtastic('mc-mt'),
  meshtasticMeshtastic('mt-mt');

  /// The firmware's word for the mode ("mode mt-mt").
  final String word;
  const BridgeMode(this.word);

  bool get twoMeshtastic => this == meshtasticMeshtastic;

  /// Name of the radio in the Meshtastic place, and of the other radio.
  String get meshtasticName => twoMeshtastic ? 'Meshtastic A' : 'Meshtastic';
  String get otherName => twoMeshtastic ? 'Meshtastic B' : 'MeshCore';

  /// Channel slots on the other radio: MeshCore has 40, Meshtastic 8.
  int get otherSlots => twoMeshtastic ? 8 : 40;

  static BridgeMode? parse(String? s) => switch (s) {
    'mc-mt' => meshcoreMeshtastic,
    'mt-mt' => meshtasticMeshtastic,
    _ => null,
  };
}

enum Direction {
  both,
  mcToMt,
  mtToMc;

  bool get mcToMtEnabled => this != mtToMc;
  bool get mtToMcEnabled => this != mcToMt;

  static Direction parse(String? s) =>
      Direction.values.firstWhere((d) => d.name == s, orElse: () => Direction.both);
}

/// Links a MeshCore channel slot to a Meshtastic channel slot. In
/// [BridgeMode.meshtasticMeshtastic], [meshcore] is radio B's slot and
/// [meshtastic] radio A's; [Direction.mtToMc] then means A -> B and
/// [Direction.mcToMt] B -> A.
class ChannelPair {
  final int meshcore;
  final int meshtastic;
  final Direction direction;

  const ChannelPair({required this.meshcore, required this.meshtastic, this.direction = Direction.both});

  Map<String, Object> toJson() => {'meshcore': meshcore, 'meshtastic': meshtastic, 'direction': direction.name};

  /// Returns null for invalid input. MeshCore has up to 40 channel slots,
  /// Meshtastic 8.
  static ChannelPair? fromJson(Object? j) {
    if (j is! Map) return null;
    final mc = j['meshcore'], mt = j['meshtastic'];
    if (mc is! int || mt is! int || mc < 0 || mc > 39 || mt < 0 || mt > 7) return null;
    return ChannelPair(meshcore: mc, meshtastic: mt, direction: Direction.parse(j['direction'] as String?));
  }

  @override
  bool operator ==(Object other) =>
      other is ChannelPair && other.meshcore == meshcore && other.meshtastic == meshtastic && other.direction == direction;

  @override
  int get hashCode => Object.hash(meshcore, meshtastic, direction);
}

/// User-tunable bridge settings. Values loaded from storage are clamped to
/// sane ranges so a corrupted preference cannot, for example, disable the
/// send gap and flood the airwaves.
class BridgeConfig {
  final BridgeMode mode;
  final String tagFromMeshcore;
  final String tagFromMeshtastic;

  /// Meshtastic-to-Meshtastic: tags on messages from radio A (into B) and
  /// from radio B (into A).
  final String tagFromMeshtasticA;
  final String tagFromMeshtasticB;
  final bool meshtasticLongNames;
  final int maxNameChars;
  final int maxBytesMeshcore;
  final int maxBytesMeshtastic;
  final int sendGapMeshcoreMs;
  final int sendGapMeshtasticMs;
  final int senderLimitPerMin;
  final int dedupeSeconds;
  final bool relayBacklog;
  final List<String> ignorePrefixes;
  final List<ChannelPair> channels;

  /// Meshtastic-to-Meshtastic only: channel pairs whose two slots hold the
  /// same channel (name and key) cross as the original encrypted packets
  /// instead of tagged text ([Passthrough.all]: direct messages too).
  final Passthrough passthrough;

  /// Encrypted passthrough: packets a minute in each direction.
  final int passthroughPerMin;

  const BridgeConfig({
    this.mode = BridgeMode.meshcoreMeshtastic,
    this.tagFromMeshcore = '[MC]',
    this.tagFromMeshtastic = '[MT]',
    this.tagFromMeshtasticA = '[MTA]',
    this.tagFromMeshtasticB = '[MTB]',
    this.meshtasticLongNames = false,
    this.maxNameChars = 20,
    this.maxBytesMeshcore = 130,
    this.maxBytesMeshtastic = 200,
    this.sendGapMeshcoreMs = 3000,
    this.sendGapMeshtasticMs = 2000,
    this.senderLimitPerMin = 6,
    this.dedupeSeconds = 600,
    this.relayBacklog = false,
    this.ignorePrefixes = const [],
    this.channels = const [ChannelPair(meshcore: 0, meshtastic: 0)],
    this.passthrough = Passthrough.off,
    this.passthroughPerMin = 20,
  });

  BridgeConfig copyWith({
    BridgeMode? mode,
    String? tagFromMeshcore,
    String? tagFromMeshtastic,
    String? tagFromMeshtasticA,
    String? tagFromMeshtasticB,
    bool? meshtasticLongNames,
    int? maxNameChars,
    int? maxBytesMeshcore,
    int? maxBytesMeshtastic,
    int? sendGapMeshcoreMs,
    int? sendGapMeshtasticMs,
    int? senderLimitPerMin,
    int? dedupeSeconds,
    bool? relayBacklog,
    List<String>? ignorePrefixes,
    List<ChannelPair>? channels,
    Passthrough? passthrough,
    int? passthroughPerMin,
  }) =>
      BridgeConfig(
        mode: mode ?? this.mode,
        tagFromMeshcore: tagFromMeshcore ?? this.tagFromMeshcore,
        tagFromMeshtastic: tagFromMeshtastic ?? this.tagFromMeshtastic,
        tagFromMeshtasticA: tagFromMeshtasticA ?? this.tagFromMeshtasticA,
        tagFromMeshtasticB: tagFromMeshtasticB ?? this.tagFromMeshtasticB,
        meshtasticLongNames: meshtasticLongNames ?? this.meshtasticLongNames,
        maxNameChars: maxNameChars ?? this.maxNameChars,
        maxBytesMeshcore: maxBytesMeshcore ?? this.maxBytesMeshcore,
        maxBytesMeshtastic: maxBytesMeshtastic ?? this.maxBytesMeshtastic,
        sendGapMeshcoreMs: sendGapMeshcoreMs ?? this.sendGapMeshcoreMs,
        sendGapMeshtasticMs: sendGapMeshtasticMs ?? this.sendGapMeshtasticMs,
        senderLimitPerMin: senderLimitPerMin ?? this.senderLimitPerMin,
        dedupeSeconds: dedupeSeconds ?? this.dedupeSeconds,
        relayBacklog: relayBacklog ?? this.relayBacklog,
        ignorePrefixes: ignorePrefixes ?? this.ignorePrefixes,
        channels: channels ?? this.channels,
        passthrough: passthrough ?? this.passthrough,
        passthroughPerMin: passthroughPerMin ?? this.passthroughPerMin,
      );

  /// The settings for [newMode]: the channel pairs start over with primary
  /// to primary, because the other radio's slots mean something else.
  BridgeConfig withMode(BridgeMode newMode) =>
      newMode == mode ? this : copyWith(mode: newMode, channels: const [ChannelPair(meshcore: 0, meshtastic: 0)]);

  Map<String, Object> toJson() => {
        'mode': mode.word,
        'tag_from_meshcore': tagFromMeshcore,
        'tag_from_meshtastic': tagFromMeshtastic,
        'tag_from_meshtastic_a': tagFromMeshtasticA,
        'tag_from_meshtastic_b': tagFromMeshtasticB,
        'meshtastic_long_names': meshtasticLongNames,
        'max_name_chars': maxNameChars,
        'max_bytes_meshcore': maxBytesMeshcore,
        'max_bytes_meshtastic': maxBytesMeshtastic,
        'send_gap_meshcore_ms': sendGapMeshcoreMs,
        'send_gap_meshtastic_ms': sendGapMeshtasticMs,
        'sender_limit_per_min': senderLimitPerMin,
        'dedupe_seconds': dedupeSeconds,
        'relay_backlog': relayBacklog,
        'ignore_prefixes': ignorePrefixes,
        'channels': [for (final c in channels) c.toJson()],
        'passthrough': passthrough.word,
        'passthrough_limit_per_min': passthroughPerMin,
      };

  static BridgeConfig fromJson(Map<String, Object?> j) {
    const d = BridgeConfig();
    String tag(Object? v, String def) {
      final s = v is String ? cleanText(v, 8) : '';
      return s.isEmpty ? def : s; // an empty tag would disable loop prevention
    }

    // Out of range: clamped. Not a whole number, or negative (a mistake,
    // not "as low as possible"): the default, so a corrupted preference can't
    // turn a protection off. 0 only where it means "off" ([zeroOff]).
    int clampInt(Object? v, int def, int lo, int hi, {bool zeroOff = false}) {
      if (v is! int || v < 0) return def;
      if (v == 0 && zeroOff) return 0;
      return v.clamp(lo, hi);
    }

    // The two tags of a mode must differ (they say where a relay came from):
    // if they don't, both go back to the standard ones.
    var tagMc = tag(j['tag_from_meshcore'], d.tagFromMeshcore);
    var tagMt = tag(j['tag_from_meshtastic'], d.tagFromMeshtastic);
    if (tagMc == tagMt) (tagMc, tagMt) = (d.tagFromMeshcore, d.tagFromMeshtastic);
    var tagA = tag(j['tag_from_meshtastic_a'], d.tagFromMeshtasticA);
    var tagB = tag(j['tag_from_meshtastic_b'], d.tagFromMeshtasticB);
    if (tagA == tagB) (tagA, tagB) = (d.tagFromMeshtasticA, d.tagFromMeshtasticB);

    final mode = BridgeMode.parse(j['mode'] as String?) ?? BridgeMode.meshcoreMeshtastic;
    final rawChannels = j['channels'];
    final channels = <ChannelPair>[
      if (rawChannels is List)
        for (final c in rawChannels.take(16))
          if (ChannelPair.fromJson(c) case final p? when p.meshcore < mode.otherSlots) p,
    ];
    final rawPrefixes = j['ignore_prefixes'];
    return BridgeConfig(
      mode: mode,
      tagFromMeshcore: tagMc,
      tagFromMeshtastic: tagMt,
      tagFromMeshtasticA: tagA,
      tagFromMeshtasticB: tagB,
      meshtasticLongNames: j['meshtastic_long_names'] == true,
      maxNameChars: clampInt(j['max_name_chars'], d.maxNameChars, 4, 40),
      maxBytesMeshcore: clampInt(j['max_bytes_meshcore'], d.maxBytesMeshcore, 40, 160),
      maxBytesMeshtastic: clampInt(j['max_bytes_meshtastic'], d.maxBytesMeshtastic, 40, 228),
      sendGapMeshcoreMs: clampInt(j['send_gap_meshcore_ms'], d.sendGapMeshcoreMs, 1000, 60000),
      sendGapMeshtasticMs: clampInt(j['send_gap_meshtastic_ms'], d.sendGapMeshtasticMs, 1000, 60000),
      senderLimitPerMin: clampInt(j['sender_limit_per_min'], d.senderLimitPerMin, 1, 60, zeroOff: true),
      dedupeSeconds: clampInt(j['dedupe_seconds'], d.dedupeSeconds, 1, 86400, zeroOff: true),
      relayBacklog: j['relay_backlog'] == true,
      ignorePrefixes: [
        if (rawPrefixes is List)
          for (final p in rawPrefixes.take(16))
            if (p is String && p.isNotEmpty) cleanText(p, 8),
      ],
      channels: rawChannels is List ? channels : d.channels,
      passthrough: Passthrough.parse(j['passthrough']),
      passthroughPerMin: clampInt(j['passthrough_limit_per_min'], d.passthroughPerMin, 1, 120),
    );
  }
}

/// One message to transmit on [target] mesh, channel slot [channel].
class Outgoing {
  final Mesh target;
  final int channel;
  final String text;
  final int createdMs;

  /// Encrypted passthrough: a ready-made ToRadio message (then [text] is
  /// only a description for the log).
  final Uint8List? raw;
  Outgoing(this.target, this.channel, this.text, this.createdMs, {this.raw});

  @override
  String toString() => raw != null ? '${target.name} $text' : '${target.name}#$channel "$text"';
}

/// Result of offering a heard message to the bridge.
class Decision {
  final List<Outgoing> out;
  final String? dropReason;
  final String sender;
  const Decision(this.out, this.dropReason, this.sender);
  bool get relayed => out.isNotEmpty;
}

class BridgeCore {
  final BridgeConfig cfg;
  final Clock _now;
  final Deduper _dedupe;
  final RateLimiter _limiter;

  /// Our MeshCore radio's node name (from SELF_INFO), used to ignore echoes.
  String? meshcoreSelfName;

  /// Our Meshtastic radio's node number, used to ignore echoes.
  int? meshtasticSelfNum;

  /// Meshtastic-to-Meshtastic: radio B's node number. Packets from either of
  /// our radios are never relayed, on either side.
  int? meshtasticBSelfNum;

  /// Encrypted passthrough: the current plan. Its source slots no longer
  /// relay text (their packets cross encrypted instead).
  PtPlan? passthroughPlan;

  BridgeCore(this.cfg, {Clock? clock})
      : _now = clock ?? monotonicMs,
        _dedupe = Deduper(ttlMs: cfg.dedupeSeconds * 1000, clock: clock),
        _limiter = RateLimiter(perMinute: cfg.senderLimitPerMin, clock: clock);

  /// MeshCore channel texts are limited to 160 bytes *including* the
  /// "NodeName: " prefix the firmware adds (MAX_TEXT_LEN in MeshCore; longer
  /// text is silently cut, possibly mid-character). So the budget for our
  /// text shrinks with the length of our radio's node name.
  int get meshcoreBudget {
    final name = meshcoreSelfName;
    if (name == null) return cfg.maxBytesMeshcore;
    final room = meshcoreMaxTextLen - utf8Length(name) - 2;
    return room.clamp(40, cfg.maxBytesMeshcore);
  }

  static const meshcoreMaxTextLen = 160;

  // Every bridge tag counts in both modes: text that already crossed any
  // meshbridge is never relayed again.
  List<String> get _tags => [cfg.tagFromMeshcore, cfg.tagFromMeshtastic, cfg.tagFromMeshtasticA, cfg.tagFromMeshtasticB];

  String? _shouldDrop(String body, String senderKey) {
    if (body.isEmpty) return 'empty';
    if (_tags.any(body.contains)) return 'carries bridge tag';
    if (cfg.ignorePrefixes.any(body.startsWith)) return 'ignored prefix';
    if (_dedupe.contains('$senderKey|$body')) return 'duplicate';
    if (!_limiter.allow(senderKey)) return 'sender rate limit';
    return null;
  }

  /// A channel text heard on MeshCore. [raw] is the over-the-air text,
  /// "SenderName: body". [textType] 0 is plain text; others are ignored.
  Decision fromMeshCore({required int channel, required String raw, int textType = 0}) {
    final targets = [
      for (final p in cfg.channels)
        if (p.meshcore == channel && p.direction.mcToMtEnabled) p.meshtastic,
    ];
    final sep = raw.indexOf(': ');
    final rawSender = sep > 0 ? raw.substring(0, sep) : '?';
    var body = sep > 0 ? raw.substring(sep + 2) : raw;
    // Clean the over-the-air name before any return, so that even a dropped
    // message never shows control or bidi characters in the UI or the log.
    var sender = cleanText(rawSender, cfg.maxNameChars);
    if (sender.isEmpty) sender = '?';
    if (cfg.mode.twoMeshtastic) return Decision(const [], 'no MeshCore radio in this mode', sender);
    if (targets.isEmpty) return Decision(const [], 'channel not mapped', sender);
    if (textType != 0) return Decision(const [], 'not plain text', sender);
    // The own-radio check compares the raw name, exactly as the radio sent it.
    if (meshcoreSelfName != null && rawSender == meshcoreSelfName) {
      return Decision(const [], 'own radio', sender);
    }
    body = cleanText(body);
    final key = 'mc:$sender';
    final why = _shouldDrop(body, key);
    if (why != null) return Decision(const [], why, sender);
    _dedupe.add('$key|$body');
    final now = _now();
    return Decision([
      for (final ch in targets)
        for (final part in relayParts(cfg.tagFromMeshcore, sender, body, cfg.maxBytesMeshtastic))
          Outgoing(Mesh.meshtastic, ch, part, now),
    ], null, sender);
  }

  /// A text packet heard on Meshtastic. Only channel broadcasts are relayed,
  /// never direct messages to the bridge's node. [heardByB]: heard by radio
  /// B in Meshtastic-to-Meshtastic mode (otherwise radio A, or the only
  /// Meshtastic radio).
  Decision fromMeshtastic({
    required int from,
    required int to,
    required int channel,
    required String text,
    required String shortName,
    required String longName,
    bool heardByB = false,
    bool viaMqtt = false,
  }) {
    final preferred = cfg.meshtasticLongNames ? longName : shortName;
    final fallback = cfg.meshtasticLongNames ? shortName : longName;
    var sender = preferred.isNotEmpty ? preferred : (fallback.isNotEmpty ? fallback : '!${from.toRadixString(16).padLeft(8, '0')}');
    sender = cleanText(sender, cfg.maxNameChars);
    if (sender.isEmpty) sender = '?';

    final twoMt = cfg.mode.twoMeshtastic;
    if (heardByB && !twoMt) return Decision(const [], 'no radio B in this mode', sender);
    if ((meshtasticSelfNum != null && from == meshtasticSelfNum) ||
        (twoMt && meshtasticBSelfNum != null && from == meshtasticBSelfNum)) {
      return Decision(const [], 'own radio', sender);
    }
    if (to != 0xFFFFFFFF) return Decision(const [], 'direct message', sender);
    if (twoMt && viaMqtt) return Decision(const [], 'came via MQTT', sender);
    if (twoMt && (passthroughPlan?.textSkip[heardByB ? 1 : 0].contains(channel) ?? false)) {
      return Decision(const [], 'passed through encrypted', sender);
    }
    // Radio A (or the only Meshtastic radio) sends to the pair's other slot;
    // radio B sends to the pair's Meshtastic (A) slot.
    final targets = heardByB
        ? [
            for (final p in cfg.channels)
              if (p.meshcore == channel && p.direction.mcToMtEnabled) p.meshtastic,
          ]
        : [
            for (final p in cfg.channels)
              if (p.meshtastic == channel && p.direction.mtToMcEnabled) p.meshcore,
          ];
    if (targets.isEmpty) return Decision(const [], 'channel not mapped', sender);

    final body = cleanText(text);
    // The same key for both Meshtastic radios: a node heard on both meshes
    // (where they overlap) is relayed once, not copied back.
    final key = 'mt:$from';
    final why = _shouldDrop(body, key);
    if (why != null) return Decision(const [], why, sender);
    _dedupe.add('$key|$body');
    final now = _now();
    final (Mesh target, String tag, int budget) = !twoMt
        ? (Mesh.meshcore, cfg.tagFromMeshtastic, meshcoreBudget)
        : heardByB
        ? (Mesh.meshtastic, cfg.tagFromMeshtasticB, cfg.maxBytesMeshtastic)
        : (Mesh.meshtasticB, cfg.tagFromMeshtasticA, cfg.maxBytesMeshtastic);
    return Decision([
      for (final ch in targets)
        for (final part in relayParts(tag, sender, body, budget)) Outgoing(target, ch, part, now),
    ], null, sender);
  }
}
