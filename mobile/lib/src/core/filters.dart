// Duplicate suppression and per-sender rate limiting.
//
// Both caches are bounded so a flood of unique messages or senders cannot
// grow memory without limit on a phone that bridges for days.

import 'dart:collection';

/// Returns a monotonic time in milliseconds. Injected so tests can control
/// time.
typedef Clock = int Function();

final Stopwatch _monotonic = Stopwatch()..start();
int monotonicMs() => _monotonic.elapsedMilliseconds;

/// Remembers normalised keys (whitespace collapsed, lower-cased) for [ttlMs].
class Deduper {
  final int ttlMs;
  final int maxEntries;
  final Clock _now;

  // Insertion-ordered: the oldest entry is always first, so expiry and
  // eviction only ever look at the head.
  final LinkedHashMap<String, int> _seen = LinkedHashMap();

  Deduper({required this.ttlMs, this.maxEntries = 2000, Clock? clock}) : _now = clock ?? monotonicMs;

  int get length => _seen.length;

  static String _normalise(String key) => key.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).join(' ').toLowerCase();

  void _purge() {
    final now = _now();
    while (_seen.isNotEmpty && now - _seen.values.first > ttlMs) {
      _seen.remove(_seen.keys.first);
    }
  }

  void add(String key) {
    _purge();
    final k = _normalise(key);
    _seen.remove(k); // re-insert so it moves to the end (newest)
    _seen[k] = _now();
    while (_seen.length > maxEntries) {
      _seen.remove(_seen.keys.first);
    }
  }

  bool contains(String key) {
    _purge();
    return _seen.containsKey(_normalise(key));
  }
}

/// Sliding one-minute window per key. [perMinute] <= 0 disables the limit.
class RateLimiter {
  final int perMinute;
  final int maxKeys;
  final Clock _now;
  final Map<String, ListQueue<int>> _hits = {};

  RateLimiter({required this.perMinute, this.maxKeys = 1000, Clock? clock}) : _now = clock ?? monotonicMs;

  int get trackedKeys => _hits.length;

  bool allow(String key) {
    if (perMinute <= 0) return true;
    final now = _now();
    final q = _hits.putIfAbsent(key, ListQueue.new);
    while (q.isNotEmpty && now - q.first >= 60000) {
      q.removeFirst();
    }
    if (q.length >= perMinute) return false;
    q.addLast(now);
    if (_hits.length > maxKeys) _evict(now);
    return true;
  }

  void _evict(int now) {
    // Drop senders idle for a minute; if that is not enough (a flood of
    // distinct senders), drop the oldest-inserted keys.
    _hits.removeWhere((_, q) => q.isEmpty || now - q.last >= 60000);
    while (_hits.length > maxKeys) {
      _hits.remove(_hits.keys.first);
    }
  }
}
