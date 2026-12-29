// Fake BLE radios that speak just enough of each protocol to exercise the
// links and the controller without hardware.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:meshbridge_mobile/src/ble/ble_transport.dart';
import 'package:meshbridge_mobile/src/core/meshcore_proto.dart';
import 'package:meshbridge_mobile/src/core/meshtastic_proto.dart';
import 'package:meshbridge_mobile/src/core/proto.dart';
import 'package:meshbridge_mobile/src/core/remote_proto.dart';

abstract class FakeRadio {
  final String service;
  bool connected = false;
  bool refuseConnect = false;
  bool refusePairing = false;
  bool paired = false;
  int connects = 0;
  final StreamController<bool> conn = StreamController.broadcast();
  final Map<String, StreamController<Uint8List>> notify = {};

  FakeRadio(this.service);

  StreamController<Uint8List> ch(String c) => notify.putIfAbsent(c, () => StreamController.broadcast());

  /// Delivers a notification asynchronously, like a real BLE stack.
  void push(String c, List<int> v) => scheduleMicrotask(() {
    if (connected) ch(c).add(Uint8List.fromList(v));
  });

  Uint8List onRead(String c) => Uint8List(0);
  void onWrite(String c, Uint8List v);

  /// Simulates the radio going out of range.
  void drop() {
    connected = false;
    conn.add(false);
  }

  bool get hasListeners => conn.hasListener || notify.values.any((c) => c.hasListener);
}

class FakeMeshtastic extends FakeRadio {
  final int nodeNum;
  final ListQueue<Uint8List> fromRadio = ListQueue();
  final List<(int, String)> sent = []; // (channel, text) we were asked to broadcast
  final Map<int, (String, String)> nodes;

  FakeMeshtastic({this.nodeNum = 0x2222, this.nodes = const {0x1111: ('ABCD', 'Alpha Bravo')}})
    : super(MeshtasticUuids.service);

  void _queue(ProtoWriter w) {
    fromRadio.add(w.toBytes());
    push(MeshtasticUuids.fromNum, [fromRadio.length, 0, 0, 0]);
  }

  @override
  Uint8List onRead(String c) => fromRadio.isEmpty ? Uint8List(0) : fromRadio.removeFirst();

  @override
  void onWrite(String c, Uint8List v) {
    final f = ProtoReader(v).next();
    if (f.number == 3) {
      fromRadio.add((ProtoWriter()..message(3, ProtoWriter()..varint(1, nodeNum))).toBytes());
      nodes.forEach((nodeNum, n) {
        final user = ProtoWriter()
          ..string(2, n.$2)
          ..string(3, n.$1);
        fromRadio.add(
          (ProtoWriter()..message(
                4,
                ProtoWriter()
                  ..varint(1, nodeNum)
                  ..message(2, user),
              ))
              .toBytes(),
        );
      });
      fromRadio.add((ProtoWriter()..varint(7, f.intValue)).toBytes());
    } else if (f.number == 1) {
      final fields = <int, ProtoField>{};
      final r = ProtoReader(f.asBytes);
      while (r.hasMore) {
        final x = r.next();
        fields[x.number] = x;
      }
      final d = ProtoReader(fields[4]!.asBytes)..next();
      sent.add((fields[3]?.intValue ?? 0, d.next().asString));
    }
  }

  /// Someone on the mesh says [text].
  void hear(String text, {int from = 0x1111, int to = 0xFFFFFFFF, int channel = 0, int rxTime = 0}) {
    final data = ProtoWriter()
      ..varint(1, PortNum.textMessage)
      ..string(2, text);
    final p = ProtoWriter()
      ..fixed32(1, from)
      ..fixed32(2, to)
      ..varint(3, channel)
      ..message(4, data)
      ..fixed32(6, 99);
    if (rxTime > 0) p.fixed32(7, rxTime);
    _queue(ProtoWriter()..message(2, p));
  }
}

class FakeMeshCore extends FakeRadio {
  final String name;
  final ListQueue<Uint8List> offline = ListQueue();
  final List<(int, String)> sent = [];
  bool silent = false; // stops answering commands

  FakeMeshCore({this.name = 'BridgeMC'}) : super(MeshCoreUuids.service);

