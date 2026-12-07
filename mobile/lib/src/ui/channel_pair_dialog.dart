// Dialog for adding a channel pair; used by the phone bridge and the ESP32
// bridge screens.

import 'package:material_ui/material_ui.dart';

import '../core/bridge_core.dart';

/// Arrow showing a pair's direction, MeshCore on the left.
String directionArrow(Direction d) => switch (d) {
  Direction.both => '⇄',
  Direction.mcToMt => '→',
  Direction.mtToMc => '←',
};

class ChannelPairDialog extends StatefulWidget {
  const ChannelPairDialog({super.key});
  @override
  State<ChannelPairDialog> createState() => _ChannelPairDialogState();
}

class _ChannelPairDialogState extends State<ChannelPairDialog> {
  int _mc = 0, _mt = 0;
  Direction _dir = Direction.both;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Add channel pair'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DropdownButtonFormField<int>(
            initialValue: _mc,
            decoration: const InputDecoration(labelText: 'MeshCore channel slot'),
            items: [for (var i = 0; i < 40; i++) DropdownMenuItem(value: i, child: Text('$i'))],
            onChanged: (v) => setState(() => _mc = v ?? 0),
          ),
          DropdownButtonFormField<int>(
            initialValue: _mt,
            decoration: const InputDecoration(labelText: 'Meshtastic channel slot'),
            items: [for (var i = 0; i < 8; i++) DropdownMenuItem(value: i, child: Text('$i'))],
            onChanged: (v) => setState(() => _mt = v ?? 0),
          ),
          DropdownButtonFormField<Direction>(
            initialValue: _dir,
            decoration: const InputDecoration(labelText: 'Direction'),
            items: const [
              DropdownMenuItem(value: Direction.both, child: Text('Both ways')),
              DropdownMenuItem(value: Direction.mcToMt, child: Text('MeshCore → Meshtastic')),
              DropdownMenuItem(value: Direction.mtToMc, child: Text('Meshtastic → MeshCore')),
            ],
            onChanged: (v) => setState(() => _dir = v ?? Direction.both),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          onPressed: () => Navigator.pop(context, ChannelPair(meshcore: _mc, meshtastic: _mt, direction: _dir)),
          child: const Text('Add'),
        ),
      ],
    );
  }
}
