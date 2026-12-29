// Tests for the screen wired to a bridge board: the bridge's "screen" lines,
// the command the app builds, and the page to set it up.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meshbridge_mobile/src/core/remote_proto.dart';
import 'package:meshbridge_mobile/src/core/wired_screen.dart';
import 'package:meshbridge_mobile/src/service/remote_controller.dart';
import 'package:meshbridge_mobile/src/service/settings_store.dart';
import 'package:meshbridge_mobile/src/ui/remote_bridge_page.dart';

import 'fake_radios.dart';

class _Store extends SettingsStore {
  @override
  Future<SavedRadio?> remoteBridge() async => const SavedRadio('esp', 'MeshBridge-AB12');
  @override
  Future<void> saveRemoteBridge(SavedRadio r) async {}
}

RemoteScreen _parse(String line) => parseRemoteLine(line) as RemoteScreen;

void main() {
  test('screen lines', () {
    expect(_parse('screen builtin').builtIn, isTrue);
    expect((_parse('screen none').wired, _parse('screen none').unknownDisplay), (null, null));
    final s = _parse('screen ssd1306 state=not_found sda=21 scl=22 addr=0 rst=-1 btn=35 w=128 h=64 rot=0 inv=0');
    expect((s.working, s.wired!.model.name, s.wired!.isI2c), (false, 'ssd1306', true));
    expect((s.wired!.pin('sda'), s.wired!.pin('rst'), s.wired!.pin('btn')), (21, null, 35));
    final newer = _parse('screen gc9a01 state=ok mosi=1');
    expect((newer.wired, newer.unknownDisplay, newer.working), (null, 'gc9a01', true));
    // Nonsense values are left out, never thrown.
    expect(_parse('screen st7789 state= mosi=99999999999999999999 clk=x dc').wired!.values, isEmpty);
    expect(parseRemoteLine('screen'), isA<RemoteLog>());
  });

  test('wiring problems and the command', () {
    final oled = ScreenModel.byName('ssd1306')!, color = ScreenModel.byName('st7789')!;
    expect(WiredScreen(oled, const {}).problem, contains('SDA'));
    expect(WiredScreen(oled, const {'sda': 21, 'scl': 21}).problem, contains('twice'));
    expect(WiredScreen(color, const {'mosi': 1, 'clk': 2}).problem, contains('DC'));
    final ok = WiredScreen(oled, const {'sda': 21, 'scl': 22, 'reboot now': 1});
    expect(ok.problem, isNull);
    expect(utf8.decode(RemoteCommand.setScreen(ok)), 'screen set ssd1306 sda=21 scl=22');
    expect(utf8.decode(RemoteCommand.screenOff()), 'screen off');
  });

  test('presets are complete', () {
    for (final p in ScreenPreset.all) {
      expect(p.screen.problem, isNull, reason: p.label);
      expect(WiredScreen.keys.containsAll(p.values.keys), isTrue, reason: p.label);
    }
    expect(ScreenPreset.forChip('esp32c6'), isNotEmpty);
    expect(ScreenPreset.forChip('nrf52840'), isEmpty);
  });

  testWidgets('sets up a wired screen, shows what the bridge refuses, and removes it', (tester) async {
    final esp = FakeEsp32Bridge()
      ..chip = 'esp32'
      ..screen = 'none';
    final c = RemoteController(ble: FakeBle({'esp': esp}), store: _Store(), usePlatform: false);
    await c.init();
    tester.view.physicalSize = const Size(1080, 6000);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: RemoteBridgePage(controller: c)));
    await c.connect();
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('Screen and button'));
    await tester.pumpAndSettle();
    final save = find.text('Save and restart the bridge');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(find.text('SDA needs a pin'), findsOneWidget);
    expect(esp.commands.where((l) => l.startsWith('screen')), isEmpty);

    await tester.enterText(find.byKey(const ValueKey('pin-sda')), '6');
    await tester.enterText(find.byKey(const ValueKey('pin-scl')), '22');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(find.text('sda: GPIO 6 is used by the flash memory'), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('pin-sda')), '21');
    await tester.enterText(find.byKey(const ValueKey('pin-btn')), '27');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(
      esp.commands.lastWhere((l) => l.startsWith('screen')),
      'screen set ssd1306 sda=21 scl=22 btn=27 w=128 h=64 rot=0 inv=0',
    );
    expect(find.text('SSD1306 (0.96" OLED): on'), findsOneWidget); // back on the first page

    // The page opens with what is set, and takes a preset.
    await tester.tap(find.text('Screen and button'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, '27'), findsOneWidget);
    await tester.tap(find.byKey(const Key('preset')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('LilyGO T-Display').last);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, '35'), findsOneWidget);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(
      esp.commands.lastWhere((l) => l.startsWith('screen')),
      'screen set st7789 mosi=19 clk=18 dc=16 cs=5 rst=23 bl=4 btn=35 w=135 h=240 rot=1 inv=1',
    );

    await tester.tap(find.text('Screen and button'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Use no screen'));
    await tester.pumpAndSettle();
    expect(esp.commands.lastWhere((l) => l.startsWith('screen')), 'screen off');
    expect(find.textContaining('Advanced: use a screen'), findsOneWidget);

    await c.disconnect();
    c.dispose();
  });

  testWidgets('no card for firmware without screen support', (tester) async {
    final c = RemoteController(ble: FakeBle({'esp': FakeEsp32Bridge()}), store: _Store(), usePlatform: false);
    await c.init();
    await tester.pumpWidget(MaterialApp(home: RemoteBridgePage(controller: c)));
    await c.connect();
    await tester.pump();
    expect(find.text('Screen and button', skipOffstage: false), findsNothing);
    await c.disconnect();
    c.dispose();
  });
}