  @override
  void onWrite(String c, Uint8List v) {
    if (silent) return;
    switch (v[0]) {
      case McCmd.appStart:
        push(MeshCoreUuids.tx, [McCode.selfInfo, ...List.filled(57, 0), ...utf8.encode(name)]);
      case McCmd.deviceQuery:
        push(MeshCoreUuids.tx, [McCode.deviceInfo, 9, 50, 8]);
      case McCmd.setDeviceTime:
        push(MeshCoreUuids.tx, [McCode.ok]);
      case McCmd.syncNextMessage:
        push(MeshCoreUuids.tx, offline.isEmpty ? [McCode.noMoreMessages] : offline.removeFirst());
      case McCmd.sendChannelText:
        sent.add((v[2], utf8.decode(v.sublist(7))));
        push(MeshCoreUuids.tx, [McCode.msgSent, 1, 0, 0, 0, 0, 0, 0, 0, 0]);
      default:
        push(MeshCoreUuids.tx, [McCode.error, 1]);
    }
  }

  /// A channel message arrives over the air ("Sender: body").
  void hear(String raw, {int channel = 0, bool notify = true}) {
    offline.add(Uint8List.fromList([McCode.channelMsgV3, 0, 0, 0, channel, 0xFF, 0, 0, 0, 0, 0, ...utf8.encode(raw)]));
    if (notify) push(MeshCoreUuids.tx, [McCode.msgWaiting]);
  }

  /// A direct (contact) message to this radio arrives: code, SNR, 2 reserved,
  /// 6-byte sender key prefix, path length, text type, timestamp, text.
  void hearDirect(String text) {
    offline.add(
      Uint8List.fromList([McCode.contactMsgV3, 0, 0, 0, 1, 2, 3, 4, 5, 6, 0xFF, 0, 0, 0, 0, 0, ...utf8.encode(text)]),
    );
    push(MeshCoreUuids.tx, [McCode.msgWaiting]);
  }
}

class FakeBle implements BleTransport {
  final Map<String, FakeRadio> radios;
  FakeBle(this.radios);

  FakeRadio _r(String id) => radios[id] ?? (throw StateError('no device $id'));

  @override
  Future<void> connect(String id, {Duration timeout = const Duration(seconds: 20)}) async {
    final r = _r(id);
    if (r.refuseConnect) throw StateError('connect refused');
    r.connected = true;
    r.connects++;
  }

  @override
  Future<void> disconnect(String id) async => _r(id).connected = false;

  @override
  Stream<bool> connectionStream(String id) => _r(id).conn.stream;

  @override
  Future<List<String>> discoverServices(String id) async => [_r(id).service];

  @override
  Future<int> requestMtu(String id, int mtu) async => mtu;

  @override
  Future<void> subscribe(String id, String s, String c) async {}

  @override
  Stream<Uint8List> values(String id, String c) => _r(id).ch(c).stream;

  @override
  Future<Uint8List> read(String id, String s, String c) async {
    final r = _r(id);
    if (!r.connected) throw StateError('not connected');
    return r.onRead(c);
  }

  @override
  Future<void> write(String id, String s, String c, Uint8List v) async {
    final r = _r(id);
    if (!r.connected) throw StateError('not connected');
    r.onWrite(c, v);
  }

  @override
  Future<void> pair(String id, String s, String c, {Duration timeout = const Duration(seconds: 90)}) async {
    final r = _r(id);
    if (!r.connected) throw StateError('not connected');
    if (r.refusePairing) throw StateError('pairing failed');
    r.paired = true;
  }
}

/// What a radio does when the fake bridge is told to `pair` with it.
enum FakePairOutcome { ready, asksForPin, wrongPin }

/// An ESP32 running meshbridge_ble, reduced to its control protocol: it
/// records the command lines it receives and answers like the firmware.
class FakeEsp32Bridge extends FakeRadio {
  final List<String> commands = [];
  String mtAddr = '-';
  bool mtPin = false;
  String mcAddr = '-';
  bool mcPin = false;
  String mcState = 'off';
  final List<String> pairs = ['0 0 both'];

