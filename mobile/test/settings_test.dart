// User-changeable settings: the shared catalog (ranges, recommendations,
// warnings), the bridge board's "set" protocol, the controller and the
// screens that edit them.

import 'dart:convert';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meshbridge_mobile/src/core/remote_proto.dart';
import 'package:meshbridge_mobile/src/core/setting_specs.dart';
import 'package:meshbridge_mobile/src/service/remote_controller.dart';
import 'package:meshbridge_mobile/src/service/settings_store.dart';
import 'package:meshbridge_mobile/src/service/bridge_controller.dart';
import 'package:meshbridge_mobile/src/ui/remote_bridge_page.dart';
import 'package:meshbridge_mobile/src/ui/settings_page.dart';

import 'fake_radios.dart';
import 'links_test.dart' show MemoryStore;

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
  group('setting catalog', () {
    test('recommended values are allowed and never warned about', () {
      for (final s in SettingSpecs.board) {
        expect(s.allows(s.recommended), isTrue, reason: s.key);
        expect(s.warning(s.recommended), isNull, reason: s.key);
        expect(s.min, greaterThan(0), reason: '${s.key}: 0 only through zeroOff');
      }
      for (final t in SettingSpecs.tags) {
        expect(TagSetting.check(t.recommended), isNull);
        expect(t.warningFor(t.recommended), isNull);
      }
    });

    test('per-sender limit: range, off and warnings', () {
      const s = SettingSpecs.senderLimit;
      expect(s.check('6'), isNull);
      expect(s.check('0'), isNull);
      expect(s.parse('off'), 0);
      expect(s.check('61'), 'Must be 1-60 (0 = off)');
      expect(s.check('-1'), isNotNull);
      expect(s.check('six'), isNotNull);
      expect(s.check(''), isNotNull);
      expect(s.warning(0), contains('No per-sender limit'));
      expect(s.warning(30), contains('airtime'));
      expect(s.warning(12), isNull);
      expect(s.format(0), 'off');
      expect(s.format(6), '6 per minute');
      expect(s.helperText, 'Recommended 6 per minute. Allowed 1-60 (0 = off).');
    });

    test('settings without an off value refuse 0', () {
      expect(SettingSpecs.gapMeshtastic.check('0'), isNotNull);
      expect(SettingSpecs.passthroughLimit.check('0'), isNotNull);
      expect(SettingSpecs.hopLimit.check('8'), isNotNull);
      expect(SettingSpecs.gapMeshcore.warning(1), contains('congest'));
      expect(SettingSpecs.bytesMeshcore.warning(150), contains('160 bytes'));
    });

    test('a bridge can narrow a range but never widen it', () {
      final narrower = SettingSpecs.senderLimit.withRange(min: 2, max: 30, recommended: 5);
      expect((narrower.min, narrower.max, narrower.recommended, narrower.zeroOff), (2, 30, 5, true));
      final wider = SettingSpecs.gapMeshtastic.withRange(min: 0, max: 600, zeroOff: true);
      expect((wider.min, wider.max, wider.zeroOff), (1, 60, false));
    });

    test('tags: 2-8 printable characters without spaces', () {
      expect(TagSetting.check('[MC]'), isNull);
      expect(TagSetting.check('<<'), isNull);
      for (final bad in ['', 'x', '[A B]', '[ABCDEFG]', 'é!']) {
        expect(TagSetting.check(bad), isNotNull, reason: bad);
      }
      expect(SettingSpecs.tagFromMeshcore.warningFor('{MC}'), TagSetting.warning);
    });
  });

  group('board protocol', () {
    test('parses setting lines', () {
      final n = parseRemoteLine('setting sender_limit 6 min=1 max=60 rec=6 off=1') as RemoteSetting;
      expect(
        (n.key, n.number, n.min, n.max, n.recommended, n.zeroOff, n.isTag),
        ('sender_limit', 6, 1, 60, '6', true, false),
      );
      final t = parseRemoteLine('setting tag_from_mc [MC] rec=[MC] tag=1') as RemoteSetting;
      expect((t.key, t.tag, t.recommended, t.isTag), ('tag_from_mc', '[MC]', '[MC]', true));
      expect((parseRemoteLine('setting-end 14') as RemoteSettingEnd).count, 14);
      expect((parseRemoteLine('hello meshbridge-ble proto=1 fw=0.3.0 set=1') as RemoteHello).hasSettings, isTrue);
      expect((parseRemoteLine('hello meshbridge-ble proto=1 fw=0.2.0') as RemoteHello).hasSettings, isFalse);
      // Malformed lines are kept as log text, never thrown.
      for (final bad in [
        'setting',
        'setting Bad-Key 1 min=0 max=1',
        'setting x 5 min=9 max=1',
        'setting x five min=0 max=9',
        'setting t a b c tag=1',
      ]) {
        expect(parseRemoteLine(bad), isA<RemoteLog>(), reason: bad);
      }
    });

    test('builds set commands and refuses injected words', () {
      expect(_s(RemoteCommand.listSettings()), 'set');
      expect(_s(RemoteCommand.setSetting('sender_limit', '10')), 'set sender_limit 10');
      expect(_s(RemoteCommand.setSetting('sender_limit', 'off')), 'set sender_limit off');
      expect(_s(RemoteCommand.setSetting('tag_from_mc', '{MC}')), 'set tag_from_mc {MC}');
      expect(_s(RemoteCommand.resetSetting('gap_mt')), 'set gap_mt default');
      expect(_s(RemoteCommand.resetAllSettings()), 'set defaults');
      expect(() => RemoteCommand.setSetting('sender_limit', '6 factory-reset'), throwsArgumentError);
      expect(() => RemoteCommand.setSetting('sender_limit factory-reset', '6'), throwsArgumentError);
      expect(() => RemoteCommand.setSetting('x', ''), throwsArgumentError);
      expect(() => RemoteCommand.resetSetting('a b'), throwsArgumentError);
    });
  });

  group('RemoteController relay settings', () {
    test('loads, changes, refuses and resets', () {
      fakeAsync((fa) {
        final esp = FakeEsp32Bridge()..hasSettings = true;
        final c = RemoteController(
          ble: FakeBle({'esp': esp}),
          store: _Store(const SavedRadio('esp', '')),
          usePlatform: false,
        );
        c.init();
        fa.flushMicrotasks();
        c.connect();
        fa.flushMicrotasks();
        expect(c.supportsSettings, isTrue);
        expect(c.settings.keys, ['sender_limit', 'gap_mt', 'pt_limit', 'tag_from_mc', 'tag_from_mt']);
        expect(c.settings['sender_limit']!.number, 6);

        c.setSetting('sender_limit', '12');
        fa.flushMicrotasks();
        expect(esp.commands.last, 'set sender_limit 12');
        expect(c.settings['sender_limit']!.number, 12);

        c.setSetting('sender_limit', '99'); // the board checks again and refuses
        fa.flushMicrotasks();
        expect(c.lastError, 'sender_limit must be 1-60 (or 0 = off)');
        expect(c.settings['sender_limit']!.number, 12);

        c.setSetting('sender_limit', '6 reboot'); // never reaches the board
        fa.flushMicrotasks();
        expect(esp.commands.last, 'set sender_limit 99');

        c.setSetting('tag_from_mc', '{MC}');
        fa.flushMicrotasks();
        expect(c.settings['tag_from_mc']!.tag, '{MC}');

        c.resetAllSettings();
        fa.flushMicrotasks();
        expect(c.settings['sender_limit']!.number, 6);
        expect(c.settings['tag_from_mc']!.tag, '[MC]');
        c.dispose();
      });
    });

    test('older firmware without the set command', () {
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
        expect(c.supportsSettings, isFalse);
        c.setSetting('sender_limit', '10');
        fa.flushMicrotasks();
        expect(esp.commands.where((l) => l.startsWith('set')), isEmpty);
        c.dispose();
      });
    });
  });

  testWidgets('Relay settings card shows values and warnings and edits a value', (tester) async {
    final esp = FakeEsp32Bridge()..hasSettings = true;
    final c = RemoteController(
      ble: FakeBle({'esp': esp}),
      store: _Store(const SavedRadio('esp', 'MeshBridge-AB12')),
      usePlatform: false,
    );
    await c.init();
    tester.view.physicalSize = const Size(1080, 6000);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: RemoteBridgePage(controller: c)));
    await c.connect();
    await tester.pump();
    await tester.pump();
    expect(find.text('Relay settings'), findsOneWidget);
    expect(find.text('Per-sender limit'), findsOneWidget);
    expect(find.text('6 per minute (recommended)'), findsOneWidget);
    expect(find.text('Passthrough limit'), findsNothing); // Meshtastic-to-Meshtastic only

    await tester.tap(find.text('Per-sender limit'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '61');
    await tester.pump();
    expect(find.text('Must be 1-60 (0 = off)'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '0');
    await tester.pump();
    expect(find.textContaining('No per-sender limit'), findsOneWidget);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(esp.commands.last, 'set sender_limit 0');
    expect(find.text('off · recommended 6 per minute'), findsOneWidget);
    expect(find.textContaining('No per-sender limit'), findsOneWidget); // the warning stays on the card

    await c.disconnect();
    c.dispose();
  });

  testWidgets('phone Settings page refuses out-of-range values and warns about risky ones', (tester) async {
    final store = MemoryStore();
    final c = BridgeController(ble: FakeBle({}), store: store, usePlatform: false);
    await c.init();
    tester.view.physicalSize = const Size(1080, 8000);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: SettingsPage(controller: c)));
    final limit = find.widgetWithText(TextField, 'Per-sender limit');
    expect(limit, findsOneWidget);
    expect(find.text('Recommended 6 per minute. Allowed 1-60 (0 = off).'), findsOneWidget);

    await tester.enterText(limit, '61');
    await tester.pump();
    expect(find.text('Must be 1-60 (0 = off)'), findsOneWidget);
    await tester.tap(find.text('Save'));
    await tester.pump();
    expect(c.config.senderLimitPerMin, 6, reason: 'not saved while a value is out of range');

    await tester.enterText(limit, '25');
    await tester.enterText(find.widgetWithText(TextField, 'Pause between Meshtastic sends'), '1');
    await tester.pump();
    expect(find.textContaining('most of the airtime'), findsOneWidget);
    expect(find.textContaining('congest a Meshtastic mesh'), findsOneWidget);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(c.config.senderLimitPerMin, 25);
    expect(c.config.sendGapMeshtasticMs, 1000);
    expect(store.cfg.senderLimitPerMin, 25);
    c.dispose();
  });
}
