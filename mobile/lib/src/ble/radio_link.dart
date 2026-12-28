// Connection management shared by both radios.
//
// A RadioLink owns one BLE connection and keeps it up: when the radio goes
// out of range, reboots or is switched off, the link tears everything down
// and retries with exponential backoff (2 s, 4 s, 8 s ... capped at 60 s,
// plus jitter) until stop() is called.
//
// Every connection attempt gets a new "generation" number. Callbacks and
// async steps check that their generation is still current before acting,
// so a late notification from a dead connection can never disturb a newer
// one, and nothing keeps running after stop().

import 'dart:async';
import 'dart:math';

import 'ble_transport.dart';

enum LinkState { idle, connecting, ready, retrying }

abstract class RadioLink {
  final BleTransport ble;
  final String label;
  final void Function(String message) log;

  /// Called whenever [state] changes.
  void Function()? onStateChanged;

  RadioLink({required this.ble, required this.label, required this.log});

  /// The service UUID this radio must expose.
  String get serviceUuid;

  /// Longest pause between two connection attempts (plus a little jitter).
  int get maxRetrySeconds => 60;

  /// Runs the protocol handshake on a freshly connected device. Throw to
  /// abort the attempt (it will be retried). Use [isCurrent] after every
  /// await, and register subscriptions with [addSubscription] so they are
  /// cancelled on disconnect.
  Future<void> onConnected(String deviceId, int gen);

  /// Releases per-connection state (timers, pending requests). Called on
  /// every disconnect and on stop().
  void onDisconnected();

  LinkState _state = LinkState.idle;
  LinkState get state => _state;
  bool get isReady => _state == LinkState.ready;

  String? _deviceId;
  String? get deviceId => _deviceId;

  int _gen = 0;
  int _failures = 0;
  Timer? _retryTimer;
  final List<StreamSubscription<Object?>> _subs = [];
  final Random _jitter = Random();

  /// Seconds until the next retry, for display.
  int retryInSeconds = 0;

  int get currentGen => _gen;
  bool isCurrent(int gen) => gen == _gen;

  void addSubscription(StreamSubscription<Object?> s) => _subs.add(s);

  void _setState(LinkState s) {
    if (_state == s) return;
    _state = s;
    onStateChanged?.call();
  }

  /// Starts (or restarts) connecting to [deviceId].
  Future<void> start(String deviceId) async {
    await stop();
    _deviceId = deviceId;
    _failures = 0;
    unawaited(_attempt());
  }

  /// Disconnects and stops retrying.
  Future<void> stop() async {
    _gen++;
    _retryTimer?.cancel();
    _retryTimer = null;
    await _teardown();
    _setState(LinkState.idle);
  }

  Future<void> _attempt() async {
    final id = _deviceId;
    if (id == null) return;
    final gen = ++_gen;
    _setState(LinkState.connecting);
    try {
      await ble.connect(id, timeout: const Duration(seconds: 20));
      if (!isCurrent(gen)) {
        // stop() was called while connecting: do not leave the radio connected.
        if (_state == LinkState.idle) unawaited(ble.disconnect(id).catchError((_) {}));
        return;
      }
      addSubscription(
        ble.connectionStream(id).listen((connected) {
          if (!connected) connectionLost('Bluetooth link dropped', gen);
        }),
      );
      final services = await ble.discoverServices(id);
      if (!isCurrent(gen)) return;
      if (!services.contains(serviceUuid)) {
        throw StateError('device does not offer the $label service (wrong firmware or wrong device?)');
      }
      try {
        // Larger packets: fewer BLE round trips. iOS negotiates this itself
        // and some stacks refuse; neither is fatal.
        await ble.requestMtu(id, 512);
      } catch (_) {}
      if (!isCurrent(gen)) return;
      await onConnected(id, gen);
      if (!isCurrent(gen)) return;
      _failures = 0;
      log('$label connected');
      _setState(LinkState.ready);
    } catch (e) {
      connectionLost('connect failed: ${_short(e)}', gen);
    }
  }

  /// Reports that the connection of generation [gen] is no longer usable.
  /// Safe to call several times; only the first call for a generation acts.
  void connectionLost(String reason, int gen) {
    if (!isCurrent(gen) || _deviceId == null) return;
    final retryGen = ++_gen; // invalidate everything belonging to [gen]
    log('$label: $reason');
    unawaited(_teardown());
    final seconds = min(maxRetrySeconds, 2 << min(_failures, 5)) + _jitter.nextInt(3);
    _failures++;
    retryInSeconds = seconds;
    _setState(LinkState.retrying);
    _retryTimer?.cancel();
    _retryTimer = Timer(Duration(seconds: seconds), () {
      _retryTimer = null;
      if (isCurrent(retryGen)) unawaited(_attempt());
    });
  }

  Future<void> _teardown() async {
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    onDisconnected();
    final id = _deviceId;
    if (id != null) {
      try {
        await ble.disconnect(id);
      } catch (_) {
        // Already disconnected.
      }
    }
  }

  static String _short(Object e) {
    final s = e.toString();
    // Android's GATT status 147 (connection timeout) and 133 (generic error):
    // the device did not answer. Say that instead of a bare number.
    final code = RegExp(r'Error (147|133)\b').firstMatch(s)?.group(1);
    if (code != null) {
      return 'no answer over Bluetooth. Is it powered on and nearby? It can also still be starting. (Android error $code)';
    }
    return s.length > 160 ? '${s.substring(0, 160)}…' : s;
  }
}