  /// The bridge mode word ("mc-mt" / "mt-mt"), or null for older firmware
  /// that has no modes.
  String? mode;

  /// How the next `pair` goes.
  FakePairOutcome pairOutcome = FakePairOutcome.ready;

  /// Firmware with the "set" command (relay settings), like the real one:
  /// name -> (value, min, max, recommended, 0 = off allowed).
  bool hasSettings = false;
  final Map<String, (int, int, int, int, bool)> numbers = {
    'sender_limit': (6, 1, 60, 6, true),
    'gap_mt': (2, 1, 60, 2, false),
    'pt_limit': (20, 1, 120, 20, false),
  };
  final Map<String, String> tags = {'tag_from_mc': '[MC]', 'tag_from_mt': '[MT]'};
  static const _tagDefaults = {'tag_from_mc': '[MC]', 'tag_from_mt': '[MT]'};

  /// Chip in the hello line.
  String chip = 'nrf52840';

  /// What firmware with screen support says after "screen ", or null.
  String? screen;

  FakeEsp32Bridge() : super(RemoteUuids.service);

  void _settingLine(String k) {
    if (numbers[k] case (final v, final lo, final hi, final rec, final off)) {
      say('setting $k $v min=$lo max=$hi rec=$rec off=${off ? 1 : 0}');
    } else {
      say('setting $k ${tags[k]} rec=${_tagDefaults[k]} tag=1');
    }
  }

  void _settings() {
    for (final k in [...numbers.keys, ...tags.keys]) {
      _settingLine(k);
    }
    say('setting-end ${numbers.length + tags.length}');
  }

  void _set(List<String> w) {
    if (w.length == 1) {
      _settings();
      say('ok set');
      return;
    }
    if (w[1] == 'defaults') {
      numbers.updateAll((k, v) => (v.$4, v.$2, v.$3, v.$4, v.$5));
      tags.updateAll((k, v) => _tagDefaults[k]!);
      say('ok set defaults');
      _settings();
      return;
    }
    final k = w[1];
    if (numbers[k] case (_, final lo, final hi, final rec, final off)) {
      final v = w[2] == 'default' ? rec : (w[2] == 'off' && off ? 0 : int.tryParse(w[2]));
      if (v == null || !((v == 0 && off) || (v >= lo && v <= hi))) {
        say('err set $k must be $lo-$hi${off ? ' (or 0 = off)' : ''}');
        return;
      }
      numbers[k] = (v, lo, hi, rec, off);
      say('ok set $k $v');
      if (k == 'sender_limit' && v == 0) say('log warning: sender_limit 0: no per-sender limit');
    } else if (tags.containsKey(k)) {
      tags[k] = w[2] == 'default' ? _tagDefaults[k]! : w[2];
      say('ok set $k ${tags[k]}');
    } else {
      say('err set unknown setting $k (type set for the list)');
      return;
    }
    _settingLine(k);
  }

  void say(String line) => push(RemoteUuids.output, utf8.encode(line));

  String _radioLine(String tag, String state) {
    final mt = tag == 'mt';
    final addr = mt ? mtAddr : mcAddr;
    final pin = (mt ? mtPin : mcPin) ? 'set' : 'none';
    final name = addr == '-' ? '-' : (mt ? 'Meshtastic_ab12' : (mode == 'mt-mt' ? 'Meshtastic_cd34' : 'MeshCore-Base'));
    final wait = state == 'pin' ? 1 : 0;
    return 'radio $tag ${state == 'pin' ? 'pairing' : state} addr=$addr pin=$pin name=$name pin_wait=$wait';
  }

  // The radio states a pairing walks through, ending as [pairOutcome] says.
  void _pair(String tag) {
    say(_radioLine(tag, 'searching'));
    say(_radioLine(tag, 'connecting'));
    say(_radioLine(tag, 'pairing'));
    switch (pairOutcome) {
      case FakePairOutcome.ready:
        say(_radioLine(tag, 'setup'));
        say(_radioLine(tag, 'ready'));
        if (tag == 'mc') mcState = 'ready';
      case FakePairOutcome.asksForPin:
        say(_radioLine(tag, 'pin'));
        say('pin-needed $tag');
      case FakePairOutcome.wrongPin:
        say('fail $tag wrong_pin pairing refused (wrong PIN, or the radio remembers an old pairing)');
        say(_radioLine(tag, 'waiting'));
    }
  }

