// Tests for the bridge board (ESP32 / nRF52840) remote control: the text protocol parser, the
// command builders' input checks, and the link + controller against a fake
// bridge.

import 'dart:convert';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshbridge_mobile/src/ble/radio_link.dart';
import 'package:meshbridge_mobile/src/core/bridge_core.dart';
import 'package:meshbridge_mobile/src/core/remote_proto.dart';
import 'package:meshbridge_mobile/src/service/remote_controller.dart';
import 'package:meshbridge_mobile/src/service/settings_store.dart';
import 'package:meshbridge_mobile/src/ui/remote_bridge_page.dart';
import 'package:meshbridge_mobile/src/ui/remote_setup_wizard.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_radios.dart';

class _Store extends SettingsStore {
  SavedRadio? bridge;
  _Store([this.bridge]);
  @override
  Future<SavedRadio?> remoteBridge() async => bridge;
  @override
  Future<void> saveRemoteBridge(SavedRadio r) async => bridge = r;
}

String _s(Uint8List b) => utf8.decode(b);

void main() {
  group('parseRemoteLine', () {
    test('hello, radio, chan, stats', () {
      final h = parseRemoteLine('hello meshbridge-ble proto=1 fw=0.1.0') as RemoteHello;
      expect((h.protocol, h.firmware), (1, '0.1.0'));
      expect((h.chip, h.chipLabel), (null, null), reason: 'older firmware does not name its chip');
      for (final (hw, label) in [
        ('nrf52840', 'nRF52840'),
        ('esp32s3', 'ESP32-S3'),
        ('esp32', 'ESP32'),
        ('esp32c6', 'ESP32-C6'),
      ]) {
        final x = parseRemoteLine('hello meshbridge-ble proto=1 fw=0.1.0 hw=$hw') as RemoteHello;
        expect((x.chip, x.chipLabel), (hw, label));
      }

      final r = parseRemoteLine(
        'radio mt pairing addr=AA:BB:CC:DD:EE:FF pin=set name=Meshtastic_ab12 pin_wait=1',
      ) as RemoteRadioLine;
      expect(r.status.radio, RemoteRadioId.meshtastic);
      expect(r.status.state, RemoteRadioState.pairing);
      expect(r.status.address, 'aa:bb:cc:dd:ee:ff');
      expect(r.status.hasPin, isTrue);
      expect(r.status.name, 'Meshtastic_ab12');
      expect(r.status.waitingForPin, isTrue);

      final off = parseRemoteLine('radio mc off addr=- pin=none name=- pin_wait=0') as RemoteRadioLine;
      expect((off.status.address, off.status.name, off.status.hasPin), (null, null, false));

      final c = parseRemoteLine('chan 1 2 mc2mt') as RemoteChan;
      expect(c.pair, const ChannelPair(meshcore: 1, meshtastic: 2, direction: Direction.mcToMt));
      expect((parseRemoteLine('chan-end 3') as RemoteChanEnd).count, 3);

      final s = parseRemoteLine('stats tomt=3 tomc=4 dropped=1 heap=200000 up=3700 pairing=1') as RemoteStats;
      expect((s.toMeshtastic, s.toMeshcore, s.dropped, s.uptimeSeconds, s.pairingOpen), (3, 4, 1, 3700, true));
      expect(s.bootReason, isNull, reason: 'older firmware sends no boot reason');
      expect(s.bootReasonText, isNull);
      for (final w in [
        'power_on',
        'power_dip',
        'watchdog',
        'crash',
        'restart',
        'recovery',
        'low_memory',
        'reset_button',
        'software_reset',
        'new_word',
      ]) {
        final b = parseRemoteLine('stats tomt=0 tomc=0 dropped=0 heap=1 up=1 pairing=0 boot=$w') as RemoteStats;
        expect((b.bootReason, b.bootReasonText!.isNotEmpty), (w, true));
      }
    });

    test('scan, pin request, ok and errors', () {
      final f = parseRemoteLine('found AA:BB:CC:DD:EE:01 mc -71 MeshCore-Base') as RemoteFoundLine;
      expect(
        (f.found.address, f.found.kind, f.found.rssi, f.found.name),
        ('aa:bb:cc:dd:ee:01', RemoteRadioId.meshcore, -71, 'MeshCore-Base'),
      );
      expect(parseRemoteLine('scan started 10s'), isA<RemoteScanStarted>());
      expect(parseRemoteLine('scan done'), isA<RemoteScanDone>());
      expect((parseRemoteLine('pin-needed mc') as RemotePinNeeded).radio, RemoteRadioId.meshcore);
      expect((parseRemoteLine('ok chan') as RemoteOk).command, 'chan');
      final e = parseRemoteLine('err radio PIN must be 6 digits') as RemoteError;
      expect((e.command, e.message), ('radio', 'PIN must be 6 digits'));
      expect((parseRemoteLine('log MC ch0 -> MT ch0 (12 bytes)') as RemoteLog).text, 'MC ch0 -> MT ch0 (12 bytes)');
    });

    test('pairing failures and test results', () {
      final f = parseRemoteLine('fail mc wrong_pin pairing refused (wrong PIN)') as RemoteFailure;
      expect((f.radio, f.code, f.text), (RemoteRadioId.meshcore, 'wrong_pin', 'pairing refused (wrong PIN)'));
      final ok = parseRemoteLine('ok test mt=sent mtch=0 mc=not_ready mcch=2') as RemoteOk;
      expect((ok.command, ok.details['mt'], ok.details['mc'], ok.details['mcch']), ('test', 'sent', 'not_ready', '2'));
      expect((parseRemoteLine('ok pair') as RemoteOk).details, isEmpty);
      // A fail line for an unknown radio is kept as a log line, never thrown.
      expect(parseRemoteLine('fail xx wrong_pin nope'), isNot(isA<RemoteFailure>()));
    });

    test('every failure code has plain-language help', () {
      for (final code in [
        'not_found',
        'connect_failed',
        'pair_failed',
        'wrong_pin',
        'pin_timeout',
        'wrong_firmware',
        'timeout',
        'link_lost',
        'rebooted',
        'silent',
        'something_new',
      ]) {
        for (final r in RemoteRadioId.values) {
          final h = FailureHelp.forCode(code, r);
          expect(h.title, isNotEmpty, reason: code);
          expect(h.advice, isNotEmpty, reason: code);
          expect(h.title, isNot(contains('_')), reason: 'no raw codes on screen: $code');
        }
      }
      expect(FailureHelp.forCode('wrong_pin', RemoteRadioId.meshtastic).aboutPin, isTrue);
      expect(FailureHelp.forCode('not_found', RemoteRadioId.meshcore).aboutPin, isFalse);
    });

    test('bad or unknown input never throws and is kept as a log line', () {
      for (final bad in [
        'radio xx ready',
        'chan 99 0 both', // out of range
        'chan a b c',
        'found not-an-address mt -1 x',
        'pin-needed zz',
        'something new',
        '',
      ]) {
        expect(parseRemoteLine(bad), isA<RemoteLog>(), reason: bad);
      }
      // Control and bidi characters are removed before parsing.
      final line = decodeRemoteLine(Uint8List.fromList(utf8.encode('log hi\u202E\u0007 there\n')));
      expect(line, 'log hi there');
    });
  });

  group('Meshtastic-to-Meshtastic mode', () {
    test('hello carries the mode; older firmware has none', () {
      expect(
        (parseRemoteLine('hello meshbridge-ble proto=1 fw=0.3.0 mode=mt-mt') as RemoteHello).mode,
        BridgeMode.meshtasticMeshtastic,
      );
      expect(
        (parseRemoteLine('hello meshbridge-ble proto=1 fw=0.3.0 mode=mc-mt') as RemoteHello).mode,
        BridgeMode.meshcoreMeshtastic,
      );
      expect((parseRemoteLine('hello meshbridge-ble proto=1 fw=0.2.0') as RemoteHello).mode, isNull);
      expect((parseRemoteLine('hello meshbridge-ble proto=1 fw=0.3.0 mode=bogus') as RemoteHello).mode, isNull);
    });

    test('slot names, commands and help follow the mode', () {
      const two = BridgeMode.meshtasticMeshtastic;
      expect(RemoteRadioId.meshcore.labelIn(two), 'Meshtastic B');
      expect(RemoteRadioId.meshtastic.labelIn(two), 'Meshtastic A');
      expect(RemoteRadioId.meshcore.labelIn(BridgeMode.meshcoreMeshtastic), 'MeshCore');
      expect(utf8.decode(RemoteCommand.setMode(two)), 'mode mt-mt');
      final help = FailureHelp.forCode('wrong_firmware', RemoteRadioId.meshcore, two);
      expect(help.title, contains('Meshtastic B'));
      expect(help.advice, contains('Meshtastic firmware'));
      expect(FailureHelp.forCode('not_found', RemoteRadioId.meshcore, two).advice, contains('Wi-Fi is off'));
    });
  });

  group('RemoteCommand', () {
    test('builds the documented command lines', () {
      expect(_s(RemoteCommand.status()), 'status');
      expect(_s(RemoteCommand.scan()), 'scan 10');
      expect(
        _s(RemoteCommand.setRadio(RemoteRadioId.meshtastic, 'AA:BB:CC:DD:EE:FF', pin: '123456')),
        'radio mt aa:bb:cc:dd:ee:ff 123456',
      );
      expect(_s(RemoteCommand.setRadio(RemoteRadioId.meshcore, 'aa:bb:cc:dd:ee:ff')), 'radio mc aa:bb:cc:dd:ee:ff');
      expect(_s(RemoteCommand.forgetRadio(RemoteRadioId.meshcore)), 'radio mc none');
      expect(_s(RemoteCommand.setPin(RemoteRadioId.meshcore, '000123')), 'pin mc 000123');
      expect(_s(RemoteCommand.clearPin(RemoteRadioId.meshtastic)), 'pin mt none');
      expect(
        _s(RemoteCommand.addPair(const ChannelPair(meshcore: 3, meshtastic: 1, direction: Direction.mtToMc))),
        'chan add 3 1 mt2mc',
      );
      expect(_s(RemoteCommand.removePair(const ChannelPair(meshcore: 3, meshtastic: 1))), 'chan del 3 1');
      expect(_s(RemoteCommand.reconnect(RemoteRadioId.meshtastic)), 'reconnect mt');
      expect(_s(RemoteCommand.openPairing()), 'pairing');
    });

    test('rejects input that could inject extra words', () {
      expect(
        () => RemoteCommand.setRadio(RemoteRadioId.meshtastic, 'aa:bb:cc:dd:ee:ff factory-reset'),
        throwsArgumentError,
      );
      expect(
        () => RemoteCommand.setRadio(RemoteRadioId.meshtastic, 'aa:bb:cc:dd:ee:ff', pin: '12 34'),
        throwsArgumentError,
      );
      expect(() => RemoteCommand.setPin(RemoteRadioId.meshtastic, '12345'), throwsArgumentError);
      expect(() => RemoteCommand.setPin(RemoteRadioId.meshtastic, '1234567'), throwsArgumentError);
      expect(() => RemoteCommand.scan(seconds: 0), throwsArgumentError);
      expect(isValidAddress('00:00:00:00:00:00'), isFalse);
    });
  });

  group('RemoteController pairing', () {
    late FakeEsp32Bridge esp;
    late RemoteController c;
    void start(FakeAsync fa) {
      esp = FakeEsp32Bridge();
      c = RemoteController(ble: FakeBle({'esp': esp}), store: _Store(const SavedRadio('esp', '')), usePlatform: false);
      c.init();
      fa.flushMicrotasks();
      c.connect();
      fa.flushMicrotasks();
    }

    void stop(FakeAsync fa) {
      c.dispose();
      fa.flushMicrotasks();
    }

    test('pairRadio chooses the radio, then starts pairing on the bridge', () {
      fakeAsync((fa) {
        start(fa);
        c.pairRadio(RemoteRadioId.meshcore, 'aa:bb:cc:dd:ee:02', pin: '123456');
        fa.flushMicrotasks();
        expect(esp.commands.sublist(esp.commands.length - 2), ['radio mc aa:bb:cc:dd:ee:02 123456', 'pair mc']);
        final mc = c.radios[RemoteRadioId.meshcore]!;
        expect((mc.state, mc.hasPin, mc.name), (RemoteRadioState.ready, true, 'MeshCore-Base'));
        expect(c.lastFailure, isEmpty);
        stop(fa);
      });
    });

    test('a refused pairing gives a failure to show; Try again clears it', () {
      fakeAsync((fa) {
        start(fa);
        esp.pairOutcome = FakePairOutcome.wrongPin;
        c.pairRadio(RemoteRadioId.meshcore, 'aa:bb:cc:dd:ee:02', pin: '111111');
        fa.flushMicrotasks();
        final f = c.lastFailure[RemoteRadioId.meshcore]!;
        expect(f.code, 'wrong_pin');
        expect(c.radios[RemoteRadioId.meshcore]!.state, RemoteRadioState.waiting);
        expect(c.logNewestFirst.map((e) => e.text), contains(contains('refused to pair')));

        esp.pairOutcome = FakePairOutcome.ready;
        c.repair(RemoteRadioId.meshcore);
        fa.flushMicrotasks();
        expect(esp.commands.last, 'pair mc');
        expect(c.radios[RemoteRadioId.meshcore]!.state, RemoteRadioState.ready);
        expect(c.lastFailure, isEmpty);
        stop(fa);
      });
    });

    test('a radio that shows its PIN raises a prompt during pairing', () {
      fakeAsync((fa) {
        start(fa);
        esp.pairOutcome = FakePairOutcome.asksForPin;
        c.pairRadio(RemoteRadioId.meshcore, 'aa:bb:cc:dd:ee:02');
        fa.flushMicrotasks();
        expect(esp.commands.contains('radio mc aa:bb:cc:dd:ee:02'), isTrue, reason: 'no PIN sent ahead');
        expect(c.pinRequest, RemoteRadioId.meshcore);
        expect(c.radios[RemoteRadioId.meshcore]!.waitingForPin, isTrue);
        c.setPin(RemoteRadioId.meshcore, '987654');
        fa.flushMicrotasks();
        expect(esp.commands.last, 'pin mc 987654');
        expect(c.radios[RemoteRadioId.meshcore]!.state, RemoteRadioState.ready);
        stop(fa);
      });
    });

    test('choosing "PIN on screen" removes a PIN stored earlier, so the bridge asks', () {
      fakeAsync((fa) {
        start(fa);
        c.pairRadio(RemoteRadioId.meshcore, 'aa:bb:cc:dd:ee:02', pin: '123456');
        fa.flushMicrotasks();
        c.pairRadio(RemoteRadioId.meshcore, 'aa:bb:cc:dd:ee:02');
        fa.flushMicrotasks();
        expect(esp.commands.sublist(esp.commands.length - 3), [
          'radio mc aa:bb:cc:dd:ee:02',
          'pin mc none',
          'pair mc',
        ]);
        stop(fa);
      });
    });

    test('a PIN typed after the radio stopped waiting is not sent', () {
      fakeAsync((fa) {
        start(fa);
        // What Android delivers in one go when the app comes back to the front.
        esp.say('pin-needed mc');
        esp.say('fail mc pin_timeout no PIN entered in time');
        fa.flushMicrotasks();
        expect(c.pinRequest, isNull);
        expect(c.isAwaitingPin(RemoteRadioId.meshcore), isFalse);
        final before = esp.commands.length;
        c.answerPin(RemoteRadioId.meshcore, '987654');
        fa.flushMicrotasks();
        expect(esp.commands.length, before);
        expect(c.lastError, contains('Too late'));

        // The next try asks again, and that answer goes through.
        esp.say('pin-needed mc');
        fa.flushMicrotasks();
        c.answerPin(RemoteRadioId.meshcore, '111222');
        fa.flushMicrotasks();
        expect(esp.commands.last, 'pin mc 111222');
        stop(fa);
      });
    });

    test('Pair now before choosing a radio reports a plain error', () {
      fakeAsync((fa) {
        start(fa);
        c.repair(RemoteRadioId.meshcore);
        fa.flushMicrotasks();
        expect(c.lastError, contains('choose the radio first'));
        stop(fa);
      });
    });

    test('the test message reports where it was sent', () {
      fakeAsync((fa) {
        start(fa);
        c.sendTest();
        fa.flushMicrotasks();
        expect(esp.commands.last, 'test');
        expect(c.testResult, (meshtastic: true, meshcore: false, mtChannel: 0, mcChannel: 0));
        stop(fa);
      });
    });
  });

  group('RemoteController', () {
    test('pairs, loads status, scans, chooses a radio and edits pairs', () {
      fakeAsync((fa) {
        final esp = FakeEsp32Bridge();
        final c = RemoteController(
          ble: FakeBle({'esp': esp}),
          store: _Store(const SavedRadio('esp', 'MeshBridge-AB12')),
          usePlatform: false,
        );
        c.init();
        fa.flushMicrotasks();
        c.connect();
        fa.flushMicrotasks();
        expect(esp.paired, isTrue);
        expect(c.connected, isTrue);
        expect(c.hello?.firmware, '0.1.0');
        expect(c.radios[RemoteRadioId.meshtastic]!.state, RemoteRadioState.ready);
        expect(c.radios[RemoteRadioId.meshcore]!.state, RemoteRadioState.off);
        expect(c.pairs, [const ChannelPair(meshcore: 0, meshtastic: 0)]);
        expect(c.stats?.toMeshcore, 4);
        expect(c.stats?.bootReason, 'power_dip');
        expect(c.stats?.bootReasonText, 'its power supply dipped');

        c.scan();
        fa.flushMicrotasks();
        expect(c.scanning, isFalse);
        expect(c.found.keys, ['aa:bb:cc:dd:ee:01', 'aa:bb:cc:dd:ee:02']);

        c.chooseRadio(RemoteRadioId.meshtastic, 'aa:bb:cc:dd:ee:01', pin: '123456');
        fa.flushMicrotasks();
        expect(esp.commands.last, 'radio mt aa:bb:cc:dd:ee:01 123456');
        final mt = c.radios[RemoteRadioId.meshtastic]!;
        expect((mt.address, mt.hasPin, mt.state), ('aa:bb:cc:dd:ee:01', true, RemoteRadioState.searching));

        c.addPair(const ChannelPair(meshcore: 1, meshtastic: 2, direction: Direction.mcToMt));
        fa.flushMicrotasks();
        expect(c.pairs.length, 2);
        expect(c.pairs.last.direction, Direction.mcToMt);

        // An unknown command is reported as an error for the screen.
        c.link.send(Uint8List.fromList(utf8.encode('bogus')));
        fa.flushMicrotasks();
        expect(c.lastError, 'unknown command (try help)');

        c.disconnect();
        fa.flushMicrotasks();
        expect(c.connected, isFalse);
        expect(esp.hasListeners, isFalse, reason: 'no subscriptions left after disconnect');
        expect(fa.pendingTimers, isEmpty);
        c.dispose();
      });
    });

    test('a radio asking for its PIN raises a prompt; answering sends it', () {
      fakeAsync((fa) {
        final esp = FakeEsp32Bridge();
        final c = RemoteController(ble: FakeBle({'esp': esp}), store: _Store(), usePlatform: false);
        c.chooseBridge(const SavedRadio('esp', ''));
        fa.flushMicrotasks();
        c.connect();
        fa.flushMicrotasks();
        esp.say('pin-needed mt');
        fa.flushMicrotasks();
        expect(c.pinRequest, RemoteRadioId.meshtastic);
        c.setPin(RemoteRadioId.meshtastic, '654321');
        fa.flushMicrotasks();
        expect(c.pinRequest, isNull);
        expect(esp.commands.last, 'pin mt 654321');
        c.dispose();
        fa.flushMicrotasks();
      });
    });

    test('failed pairing stops instead of prompting again and again', () {
      fakeAsync((fa) {
        final esp = FakeEsp32Bridge()..refusePairing = true;
        final c = RemoteController(
          ble: FakeBle({'esp': esp}),
          store: _Store(const SavedRadio('esp', '')),
          usePlatform: false,
        );
        c.init();
        fa.flushMicrotasks();
        c.connect();
        fa.flushMicrotasks();
        fa.elapse(const Duration(minutes: 5));
        expect(c.link.state, LinkState.idle);
        expect(c.link.pairingError, isNotNull);
        expect(esp.connects, 1, reason: 'no automatic retries');
        expect(fa.pendingTimers, isEmpty);
        c.dispose();
      });
    });

    test('reconnects after the bridge reboots', () {
      fakeAsync((fa) {
        final esp = FakeEsp32Bridge();
        final c = RemoteController(
          ble: FakeBle({'esp': esp}),
          store: _Store(const SavedRadio('esp', '')),
          usePlatform: false,
        );
        c.init();
        fa.flushMicrotasks();
        c.connect();
        fa.flushMicrotasks();
        expect(c.connected, isTrue);
        esp.drop();
        fa.flushMicrotasks();
        expect(c.link.state, LinkState.retrying);
        fa.elapse(const Duration(seconds: 5));
        expect(c.connected, isTrue);
        expect(esp.connects, 2);
        c.dispose();
        fa.flushMicrotasks();
      });
    });
  });

  testWidgets('Bridge board screen shows radios, pairs and a PIN prompt', (tester) async {
    final esp = FakeEsp32Bridge();
    final c = RemoteController(
      ble: FakeBle({'esp': esp}),
      store: _Store(const SavedRadio('esp', 'MeshBridge-AB12')),
      usePlatform: false,
    );
    await c.init();
    tester.view.physicalSize = const Size(1080, 3200);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: RemoteBridgePage(controller: c)));
    expect(find.text('Guided setup'), findsOneWidget);
    expect(find.text('MeshBridge-AB12'), findsOneWidget);
    await c.connect();
    await tester.pump();
    await tester.pump();
    expect(find.text('Meshtastic radio'), findsOneWidget);
    expect(find.textContaining('MeshCore 0'), findsOneWidget);
    esp.say('pin-needed mc');
    await tester.pump();
    await tester.pump();
    expect(find.text('MeshCore radio PIN needed'), findsOneWidget);
    // The radio gives up: the prompt closes; its next try opens a new one.
    esp.say('fail mc pin_timeout no PIN entered in time');
    await tester.pump();
    await tester.pump();
    expect(find.text('MeshCore radio PIN needed'), findsNothing);
    esp.say('pin-needed mc');
    await tester.pump();
    await tester.pump();
    expect(find.text('MeshCore radio PIN needed'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '123456');
    await tester.pump();
    await tester.tap(find.text('OK'));
    await tester.pump();
    await tester.pump();
    expect(esp.commands.last, 'pin mc 123456');
    await c.disconnect();
    c.dispose();
  });

  testWidgets('guided setup walks from the bridge to a test message', (tester) async {
    final esp = FakeEsp32Bridge();
    final c = RemoteController(
      ble: FakeBle({'esp': esp}),
      store: _Store(const SavedRadio('esp', 'MeshBridge-AB12')),
      usePlatform: false,
    );
    await c.init();
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: RemoteSetupWizard(controller: c)));
    Future<void> settle() async {
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
    }

    Future<void> tapText(String t) async {
      await tester.ensureVisible(find.text(t).last);
      await tester.tap(find.text(t).last);
      await settle();
    }

    expect(find.text('Before you start'), findsOneWidget);
    await tapText('Start');

    // Step 2: the bridge. Next stays off until the phone is connected.
    expect(find.text('Connect to the bridge'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Next')).onPressed, isNull);
    await c.connect();
    await settle();
    await tapText('Next');

    // Step 3: what to bridge. This (older) firmware has no modes: just go on.
    expect(find.text('What do you want to bridge?'), findsOneWidget);
    expect(find.textContaining('bridges MeshCore and Meshtastic only'), findsOneWidget);
    await tapText('Next');

    // Step 4: Meshtastic. The bridge scans; tap the radio, then Pair.
    expect(find.text('Pair the Meshtastic radio'), findsOneWidget);
    expect(esp.commands, contains('scan 10'));
    await tapText('Meshtastic_ab12');
    await tapText('Pair with Meshtastic_ab12');
    expect(esp.commands.sublist(esp.commands.length - 2), ['radio mt aa:bb:cc:dd:ee:01 123456', 'pair mt']);
    expect(find.textContaining('Paired.'), findsOneWidget);
    await tapText('Next');

    // Step 4: MeshCore. The first try uses a wrong PIN.
    expect(find.text('Pair the MeshCore radio'), findsOneWidget);
    esp.pairOutcome = FakePairOutcome.wrongPin;
    await tapText('MeshCore-Base');
    await tapText('Pair with MeshCore-Base');
    expect(find.text('The MeshCore radio refused to pair'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    await tapText('Change PIN');
    await tester.enterText(find.byType(TextField), '222222');
    await settle();
    esp.pairOutcome = FakePairOutcome.ready;
    await tapText('Pair with MeshCore-Base');
    expect(esp.commands.sublist(esp.commands.length - 2), ['radio mc aa:bb:cc:dd:ee:02 222222', 'pair mc']);
    expect(find.text('The MeshCore radio refused to pair'), findsNothing);
    await tapText('Next');

    // Step 5: channels (the fake bridge already has Public <-> primary).
    expect(find.textContaining('MeshCore 0'), findsWidgets);
    await tapText('Next');

    // Step 6: test message.
    await tapText('Send test message');
    expect(esp.commands.last, 'test');
    expect(find.text('Sent into Meshtastic channel 0'), findsOneWidget);
    expect(find.text('Sent into MeshCore channel 0'), findsOneWidget);
    await tapText('Next');
    expect(find.text('Finish'), findsOneWidget);

    await c.disconnect();
    c.dispose();
  });

  testWidgets('guided setup can bridge two Meshtastic radios (e.g. LongFast and LongTurbo)', (tester) async {
    final esp = FakeEsp32Bridge()..mode = 'mc-mt';
    final c = RemoteController(
      ble: FakeBle({'esp': esp}),
      store: _Store(const SavedRadio('esp', 'MeshBridge-AB12')),
      usePlatform: false,
    );
    await c.init();
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: RemoteSetupWizard(controller: c)));
    Future<void> settle() async {
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
    }

    Future<void> tapText(String t) async {
      await tester.ensureVisible(find.text(t).last);
      await tester.tap(find.text(t).last);
      await settle();
    }

    await tapText('Start');
    await c.connect();
    await settle();
    await tapText('Next');

    // Step 3: switch to Meshtastic <-> Meshtastic. No second radio yet, so no confirmation.
    expect(find.text('What do you want to bridge?'), findsOneWidget);
    expect(c.supportsModes, isTrue);
    await tapText('Meshtastic ⇄ Meshtastic');
    expect(esp.commands, contains('mode mt-mt'));
    expect(c.mode, BridgeMode.meshtasticMeshtastic);
    expect(c.switchingMode, isFalse);
    expect(find.textContaining('"[MTA]"'), findsOneWidget);
    await tapText('Next');

    // Step 4: radio A.
    expect(find.text('Pair Meshtastic A (e.g. LongFast)'), findsOneWidget);
    await tapText('Meshtastic_ab12');
    await tapText('Pair with Meshtastic_ab12');
    await tapText('Next');

    // Step 5: radio B. Only Meshtastic radios are offered, minus radio A.
    expect(find.text('Pair Meshtastic B (e.g. LongTurbo)'), findsOneWidget);
    expect(find.text('MeshCore-Base'), findsNothing);
    expect(find.text('Meshtastic_ab12'), findsNothing);
    await tapText('Meshtastic_cd34');
    await tapText('Pair with Meshtastic_cd34');
    expect(esp.commands.sublist(esp.commands.length - 2), ['radio mc aa:bb:cc:dd:ee:03 123456', 'pair mc']);
    await tapText('Next');

    // Step 6: channels, shown as A <-> B.
    expect(find.text('Meshtastic A 0  ⇄  Meshtastic B 0'), findsOneWidget);
    await tapText('Next');

    // Step 7: test message into both Meshtastic meshes.
    await tapText('Send test message');
    expect(find.text('Sent into Meshtastic A channel 0'), findsOneWidget);
    expect(find.text('Sent into Meshtastic B channel 0'), findsOneWidget);

    await c.disconnect();
    c.dispose();
  });
}
