// What every user-changeable bridge setting means, its allowed range, the
// recommended value, and when an allowed value is risky. Used by the app's
// own Settings page and by the bridge board's "Relay settings" card, so both
// say the same thing (and match README.md and docs/esp32-ble.md).
//
// Ranges are enforced: a value outside them is refused with [NumberSetting.check]
// (and, when loaded from storage, replaced by the recommended value). Warnings
// are advice: the value is allowed, but the person should know what it does.

/// A whole-number setting.
class NumberSetting {
  /// The bridge board's word for it (`set <key> <value>`); also the key the
  /// app looks up firmware-reported ranges by.
  final String key;
  final String label;

  /// One sentence on what it does.
  final String help;

  /// Shown after the number ("s", "per minute", "bytes"), or empty.
  final String unit;
  final int min, max, recommended;

  /// 0 is also allowed and means "off" (no limit, never, ...).
  final bool zeroOff;

  /// Allowed but risky below [warnBelow] / above [warnAbove] (and at 0 for
  /// [zeroOff] settings), with why.
  final int? warnBelow, warnAbove;
  final String? lowWarning, highWarning, offWarning;

  const NumberSetting({
    required this.key,
    required this.label,
    required this.help,
    this.unit = '',
    required this.min,
    required this.max,
    required this.recommended,
    this.zeroOff = false,
    this.warnBelow,
    this.warnAbove,
    this.lowWarning,
    this.highWarning,
    this.offWarning,
  });

  /// The same setting with the range a bridge reported (its firmware may
  /// be newer or older than this app). The app never widens its own range:
  /// it takes the narrower of the two, so neither side can be talked into
  /// a value the other considers unsafe.
  NumberSetting withRange({int? min, int? max, int? recommended, bool? zeroOff}) => NumberSetting(
    key: key,
    label: label,
    help: help,
    unit: unit,
    min: min == null ? this.min : (min > this.min ? min : this.min),
    max: max == null ? this.max : (max < this.max ? max : this.max),
    recommended: recommended ?? this.recommended,
    zeroOff: (zeroOff ?? this.zeroOff) && this.zeroOff,
    warnBelow: warnBelow,
    warnAbove: warnAbove,
    lowWarning: lowWarning,
    highWarning: highWarning,
    offWarning: offWarning,
  );

  bool allows(int v) => (v == 0 && zeroOff) || (v >= min && v <= max);

  /// "1-60 (0 = off)".
  String get rangeText => '$min-$max${zeroOff ? ' (0 = off)' : ''}';

  /// Why [text] can't be used, or null if it can. Accepts "off" for 0.
  String? check(String text) {
    final v = parse(text);
    if (v == null) return 'Enter a whole number${zeroOff ? ' (or 0 for off)' : ''}';
    if (!allows(v)) return 'Must be $rangeText';
    return null;
  }

  /// The number in [text], or null. "off" means 0 where that is allowed.
  int? parse(String text) {
    final t = text.trim().toLowerCase();
    if (zeroOff && t == 'off') return 0;
    if (!RegExp(r'^\d{1,6}$').hasMatch(t)) return null;
    return int.parse(t);
  }

  /// Why the allowed value [v] is risky, or null.
  String? warning(int v) {
    if (v == 0 && zeroOff) return offWarning;
    if (warnBelow != null && v < warnBelow!) return lowWarning;
    if (warnAbove != null && v > warnAbove!) return highWarning;
    return null;
  }

  /// [v] the way people read it: "6 per minute", "off".
  String format(int v) => v == 0 && zeroOff ? 'off' : (unit.isEmpty ? '$v' : '$v $unit');

  /// "Recommended 6. Allowed 1-60 (0 = off)."
  String get helperText => 'Recommended ${format(recommended)}. Allowed $rangeText.';
}

/// A tag put in front of relayed text, and recognised in heard text so
/// nothing is relayed twice.
class TagSetting {
  final String key;
  final String label;
  final String recommended;
  const TagSetting(this.key, this.label, this.recommended);

  static const maxBytes = 8;
  static final _pattern = RegExp(r'^[!-~]{2,8}$');

  /// Why [t] can't be a tag, or null. 2-8 printable ASCII characters without
  /// spaces: the same rule as the board's firmware.
  static String? check(String t) =>
      _pattern.hasMatch(t) ? null : 'Use 2-8 letters, digits or symbols, no spaces (e.g. [MC])';

  /// Shown for any tag other than the standard one.
  static const warning =
      'Other bridges only recognise their own tags. Give every bridge on these meshes the same tags, or their '
      'relays can be copied back and forth.';

  String? warningFor(String t) => t == recommended ? null : warning;
}

/// Catalog of the settings, by the bridge board's names. The phone's own
/// bridge uses the same entries (with its own storage keys).
abstract final class SettingSpecs {
  static const senderLimit = NumberSetting(
    key: 'sender_limit',
    label: 'Per-sender limit',
    help:
        'Most messages relayed from one person in a minute. More are dropped, which stops one person or a '
        'stuck node from flooding the other mesh.',
    unit: 'per minute',
    min: 1,
    max: 60,
    recommended: 6,
    zeroOff: true,
    warnAbove: 20,
    highWarning: 'One sender can take most of the airtime on the other mesh.',
    offWarning: 'No per-sender limit: one person or a stuck node can fill the queue and the other mesh\'s airtime.',
  );

