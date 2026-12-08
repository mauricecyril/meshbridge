// "ESP32 bridge" screen: set up and watch an ESP32 that bridges the two
// radios by itself (esp32/meshbridge_ble). The phone is only the remote
// control; the ESP32 makes and keeps the Bluetooth connections to the radios.

import 'package:material_ui/material_ui.dart';

import '../ble/radio_link.dart';
import '../core/bridge_core.dart';
import '../core/passthrough.dart';
import '../core/remote_proto.dart';
import '../service/remote_controller.dart';
import 'channel_pair_dialog.dart';
import 'firmware_update_page.dart';
import 'device_picker_page.dart';
import 'remote_setup_wizard.dart';
import 'remote_widgets.dart';
import '../service/settings_store.dart';

class RemoteBridgePage extends StatefulWidget {
  final RemoteController controller;
  const RemoteBridgePage({super.key, required this.controller});

  @override
  State<RemoteBridgePage> createState() => _RemoteBridgePageState();
}

class _RemoteBridgePageState extends State<RemoteBridgePage> {
  RemoteController get c => widget.controller;
  bool _pinDialogOpen = false;

  @override
  void initState() {
    super.initState();
    c.addListener(_onChange);
  }

  @override
  void dispose() {
    c.removeListener(_onChange);
    super.dispose();
  }

  // Shows prompts the bridge asked for: radio PINs and errors.
  void _onChange() {
    if (!mounted) return;
    final err = c.lastError;
    if (err != null) {
      c.clearError();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
    }
    final r = c.pinRequest;
    if (r != null && !_pinDialogOpen) {
      _pinDialogOpen = true;
      c.clearPinRequest();
      _askPin(r, prompt: true).whenComplete(() => _pinDialogOpen = false);
    }
  }

  Future<void> _askPin(RemoteRadioId r, {bool prompt = false}) async {
    final pin = await showDialog<String>(
      context: context,
      builder: (_) => PinDialog(radio: r, prompt: prompt, mode: c.mode),
    );
    if (pin != null) await c.setPin(r, pin);
  }

  Future<void> _chooseBridge() async {
    final b = await Navigator.of(context).push<SavedRadio>(
      MaterialPageRoute(
        builder: (_) => const DevicePickerPage(
          kind: 'Bridge board',
          serviceUuid: RemoteUuids.service,
          namePrefixes: ['MeshBridge'],
        ),
      ),
    );
    if (b == null) return;
    await c.chooseBridge(b);
    await _connect();
  }

  Future<void> _connect() async {
    final err = await c.connect();
    if (err != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
    }
  }

