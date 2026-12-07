// The bridge's decision logic, independent of Bluetooth and Flutter.
//
// Given a message heard on one mesh, BridgeCore decides whether to relay it
// and produces the text to send on the other mesh. The rules match the Linux
// bridge (bridge/meshbridge.py) so both variants behave the same:
//
//  * Loop prevention: never relay our own radio's messages, and never relay
//    text that already carries a bridge tag ("[MC]" / "[MT]"), which is what
//    another bridge (or this one) would have produced.
//  * Duplicates: the same sender saying the same thing is relayed once per
//    dedupe window (default 10 minutes). Different senders saying "ok" are
//    both relayed.
//  * Flood control: each sender may be relayed at most N times per minute.
//  * Hygiene: control and bidi characters are stripped, names are cut to a
//    maximum length, long messages are split into numbered parts.

import 'filters.dart';
import 'text.dart';

enum Mesh { meshcore, meshtastic }

enum Direction {
  both,
  mcToMt,
  mtToMc;

  bool get mcToMtEnabled => this != mtToMc;
  bool get mtToMcEnabled => this != mcToMt;

  static Direction parse(String? s) =>
      Direction.values.firstWhere((d) => d.name == s, orElse: () => Direction.both);
}

/// Links a MeshCore channel slot to a Meshtastic channel slot.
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
  final String tagFromMeshcore;
  final String tagFromMeshtastic;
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

  const BridgeConfig({
    this.tagFromMeshcore = '[MC]',
    this.tagFromMeshtastic = '[MT]',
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
  });

  BridgeConfig copyWith({
    String? tagFromMeshcore,
    String? tagFromMeshtastic,
    bool? meshtasticLongNames,
    int? senderLimitPerMin,
    int? dedupeSeconds,
    bool? relayBacklog,
    List<String>? ignorePrefixes,
    List<ChannelPair>? channels,
  }) =>
      BridgeConfig(
        tagFromMeshcore: tagFromMeshcore ?? this.tagFromMeshcore,
        tagFromMeshtastic: tagFromMeshtastic ?? this.tagFromMeshtastic,
        meshtasticLongNames: meshtasticLongNames ?? this.meshtasticLongNames,
        maxNameChars: maxNameChars,
        maxBytesMeshcore: maxBytesMeshcore,
        maxBytesMeshtastic: maxBytesMeshtastic,
        sendGapMeshcoreMs: sendGapMeshcoreMs,
        sendGapMeshtasticMs: sendGapMeshtasticMs,
        senderLimitPerMin: senderLimitPerMin ?? this.senderLimitPerMin,
        dedupeSeconds: dedupeSeconds ?? this.dedupeSeconds,
        relayBacklog: relayBacklog ?? this.relayBacklog,
        ignorePrefixes: ignorePrefixes ?? this.ignorePrefixes,
        channels: channels ?? this.channels,
      );

  Map<String, Object> toJson() => {
        'tag_from_meshcore': tagFromMeshcore,
        'tag_from_meshtastic': tagFromMeshtastic,
        'meshtastic_long_names': meshtasticLongNames,
        'sender_limit_per_min': senderLimitPerMin,
        'dedupe_seconds': dedupeSeconds,
        'relay_backlog': relayBacklog,
        'ignore_prefixes': ignorePrefixes,
        'channels': [for (final c in channels) c.toJson()],
      };

  static BridgeConfig fromJson(Map<String, Object?> j) {
    const d = BridgeConfig();
    String tag(Object? v, String def) {
      final s = v is String ? cleanText(v, 8) : '';
      return s.isEmpty ? def : s; // an empty tag would disable loop prevention
    }

    int clampInt(Object? v, int def, int lo, int hi) => v is int ? v.clamp(lo, hi) : def;

    final rawChannels = j['channels'];
    final channels = <ChannelPair>[
      if (rawChannels is List)
        for (final c in rawChannels.take(16)) ?ChannelPair.fromJson(c),
    ];
    final rawPrefixes = j['ignore_prefixes'];
    return BridgeConfig(
      tagFromMeshcore: tag(j['tag_from_meshcore'], d.tagFromMeshcore),
      tagFromMeshtastic: tag(j['tag_from_meshtastic'], d.tagFromMeshtastic),
      meshtasticLongNames: j['meshtastic_long_names'] == true,
      senderLimitPerMin: clampInt(j['sender_limit_per_min'], d.senderLimitPerMin, 0, 60),
      dedupeSeconds: clampInt(j['dedupe_seconds'], d.dedupeSeconds, 0, 86400),
      relayBacklog: j['relay_backlog'] == true,
      ignorePrefixes: [
        if (rawPrefixes is List)
          for (final p in rawPrefixes.take(16))
            if (p is String && p.isNotEmpty) cleanText(p, 8),
      ],
      channels: rawChannels is List ? channels : d.channels,
    );
  }
}

/// One message to transmit on [target] mesh, channel slot [channel].
class Outgoing {
  final Mesh target;
  final int channel;
  final String text;
  final int createdMs;
  Outgoing(this.target, this.channel, this.text, this.createdMs);

  @override
  String toString() => '${target.name}#$channel "$text"';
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

  List<String> get _tags => [cfg.tagFromMeshcore, cfg.tagFromMeshtastic];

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
  /// never direct messages to the bridge's node.
  Decision fromMeshtastic({
    required int from,
    required int to,
    required int channel,
    required String text,
    required String shortName,
    required String longName,
  }) {
    final preferred = cfg.meshtasticLongNames ? longName : shortName;
    final fallback = cfg.meshtasticLongNames ? shortName : longName;
    var sender = preferred.isNotEmpty ? preferred : (fallback.isNotEmpty ? fallback : '!${from.toRadixString(16).padLeft(8, '0')}');
    sender = cleanText(sender, cfg.maxNameChars);
    if (sender.isEmpty) sender = '?';

    if (meshtasticSelfNum != null && from == meshtasticSelfNum) return Decision(const [], 'own radio', sender);
    if (to != 0xFFFFFFFF) return Decision(const [], 'direct message', sender);
    final targets = [
      for (final p in cfg.channels)
        if (p.meshtastic == channel && p.direction.mtToMcEnabled) p.meshcore,
    ];
    if (targets.isEmpty) return Decision(const [], 'channel not mapped', sender);

    final body = cleanText(text);
    final key = 'mt:$from';
    final why = _shouldDrop(body, key);
    if (why != null) return Decision(const [], why, sender);
    _dedupe.add('$key|$body');
    final now = _now();
    return Decision([
      for (final ch in targets)
        for (final part in relayParts(cfg.tagFromMeshtastic, sender, body, meshcoreBudget))
          Outgoing(Mesh.meshcore, ch, part, now),
    ], null, sender);
  }
}
