// Guided setup for the ESP32 Bluetooth bridge: one screen per step, written
// for someone doing this for the first time.
//
//   1. Before you start   what to prepare on the radios
//   2. Bridge             find the ESP32, pair the phone with its passkey
//   3. What to bridge     MeshCore ⇄ Meshtastic, or two Meshtastic radios
//                         (e.g. LongFast ⇄ LongTurbo)
//   4. Meshtastic radio   bridge scans → tap the radio → PIN → Pair, live progress
//                         (radio A in Meshtastic-to-Meshtastic mode)
//   5. MeshCore radio     same (or Meshtastic radio B)
//   6. Channels           which channels are bridged
//   7. Test               bridge sends a test message into both meshes
//   8. Done
//
// The wizard only drives RemoteController; the ESP32 does the scanning and
// pairing. Every step can be left and resumed: it shows what the bridge
// already has.

import 'package:material_ui/material_ui.dart';

import '../ble/radio_link.dart';
import '../core/bridge_core.dart';
import '../core/remote_proto.dart';
import '../service/remote_controller.dart';
import '../service/settings_store.dart';
import 'channel_pair_dialog.dart';
import 'device_picker_page.dart';
import 'remote_widgets.dart';

enum _Step { intro, bridge, mode, meshtastic, meshcore, channels, test, done }

class RemoteSetupWizard extends StatefulWidget {
  final RemoteController controller;
  const RemoteSetupWizard({super.key, required this.controller});

  @override
  State<RemoteSetupWizard> createState() => _RemoteSetupWizardState();
}

class _RemoteSetupWizardState extends State<RemoteSetupWizard> {
  RemoteController get c => widget.controller;
  _Step _step = _Step.intro;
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

  // PIN prompts can arrive on any step (e.g. a radio re-pairing).
  void _onChange() {
    final r = c.pinRequest;
    if (!mounted || r == null || _pinDialogOpen) return;
    _pinDialogOpen = true;
    c.clearPinRequest();
    showDialog<String>(
          context: context,
          builder: (_) => PinDialog(radio: r, promptFrom: c, mode: c.mode),
        )
        .then((pin) async {
          if (pin != null) await c.answerPin(r, pin);
        })
        .whenComplete(() => _pinDialogOpen = false);
  }

  bool get _canContinue => switch (_step) {
    _Step.intro => true,
    _Step.bridge => c.connected,
    _Step.mode => c.connected && !c.switchingMode,
    _Step.meshtastic =>
      c.radios[RemoteRadioId.meshtastic]!.state == RemoteRadioState.ready,
    _Step.meshcore =>
      c.radios[RemoteRadioId.meshcore]!.state == RemoteRadioState.ready,
    _Step.channels => c.pairs.isNotEmpty,
    _Step.test => true,
    _Step.done => true,
  };

  // Radio steps can be skipped (e.g. set up one radio now, the other later).
  bool get _canSkip =>
      _step == _Step.meshtastic ||
      _step == _Step.meshcore ||
      _step == _Step.test;

  void _next() {
    if (_step == _Step.done) {
      Navigator.of(context).pop();
      return;
    }
    setState(() => _step = _Step.values[_step.index + 1]);
  }

