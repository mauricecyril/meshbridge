import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshbridge_mobile/src/ble/meshcore_link.dart';
import 'package:meshbridge_mobile/src/ble/meshtastic_link.dart';
import 'package:meshbridge_mobile/src/ble/radio_link.dart';
import 'package:meshbridge_mobile/src/core/bridge_core.dart';
import 'package:meshbridge_mobile/src/service/bridge_controller.dart';
import 'package:meshbridge_mobile/src/service/settings_store.dart';

import 'fake_radios.dart';

class MemoryStore extends SettingsStore {
  SavedRadio? mt, mc, mtb;
  BridgeConfig cfg;
  bool running = false;
  MemoryStore({this.mt, this.mc, this.mtb, this.cfg = const BridgeConfig()});
  @override
  Future<SavedRadio?> meshtasticB() async => mtb;
  @override
  Future<void> saveMeshtasticB(SavedRadio r) async => mtb = r;
  @override
  Future<SavedRadio?> meshtastic() async => mt;
  @override
  Future<SavedRadio?> meshcore() async => mc;
  @override
  Future<void> saveMeshtastic(SavedRadio r) async => mt = r;
  @override
  Future<void> saveMeshcore(SavedRadio r) async => mc = r;
  @override
  Future<BridgeConfig> config() async => cfg;
  @override
  Future<void> saveConfig(BridgeConfig c) async => cfg = c;
  @override
  Future<bool> wasRunning() async => running;
  @override
  Future<void> setRunning(bool v) async => running = v;
}

