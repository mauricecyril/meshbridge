// "Screen and button" page: tells the bridge board which screen somebody
// wired to it, and to which pins (see core/wired_screen.dart). The bridge
// checks the pins, saves them and restarts with the screen on.

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/wired_screen.dart';
import '../service/remote_controller.dart';

class ScreenSetupPage extends StatefulWidget {
  final RemoteController controller;
  const ScreenSetupPage({super.key, required this.controller});

  @override
  State<ScreenSetupPage> createState() => _ScreenSetupPageState();
}

class _ScreenSetupPageState extends State<ScreenSetupPage> {
  RemoteController get c => widget.controller;

  ScreenModel _model = ScreenModel.all.first;
  bool _i2c = true;
  (int, int) _size = ScreenModel.all.first.sizes.first;
  int _rotation = 0;
  bool _inverted = false, _backlightLow = false, _powerHigh = false;

  // Text of the pin fields, and of the numbers only few people need.
  final Map<String, TextEditingController> _text = {
    for (final k in [
      ...[...ScreenPin.i2c, ...ScreenPin.spi, ...ScreenPin.both].map((p) => p.key),
      ..._extras.keys,
    ])
      k: TextEditingController(),
  };
  static const _extras = {
    'addr': 'I2C address, as a decimal number (empty = find it)',
    'mhz': 'SPI speed in MHz (lower it if the picture is garbled)',
    'ox': 'Picture starts at column',
    'oy': 'Picture starts at row',
  };

  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (c.screen?.wired case final w?) _load(w);
  }

  @override
  void dispose() {
    for (final t in _text.values) {
      t.dispose();
    }
    super.dispose();
  }

  void _load(WiredScreen s) {
    _model = s.model;
    _i2c = s.isI2c;
    final size = (s.values['w'] ?? s.model.sizes.first.$1, s.values['h'] ?? s.model.sizes.first.$2);
    _size = size;
    _rotation = (s.values['rot'] ?? s.model.rotation).clamp(0, 3);
    _inverted = s.values.containsKey('inv') ? s.values['inv'] == 1 : s.model.inverted;
    _backlightLow = s.values['bllow'] == 1;
    _powerHigh = s.values['pwrhigh'] == 1;
    for (final e in _text.entries) {
      final v = e.key == 'addr' && s.values['addr'] == 0 ? null : s.pin(e.key);
      e.value.text = v == null ? '' : '$v';
    }
    _error = null;
  }

  void _chooseModel(ScreenModel m) {
    _model = m;
    _i2c = m.oled;
    _size = m.sizes.first;
    _rotation = m.rotation;
    _inverted = m.inverted;
    _forgetOffsets();
  }

  // They belong to one model and size; empty = the bridge knows the usual ones.
  void _forgetOffsets() {
    for (final k in ['ox', 'oy', 'mhz']) {
      _text[k]!.clear();
    }
  }

  List<ScreenPin> get _pins => [
    ...(_i2c ? ScreenPin.i2c : ScreenPin.spi),
    for (final p in ScreenPin.both)
      if (p.key != 'bl' || !_model.oled) p,
  ];

  List<String> get _shownExtras => [if (_i2c) 'addr' else 'mhz', 'ox', 'oy'];

  /// The form as the bridge takes it.
  WiredScreen get _screen => WiredScreen(_model, {
    for (final k in [..._pins.map((p) => p.key), ..._shownExtras]) k: ?int.tryParse(_text[k]!.text),
    if (_backlightLow && _text['bl']!.text.isNotEmpty) 'bllow': 1,
    if (_powerHigh && _text['pwr']!.text.isNotEmpty) 'pwrhigh': 1,
    'w': _size.$1,
    'h': _size.$2,
    'rot': _rotation,
    'inv': _inverted ? 1 : 0,
  });

  Future<void> _save(WiredScreen? screen) async {
    final problem = screen?.problem;
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final error = await c.setScreen(screen);
    if (!mounted) return;
    if (error != null) {
      setState(() {
        _saving = false;
        _error = error;
      });
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          screen == null
              ? 'Saved. The bridge restarts without a screen.'
              : 'Saved. The bridge restarts and switches the screen on.',
        ),
      ),
    );
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final small = Theme.of(context).textTheme.bodySmall;
    final presets = ScreenPreset.forChip(c.hello?.chip);
    return Scaffold(
      appBar: AppBar(title: const Text('Screen and button')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            'For a screen that you wired to the bridge board. Its pages show the radios, messages, channels, '
            'pairing and settings.',
          ),
          const SizedBox(height: 12),
          if (presets.isNotEmpty)
            DropdownMenu<ScreenPreset>(
              key: const Key('preset'),
              expandedInsets: EdgeInsets.zero,
              label: const Text('Start from a known board or module'),
              dropdownMenuEntries: [for (final p in presets) DropdownMenuEntry(value: p, label: p.label)],
              onSelected: (p) => setState(() {
                if (p != null) _load(p.screen);
              }),
            ),
          const SizedBox(height: 16),
          DropdownButtonFormField<ScreenModel>(
            key: ValueKey(('model', _model.name)),
            isExpanded: true,
            initialValue: _model,
            decoration: const InputDecoration(
              labelText: 'Display chip',
              helperText: 'Printed on the module or in the shop\'s description',
            ),
            items: [for (final m in ScreenModel.all) DropdownMenuItem(value: m, child: Text(m.label))],
            onChanged: (m) => setState(() {
              if (m != null) _chooseModel(m);
            }),
          ),
          if ({..._model.sizes, _size}.length > 1) ...[
            const SizedBox(height: 12),
            DropdownButtonFormField<(int, int)>(
              key: ValueKey(('size', _model.name, _size)),
              isExpanded: true,
              initialValue: _size,
              decoration: const InputDecoration(labelText: 'Size in pixels'),
              items: [
                for (final s in {..._model.sizes, _size}) DropdownMenuItem(value: s, child: Text('${s.$1} x ${s.$2}')),
              ],
              onChanged: (s) => setState(() {
                if (s == null) return;
                _size = s;
                _forgetOffsets();
                // The text needs 126 pixels across.
                if (s.$1 < 126 && _rotation.isEven) _rotation = 1;
              }),
            ),
          ],
          if (_model.oled) ...[
            const SizedBox(height: 16),
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: true, label: Text('I2C (4 pins)')),
                ButtonSegment(value: false, label: Text('SPI (6-7 pins)')),
              ],
              selected: {_i2c},
              onSelectionChanged: (v) => setState(() => _i2c = v.first),
            ),
          ],
          const SizedBox(height: 16),
          Text('Pins', style: Theme.of(context).textTheme.titleMedium),
          Text('GPIO numbers of the board. Leave empty what is not connected.', style: small),
          for (final p in _pins) _number(p.key, p.required ? '${p.label} *' : p.label),
          if (_text['btn']!.text.isNotEmpty)
            Text(
              'The extra button works like the board\'s own one: press for the next page, hold to choose. '
              'It can\'t allow updates that need somebody at the board.',
              style: small,
            ),
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: const Text('If the picture is not right'),
            children: [
              DropdownButtonFormField<int>(
                key: ValueKey(('rot', _rotation)),
                initialValue: _rotation,
                decoration: const InputDecoration(labelText: 'Turned by'),
                items: [for (var r = 0; r < 4; r++) DropdownMenuItem(value: r, child: Text('${r * 90}°'))],
                onChanged: (r) => setState(() => _rotation = r ?? _rotation),
              ),
              _switch('Swap light and dark', _inverted, (v) => _inverted = v),
              if (!_model.oled) _switch('Backlight is on when its pin is low', _backlightLow, (v) => _backlightLow = v),
              _switch('Power switch is on when its pin is high', _powerHigh, (v) => _powerHigh = v),
              for (final k in _shownExtras) _number(k, _extras[k]!),
            ],
          ),
          if (_error case final e?)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(e, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: _saving ? null : () => _save(_screen),
            child: Text(_saving ? 'Saving…' : 'Save and restart the bridge'),
          ),
          if (c.screen?.wired != null || c.screen?.unknownDisplay != null)
            TextButton(onPressed: _saving ? null : () => _save(null), child: const Text('Use no screen')),
        ],
      ),
    );
  }

  Widget _number(String key, String label) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: TextField(
      key: ValueKey('pin-$key'),
      controller: _text[key],
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(3)],
      decoration: InputDecoration(labelText: label, isDense: true),
      onChanged: (_) => setState(() => _error = null),
    ),
  );

  Widget _switch(String label, bool value, void Function(bool) set) => SwitchListTile(
    contentPadding: EdgeInsets.zero,
    title: Text(label),
    value: value,
    onChanged: (v) => setState(() => set(v)),
  );
}