  void _back() {
    if (_step == _Step.intro) {
      Navigator.of(context).pop();
      return;
    }
    setState(() => _step = _Step.values[_step.index - 1]);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        // Losing the bridge mid-way sends the user back to the bridge step.
        final needsBridge =
            _step.index > _Step.bridge.index &&
            _step != _Step.done &&
            !c.connected;
        final total = _Step.values.length - 1; // "done" isn't counted
        return Scaffold(
          appBar: AppBar(
            title: const Text('Set up the bridge board'),
            bottom: PreferredSize(
              preferredSize: const Size.fromHeight(4),
              child: LinearProgressIndicator(
                value: (_step.index + 1) / (total + 1),
              ),
            ),
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
            children: [
              if (_step != _Step.done)
                Text(
                  'Step ${_step.index + 1} of $total',
                  style: Theme.of(context).textTheme.labelLarge,
                ),
              const SizedBox(height: 4),
              if (needsBridge) _bridgeLostCard(context),
              ...switch (_step) {
                _Step.intro => _intro(context),
                _Step.bridge => _bridge(context),
                _Step.mode => _modeStep(context),
                _Step.meshtastic => [
                  _RadioStep(controller: c, radio: RemoteRadioId.meshtastic),
                ],
                _Step.meshcore => [
                  _RadioStep(controller: c, radio: RemoteRadioId.meshcore),
                ],
                _Step.channels => _channels(context),
                _Step.test => _test(context),
                _Step.done => _done(context),
              },
            ],
          ),
          bottomNavigationBar: SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                children: [
                  TextButton(
                    onPressed: _back,
                    child: Text(_step == _Step.intro ? 'Cancel' : 'Back'),
                  ),
                  const Spacer(),
                  if (_canSkip && !_canContinue)
                    TextButton(
                      onPressed: _next,
                      child: const Text('Skip for now'),
                    ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _canContinue && !needsBridge ? _next : null,
                    child: Text(switch (_step) {
                      _Step.intro => 'Start',
                      _Step.done => 'Finish',
                      _ => 'Next',
                    }),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // ------------------------------------------------------------------ steps

  static Widget _h(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Text(text, style: Theme.of(context).textTheme.headlineSmall),
  );

  static Widget _p(String text) =>
      Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(text));

  static Widget _bullet(BuildContext context, IconData icon, String text) =>
      ListTile(
        contentPadding: EdgeInsets.zero,
        dense: true,
        leading: Icon(icon, color: Theme.of(context).colorScheme.primary),
        title: Text(text),
      );

  List<Widget> _intro(BuildContext context) => [
    _h(context, 'Before you start'),
    _p(
      'The bridge board connects to two radios over Bluetooth and passes channel messages between '
      'them, day and night: a MeshCore radio and a Meshtastic radio, or two Meshtastic radios on different '
      'presets (for example LongFast and LongTurbo). This phone is only used to set it up. It takes about '
      '5 minutes.',
    ),
    _bullet(
      context,
      Icons.developer_board,
      'The bridge board (a plain ESP32 such as an M5Stack AtomS3, or an nRF52840) is flashed and powered. Keep its USB serial '
      'console open the first time, unless the board has a screen: it shows the 6-digit passkey you need in step 2.',
    ),
    _bullet(
      context,
      Icons.router,
      'Meshtastic radio: Bluetooth on, Wi-Fi off. Easiest: Settings › Bluetooth › '
      'Pairing mode › Fixed PIN (default 123456).',
    ),
    _bullet(
      context,
      Icons.router_outlined,
      'MeshCore radio: "Companion – BLE" firmware. Note its Bluetooth PIN '
      '(default 123456, or the one on its screen).',
    ),
    _bullet(
      context,
      Icons.settings_input_antenna,
      'Or, for two Meshtastic radios: set each one\'s preset in the Meshtastic app first (Settings › LoRa › '
      'Modem preset), for example radio A on LongFast and radio B on LongTurbo. They must not use the same preset '
      'and frequency slot, or they would be on one mesh with nothing to bridge.',
    ),
    _bullet(
      context,
      Icons.phonelink_erase,
      'Disconnect both radios from the Meshtastic and MeshCore apps. A radio '
      'talks to only one device at a time, and from now on that is the bridge.',
    ),
    _bullet(
      context,
      Icons.place,
      'Put the bridge within a few metres of both radios.',
    ),
  ];

  List<Widget> _bridge(BuildContext context) {
    final b = c.bridge;
    final state = c.link.state;
    return [
      _h(context, 'Connect to the bridge'),
      _p(
        'Your phone pairs with the bridge once, using the bridge\'s 6-digit passkey. A bridge with a '
        'screen shows it after you hold its button for 1 second. Otherwise it is printed on the bridge\'s USB '
        'serial console at every start ("Control passkey for the phone app: …"), or it is the CONTROL_PASSKEY '
        'set in config.h.',
      ),
      Card(
        child: ListTile(
          leading: const Icon(Icons.timer_outlined),
          title: const Text('New phones can pair only for 2 minutes'),
          subtitle: const Text(
            '…after the bridge powers on, or after you hold its button (often marked BOOT) for 1 second. '
            'Do that now if the bridge has been on for a while.',
          ),
        ),
      ),
      const SizedBox(height: 8),
      if (state == LinkState.ready)
        Card(
          child: ListTile(
            leading: Icon(Icons.check_circle, color: Colors.green.shade600),
            title: Text(
              'Connected to ${b?.name.isNotEmpty == true ? b!.name : 'the bridge'}',
            ),
            subtitle: Text(
              '${c.hello?.chipLabel != null ? '${c.hello!.chipLabel} · ' : ''}Firmware ${c.hello?.firmware ?? '…'}',
            ),
          ),
        )
      else if (state == LinkState.connecting)
        const Card(
          child: ListTile(
            leading: SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            title: Text('Connecting…'),
            subtitle: Text(
              'When your phone asks for a PIN or passkey, type the bridge\'s 6-digit passkey.',
            ),
          ),
        )
      else ...[
        if (c.link.pairingError != null)
          Card(
            color: Theme.of(context).colorScheme.errorContainer,
            child: const ListTile(
              leading: Icon(Icons.error_outline),
              title: Text('The phone couldn\'t pair with the bridge'),
              subtitle: Text(
                'Hold the bridge\'s button for 1 second (opens pairing for 2 minutes), check '
                'the passkey on its screen or console, then tap Try again. If you paired this phone before a factory '
                'reset, first remove "MeshBridge-…" from your phone\'s Bluetooth settings.',
              ),
            ),
          ),
        if (state == LinkState.retrying)
          Card(
            child: ListTile(
              leading: const Icon(Icons.sync),
              title: const Text('Trying to reach the bridge…'),
              subtitle: Text(
                'Is it powered and nearby? Next try in about ${c.link.retryInSeconds} s.',
              ),
            ),
          ),
        const SizedBox(height: 8),
        if (b != null)
          FilledButton.icon(
            icon: const Icon(Icons.link),
            label: Text(
              c.link.pairingError != null
                  ? 'Try again'
                  : 'Connect to ${b.name.isEmpty ? b.id : b.name}',
            ),
            onPressed: _connect,
          ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          icon: const Icon(Icons.search),
          label: Text(
            b == null ? 'Find my bridge' : 'Choose a different bridge',
          ),
          onPressed: _findBridge,
        ),
      ],
    ];
  }

  List<Widget> _modeStep(BuildContext context) {
    Widget option(BridgeMode m, IconData icon, String title, String text) {
      final selected = c.mode == m;
      return Card(
        color: selected ? Theme.of(context).colorScheme.primaryContainer : null,
        child: ListTile(
          leading: Icon(icon),
          title: Text(title),
          subtitle: Text(text),
          isThreeLine: true,
          trailing: Icon(
            selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
            color: Theme.of(context).colorScheme.primary,
          ),
          onTap: !c.supportsModes || c.switchingMode || selected ? null : () => _switchMode(m),
        ),
      );
    }

    return [
      _h(context, 'What do you want to bridge?'),
      _p('Pick the two radios the bridge connects. You can change this later.'),
      option(
        BridgeMode.meshcoreMeshtastic,
        Icons.swap_horiz,
        'MeshCore ⇄ Meshtastic',
        'A MeshCore companion radio and a Meshtastic radio.',
      ),
      option(
        BridgeMode.meshtasticMeshtastic,
        Icons.compare_arrows,
        'Meshtastic ⇄ Meshtastic',
        'Two Meshtastic radios on meshes that can\'t hear each other, for example one on LongFast and one on '
            'LongTurbo, or the same preset on two frequency slots.',
      ),
      if (c.switchingMode)
        const Card(
          child: ListTile(
            leading: SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5)),
            title: Text('Switching…'),
            subtitle: Text('The bridge restarts. The app reconnects by itself in a few seconds.'),
          ),
        ),
      if (!c.supportsModes)
        _p(
          'This bridge\'s firmware bridges MeshCore and Meshtastic only. To bridge two Meshtastic radios, '
          'update its firmware first (Bridge board screen › Firmware › Update), then come back here.',
        ),
      if (c.mode.twoMeshtastic)
        _p(
          'In the next two steps, pair Meshtastic radio A, then radio B. Messages from A appear on B with "[MTA]" '
          'in front, and messages from B appear on A with "[MTB]".',
        ),
    ];
  }

  Future<void> _switchMode(BridgeMode m) async {
    final hasOther = c.radios[RemoteRadioId.meshcore]!.address != null;
    if (hasOther) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('Bridge ${m.meshtasticName} ⇄ ${m.otherName}?'),
          content: Text(
            'The bridge forgets its ${c.mode.otherName} radio, sets the channel pairs back to primary ⇄ primary, '
            'and restarts.',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Switch')),
          ],
        ),
      );
      if (ok != true) return;
    }
    await c.setMode(m);
  }

  Future<void> _findBridge() async {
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

  List<Widget> _channels(BuildContext context) => [
    _h(context, 'Choose which channels are bridged'),
    _p(
      c.mode.twoMeshtastic
          ? 'Each pair links a channel slot on Meshtastic radio A to a channel slot on radio B. Only these '
                'channels are bridged; direct messages never are. Slot 0 is each radio\'s primary channel. To be '
                'heard on the other side, the channel there needs the same name and key as the people using it '
                '(the primary channel with the default key works out of the box).'
          : 'Each pair links a MeshCore channel slot to a Meshtastic channel slot. Only these channels are '
                'bridged; direct messages never are. Slot 0 is MeshCore\'s Public channel and Meshtastic\'s primary '
                'channel (e.g. LongFast).',
    ),
    Card(
      child: Column(
        children: [
          if (c.pairs.isEmpty)
            const ListTile(title: Text('No channel pairs yet.')),
          for (final p in c.pairs)
            ListTile(
              leading: const Icon(Icons.swap_horiz),
              title: Text(pairLabel(p, c.mode)),
              subtitle: Text(directionText(p.direction, c.mode)),
              trailing: IconButton(
                tooltip: 'Remove',
                icon: const Icon(Icons.delete_outline),
                onPressed: () => c.removePair(p),
              ),
            ),
        ],
      ),
    ),
    const SizedBox(height: 8),
    if (!c.pairs.contains(const ChannelPair(meshcore: 0, meshtastic: 0)))
      FilledButton.tonalIcon(
        icon: const Icon(Icons.auto_awesome),
        label: Text(
          c.mode.twoMeshtastic ? 'Add the usual pair: primary ⇄ primary' : 'Add the usual pair: Public ⇄ primary',
        ),
        onPressed: () =>
            c.addPair(const ChannelPair(meshcore: 0, meshtastic: 0)),
      ),
    const SizedBox(height: 8),
    OutlinedButton.icon(
      icon: const Icon(Icons.add),
      label: const Text('Add another pair'),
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
  ];

  List<Widget> _test(BuildContext context) {
    final r = c.testResult;
    final s = c.stats;
    final m = c.mode;
    return [
      _h(context, 'Send a test message'),
      _p(
        m.twoMeshtastic
            ? 'The bridge sends "meshbridge: test message from the bridge" into both meshes, on your first channel '
                  'pair. Check that it shows up in the Meshtastic app on a phone connected to a radio on each mesh '
                  '(one on radio A\'s preset, one on radio B\'s).'
            : 'The bridge sends "meshbridge: test message from the bridge" into both meshes, on your first channel '
                  'pair. Check that it shows up in the Meshtastic app and in the MeshCore app (on another device).',
      ),
      FilledButton.icon(
        icon: const Icon(Icons.send),
        label: const Text('Send test message'),
        onPressed: c.sendTest,
      ),
      const SizedBox(height: 12),
      if (r != null)
        Card(
          child: Column(
            children: [
              ListTile(
                leading: Icon(
                  r.meshtastic ? Icons.check_circle : Icons.error_outline,
                  color: r.meshtastic
                      ? Colors.green.shade600
                      : Theme.of(context).colorScheme.error,
                ),
                title: Text(
                  r.meshtastic
                      ? 'Sent into ${m.meshtasticName} channel ${r.mtChannel}'
                      : 'Not sent to ${m.meshtasticName}: radio not connected',
                ),
              ),
              ListTile(
                leading: Icon(
                  r.meshcore ? Icons.check_circle : Icons.error_outline,
                  color: r.meshcore
                      ? Colors.green.shade600
                      : Theme.of(context).colorScheme.error,
                ),
                title: Text(
                  r.meshcore
                      ? 'Sent into ${m.otherName} channel ${r.mcChannel}'
                      : 'Not sent to ${m.otherName}: radio not connected',
                ),
              ),
            ],
          ),
        ),
      const SizedBox(height: 8),
      _p(
        'Then try it for real: send a message on a bridged channel from one app. It should appear on the other '
        'mesh with ${m.twoMeshtastic ? '"[MTA]" or "[MTB]"' : '"[MC]" or "[MT]"'} and the sender\'s name in front.',
      ),
      if (s != null)
        Text(
          'Relayed so far: ${s.toMeshtastic} to ${m.meshtasticName}, ${s.toMeshcore} to ${m.otherName}.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      TextButton.icon(
        icon: const Icon(Icons.refresh),
        label: const Text('Refresh counters'),
        onPressed: c.refresh,
      ),
    ];
  }

  List<Widget> _done(BuildContext context) {
    final mt = c.radios[RemoteRadioId.meshtastic]!,
        mc = c.radios[RemoteRadioId.meshcore]!;
    return [
      Icon(
        Icons.celebration,
        size: 56,
        color: Theme.of(context).colorScheme.primary,
      ),
      const SizedBox(height: 8),
      _h(context, 'The bridge is set up'),
      _bullet(
        context,
        mt.state == RemoteRadioState.ready ? Icons.check_circle : Icons.pending,
        '${c.mode.meshtasticName} radio: ${mt.state.label}',
      ),
      _bullet(
        context,
        mc.state == RemoteRadioState.ready ? Icons.check_circle : Icons.pending,
        '${c.mode.otherName} radio: ${mc.state.label}',
      ),
      _bullet(
        context,
        Icons.swap_horiz,
        '${c.pairs.length} channel pair${c.pairs.length == 1 ? '' : 's'}',
      ),
      const SizedBox(height: 8),
      _p(
        'Everything is saved on the bridge. It reconnects to the radios by itself after power cuts or if a '
        'radio restarts, and keeps working when this phone is away. Come back to the bridge board screen any '
        'time to check on it.',
      ),
    ];
  }

  Widget _bridgeLostCard(BuildContext context) => Card(
    color: Theme.of(context).colorScheme.errorContainer,
    child: ListTile(
      leading: const Icon(Icons.link_off),
      title: const Text('Lost the connection to the bridge'),
      subtitle: const Text(
        'The app is reconnecting. If it doesn\'t, go back to step 2.',
      ),
      trailing: TextButton(
        onPressed: () => setState(() => _step = _Step.bridge),
        child: const Text('Step 2'),
      ),
    ),
  );
}

// ---------------------------------------------------------------------------
// One radio: pick it from the bridge's scan, say how it pairs, pair, watch.
// ---------------------------------------------------------------------------

enum _PinMode { fixed, onScreen, none }

class _RadioStep extends StatefulWidget {
  final RemoteController controller;
  final RemoteRadioId radio;
  const _RadioStep({required this.controller, required this.radio});

  @override
  State<_RadioStep> createState() => _RadioStepState();
}

class _RadioStepState extends State<_RadioStep> {
  RemoteController get c => widget.controller;
  RemoteRadioId get r => widget.radio;

  RemoteFound? _picked;
  _PinMode _mode = _PinMode.fixed;
  final _pin = TextEditingController(text: '123456');
  bool _choosing = false; // user asked to pick a (different) radio
  bool _pairingStarted = false;

  @override
  void initState() {
    super.initState();
    final s = c.radios[r]!;
    _choosing = s.address == null;
    if (_choosing) _scanSoon();
  }

  // Scans after this frame: initState/didUpdateWidget run during a build,
  // and the scan notifies the controller's listeners straight away.
  void _scanSoon() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted && c.connected) c.scan();
  });

  @override
  void didUpdateWidget(_RadioStep old) {
    super.didUpdateWidget(old);
    if (old.radio != widget.radio) {
      _picked = null;
      _pairingStarted = false;
      _choosing = c.radios[r]!.address == null;
      if (_choosing) _scanSoon();
    }
  }

  @override
  void dispose() {
    _pin.dispose();
    super.dispose();
  }

  bool get _pinValid => _mode != _PinMode.fixed || isValidPin(_pin.text);

  Future<void> _pair() async {
    final f = _picked;
    if (f == null || !_pinValid) return;
    setState(() {
      _pairingStarted = true;
      _choosing = false;
    });
    await c.pairRadio(
      r,
      f.address,
      pin: _mode == _PinMode.fixed ? _pin.text : null,
    );
  }

  void _chooseAgain() {
    setState(() {
      _choosing = true;
      _pairingStarted = false;
      _picked = null;
    });
    c.scan();
  }

  void _changePin() => setState(() {
    _choosing = true;
    _pairingStarted = false;
    // Keep the radio picked; only the PIN changes.
    final s = c.radios[r]!;
    if (_picked == null && s.address != null) {
      _picked = RemoteFound(s.address!, r, 0, s.name ?? '');
    }
  });

  @override
  Widget build(BuildContext context) {
    final s = c.radios[r]!;
    final failure = c.lastFailure[r];
    final mode = c.mode;
    final isMt = r.isMeshtasticIn(mode);
    final title = mode.twoMeshtastic
        ? 'Pair ${c.radioLabel(r)} (${r == RemoteRadioId.meshtastic ? 'e.g. LongFast' : 'e.g. LongTurbo'})'
        : 'Pair the ${c.radioLabel(r)} radio';
    final children = <Widget>[
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Text(title, style: Theme.of(context).textTheme.headlineSmall),
      ),
    ];

    if (!_choosing && s.address != null) {
      // Pairing in progress, done, or failed.
      children.addAll([
        Card(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ListTile(
                  leading: const Icon(Icons.router),
                  title: Text(s.name ?? _picked?.name ?? 'Radio'),
                  subtitle: Text(
                    '${s.address} · PIN ${s.hasPin ? 'stored on the bridge' : 'not stored'}',
                  ),
                ),
                RadioPairingProgress(status: s, failure: failure),
              ],
            ),
          ),
        ),
        if (s.waitingForPin)
          FilledButton.icon(
            icon: const Icon(Icons.pin),
            label: const Text('Type the PIN shown on the radio'),
            onPressed: () async {
              final pin = await showDialog<String>(
                context: context,
                builder: (_) => PinDialog(radio: r, promptFrom: c, mode: mode),
              );
              if (pin != null) await c.answerPin(r, pin);
            },
          ),
        if (failure != null && s.state != RemoteRadioState.ready)
          FailureCard(
            failure: failure,
            onRetry: () => c.repair(r),
            onChangePin: _changePin,
            onChooseOther: _chooseAgain,
            mode: mode,
          ),
        if (s.state == RemoteRadioState.ready)
          Text(
            'Paired. The bridge remembers this radio and reconnects to it by itself.',
            style: Theme.of(context).textTheme.bodyMedium,
          ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: [
            if (!_pairingStarted && s.state != RemoteRadioState.ready)
              FilledButton.icon(
                icon: const Icon(Icons.link),
                label: const Text('Pair now'),
                onPressed: () => c.repair(r),
              ),
            TextButton(
              onPressed: _chooseAgain,
              child: const Text('Use a different radio'),
            ),
          ],
        ),
      ]);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      );
    }

    // Choosing a radio and its PIN.
    final found = c.candidatesFor(r);
    children.addAll([
      const Text('1. Tap your radio. The bridge is scanning, not your phone.'),
      const SizedBox(height: 8),
      Card(
        child: Column(
          children: [
            for (final f in found)
              ListTile(
                leading: Icon(
                  _picked?.address == f.address
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  color: Theme.of(context).colorScheme.primary,
                ),
                title: Text(f.name.isEmpty ? 'Unnamed radio' : f.name),
                subtitle: Text(f.address),
                trailing: _SignalIcon(rssi: f.rssi),
                selected: _picked?.address == f.address,
                onTap: () => setState(() => _picked = f),
              ),
            if (c.scanning)
              const ListTile(
                leading: SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2.5),
                ),
                title: Text('Scanning (about 10 seconds)…'),
              )
            else ...[
              if (found.isEmpty)
                ListTile(
                  leading: const Icon(Icons.help_outline),
                  title: Text('No ${isMt ? 'Meshtastic' : 'MeshCore'} radio found'),
                  subtitle: Text(
                    isMt
                        ? 'Is it on, with Bluetooth on and Wi-Fi off, and disconnected from your phone?'
                        : 'Is it on, running "Companion – BLE" firmware, and disconnected from your phone?',
                  ),
                ),
              ListTile(
                leading: const Icon(Icons.refresh),
                title: const Text('Scan again'),
                onTap: c.scan,
              ),
            ],
          ],
        ),
      ),
      const SizedBox(height: 16),
      Text('2. How does this radio pair?'),
      const SizedBox(height: 8),
      SegmentedButton<_PinMode>(
        segments: const [
          ButtonSegment(value: _PinMode.fixed, label: Text('Fixed PIN')),
          ButtonSegment(value: _PinMode.onScreen, label: Text('PIN on screen')),
          ButtonSegment(value: _PinMode.none, label: Text('No PIN')),
        ],
        selected: {_mode},
        onSelectionChanged: (v) => setState(() => _mode = v.first),
      ),
      const SizedBox(height: 8),
      switch (_mode) {
        _PinMode.fixed => TextField(
          controller: _pin,
          keyboardType: TextInputType.number,
          maxLength: 6,
          obscureText: false,
          decoration: InputDecoration(
            labelText: 'PIN (6 digits)',
            helperText: isMt
                ? 'Meshtastic app › Settings › Bluetooth › Fixed PIN (default 123456)'
                : 'The MeshCore companion\'s BLE PIN (default 123456)',
            errorText: _pin.text.isEmpty || isValidPin(_pin.text)
                ? null
                : 'Six digits, e.g. 123456',
          ),
          onChanged: (_) => setState(() {}),
        ),
        _PinMode.onScreen => const Text(
          'When the bridge starts pairing, the radio shows a 6-digit PIN on its screen '
          'and this app asks you to type it. You have about 30 seconds, so keep this app open and the radio '
          'in view: the prompt can\'t appear while you are in another app.',
        ),
        _PinMode.none => const Text(
          'Only if the radio is set to pair without a PIN (Meshtastic "No PIN").',
        ),
      },
      const SizedBox(height: 16),
      FilledButton.icon(
        icon: const Icon(Icons.link),
        label: Text(
          _picked == null
              ? 'Tap a radio above first'
              : 'Pair with ${_picked!.name.isEmpty ? _picked!.address : _picked!.name}',
        ),
        onPressed: _picked != null && _pinValid && c.connected ? _pair : null,
      ),
      if (s.address != null)
        TextButton(
          onPressed: () => setState(() => _choosing = false),
          child: const Text('Keep the current radio'),
        ),
    ]);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }
}

/// Signal strength as bars plus dBm, so "closest radio" is easy to spot.
class _SignalIcon extends StatelessWidget {
  final int rssi;
  const _SignalIcon({required this.rssi});

  @override
  Widget build(BuildContext context) {
    final icon = rssi >= -60
        ? Icons.signal_cellular_alt
        : rssi >= -75
        ? Icons.signal_cellular_alt_2_bar
        : Icons.signal_cellular_alt_1_bar;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 18),
        const SizedBox(width: 4),
        Text('$rssi dBm'),
      ],
    );
  }
}