void main() {
  test('Meshtastic link: handshake, names, text and send', () {
    fakeAsync((fa) {
      final radio = FakeMeshtastic();
      final link = MeshtasticLink(ble: FakeBle({'mt': radio}), log: (_) {});
      final heard = <String>[];
      link.onText = (m, backlog) => heard.add('${m.text}|$backlog');
      link.start('mt');
      fa.flushMicrotasks();
      expect(link.state, LinkState.ready);
      expect(link.myNodeNum, 0x2222);
      expect(link.namesOf(0x1111), ('ABCD', 'Alpha Bravo'));

      radio.hear('hello');
      final old = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 3600;
      radio.hear('stale', rxTime: old);
      fa.flushMicrotasks();
      expect(heard, ['hello|false', 'stale|true']);

      link.send(1, 'out');
      fa.flushMicrotasks();
      expect(radio.sent, [(1, 'out')]);

      link.stop();
      fa.flushMicrotasks();
      expect(fa.pendingTimers, isEmpty, reason: 'no timers left after stop');
      expect(radio.hasListeners, isFalse, reason: 'no subscriptions left after stop');
    });
  });

  test('MeshCore link: handshake, backlog flag, live push, send', () {
    fakeAsync((fa) {
      final radio = FakeMeshCore()..hear('Old: queued', notify: false);
      final link = MeshCoreLink(ble: FakeBle({'mc': radio}), log: (_) {});
      final heard = <String>[];
      link.onChannelMessage = (m, backlog) => heard.add('${m.text}|$backlog');
      link.start('mc');
      fa.flushMicrotasks();
      expect(link.state, LinkState.ready);
      expect(link.selfName, 'BridgeMC');
      expect(heard, ['Old: queued|true']);

      radio.hear('Alice: live');
      fa.flushMicrotasks();
      expect(heard.last, 'Alice: live|false');

      link.send(2, 'hi');
      fa.flushMicrotasks();
      expect(radio.sent, [(2, 'hi')]);

      link.stop();
      fa.flushMicrotasks();
      expect(fa.pendingTimers, isEmpty);
      expect(radio.hasListeners, isFalse);
    });
  });

  test('reconnects with backoff after the radio drops out', () {
    fakeAsync((fa) {
      final radio = FakeMeshCore();
      final link = MeshCoreLink(ble: FakeBle({'mc': radio}), log: (_) {});
      link.start('mc');
      fa.flushMicrotasks();
      expect(radio.connects, 1);

      radio.refuseConnect = true;
      radio.drop();
      fa.flushMicrotasks();
      expect(link.state, LinkState.retrying);
      fa.elapse(const Duration(seconds: 5)); // first retry (2-4 s) fails
      expect(link.state, LinkState.retrying);
      radio.refuseConnect = false;
      fa.elapse(const Duration(seconds: 70)); // backoff never exceeds ~62 s
      expect(link.state, LinkState.ready);
      expect(radio.connects, 2);

      link.stop();
      fa.flushMicrotasks();
      expect(fa.pendingTimers, isEmpty);
    });
  });

  test('a radio that stops answering triggers a reconnect', () {
    fakeAsync((fa) {
      final radio = FakeMeshCore();
      final link = MeshCoreLink(ble: FakeBle({'mc': radio}), log: (_) {});
      link.start('mc');
      fa.flushMicrotasks();
      radio.silent = true;
      fa.elapse(const Duration(seconds: 66)); // periodic sync times out after 5 s
      expect(link.state, isNot(LinkState.ready));
      radio.silent = false;
      fa.elapse(const Duration(seconds: 70));
      expect(link.state, LinkState.ready);
      link.stop();
      fa.flushMicrotasks();
    });
  });

  test('controller relays both ways end to end and never loops', () {
    fakeAsync((fa) {
      final mt = FakeMeshtastic();
      final mc = FakeMeshCore();
      final store = MemoryStore(mt: const SavedRadio('mt', 'T'), mc: const SavedRadio('mc', 'C'));
      final c = BridgeController(ble: FakeBle({'mt': mt, 'mc': mc}), store: store, usePlatform: false);
      c.init();
      fa.flushMicrotasks();
      c.start();
      fa.flushMicrotasks();
      expect(c.meshtastic.isReady && c.meshcore.isReady, isTrue);

      mc.hear('Alice: hello');
      fa.elapse(const Duration(seconds: 1));
      expect(mt.sent, [(0, '[MC] Alice: hello')]);

      mt.hear('hi back');
      fa.elapse(const Duration(seconds: 1));
      expect(mc.sent, [(0, '[MT] ABCD: hi back')]);

      // Another bridge (or an echo) repeating our relayed text is not relayed again.
      mt.hear('[MC] Alice: hello', from: 0x5555);
      mc.hear('Someone: [MT] ABCD: hi back');
      // Our own radios' messages are ignored.
      mc.hear('BridgeMC: from myself');
      mt.hear('from my node', from: 0x2222);
      // DMs to the bridge node stay private, on both radios.
      mt.hear('secret', to: 0x2222);
      mc.hearDirect('private note');
      fa.elapse(const Duration(seconds: 10));
      expect(mt.sent.length, 1);
      expect(mc.sent.length, 1);
      expect(c.dropped, 4);

      // Paced: two quick messages to MeshCore go out >= 3 s apart.
      mt.hear('one');
      mt.hear('two');
      fa.elapse(const Duration(seconds: 1));
      expect(mc.sent.length, 2);
      fa.elapse(const Duration(seconds: 3));
      expect(mc.sent.length, 3);

      c.stop();
      fa.flushMicrotasks();
      expect(store.running, isFalse);
      expect(fa.pendingTimers, isEmpty, reason: 'stop() must release every timer');
      expect(mt.hasListeners || mc.hasListeners, isFalse, reason: 'stop() must cancel every subscription');
      c.dispose();
    });
  });

  test('Meshtastic-to-Meshtastic: relays A <-> B with side tags, never loops', () {
    fakeAsync((fa) {
      // Radio A (e.g. LongFast) and radio B (e.g. LongTurbo), each with its own node list.
      final a = FakeMeshtastic(nodeNum: 0x2222, nodes: const {0x1111: ('ABCD', 'Alpha Bravo')});
      final b = FakeMeshtastic(nodeNum: 0x3333, nodes: const {0x4444: ('WXYZ', 'Whiskey')});
      final mc = FakeMeshCore();
      final store = MemoryStore(
        mt: const SavedRadio('a', 'A'),
        mc: const SavedRadio('mc', 'C'),
        mtb: const SavedRadio('b', 'B'),
        cfg: const BridgeConfig(mode: BridgeMode.meshtasticMeshtastic),
      );
      final c = BridgeController(ble: FakeBle({'a': a, 'b': b, 'mc': mc}), store: store, usePlatform: false);
      c.init();
      fa.flushMicrotasks();
      expect(c.otherRadio?.id, 'b');
      c.start();
      fa.flushMicrotasks();
      expect(c.meshtastic.isReady && c.meshtasticB.isReady, isTrue);
      expect(mc.connects, 0, reason: 'no MeshCore radio in this mode');
      expect(c.statusLine, 'Meshtastic A connected · Meshtastic B connected');

      a.hear('hello from LongFast', from: 0x1111);
      fa.elapse(const Duration(seconds: 1));
      expect(b.sent, [(0, '[MTA] ABCD: hello from LongFast')]);
      b.hear('hi from LongTurbo', from: 0x4444);
      fa.elapse(const Duration(seconds: 1));
      expect(a.sent, [(0, '[MTB] WXYZ: hi from LongTurbo')]);

      // Our relays heard back, by either radio, and our radios' own packets: dropped.
      b.hear('[MTA] ABCD: hello from LongFast', from: 0x9999);
      a.hear('[MTB] WXYZ: hi from LongTurbo', from: 0x9999);
      a.hear('relay echo', from: 0x3333); // radio B's node heard on A's mesh
      b.hear('relay echo', from: 0x2222);
      // The same node heard on both meshes (where they overlap): relayed once.
      a.hear('overlap', from: 0x1111);
      fa.elapse(const Duration(seconds: 3));
      b.hear('overlap', from: 0x1111);
      // DMs stay private.
      a.hear('secret', to: 0x2222);
      fa.elapse(const Duration(seconds: 10));
      expect(b.sent.map((e) => e.$2), ['[MTA] ABCD: hello from LongFast', '[MTA] ABCD: overlap']);
      expect(a.sent.length, 1);
      expect(c.relayedToMeshtastic, 1);
      expect(c.relayedToMeshcore, 2); // "to radio B" in this mode

      c.stop();
      fa.flushMicrotasks();
      expect(fa.pendingTimers, isEmpty, reason: 'stop() must release every timer');
      c.dispose();
    });
  });

  test('switching mode resets the channel pairs and needs radio B', () {
    fakeAsync((fa) {
      final store = MemoryStore(mt: const SavedRadio('a', 'A'), mc: const SavedRadio('mc', 'C'));
      final c = BridgeController(ble: FakeBle({}), store: store, usePlatform: false);
      c.init();
      fa.flushMicrotasks();
      c.updateConfig(c.config.copyWith(channels: const [ChannelPair(meshcore: 12, meshtastic: 1)]));
      c.setMode(BridgeMode.meshtasticMeshtastic);
      fa.flushMicrotasks();
      expect(store.cfg.mode, BridgeMode.meshtasticMeshtastic);
      expect(store.cfg.channels, const [ChannelPair(meshcore: 0, meshtastic: 0)]);
      String? err;
      c.start().then((e) => err = e);
      fa.flushMicrotasks();
      expect(err, 'Choose both radios first.');
      c.setMeshtasticBRadio(const SavedRadio('a', 'A'));
      c.start().then((e) => err = e);
      fa.flushMicrotasks();
      expect(err, 'The two radios must be different devices.');
      c.dispose();
    });
  });

  test('double-tapping Start creates only one connection per radio', () {
    fakeAsync((fa) {
      final mt = FakeMeshtastic();
      final mc = FakeMeshCore();
      final store = MemoryStore(mt: const SavedRadio('mt', 'T'), mc: const SavedRadio('mc', 'C'));
      final c = BridgeController(ble: FakeBle({'mt': mt, 'mc': mc}), store: store, usePlatform: false);
      c.init();
      fa.flushMicrotasks();
      c.start();
      c.start();
      fa.flushMicrotasks();
      expect(mt.connects, 1);
      expect(mc.connects, 1);
      c.stop();
      fa.flushMicrotasks();
      expect(fa.pendingTimers, isEmpty);
      c.dispose();
    });
  });

  test('soak: thousands of messages keep memory bounded', () {
    fakeAsync((fa) {
      final mt = FakeMeshtastic();
      final mc = FakeMeshCore();
      final store = MemoryStore(mt: const SavedRadio('mt', 'T'), mc: const SavedRadio('mc', 'C'));
      final c = BridgeController(ble: FakeBle({'mt': mt, 'mc': mc}), store: store, usePlatform: false);
      c.init();
      fa.flushMicrotasks();
      c.start();
      fa.flushMicrotasks();
      for (var i = 0; i < 3000; i++) {
        mc.hear('User${i % 500}: message number $i');
        mt.hear('flood $i', from: 0x10000 + i);
        if (i % 50 == 0) fa.elapse(const Duration(seconds: 1));
      }
      fa.elapse(const Duration(minutes: 30));
      expect(c.logNewestFirst.length, lessThanOrEqualTo(300));
      expect(mt.fromRadio, isEmpty);
      c.stop();
      fa.flushMicrotasks();
      expect(fa.pendingTimers, isEmpty);
      c.dispose();
    });
  });
}
