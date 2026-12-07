// BLE link to a MeshCore radio running "BLE companion" firmware.
//
// Protocol (docs/companion_protocol.md in meshcore-dev/MeshCore):
//  * Subscribe to TX notifications; every notification is one frame.
//  * Commands are written to RX one at a time; each gets one response frame.
//    Frames with codes >= 0x80 are unsolicited pushes.
//  * Handshake: APP_START -> SELF_INFO (gives our node name),
//    DEVICE_QUERY(ver 3) -> DEVICE_INFO, SET_DEVICE_TIME -> OK.
//  * Received messages are queued in the radio. A MSG_WAITING push says so;
//    we then send SYNC_NEXT_MESSAGE until NO_MORE_MESSAGES.

import 'dart:async';
import 'dart:typed_data';

import '../core/meshcore_proto.dart';
import 'radio_link.dart';

class MeshCoreLink extends RadioLink {
  /// Called for each channel message. [backlog] is true for messages that
  /// were queued in the radio before we connected.
  void Function(McChannelMessage msg, bool backlog)? onChannelMessage;

  MeshCoreLink({required super.ble, required super.log}) : super(label: 'MeshCore');

  @override
  String get serviceUuid => MeshCoreUuids.service;

  /// Our radio's node name, known after the handshake.
  String? selfName;
  int maxChannels = 0;

  static const _commandTimeout = Duration(seconds: 5);
  static const _maxSyncPerPass = 100;

  Completer<McFrame>? _pending;
  Future<void> _lock = Future.value();
  bool _syncing = false;
  bool _syncAgain = false;
  Timer? _poll;

  @override
  Future<void> onConnected(String id, int gen) async {
    addSubscription(ble.values(id, MeshCoreUuids.tx).listen((b) => _onFrame(b, gen, id)));
    await ble.subscribe(id, MeshCoreUuids.service, MeshCoreUuids.tx);
    if (!isCurrent(gen)) return;

    final self = await _command(id, mcAppStart('meshbridge'), gen);
    if (self is! McSelfInfo) throw StateError('unexpected reply to APP_START (code ${self.code})');
    selfName = self.name;
    final info = await _command(id, mcDeviceQuery(), gen);
    if (info is McDeviceInfo) maxChannels = info.maxChannels;
    // Keeps message timestamps sensible; the radio has no clock of its own.
    await _command(id, mcSetDeviceTime(DateTime.now().millisecondsSinceEpoch ~/ 1000), gen);
    if (!isCurrent(gen)) return;

    // Drain what was queued while we were away (flagged as backlog).
    await _syncAll(id, gen, backlog: true);
    if (!isCurrent(gen)) return;

    // Safety net in case a MSG_WAITING push is missed; also notices a dead
    // link, because a timed-out command triggers a reconnect.
    _poll = Timer.periodic(const Duration(seconds: 60), (_) => _syncAll(id, gen));
  }

  void _onFrame(Uint8List bytes, int gen, String id) {
    if (!isCurrent(gen)) return;
    McFrame f;
    try {
      f = parseMcFrame(bytes);
    } on FormatException catch (e) {
      log('MeshCore: ignored malformed frame (${e.message})');
      return;
    }
    if (f.isPush) {
      if (f.code == McCode.msgWaiting) unawaited(_syncAll(id, gen));
      return; // adverts, acks, logs: not needed by the bridge
    }
    final p = _pending;
    if (p != null && !p.isCompleted) p.complete(f);
  }

  /// Sends one command and waits for its response frame. Commands are
  /// strictly serialised, as the companion protocol requires.
  Future<McFrame> _command(String id, Uint8List cmd, int gen) async {
    final previous = _lock;
    final mine = Completer<void>();
    _lock = mine.future;
    try {
      await previous;
      if (!isCurrent(gen)) throw StateError('connection replaced');
      final p = _pending = Completer<McFrame>();
      // If the link drops before we start waiting, onDisconnected() fails
      // this completer; ignore() keeps that from being an unhandled error.
      p.future.ignore();
      await ble.write(id, MeshCoreUuids.service, MeshCoreUuids.rx, cmd);
      return await p.future.timeout(_commandTimeout);
    } finally {
      _pending = null;
      mine.complete();
    }
  }

  Future<void> _syncAll(String id, int gen, {bool backlog = false}) async {
    if (_syncing) {
      _syncAgain = true;
      return;
    }
    _syncing = true;
    try {
      do {
        _syncAgain = false;
        for (var i = 0; i < _maxSyncPerPass; i++) {
          final f = await _command(id, mcSyncNextMessage(), gen);
          if (!isCurrent(gen)) return;
          if (f is McChannelMessage) {
            onChannelMessage?.call(f, backlog);
          } else if (f.code == McCode.noMoreMessages || f is McError) {
            break;
          }
          // Direct (contact) messages are skipped: the bridge relays channels.
        }
      } while (_syncAgain && isCurrent(gen));
    } catch (e) {
      connectionLost('no response from radio', gen);
    } finally {
      if (isCurrent(gen)) _syncing = false;
    }
  }

  /// Sends [text] to channel slot [channel]. Returns false on failure.
  Future<bool> send(int channel, String text) async {
    final id = deviceId;
    final gen = currentGen;
    if (id == null || !isReady) return false;
    try {
      final f = await _command(
        id,
        mcSendChannelText(channel, DateTime.now().millisecondsSinceEpoch ~/ 1000, text),
        gen,
      );
      if (f is McError) {
        log('MeshCore refused message (error ${f.errorCode})');
        return false;
      }
      return f.code == McCode.msgSent || f.code == McCode.ok;
    } catch (e) {
      connectionLost('send failed', gen);
      return false;
    }
  }

  @override
  void onDisconnected() {
    _poll?.cancel();
    _poll = null;
    final p = _pending;
    if (p != null && !p.isCompleted) p.completeError(StateError('disconnected'));
    _pending = null;
    _lock = Future.value();
    _syncing = false;
    _syncAgain = false;
  }
}
