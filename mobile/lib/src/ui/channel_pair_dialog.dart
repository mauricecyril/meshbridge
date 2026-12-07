// Dialog for adding a channel pair; used by the phone bridge and the ESP32
// bridge screens. Also the words and arrows used to show a pair, which
// depend on what is bridged (BridgeMode).

import 'package:material_ui/material_ui.dart';

import '../core/bridge_core.dart';

/// Arrow showing a pair's direction, MeshCore on the left.
String directionArrow(Direction d) => switch (d) {
  Direction.both => '⇄',
  Direction.mcToMt => '→',
  Direction.mtToMc => '←',
};

/// A pair as people read it. MeshCore-Meshtastic: "MeshCore 0 ⇄ Meshtastic 0".
/// Meshtastic-Meshtastic: radio A on the left, "Meshtastic A 0 → Meshtastic B 1".
String pairLabel(ChannelPair p, BridgeMode mode) {
  if (!mode.twoMeshtastic) {
    return 'MeshCore ${p.meshcore}  ${directionArrow(p.direction)}  Meshtastic ${p.meshtastic}';
  }
  final arrow = switch (p.direction) {
    Direction.both => '⇄',
    Direction.mtToMc => '→', // A -> B
    Direction.mcToMt => '←', // B -> A
  };
  return 'Meshtastic A ${p.meshtastic}  $arrow  Meshtastic B ${p.meshcore}';
}

/// "both ways", "MeshCore to Meshtastic only", "Meshtastic A to B only"...
String directionText(Direction d, BridgeMode mode) => switch (d) {
  Direction.both => 'both ways',
  Direction.mcToMt => mode.twoMeshtastic ? 'Meshtastic B to A only' : 'MeshCore to Meshtastic only',
  Direction.mtToMc => mode.twoMeshtastic ? 'Meshtastic A to B only' : 'Meshtastic to MeshCore only',
};

class ChannelPairDialog extends StatefulWidget {
  final BridgeMode mode;
  const ChannelPairDialog({super.key, this.mode = BridgeMode.meshcoreMeshtastic});
  @override
  State<ChannelPairDialog> createState() => _ChannelPairDialogState();
}

class _ChannelPairDialogState extends State<ChannelPairDialog> {
  int _mc = 0, _mt = 0;
  Direction _dir = Direction.both;

  @override
  Widget build(BuildContext context) {
    final m = widget.mode;
    final mtField = DropdownButtonFormField<int>(
      initialValue: _mt,
      decoration: InputDecoration(labelText: '${m.meshtasticName} channel slot'),
      items: [for (var i = 0; i < 8; i++) DropdownMenuItem(value: i, child: Text('$i'))],
      onChanged: (v) => setState(() => _mt = v ?? 0),
    );
    final otherField = DropdownButtonFormField<int>(
      initialValue: _mc,
      decoration: InputDecoration(labelText: '${m.otherName} channel slot'),
      items: [for (var i = 0; i < m.otherSlots; i++) DropdownMenuItem(value: i, child: Text('$i'))],
      onChanged: (v) => setState(() => _mc = v ?? 0),
    );
    return AlertDialog(
      title: const Text('Add channel pair'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Shown in the order the pair is written: MeshCore first, or radio A first.
          if (m.twoMeshtastic) ...[mtField, otherField] else ...[otherField, mtField],
          DropdownButtonFormField<Direction>(
            initialValue: _dir,
            decoration: const InputDecoration(labelText: 'Direction'),
            items: [
              const DropdownMenuItem(value: Direction.both, child: Text('Both ways')),
              if (m.twoMeshtastic) ...const [
                DropdownMenuItem(value: Direction.mtToMc, child: Text('Meshtastic A → B')),
                DropdownMenuItem(value: Direction.mcToMt, child: Text('Meshtastic B → A')),
              ] else ...const [
                DropdownMenuItem(value: Direction.mcToMt, child: Text('MeshCore → Meshtastic')),
                DropdownMenuItem(value: Direction.mtToMc, child: Text('Meshtastic → MeshCore')),
              ],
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
