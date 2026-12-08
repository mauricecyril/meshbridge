import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../core/bridge_core.dart';
import '../core/setting_specs.dart';
import '../service/bridge_controller.dart';
import '../service/background_service.dart';
import 'setting_widgets.dart';

class SettingsPage extends StatefulWidget {
  final BridgeController controller;
  const SettingsPage({super.key, required this.controller});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final TextEditingController _tagMc, _tagMt, _tagA, _tagB, _prefixes;
  late final Map<NumberSetting, TextEditingController> _numbers;
  late bool _longNames, _backlog;

  BridgeMode get _mode => widget.controller.config.mode;

  // The phone's bridge uses these (no hop limit: Meshtastic radios use their
  // own; no self-restart: that is the bridge board's).
  static const _specs = [
    SettingSpecs.senderLimit,
    SettingSpecs.dedupeMinutes,
    SettingSpecs.gapMeshtastic,
    SettingSpecs.gapMeshcore,
    SettingSpecs.bytesMeshtastic,
    SettingSpecs.bytesMeshcore,
    SettingSpecs.nameLength,
    SettingSpecs.passthroughLimit,
  ];

  static Map<NumberSetting, int> _valuesOf(BridgeConfig c) => {
    SettingSpecs.senderLimit: c.senderLimitPerMin,
    SettingSpecs.dedupeMinutes: (c.dedupeSeconds + 59) ~/ 60,
    SettingSpecs.gapMeshtastic: (c.sendGapMeshtasticMs + 999) ~/ 1000,
    SettingSpecs.gapMeshcore: (c.sendGapMeshcoreMs + 999) ~/ 1000,
    SettingSpecs.bytesMeshtastic: c.maxBytesMeshtastic,
    SettingSpecs.bytesMeshcore: c.maxBytesMeshcore,
    SettingSpecs.nameLength: c.maxNameChars,
    SettingSpecs.passthroughLimit: c.passthroughPerMin,
  };

  @override
  void initState() {
    super.initState();
    final c = widget.controller.config;
    _tagMc = TextEditingController(text: c.tagFromMeshcore);
    _tagMt = TextEditingController(text: c.tagFromMeshtastic);
    _tagA = TextEditingController(text: c.tagFromMeshtasticA);
    _tagB = TextEditingController(text: c.tagFromMeshtasticB);
    _prefixes = TextEditingController(text: c.ignorePrefixes.join(' '));
    final values = _valuesOf(c);
    _numbers = {for (final s in _specs) s: TextEditingController(text: '${values[s]}')};
    _longNames = c.meshtasticLongNames;
    _backlog = c.relayBacklog;
  }

  @override
  void dispose() {
    for (final t in [_tagMc, _tagMt, _tagA, _tagB, _prefixes, ..._numbers.values]) {
      t.dispose();
    }
    super.dispose();
  }

  /// The two tags of the current mode, their controllers.
  (TextEditingController, TextEditingController) get _modeTags =>
      _mode.twoMeshtastic ? (_tagA, _tagB) : (_tagMc, _tagMt);

  String? _problem() {
    for (final e in _numbers.entries) {
      final error = e.key.check(e.value.text);
      if (error != null) return '${e.key.label}: $error';
    }
    final (t1, t2) = _modeTags;
    final a = t1.text.trim(), b = t2.text.trim();
    final tagError = TagSetting.check(a) ?? TagSetting.check(b);
    if (tagError != null) return 'Tags: $tagError';
    if (a == b) return 'The two tags must be different.';
    return null;
  }

  int _value(NumberSetting s) => s.parse(_numbers[s]!.text)!;