  Future<void> _openWizard() =>
      Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => RemoteSetupWizard(controller: c)));

  // True until both radios are paired and at least one channel pair exists:
  // the guided setup is then the first thing on the page.
  bool get _needsSetup => !c.connected || c.pairs.isEmpty || c.radios.values.any((s) => s.address == null);

  Future<void> _chooseRadio(RemoteRadioId r) async {
    final picked = await Navigator.of(context).push<RemoteFound>(
      MaterialPageRoute(
        builder: (_) => _RemoteScanPage(controller: c, radio: r),
      ),
    );
    if (picked == null || !mounted) return;
    final pin = await showDialog<String>(
      context: context,
      builder: (_) => PinDialog(radio: r, optional: true, mode: c.mode),
    );
    // null = dialog cancelled; '' = no PIN (radio uses none, or type it later)
    if (pin == null) return;
    // Choosing a radio here also starts pairing straight away.
    await c.pairRadio(r, picked.address, pin: pin.isEmpty ? null : pin);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final ready = c.connected;
        return Scaffold(
          appBar: AppBar(
            title: const Text('Bridge board'),
            actions: [if (ready) IconButton(tooltip: 'Refresh', icon: const Icon(Icons.refresh), onPressed: c.refresh)],
          ),
          body: ListView(
            padding: const EdgeInsets.all(12),
            children: [
              _setupCard(context),
              _bridgeCard(context),
              if (c.protocolMismatch)
                const Card(
                  child: ListTile(
                    leading: Icon(Icons.warning_amber),
                    title: Text(
                      'This app and the bridge firmware are different versions. '
                      'Some settings may not work until both are updated.',
                    ),
                  ),
                ),
              if (ready) ...[
                _modeCard(context),
                for (final r in RemoteRadioId.values) _radioCard(context, c.radios[r]!),
                _pairsCard(context),
                if (c.mode.twoMeshtastic) _passthroughCard(context),
                _statsCard(context),
                _firmwareCard(context),
                Wrap(
                  spacing: 8,
                  children: [
                    OutlinedButton.icon(
                      icon: const Icon(Icons.sync),
                      label: const Text('Reconnect radios'),
                      onPressed: c.reconnectRadios,
                    ),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.phonelink_lock),
                      label: const Text('Let another phone pair'),
                      onPressed: c.openPairingWindow,
                    ),
                  ],
                ),
              ],
              _logCard(context),
            ],
          ),
        );
      },
    );
  }

  Widget _firmwareCard(BuildContext context) {
    final h = c.hello;
    if (h == null) return const SizedBox.shrink();
    final st = c.otaStatus;
    final canUpdate = h.otaMode != OtaMode.none;
    return Card(
      child: ListTile(
        leading: const Icon(Icons.system_update),
        title: Text('Firmware ${h.firmware}'),
        subtitle: Text(
          c.confirmedUpdate ??
              (st != null && st.unconfirmed
                  ? 'New firmware on probation: confirming…'
                  : canUpdate
                  ? 'Update over Bluetooth from this phone.'
                  : 'Install new firmware once over USB to get updates over Bluetooth.'),
        ),
        trailing: TextButton(
          onPressed: () =>
              Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => FirmwareUpdatePage(remote: c))),
          child: const Text('Update'),
        ),
      ),
    );
  }

  Widget _setupCard(BuildContext context) {
    final prominent = _needsSetup;
    return Card(
      color: prominent ? Theme.of(context).colorScheme.primaryContainer : null,
      child: ListTile(
        leading: const Icon(Icons.auto_fix_high),
        title: const Text('Guided setup'),
        subtitle: Text(
          prominent
              ? 'Step by step: connect the bridge, pair both radios, choose channels, send a test.'
              : 'Run through the setup again, e.g. to swap a radio.',
        ),
        trailing: prominent
            ? FilledButton(onPressed: _openWizard, child: const Text('Start'))
            : TextButton(onPressed: _openWizard, child: const Text('Open')),
      ),
    );
  }

  Widget _bridgeCard(BuildContext context) {
    final b = c.bridge;
    final state = c.link.state;
    final color = switch (state) {
      LinkState.ready => Colors.green,
      LinkState.connecting => Colors.amber,
      LinkState.retrying => Colors.orange,
      LinkState.idle => Colors.grey,
    };
    final chip = c.hello?.chipLabel;
    final fw = c.hello != null ? '${chip != null ? ' · $chip' : ''} · firmware ${c.hello!.firmware}' : '';
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ListTile(
            leading: Icon(Icons.developer_board, color: color),
            title: Text(b == null ? 'No bridge chosen' : (b.name.isEmpty ? b.id : b.name)),
            subtitle: Text('${c.statusLine}$fw'),
            trailing: TextButton(onPressed: _chooseBridge, child: const Text('Choose')),
          ),
          if (c.link.pairingError != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(c.link.pairingError!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ),
          if (b != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: state == LinkState.idle
                  ? FilledButton.icon(icon: const Icon(Icons.link), label: const Text('Connect'), onPressed: _connect)
                  : OutlinedButton.icon(
                      icon: const Icon(Icons.link_off),
                      label: const Text('Disconnect'),
                      onPressed: c.disconnect,
                    ),
            ),
          if (b == null || state != LinkState.ready)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Text(
                'The first time, your phone asks for the bridge\'s 6-digit passkey. It is printed on the '
                'bridge\'s USB serial console (or set in its config.h). New phones can pair only during '
                'the 2 minutes after the bridge powers on or after you hold its BOOT button for 1 second.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
        ],
      ),
    );
  }

  /// What the bridge connects, and a way to switch (newer firmware only).
  Widget _modeCard(BuildContext context) {
    final m = c.mode;
    final other = m.twoMeshtastic ? BridgeMode.meshcoreMeshtastic : BridgeMode.meshtasticMeshtastic;
    return Card(
      child: ListTile(
        leading: const Icon(Icons.swap_horiz),
        title: Text('Bridges ${m.meshtasticName} ⇄ ${m.otherName}'),
        subtitle: Text(
          c.switchingMode
              ? 'Switching; the bridge restarts and the app reconnects…'
              : c.supportsModes
              ? (m.twoMeshtastic
                    ? 'Two Meshtastic radios on different presets or frequencies (e.g. LongFast and LongTurbo).'
                    : 'A Meshtastic radio and a MeshCore companion radio.')
              : 'Update the bridge firmware to also bridge two Meshtastic radios.',
        ),
        isThreeLine: true,
        trailing: c.supportsModes && !c.switchingMode
            ? TextButton(
                onPressed: () async {
                  final ok = await _confirm(
                    context,
                    'Bridge ${other.meshtasticName} ⇄ ${other.otherName}?',
                    'The bridge forgets its ${m.otherName} radio, sets the channel pairs back to primary ⇄ primary, '
                        'and restarts. Then choose the ${other.otherName} radio. The guided setup walks you through it.',
                  );
                  if (ok) await c.setMode(other);
                },
                child: const Text('Switch'),
              )
            : null,
      ),
    );
  }

  Widget _radioCard(BuildContext context, RemoteRadioStatus s) {
    final color = switch (s.state) {
      RemoteRadioState.ready => Colors.green,
      RemoteRadioState.off => Colors.grey,
      RemoteRadioState.waiting => Colors.orange,
      _ => Colors.amber,
    };
    final lines = <String>[
      s.address == null ? 'No radio chosen' : '${s.name ?? 'Radio'} · ${s.address}',
      '${s.state.label} · PIN ${s.hasPin ? 'stored' : 'not stored'}',
    ];
    return Card(
      child: Column(
        children: [
          ListTile(
            leading: Icon(Icons.router, color: color),
            title: Text(
              c.mode.twoMeshtastic
                  ? '${c.radioLabel(s.radio)} radio'
                  : (s.radio == RemoteRadioId.meshtastic ? 'Meshtastic radio' : 'MeshCore radio (BLE companion)'),
            ),
            subtitle: Text(lines.join('\n')),
            isThreeLine: true,
          ),
          if (s.address != null && s.state != RemoteRadioState.ready)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: RadioPairingProgress(status: s, failure: c.lastFailure[s.radio]),
            ),
          if (c.lastFailure[s.radio] != null && s.state != RemoteRadioState.ready)
            FailureCard(
              failure: c.lastFailure[s.radio]!,
              onRetry: () => c.repair(s.radio),
              onChangePin: () => _askPin(s.radio),
              onChooseOther: () => _chooseRadio(s.radio),
              mode: c.mode,
            ),
          if (s.waitingForPin)
            ListTile(
              leading: const Icon(Icons.pin),
              title: const Text('The radio is asking for its pairing PIN'),
              trailing: FilledButton(onPressed: () => _askPin(s.radio, prompt: true), child: const Text('Enter PIN')),
            ),
          OverflowBar(
            alignment: MainAxisAlignment.end,
            children: [
              TextButton(onPressed: () => _chooseRadio(s.radio), child: const Text('Choose')),
              if (s.address != null) TextButton(onPressed: () => _askPin(s.radio), child: const Text('Set PIN')),
              if (s.address != null)
                TextButton(
                  onPressed: () => c.repair(s.radio),
                  child: Text(s.state == RemoteRadioState.ready ? 'Pair again' : 'Pair now'),
                ),
              if (s.address != null)
                TextButton(
                  onPressed: () async {
                    final ok = await _confirm(
                      context,
                      'Forget this ${c.radioLabel(s.radio)} radio?',
                      'The bridge disconnects from it and forgets its pairing.',
                    );
                    if (ok) await c.forgetRadio(s.radio);
                  },
                  child: const Text('Forget'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _pairsCard(BuildContext context) {
    return Card(
      child: Column(
        children: [
          ListTile(
            title: const Text('Channel pairs'),
            subtitle: Text(
              c.mode.twoMeshtastic && (c.hello?.passthrough ?? Passthrough.off) == Passthrough.all
                  ? 'Only these channels are bridged. Direct messages cross encrypted (passthrough).'
                  : 'Only these channels are bridged. Direct messages never are.',
            ),
            trailing: IconButton(
              tooltip: 'Add pair',
              icon: const Icon(Icons.add),
              onPressed: c.pairs.length >= 16
                  ? null
                  : () async {
                      final p = await showDialog<ChannelPair>(
                        context: context,
                        builder: (_) => ChannelPairDialog(mode: c.mode),
                      );
                      if (p != null) await c.addPair(p);
                    },
            ),
          ),
          if (c.pairs.isEmpty) const ListTile(dense: true, title: Text('None: nothing is bridged yet.')),
          for (final p in c.pairs)
            ListTile(
              dense: true,
              title: Text(pairLabel(p, c.mode)),
              subtitle: c.mode.twoMeshtastic && (c.passthrough?.setting ?? Passthrough.off) != Passthrough.off
                  ? Text(c.pairCrossesEncrypted(p) ? 'crosses encrypted (same channel on both radios)' : 'crosses as tagged text')
                  : null,
              trailing: IconButton(
                tooltip: 'Remove',
                icon: const Icon(Icons.delete_outline),
                onPressed: () => c.removePair(p),
              ),
            ),
        ],
      ),
    );
  }

  /// Meshtastic-to-Meshtastic: whether channels with the same name and key
  /// on both radios cross as the original encrypted packets.
  Widget _passthroughCard(BuildContext context) {
    final small = Theme.of(context).textTheme.bodySmall;
    if (!c.supportsPassthrough) {
      return const Card(
        child: ListTile(
          leading: Icon(Icons.lock_outline),
          title: Text('Encrypted passthrough'),
          subtitle: Text('Update the bridge firmware to pass encrypted channels and direct messages through.'),
        ),
      );
    }
    final current = c.passthrough?.setting ?? c.hello?.passthrough ?? Passthrough.off;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Encrypted passthrough', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            SegmentedButton<Passthrough>(
              segments: const [
                ButtonSegment(value: Passthrough.off, label: Text('Off')),
                ButtonSegment(value: Passthrough.channels, label: Text('Channels')),
                ButtonSegment(value: Passthrough.all, label: Text('Channels + DMs')),
              ],
              selected: {current},
              onSelectionChanged: (v) => c.setPassthrough(v.first),
            ),
            const SizedBox(height: 8),
            Text(
              'Off: every channel pair crosses as tagged text ("[MTA] Name: hi").\n'
              'Channels: a pair whose two slots hold the same channel (same name AND key) crosses as the original '
              'encrypted messages: the real sender, in that channel, no tag. The bridge never sees the text. '
              'Other pairs stay tagged text.\n'
              'Channels + DMs: also direct messages to people on the other mesh.\n'
              'The first time, the bridge turns on MQTT "proxy to client" and channel uplink/downlink on both '
              'radios; they restart once.',
              style: small,
            ),
            if (c.passthrough case final pt? when pt.setting != Passthrough.off) ...[
              const SizedBox(height: 8),
              Text('Status: ${pt.stateText} · A → B ${pt.aToB} · B → A ${pt.bToA}', style: small),
            ],
          ],
        ),
      ),
    );
  }

  Widget _statsCard(BuildContext context) {
    final s = c.stats;
    if (s == null) return const SizedBox.shrink();
    // Each figure gets a quarter of the width and shrinks to fit, so large
    // system font sizes don't overflow the row.
    Widget stat(String label, String value) => Expanded(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Column(
          children: [
            Text(value, style: Theme.of(context).textTheme.titleLarge),
            Text(label, style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      ),
    );
    final up = Duration(seconds: s.uptimeSeconds);
    final boot = s.bootReasonText;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                stat('To ${c.mode.meshtasticName}', '${s.toMeshtastic}'),
                stat('To ${c.mode.otherName}', '${s.toMeshcore}'),
                stat('Not relayed', '${s.dropped}'),
                stat('Up', up.inHours > 0 ? '${up.inHours}h' : '${up.inMinutes}m'),
              ],
            ),
            if (boot != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'Last start: $boot. It reconnects to the radios by itself.',
                  style: Theme.of(context).textTheme.bodySmall,
                  textAlign: TextAlign.center,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _logCard(BuildContext context) {
    final entries = c.logNewestFirst.take(60).toList();
    if (entries.isEmpty) return const SizedBox.shrink();
    String hhmmss(DateTime t) =>
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const ListTile(title: Text('Activity'), dense: true),
          for (final e in entries)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: Text('${hhmmss(e.time)}  ${e.text}', style: Theme.of(context).textTheme.bodySmall),
            ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  static Future<bool> _confirm(BuildContext context, String title, String body) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('OK')),
        ],
      ),
    );
    return ok ?? false;
  }
}