  @override
  void onWrite(String c, Uint8List v) {
    if (!paired) throw StateError('insufficient authentication');
    final line = utf8.decode(v);
    commands.add(line);
    final w = line.split(' ');
    switch (w[0]) {
      case 'status':
        say(
          'hello meshbridge-ble proto=1 fw=0.1.0 hw=$chip${mode != null ? ' mode=$mode' : ''}'
          '${hasSettings ? ' set=1' : ''}',
        );
        say('radio mt ready addr=$mtAddr pin=${mtPin ? 'set' : 'none'} name=Meshtastic_ab12 pin_wait=0');
        say(_radioLine('mc', mcState));
        for (final p in pairs) {
          say('chan $p');
        }
        say('chan-end ${pairs.length}');
        if (screen != null) say('screen $screen');
        if (hasSettings) _settings();
        say('stats tomt=3 tomc=4 dropped=1 heap=200000 up=3700 pairing=0 boot=power_dip');
      case 'scan':
        say('scan started ${w[1]}s');
        say('found aa:bb:cc:dd:ee:01 mt -60 Meshtastic_ab12');
        say('found aa:bb:cc:dd:ee:02 mc -70 MeshCore-Base');
        if (mode == 'mt-mt') say('found aa:bb:cc:dd:ee:03 mt -65 Meshtastic_cd34');
        say('scan done');
      case 'radio':
        final addr = w[2] == 'none' ? '-' : w[2];
        if (w[1] == 'mt') {
          mtAddr = addr;
          mtPin = w.length > 3;
        } else {
          mcAddr = addr;
          mcPin = w.length > 3;
          mcState = addr == '-' ? 'off' : 'searching';
        }
        say('ok radio');
        say(_radioLine(w[1], addr == '-' ? 'off' : 'searching'));
      case 'pair':
        if ((w[1] == 'mt' ? mtAddr : mcAddr) == '-') {
          say('err pair choose the radio first (radio ${w[1]} <address>)');
          return;
        }
        say('ok pair');
        _pair(w[1]);
      case 'pin' when w[2] == 'none':
        if (w[1] == 'mt') mtPin = false;
        if (w[1] == 'mc') mcPin = false;
        say('ok pin');
      case 'pin':
        if (w[1] == 'mt') mtPin = true;
        if (w[1] == 'mc') mcPin = true;
        say('ok pin');
        pairOutcome = FakePairOutcome.ready;
        say(_radioLine(w[1], 'setup'));
        say(_radioLine(w[1], 'ready'));
        if (w[1] == 'mc') mcState = 'ready';
      case 'test':
        say('ok test mt=sent mtch=0 mc=${mcState == 'ready' ? 'sent' : 'not_ready'} mcch=0');
      case 'chan':
        if (w[1] == 'add') pairs.add('${w[2]} ${w[3]} ${w[4]}');
        say('ok chan');
        for (final p in pairs) {
          say('chan $p');
        }
        say('chan-end ${pairs.length}');
      case 'screen' when screen != null:
        if (line.contains('=6 ')) {
          say('err screen sda: GPIO 6 is used by the flash memory');
          return;
        }
        screen = w[1] == 'off' ? 'none' : '${w[2]} state=ok ${w.skip(3).join(' ')}';
        say('ok screen (restarting)');
        onWrite(c, Uint8List.fromList(utf8.encode('status'))); // back after the restart
      case 'set' when hasSettings:
        _set(w);
      case 'mode' when mode != null && w.length > 1:
        if (w[1] != mode) {
          // Like the firmware: forget the second radio, reset pairs, restart.
          mode = w[1];
          mcAddr = '-';
          mcPin = false;
          mcState = 'off';
          pairs
            ..clear()
            ..add('0 0 both');
        }
        say('ok mode $mode');
        onWrite(c, Uint8List.fromList(utf8.encode('status'))); // back after the restart
      default:
        say('err ${w[0]} unknown command (try help)');
    }
  }
}
