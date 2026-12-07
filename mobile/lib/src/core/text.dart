// Text helpers shared by both directions of the bridge.
//
// These mirror clean() and split_utf8() in the Linux bridge
// (bridge/meshbridge.py) so the phone app and the Pi bridge format relayed
// messages identically.

import 'dart:convert';

// Characters removed from relayed text: C0 controls except tab/LF/CR, DEL,
// C1 controls (incl. the 8-bit terminal escape CSI; NEL counts as a line
// break), soft hyphen, zero-width, invisible and bidirectional-control
// characters. Radio text is untrusted: this stops terminal-escape tricks in
// logs and "reversed text" spoofing on the other mesh's screens. Same list
// as clean() in bridge/meshbridge.py and sanitizeText() in the ESP32 code.
final Set<int> _stripped = {
  for (var c = 0; c < 32; c++)
    if (c != 9 && c != 10 && c != 13) c,
  0x7F,
  for (var c = 0x80; c <= 0x9F; c++)
    if (c != 0x85) c,
  0x00AD, 0x061C,
  for (var c = 0x200B; c <= 0x200F; c++) c,
  for (var c = 0x202A; c <= 0x202E; c++) c,
  for (var c = 0x2060; c <= 0x206F; c++) c,
  0xFEFF,
};

final RegExp _whitespace = RegExp(r'\s+', unicode: true);

/// Removes control / bidi-override characters, collapses all whitespace
/// (including newlines) to single spaces and optionally cuts the result to
/// [maxChars] Unicode code points.
String cleanText(String text, [int? maxChars]) {
  // Lone surrogates (from malformed input) become U+FFFD first.
  final valid = utf8.decode(utf8.encode(text), allowMalformed: true);
  // NEL (U+0085) is a line break, but the \s below does not match it.
  final kept = String.fromCharCodes(valid.runes.where((r) => !_stripped.contains(r)).map((r) => r == 0x85 ? 0x20 : r));
  var out = kept.split(_whitespace).where((w) => w.isNotEmpty).join(' ');
  if (maxChars != null && out.runes.length > maxChars) {
    out = String.fromCharCodes(out.runes.take(maxChars)).trimRight();
  }
  return out;
}

int utf8Length(String s) => utf8.encode(s).length;

/// Longest prefix of [word] (in whole code points) that fits in [budget] bytes.
String _fitPrefix(String word, int budget) {
  final buf = StringBuffer();
  var used = 0;
  for (final r in word.runes) {
    final ch = String.fromCharCode(r);
    final n = utf8Length(ch);
    if (used + n > budget) break;
    buf.write(ch);
    used += n;
  }
  return buf.toString();
}

/// Greedy word packing into chunks of at most [budget] UTF-8 bytes. Words
/// longer than the budget are hard-cut on character boundaries.
List<String> _pack(String text, int budget) {
  final chunks = <String>[];
  var cur = '';
  for (var word in text.split(' ')) {
    final cand = cur.isEmpty ? word : '$cur $word';
    if (utf8Length(cand) <= budget) {
      cur = cand;
      continue;
    }
    if (cur.isNotEmpty) chunks.add(cur);
    while (utf8Length(word) > budget) {
      final head = _fitPrefix(word, budget);
      if (head.isEmpty) break; // budget smaller than one character; cannot happen with budget >= 8
      chunks.add(head);
      word = word.substring(head.length);
    }
    cur = word;
  }
  if (cur.isNotEmpty) chunks.add(cur);
  return chunks;
}

/// Splits [text] into parts of at most [limit] UTF-8 bytes, on word
/// boundaries where possible, each suffixed with " (i/n)". At most [maxParts]
/// parts are produced; the last one then ends with "…" and the rest is
/// dropped, which protects airtime from very long messages.
List<String> splitUtf8(String text, int limit, {int maxParts = 9}) {
  if (utf8Length(text) <= limit) return [text];
  final reserve = utf8Length(' ($maxParts/$maxParts)');
  final budget = (limit - reserve) < 8 ? 8 : limit - reserve;
  var chunks = _pack(text, budget);
  if (chunks.length > maxParts) {
    chunks = chunks.sublist(0, maxParts);
    var last = chunks.last;
    while (last.isNotEmpty && utf8Length('$last…') > budget) {
      last = String.fromCharCodes(last.runes.take(last.runes.length - 1));
    }
    chunks[chunks.length - 1] = '$last…';
  }
  final n = chunks.length;
  return [for (var i = 0; i < n; i++) '${chunks[i]} (${i + 1}/$n)'];
}

/// Formats `<tag> <sender>: <body>` in parts of at most [limit] UTF-8 bytes.
/// Every part starts with the tag and sender, so a later part heard by any
/// bridge is still recognised as a relay (loop protection) and readers see
/// who wrote it. The header takes at most half the budget. Same as
/// relay_parts() in bridge/meshbridge.py.
List<String> relayParts(String tag, String sender, String body, int limit) {
  var name = sender;
  var head = '$tag $name: ';
  while (utf8Length(head) > limit ~/ 2 && name.isNotEmpty) {
    name = String.fromCharCodes(name.runes.take(name.runes.length - 1)).trimRight();
    head = '$tag $name: ';
  }
  return [for (final p in splitUtf8(body, limit - utf8Length(head))) '$head$p'];
}