/// Asks the bridge to scan and lists the radios it finds. Returns the one
/// the user taps.
class _RemoteScanPage extends StatefulWidget {
  final RemoteController controller;
  final RemoteRadioId radio;
  const _RemoteScanPage({required this.controller, required this.radio});

  @override
  State<_RemoteScanPage> createState() => _RemoteScanPageState();
}

class _RemoteScanPageState extends State<_RemoteScanPage> {
  bool _showAll = false;

  @override
  void initState() {
    super.initState();
    widget.controller.scan();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final list = _showAll
            ? (c.found.values.toList()..sort((a, b) => b.rssi.compareTo(a.rssi)))
            : c.candidatesFor(widget.radio);
        return Scaffold(
          appBar: AppBar(
            title: Text('${c.radioLabel(widget.radio)} radios near the bridge'),
            actions: [
              if (c.scanning)
                const Padding(
                  padding: EdgeInsets.all(16),
                  child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
                )
              else
                IconButton(tooltip: 'Scan again', icon: const Icon(Icons.refresh), onPressed: c.scan),
            ],
          ),
          body: ListView(
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  'The bridge is scanning, not your phone. Switch the radio on, make sure Bluetooth is enabled '
                  'on it, and disconnect it from any other phone or app.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              SwitchListTile(
                title: const Text('Show every radio found'),
                value: _showAll,
                onChanged: (v) => setState(() => _showAll = v),
              ),
              for (final f in list)
                ListTile(
                  leading: const Icon(Icons.router),
                  title: Text(f.name.isEmpty ? 'Unnamed radio' : f.name),
                  subtitle: Text('${f.address} · ${f.kind?.label ?? 'unknown'}'),
                  trailing: Text('${f.rssi} dBm'),
                  onTap: () => Navigator.pop(context, f),
                ),
              if (list.isEmpty && !c.scanning)
                const ListTile(title: Text('No radios found. Tap refresh to scan again.')),
            ],
          ),
        );
      },
    );
  }
}
