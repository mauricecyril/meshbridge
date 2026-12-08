// Named-parameter fields are private, so initializing formals cannot be used.
// ignore_for_file: prefer_initializing_formals

// A bounded, paced transmit queue for one radio.
//
// LoRa airtime is scarce and both firmwares have small internal queues, so we
// send one message at a time with a minimum gap between transmissions. The
// queue is bounded: under a flood the newest messages are dropped instead of
// growing memory, and messages that waited too long (for example while the
// radio was disconnected) are discarded rather than relayed late.

import 'dart:async';
import 'dart:collection';

import 'bridge_core.dart';
import 'filters.dart';

/// Sends one message; returns true on success. Should not throw.
typedef SendFn = Future<bool> Function(Outgoing msg);

class SendQueue {
  final SendFn _send;
  final bool Function() _isReady;

  /// Shortest time between two sends. May be changed while running (a
  /// settings change); the next send uses the new value.
  Duration gap;
  final int maxItems;
  final int maxAgeMs;
  final int maxAttempts;
  final Clock _now;
  final void Function(String)? _log;

  final ListQueue<Outgoing> _items = ListQueue();
  int _attempts = 0;
  bool _busy = false;
  bool _disposed = false;
  Timer? _timer;

  int dropped = 0;
  int sent = 0;

  SendQueue({
    required SendFn send,
    required bool Function() isReady,
    required this.gap,
    this.maxItems = 50,
    this.maxAgeMs = 5 * 60 * 1000,
    this.maxAttempts = 3,
    Clock? clock,
    void Function(String)? log,
  }) : _send = send,
       _isReady = isReady,
       _now = clock ?? monotonicMs,
       _log = log;

  int get length => _items.length;

  /// Adds a message. Returns false (and drops it) when the queue is full.
  bool add(Outgoing m) {
    if (_disposed) return false;
    if (_items.length >= maxItems) {
      dropped++;
      _log?.call('queue full, dropped: $m');
      return false;
    }
    _items.addLast(m);
    kick();
    return true;
  }

  /// Tries to send now. Call when the radio becomes ready.
  void kick() {
    if (_disposed || _busy || _timer != null) return;
    unawaited(_pump());
  }

  Future<void> _pump() async {
    if (_busy || _disposed) return;
    _busy = true;
    try {
      while (!_disposed && _items.isNotEmpty && _isReady()) {
        final m = _items.first;
        if (_now() - m.createdMs > maxAgeMs) {
          _items.removeFirst();
          dropped++;
          _log?.call('too old, dropped: $m');
          continue;
        }
        final ok = await _send(m);
        if (_disposed) return;
        if (ok) {
          _items.removeFirst();
          _attempts = 0;
          sent++;
        } else if (++_attempts >= maxAttempts) {
          _items.removeFirst();
          _attempts = 0;
          dropped++;
          _log?.call('send failed $maxAttempts times, dropped: $m');
        }
        // Pace transmissions (and retries) with the configured gap.
        _timer = Timer(gap, () {
          _timer = null;
          kick();
        });
        return;
      }
    } finally {
      _busy = false;
    }
  }

  void clear() => _items.clear();

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    _items.clear();
  }
}
