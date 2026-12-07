import 'package:material_ui/material_ui.dart';

class AboutPage extends StatelessWidget {
  const AboutPage({super.key});

  static const _credits = [
    ('Meshtastic protobufs and client API docs', 'github.com/meshtastic/protobufs', 'GPL-3.0'),
    ('MeshCore companion protocol', 'github.com/meshcore-dev/MeshCore', 'MIT'),
    ('universal_ble (Bluetooth LE)', 'github.com/Navideck/universal_ble', 'BSD-3-Clause'),
    ('shared_preferences, path_provider', 'github.com/flutter/packages', 'BSD-3-Clause'),
    ('nordic_dfu (nRF52840 updates)', 'github.com/juliansteenbakker/nordic_dfu', 'MIT'),
    ('Nordic DFU libraries for Android and iOS', 'github.com/NordicSemiconductor', 'BSD-3-Clause'),
    ('usb_serial (USB flashing)', 'github.com/altera2015/usbserial', 'BSD-3-Clause'),
    ('file_picker', 'github.com/miguelpruivo/flutter_file_picker', 'MIT'),
    ('flutter_secure_storage', 'github.com/juliansteenbakker/flutter_secure_storage', 'BSD-3-Clause'),
    ('pointycastle (signature check)', 'github.com/bcgit/pc-dart', 'MIT'),
    ('http, crypto', 'github.com/dart-lang', 'BSD-3-Clause'),
    ('ESP32 serial bootloader protocol (as in esptool)', 'github.com/espressif/esptool', 'protocol docs'),
    ('Flutter and Material UI', 'github.com/flutter/flutter', 'BSD-3-Clause'),
  ];

  @override
  Widget build(BuildContext context) {
    final small = Theme.of(context).textTheme.bodySmall;
    return Scaffold(
      appBar: AppBar(title: const Text('About')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            'MeshBridge relays channel messages between a Meshtastic mesh and a MeshCore mesh, '
            'using two LoRa radios connected to this phone over Bluetooth.',
          ),
          const SizedBox(height: 12),
          const Text(
            'This app was written with AI assistance and may contain mistakes. It is provided as is, '
            'without warranty. Check that relaying messages between meshes is acceptable to the people '
            'on both channels, and follow your local radio regulations.',
            style: TextStyle(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 12),
          const Text(
            'Privacy: the app only goes online to download bridge firmware from GitHub when you ask it to. '
            'Message activity is kept in memory only.',
          ),
          const SizedBox(height: 16),
          Text('Built with and thanks to', style: Theme.of(context).textTheme.titleMedium),
          for (final (name, url, licence) in _credits)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(name),
              subtitle: Text('$url · $licence', style: small),
            ),
          TextButton(
            onPressed: () => showLicensePage(context: context, applicationName: 'MeshBridge'),
            child: const Text('All open-source licences'),
          ),
        ],
      ),
    );
  }
}
