// Sends a firmware image to an ESP32 bridge over its control service (see
// esp32/meshbridge_ble/ota_logic.h for the bridge's side and
// docs/firmware-updates.md for the whole picture).
//
//   "ota begin <size> <sha256> <version>"  -> "ok ota begin chunk=240 window=8"
//   "ota sig <hex>" (signed releases)      -> "ok ota sig"
//   DATA writes [offset u32 LE][<=240 B]   <- "ota ack <next>" / "ota nak <expected>"
//   "ota end"                              -> "ok ota end version=..." (then it restarts)
//
// At most `window` chunks travel past the last ack. A nak, or no ack for a
// few seconds, sends again from the bridge's position, so a chunk the bridge
// had to drop is not fatal. Every wait has a timeout; any "err ota ..." from
// the bridge, a dropped link or cancel() ends the transfer, and the bridge
// then discards the half-written slot.

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import '../core/remote_proto.dart';

/// What the updater needs from the Bluetooth link to the bridge.
abstract interface class OtaChannel {
  /// Writes one command line; false if not connected or the write failed.
  Future<bool> sendLine(Uint8List line);

  /// Writes one DATA packet (with response); false if it failed.
  Future<bool> sendData(Uint8List packet);

  /// Every line the bridge sends.
  Stream<RemoteLine> get lines;
}

class OtaException implements Exception {
  final String message;

  /// The bridge's own reason (`err ota <reason>`), when it stopped the update.
  final String? bridgeMessage;
  const OtaException(this.message, {this.bridgeMessage});
  @override
  String toString() => message;
}

/// The sending window: which offset goes next, given the acks so far.
class OtaWindow {
  final int size;
  final int chunk;
  final int window;
  int acked = 0;
  int sent = 0;

  OtaWindow(this.size, {this.chunk = 240, this.window = 8}) {
    if (size <= 0 || chunk <= 0 || window <= 0) throw ArgumentError('bad window');
  }

  bool get done => acked >= size;

  /// Offset to send next, or null while the window is full (or all is sent).
  int? next() {
    if (sent >= size) return null;
    if (sent - acked >= window * chunk) return null;
    return sent;
  }

  int lengthAt(int offset) => min(chunk, size - offset);

  void onSent(int offset, int len) {
    if (offset == sent) sent += len;
  }

  /// The bridge has everything before [offset].
  void onAck(int offset) {
    if (offset > size) return; // nonsense: ignore
    if (offset > acked) acked = offset;
    if (sent < acked) sent = acked;
  }

  /// The bridge expects [offset] next: go back there.
  void onNak(int offset) {
    if (offset > size || offset < acked) return;
    acked = offset;
    sent = offset;
  }

  /// No word from the bridge for a while: resend from the last ack.
  void onTimeout() => sent = acked;
}

/// Builds one DATA packet.
Uint8List otaPacket(int offset, Uint8List image, int len) {
  final p = Uint8List(4 + len);
  p[0] = offset & 0xff;
  p[1] = (offset >> 8) & 0xff;
  p[2] = (offset >> 16) & 0xff;
  p[3] = (offset >> 24) & 0xff;
  p.setRange(4, 4 + len, image, offset);
  return p;
}

class EspOtaUpdater {
  final OtaChannel channel;

  /// How long to wait for the bridge's answer to a command, and for an ack.
  final Duration replyTimeout;
  final Duration ackTimeout;
  final int maxStalls;

  EspOtaUpdater(
    this.channel, {
    this.replyTimeout = const Duration(seconds: 20),
    this.ackTimeout = const Duration(seconds: 4),
    this.maxStalls = 8,
  });

  StreamSubscription<RemoteLine>? _sub;
  Completer<void>? _kick;
  OtaWindow? _window;
  String? _error;
  final List<RemoteLine> _replies = [];
  bool _cancelled = false;

  /// Stops a running transfer (the bridge is told to discard it).
  void cancel() {
    _cancelled = true;
    _wake();
  }

