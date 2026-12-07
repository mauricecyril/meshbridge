// MeshBridge mobile: bridges a Meshtastic mesh and a MeshCore mesh through
// two LoRa radios paired with this phone over Bluetooth LE, or remotely
// controls an ESP32 that does the bridging (the "ESP32 bridge" screen).

import 'package:material_ui/material_ui.dart';

import 'src/service/bridge_controller.dart';
import 'src/service/remote_controller.dart';
import 'src/ui/home_page.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // On Android this runs once per process: the engine is cached by the
  // Application, so the controller (and the bridge) outlive the activity.
  final controller = BridgeController();
  controller.init();
  final remote = RemoteController();
  remote.init();
  runApp(MeshBridgeApp(controller: controller, remote: remote));
}

class MeshBridgeApp extends StatelessWidget {
  final BridgeController controller;
  final RemoteController remote;
  const MeshBridgeApp({super.key, required this.controller, required this.remote});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'MeshBridge',
      theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
      darkTheme: ThemeData(colorSchemeSeed: Colors.teal, brightness: Brightness.dark, useMaterial3: true),
      home: HomePage(controller: controller, remote: remote),
    );
  }
}