  static const passthroughLimit = NumberSetting(
    key: 'pt_limit',
    label: 'Passthrough limit',
    help: 'Encrypted passthrough: most packets a minute in each direction (positions and telemetry count too).',
    unit: 'per minute',
    min: 1,
    max: 120,
    recommended: 20,
    warnBelow: 5,
    warnAbove: 40,
    lowWarning: 'Most passthrough traffic will be dropped.',
    highWarning: 'Positions and telemetry cross too: a busy mesh can crowd the other one.',
  );

  static const dedupeMinutes = NumberSetting(
    key: 'dedupe_min',
    label: 'Ignore repeats for',
    help: 'The same person sending the same text is relayed once in this time.',
    unit: 'min',
    min: 1,
    max: 1440,
    recommended: 10,
    zeroOff: true,
    offWarning: 'Repeats and re-deliveries are relayed again every time.',
  );

  static const gapMeshtastic = NumberSetting(
    key: 'gap_mt',
    label: 'Pause between Meshtastic sends',
    help: 'Shortest time between two transmissions on a Meshtastic radio. Protects the mesh\'s airtime.',
    unit: 's',
    min: 1,
    max: 60,
    recommended: 2,
    warnBelow: 2,
    warnAbove: 30,
    lowWarning: 'Less than 2 s between transmissions can congest a Meshtastic mesh.',
    highWarning: 'Bursts wait a long time; the queue may fill and drop messages.',
  );

  static const gapMeshcore = NumberSetting(
    key: 'gap_mc',
    label: 'Pause between MeshCore sends',
    help: 'Shortest time between two transmissions on the MeshCore radio. Protects the mesh\'s airtime.',
    unit: 's',
    min: 1,
    max: 60,
    recommended: 3,
    warnBelow: 3,
    warnAbove: 30,
    lowWarning: 'Less than 3 s between transmissions can congest a MeshCore mesh.',
    highWarning: 'Bursts wait a long time; the queue may fill and drop messages.',
  );

  static const bytesMeshtastic = NumberSetting(
    key: 'bytes_mt',
    label: 'Longest message into Meshtastic',
    help: 'Relayed text longer than this is split into parts (phone, Pi) or cut (bridge board).',
    unit: 'bytes',
    min: 40,
    max: 228,
    recommended: 200,
    warnBelow: 80,
    warnAbove: 200,
    lowWarning: 'Messages are cut or split a lot.',
    highWarning: 'Close to Meshtastic\'s limit: some apps and radios may drop the message.',
  );

  static const bytesMeshcore = NumberSetting(
    key: 'bytes_mc',
    label: 'Longest message into MeshCore',
    help: 'Relayed text longer than this is split into parts (phone, Pi) or cut (bridge board).',
    unit: 'bytes',
    min: 40,
    max: 160,
    recommended: 130,
    warnBelow: 80,
    warnAbove: 130,
    lowWarning: 'Messages are cut or split a lot.',
    highWarning: 'MeshCore cuts channel text at 160 bytes including the bridge radio\'s name: the end may be lost.',
  );

  static const nameLength = NumberSetting(
    key: 'name_bytes',
    label: 'Longest sender name',
    help: 'Sender names are cut to this length.',
    unit: 'characters',
    min: 4,
    max: 40,
    recommended: 20,
    warnBelow: 8,
    warnAbove: 24,
    lowWarning: 'Names this short are hard to tell apart.',
    highWarning: 'Long names leave less room for the message.',
  );

  static const hopLimit = NumberSetting(
    key: 'hop_limit',
    label: 'Meshtastic hop limit',
    help: 'How many times the Meshtastic mesh repeats what the bridge sends.',
    min: 1,
    max: 7,
    recommended: 3,
    warnBelow: 2,
    warnAbove: 3,
    lowWarning: 'Relayed messages may not reach far into the mesh.',
    highWarning: 'Every extra hop is repeated by more nodes: more airtime on the whole mesh.',
  );

  static const stuckReboot = NumberSetting(
    key: 'stuck_reboot',
    label: 'Restart when a radio is unreachable for',
    help:
        'Last-resort self-recovery: the board restarts if a chosen radio stays unreachable this long '
        '(never while the app is connected).',
    unit: 'min',
    min: 10,
    max: 1440,
    recommended: 60,
    zeroOff: true,
    offWarning: 'The bridge never restarts itself when a radio stays unreachable.',
  );

  /// Bridge board settings, in the order the card shows them.
  static const board = <NumberSetting>[
    senderLimit,
    dedupeMinutes,
    gapMeshtastic,
    gapMeshcore,
    bytesMeshtastic,
    bytesMeshcore,
    nameLength,
    hopLimit,
    passthroughLimit,
    stuckReboot,
  ];

  static const tagFromMeshcore = TagSetting('tag_from_mc', 'Tag on messages from MeshCore', '[MC]');
  static const tagFromMeshtastic = TagSetting('tag_from_mt', 'Tag on messages from Meshtastic', '[MT]');
  static const tagFromMeshtasticA = TagSetting('tag_from_mta', 'Tag on messages from Meshtastic A', '[MTA]');
  static const tagFromMeshtasticB = TagSetting('tag_from_mtb', 'Tag on messages from Meshtastic B', '[MTB]');
  static const tags = <TagSetting>[tagFromMeshcore, tagFromMeshtastic, tagFromMeshtasticA, tagFromMeshtasticB];

  static NumberSetting? number(String key) => {for (final s in board) s.key: s}[key];
  static TagSetting? tag(String key) => {for (final t in tags) t.key: t}[key];
}