  void _wake() {
    final k = _kick;
    if (k != null && !k.isCompleted) k.complete();
  }

  void _onLine(RemoteLine l) {
    switch (l) {
      case RemoteOtaAck(:final offset):
        _window?.onAck(offset);
      case RemoteOtaNak(:final offset):
        _window?.onNak(offset);
      case RemoteError(:final command, :final message) when command == 'ota':
        _error = message;
      case RemoteOk(:final command) when command == 'ota':
        _replies.add(l);
      default:
        return;
    }
    _wake();
  }

  void _check() {
    if (_cancelled) throw const OtaException('Update cancelled.');
    final e = _error;
    if (e != null) throw OtaException('The bridge stopped the update: $e', bridgeMessage: e);
  }

  /// Waits until a reply "ok ota <sub>" arrives. Returns its details.
  Future<Map<String, String>> _await(String sub, Duration timeout) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      _check();
      for (final r in _replies) {
        if (r is RemoteOk && r.sub == sub) {
          _replies.remove(r);
          return r.details;
        }
      }
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) throw const OtaException('The bridge did not answer. Is it still in range?');
      _kick = Completer<void>();
      await _kick!.future.timeout(left, onTimeout: () {});
    }
  }

  Future<void> _line(Uint8List line) async {
    if (!await channel.sendLine(line)) throw const OtaException('Lost the connection to the bridge.');
  }

  /// Sends [image]. [onProgress] gets the fraction the bridge has stored.
  /// Throws [OtaException] with a plain-language message on failure. On
  /// success the bridge restarts into the new firmware right after.
  Future<void> run({
    required Uint8List image,
    required String sha256,
    required String version,
    Uint8List? signature,
    void Function(double fraction)? onProgress,
  }) async {
    _sub = channel.lines.listen(_onLine);
    try {
      await _line(RemoteCommand.otaBegin(image.length, sha256, version));
      final details = await _await('begin', replyTimeout);
      final chunk = int.tryParse(details['chunk'] ?? '') ?? 240;
      final window = int.tryParse(details['window'] ?? '') ?? 8;
      if (chunk < 16 || chunk > 512 || window < 1 || window > 64) {
        throw const OtaException('The bridge asked for an unexpected transfer size.');
      }
      if (signature != null) {
        await _line(RemoteCommand.otaSig(signature));
        await _await('sig', replyTimeout);
      }
      final w = _window = OtaWindow(image.length, chunk: chunk, window: window);
      var stalls = 0;
      var lastAcked = 0;
      while (!w.done) {
        _check();
        if (w.acked != lastAcked) {
          lastAcked = w.acked;
          stalls = 0;
          onProgress?.call(w.acked / w.size);
        }
        final off = w.next();
        if (off != null) {
          final len = w.lengthAt(off);
          if (!await channel.sendData(otaPacket(off, image, len))) {
            throw const OtaException('Lost the connection to the bridge.');
          }
          w.onSent(off, len);
          continue;
        }
        // Window full, or everything sent: wait for the bridge.
        _kick = Completer<void>();
        var timedOut = false;
        await _kick!.future.timeout(ackTimeout, onTimeout: () => timedOut = true);
        if (timedOut && w.acked == lastAcked) {
          if (++stalls > maxStalls) throw const OtaException('The bridge stopped answering during the update.');
          w.onTimeout();
        }
      }
      onProgress?.call(1);
      await _line(RemoteCommand.otaEnd());
      // The bridge hashes the whole image and checks it: a few seconds.
      await _await('end', const Duration(seconds: 45));
    } on OtaException {
      if (_error == null) {
        // Tell the bridge to drop the half-written slot (best effort).
        unawaited(channel.sendLine(RemoteCommand.otaAbort()).catchError((_) => false));
      }
      rethrow;
    } finally {
      await _sub?.cancel();
      _sub = null;
      _window = null;
      _kick = null;
    }
  }
}
