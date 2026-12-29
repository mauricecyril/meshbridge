// Renders the guided ESP32 setup screens to docs/img/ for the docs.
// Skipped in normal test runs. To regenerate after a UI change:
//
//   MESHBRIDGE_SCREENSHOTS=1 flutter test test/screenshots_test.dart --update-goldens
//
// Uses the Inter font and Material icons from the local machine, so the
// images look like a phone instead of the test font's grey boxes.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meshbridge_mobile/src/service/remote_controller.dart';
import 'package:meshbridge_mobile/src/service/settings_store.dart';
import 'package:meshbridge_mobile/src/ui/remote_bridge_page.dart';
import 'package:meshbridge_mobile/src/ui/remote_setup_wizard.dart';
import 'package:meshbridge_mobile/src/ui/screen_setup_page.dart';

import 'fake_radios.dart';

class _Store extends SettingsStore {
  SavedRadio? bridge;
  _Store([this.bridge]);
  @override
  Future<SavedRadio?> remoteBridge() async => bridge;
  @override
  Future<void> saveRemoteBridge(SavedRadio r) async => bridge = r;
}

final _enabled = Platform.environment['MESHBRIDGE_SCREENSHOTS'] == '1';

Future<void> _loadFont(String family, List<String> paths) async {
  final loader = FontLoader(family);
  for (final p in paths) {
    loader.addFont(Future.value(ByteData.sublistView(File(p).readAsBytesSync())));
  }
  await loader.load();
}

Future<void> _loadFonts() async {
  const inter = '/usr/share/fonts/opentype/inter';
  await _loadFont('Inter', ['$inter/Inter-Regular.otf', '$inter/Inter-Medium.otf', '$inter/Inter-SemiBold.otf']);
  // Fallback for symbols Inter lacks, such as the ⇄ arrows.
  await _loadFont('DejaVuSans', ['/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf']);
  final flutterRoot =
      Platform.environment['FLUTTER_ROOT'] ?? File(Platform.resolvedExecutable).parent.parent.parent.parent.parent.path;
  await _loadFont('MaterialIcons', ['$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf']);
}

void main() {
  setUpAll(() async {
    if (_enabled) await _loadFonts();
  });

  testWidgets('guided setup screenshots', skip: !_enabled, (tester) async {
    tester.view.physicalSize = const Size(780, 1688); // 390 x 844 pt phone at 2x
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final esp = FakeEsp32Bridge();
    final c = RemoteController(
      ble: FakeBle({'esp': esp}),
      store: _Store(const SavedRadio('esp', 'MeshBridge-AB12')),
      usePlatform: false,
    );
    await c.init();
    final theme = ThemeData(
      colorSchemeSeed: Colors.teal,
      useMaterial3: true,
      fontFamily: 'Inter',
      fontFamilyFallback: const ['DejaVuSans'],
    );
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        debugShowCheckedModeBanner: false,
        theme: theme,
        home: RemoteSetupWizard(controller: c),
      ),
    );
    Future<void> settle() async {
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    Future<void> tapText(String t) async {
      await tester.ensureVisible(find.text(t).last);
      await settle();
      await tester.tap(find.text(t).last);
      await settle();
    }

    Future<void> shot(String name) async {
      await settle();
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('../../docs/img/$name.png'));
    }

    await shot('setup-1-intro');
    await tapText('Start');
    await c.connect();
    await settle();
    await shot('setup-2-bridge');
    await tapText('Next');
    await shot('setup-3-choose-radio');
    await tapText('Meshtastic_ab12');
    esp.pairOutcome = FakePairOutcome.asksForPin;
    await tapText('Pair with Meshtastic_ab12');
    // The wizard pops up the PIN dialog by itself when the radio asks.
    await shot('setup-4-pin-prompt');
    await tester.enterText(find.byType(TextField).last, '482913');
    await tapText('OK');
    await shot('setup-5-paired');
    await tapText('Next');
    esp.pairOutcome = FakePairOutcome.wrongPin;
    await tapText('MeshCore-Base');
    await tapText('Pair with MeshCore-Base');
    await shot('setup-6-wrong-pin');
    esp.pairOutcome = FakePairOutcome.ready;
    await tapText('Try again');
    await tapText('Next');
    await tapText('Next');
    await tapText('Send test message');
    await shot('setup-7-test');

    // The bridge screen afterwards, with the guided setup entry on top.
    nav.currentState!.pushReplacement(MaterialPageRoute<void>(builder: (_) => RemoteBridgePage(controller: c)));
    await settle();
    await shot('bridge-screen');

    await c.disconnect();
    c.dispose();
    await settle();
  });

  testWidgets('wired screen screenshot', skip: !_enabled, (tester) async {
    tester.view.physicalSize = const Size(780, 2100);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final esp = FakeEsp32Bridge()
      ..chip = 'esp32'
      ..screen = 'st7789 state=ok mosi=19 clk=18 cs=5 dc=16 rst=23 bl=4 btn=35 w=135 h=240 rot=1 inv=1';
    final c = RemoteController(
      ble: FakeBle({'esp': esp}),
      store: _Store(const SavedRadio('esp', 'MeshBridge-AB12')),
      usePlatform: false,
    );
    await c.init();
    await c.connect();
    await tester.pump();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          colorSchemeSeed: Colors.teal,
          useMaterial3: true,
          fontFamily: 'Inter',
          fontFamilyFallback: const ['DejaVuSans'],
        ),
        home: ScreenSetupPage(controller: c),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../../docs/img/screen-setup.png'));
    await c.disconnect();
    c.dispose();
  });
}
