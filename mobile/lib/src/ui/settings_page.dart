import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../core/bridge_core.dart';
import '../service/bridge_controller.dart';
import '../service/background_service.dart';

class SettingsPage extends StatefulWidget {
  final BridgeController controller;
  const SettingsPage({super.key, required this.controller});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final TextEditingController _tagMc, _tagMt, _limit, _dedupe, _prefixes;
  late bool _longNames, _backlog;

  @override
  void initState() {
    super.initState();
    final c = widget.controller.config;
    _tagMc = TextEditingController(text: c.tagFromMeshcore);
    _tagMt = TextEditingController(text: c.tagFromMeshtastic);
    _limit = TextEditingController(text: '${c.senderLimitPerMin}');
    _dedupe = TextEditingController(text: '${c.dedupeSeconds ~/ 60}');
    _prefixes = TextEditingController(text: c.ignorePrefixes.join(' '));
    _longNames = c.meshtasticLongNames;
    _backlog = c.relayBacklog;
  }

  @override
  void dispose() {
    for (final t in [_tagMc, _tagMt, _limit, _dedupe, _prefixes]) {
      t.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    final old = widget.controller.config;
    // Round-trip through fromJson so the same validation and clamping applies
    // as when loading from storage.
    final next = BridgeConfig.fromJson({
      ...old.toJson(),
      'tag_from_meshcore': _tagMc.text,
      'tag_from_meshtastic': _tagMt.text,
      'meshtastic_long_names': _longNames,
      'sender_limit_per_min': int.tryParse(_limit.text.trim()) ?? old.senderLimitPerMin,
      'dedupe_seconds': (int.tryParse(_dedupe.text.trim()) ?? old.dedupeSeconds ~/ 60) * 60,
      'relay_backlog': _backlog,
      'ignore_prefixes': _prefixes.text.split(' ').where((s) => s.isNotEmpty).toList(),
    });
    if (next.tagFromMeshcore == next.tagFromMeshtastic) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('The two tags must be different.')));
      return;
    }
    await widget.controller.updateConfig(next);
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
        actions: [TextButton(onPressed: _save, child: const Text('Save'))],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: _tagMc,
            maxLength: 8,
            decoration: const InputDecoration(
              labelText: 'Tag on messages from MeshCore',
              helperText: 'Also used to recognise and skip relayed text',
            ),
          ),
          TextField(
            controller: _tagMt,
            maxLength: 8,
            decoration: const InputDecoration(labelText: 'Tag on messages from Meshtastic'),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Use Meshtastic long names'),
            subtitle: const Text('Off: 4-character short names'),
            value: _longNames,
            onChanged: (v) => setState(() => _longNames = v),
          ),
          TextField(
            controller: _limit,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'Max relays per sender per minute (0 = no limit)'),
          ),
          TextField(
            controller: _dedupe,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'Ignore repeats of the same message for (minutes)'),
          ),
          TextField(
            controller: _prefixes,
            decoration: const InputDecoration(
              labelText: 'Do not relay messages starting with',
              helperText: 'Space separated, e.g. ! /',
            ),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Relay messages stored while disconnected'),
            subtitle: const Text('Off: only relay messages heard while the bridge is connected'),
            value: _backlog,
            onChanged: (v) => setState(() => _backlog = v),
          ),
          if (Platform.isAndroid) ...[
            const Divider(),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Battery optimisation'),
              subtitle: const Text('Exempting MeshBridge makes background relaying more reliable on some phones.'),
              trailing: const Icon(Icons.open_in_new),
              onTap: () => BackgroundService.openBatterySettings().catchError((_) {}),
            ),
          ],
        ],
      ),
    );
  }
}