  Future<void> _save() async {
    final problem = _problem();
    if (problem != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(problem)));
      return;
    }
    final old = widget.controller.config;
    // Round-trip through fromJson so the same validation and clamping applies
    // as when loading from storage.
    final next = BridgeConfig.fromJson({
      ...old.toJson(),
      'tag_from_meshcore': _tagMc.text.trim(),
      'tag_from_meshtastic': _tagMt.text.trim(),
      'tag_from_meshtastic_a': _tagA.text.trim(),
      'tag_from_meshtastic_b': _tagB.text.trim(),
      'meshtastic_long_names': _longNames,
      'sender_limit_per_min': _value(SettingSpecs.senderLimit),
      'dedupe_seconds': _value(SettingSpecs.dedupeMinutes) * 60,
      'send_gap_meshtastic_ms': _value(SettingSpecs.gapMeshtastic) * 1000,
      'send_gap_meshcore_ms': _value(SettingSpecs.gapMeshcore) * 1000,
      'max_bytes_meshtastic': _value(SettingSpecs.bytesMeshtastic),
      'max_bytes_meshcore': _value(SettingSpecs.bytesMeshcore),
      'max_name_chars': _value(SettingSpecs.nameLength),
      'passthrough_limit_per_min': _value(SettingSpecs.passthroughLimit),
      'relay_backlog': _backlog,
      'ignore_prefixes': _prefixes.text.split(' ').where((s) => s.isNotEmpty).toList(),
    });
    await widget.controller.updateConfig(next);
    if (mounted) Navigator.pop(context);
  }

  /// Every field back to the recommended value (not saved until Save).
  void _resetToRecommended() {
    setState(() {
      for (final e in _numbers.entries) {
        e.value.text = '${e.key.recommended}';
      }
      _tagMc.text = SettingSpecs.tagFromMeshcore.recommended;
      _tagMt.text = SettingSpecs.tagFromMeshtastic.recommended;
      _tagA.text = SettingSpecs.tagFromMeshtasticA.recommended;
      _tagB.text = SettingSpecs.tagFromMeshtasticB.recommended;
      _longNames = false;
      _backlog = false;
      _prefixes.text = '';
    });
  }

  Widget _section(BuildContext context, String title) => Padding(
    padding: const EdgeInsets.only(top: 16, bottom: 4),
    child: Text(title, style: Theme.of(context).textTheme.titleMedium),
  );

  Widget _number(NumberSetting s, {String? label}) =>
      NumberSettingField(spec: s, controller: _numbers[s]!, label: label);

  @override
  Widget build(BuildContext context) {
    final twoMt = _mode.twoMeshtastic;
    final (t1, t2) = _modeTags;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
        actions: [
          IconButton(
            tooltip: 'Back to recommended values',
            icon: const Icon(Icons.settings_backup_restore),
            onPressed: _resetToRecommended,
          ),
          TextButton(onPressed: _save, child: const Text('Save')),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            'The recommended values suit most meshes. Values outside the allowed range are refused; '
            'allowed values that can cause trouble show a warning. Changes apply as soon as you save.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          _section(context, 'Flood and loop protection'),
          _number(SettingSpecs.senderLimit),
          _number(SettingSpecs.dedupeMinutes),
          if (twoMt) _number(SettingSpecs.passthroughLimit),
          TagSettingField(
            spec: twoMt ? SettingSpecs.tagFromMeshtasticA : SettingSpecs.tagFromMeshcore,
            controller: t1,
            extraCheck: (t) => t == t2.text.trim() ? 'Must differ from the other tag' : null,
          ),
          TagSettingField(
            spec: twoMt ? SettingSpecs.tagFromMeshtasticB : SettingSpecs.tagFromMeshtastic,
            controller: t2,
            extraCheck: (t) => t == t1.text.trim() ? 'Must differ from the other tag' : null,
          ),
          _section(context, 'Airtime'),
          _number(SettingSpecs.gapMeshtastic, label: twoMt ? 'Pause between sends (both radios)' : null),
          if (!twoMt) _number(SettingSpecs.gapMeshcore),
          _section(context, 'Message format'),
          _number(SettingSpecs.bytesMeshtastic),
          if (!twoMt) _number(SettingSpecs.bytesMeshcore),
          _number(SettingSpecs.nameLength),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Use Meshtastic long names'),
            subtitle: const Text('Off: 4-character short names (recommended)'),
            value: _longNames,
            onChanged: (v) => setState(() => _longNames = v),
          ),
          _section(context, 'What is relayed'),
          TextField(
            controller: _prefixes,
            decoration: const InputDecoration(
              labelText: 'Do not relay messages starting with',
              helperText: 'Space separated, e.g. ! / (keeps bot commands local). Empty = relay everything.',
              helperMaxLines: 2,
            ),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Relay messages stored while disconnected'),
            subtitle: const Text(
              'Off (recommended): only relay messages heard while the bridge is connected. On: after a '
              'reconnect, old messages can arrive in a burst.',
            ),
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
