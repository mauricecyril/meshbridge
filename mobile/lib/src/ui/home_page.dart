import 'package:material_ui/material_ui.dart';

import '../ble/radio_link.dart';
import '../core/bridge_core.dart';
import '../core/meshcore_proto.dart';
import '../core/meshtastic_proto.dart';
import '../core/passthrough.dart';
import '../service/bridge_controller.dart';
import '../service/remote_controller.dart';
import '../service/settings_store.dart';
import 'about_page.dart';
import 'channel_pair_dialog.dart';
import 'device_picker_page.dart';
import 'remote_bridge_page.dart';
import 'settings_page.dart';
import 'usb_flash_page.dart';

class HomePage extends StatelessWidget {
  final BridgeController controller;
  final RemoteController remote;
  const HomePage({super.key, required this.controller, required this.remote});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final c = controller;
        return Scaffold(
          appBar: AppBar(
            title: const Text('MeshBridge'),
            actions: [
              IconButton(
                tooltip: 'Bluetooth bridge board (remote control)',
                icon: const Icon(Icons.developer_board),
                onPressed: () => _openRemote(context),
              ),
              IconButton(
                tooltip: 'Settings',
                icon: const Icon(Icons.settings),
                onPressed: () =>
                    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => SettingsPage(controller: c))),
              ),
              IconButton(
                tooltip: 'About and credits',
                icon: const Icon(Icons.info_outline),
                onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const AboutPage())),
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.all(12),
            children: [
              Card(
                child: ListTile(
                  leading: const Icon(Icons.developer_board),
                  title: const Text('Have a Bluetooth bridge board?'),
                  subtitle: const Text(
                    'An ESP32-S3 or nRF52840 running meshbridge. Set it up and watch it from here. It then bridges the radios '
                    'by itself; this phone does not need to stay nearby.',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _openRemote(context),
                ),
              ),
              Card(
                child: ListTile(
                  leading: const Icon(Icons.usb),
                  title: const Text('Make a new bridge board'),
                  subtitle: const Text(
                    'Put the bridge firmware on an ESP32 board with a USB cable (Android), or see how to do it from a '
                    'computer.',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () =>
                      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const UsbFlashPage())),
                ),
              ),
              _ModeCard(controller: c),
              _RadioCard(
                title: c.mode.twoMeshtastic ? 'Meshtastic radio A (e.g. LongFast)' : 'Meshtastic radio',
                radio: c.meshtasticRadio,
                link: c.meshtastic,
                enabled: !c.running,
                onChoose: () async {
                  final r = await _pick(context, c.mode.meshtasticName, MeshtasticUuids.service, const []);
                  if (r != null) await c.setMeshtasticRadio(r);
                },
              ),
              if (c.mode.twoMeshtastic)
                _RadioCard(
                  title: 'Meshtastic radio B (e.g. LongTurbo)',
                  radio: c.meshtasticBRadio,
                  link: c.meshtasticB,
                  enabled: !c.running,
                  onChoose: () async {
                    final r = await _pick(context, 'Meshtastic B', MeshtasticUuids.service, const []);
                    if (r != null) await c.setMeshtasticBRadio(r);
                  },
                )
              else
                _RadioCard(
                  title: 'MeshCore radio (BLE companion)',
                  radio: c.meshcoreRadio,
                  link: c.meshcore,
                  enabled: !c.running,
                  onChoose: () async {
                    final r = await _pick(context, 'MeshCore', MeshCoreUuids.service, const ['MeshCore']);
                    if (r != null) await c.setMeshcoreRadio(r);
                  },
                ),
              _ChannelsCard(controller: c),
              if (c.mode.twoMeshtastic) _PassthroughCard(controller: c),
              const SizedBox(height: 8),
              FilledButton.icon(
                icon: Icon(c.running ? Icons.stop : Icons.play_arrow),
                label: Text(c.running ? 'Stop bridge' : 'Start bridge'),
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                onPressed: c.busy
                    ? null
                    : () async {
                        if (c.running) {
                          await c.stop();
                          return;
                        }
                        final err = await c.start();
                        if (err != null && context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
                        }
                      },
              ),
              const SizedBox(height: 8),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      _Stat('To ${c.mode.meshtasticName}', c.relayedToMeshtastic),
                      _Stat('To ${c.mode.otherName}', c.relayedToMeshcore),
                      _Stat('Not relayed', c.dropped),
                    ],
                  ),
                ),
              ),
              Card(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const ListTile(title: Text('Activity'), dense: true),
                    for (final e in c.logNewestFirst.take(60))
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                        child: Text('${_hhmmss(e.time)}  ${e.text}', style: Theme.of(context).textTheme.bodySmall),
                      ),
                    const SizedBox(height: 8),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  static String _hhmmss(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';

  void _openRemote(BuildContext context) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => RemoteBridgePage(controller: remote)));

  static Future<SavedRadio?> _pick(BuildContext context, String kind, String service, List<String> prefixes) {
    return Navigator.of(context).push<SavedRadio>(
      MaterialPageRoute(
        builder: (_) => DevicePickerPage(kind: kind, serviceUuid: service, namePrefixes: prefixes),
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  final String label;
  final int value;
  const _Stat(this.label, this.value);

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Text('$value', style: Theme.of(context).textTheme.headlineSmall),
      Text(label, style: Theme.of(context).textTheme.bodySmall),
    ],
  );
}

class _RadioCard extends StatelessWidget {
  final String title;
  final SavedRadio? radio;
  final RadioLink link;
  final bool enabled;
  final VoidCallback onChoose;

  const _RadioCard({
    required this.title,
    required this.radio,
    required this.link,
    required this.enabled,
    required this.onChoose,
  });

  @override
  Widget build(BuildContext context) {
    final state = link.state;
    final color = switch (state) {
      LinkState.ready => Colors.green,
      LinkState.connecting => Colors.amber,
      LinkState.retrying => Colors.orange,
      LinkState.idle => Colors.grey,
    };
    var status = BridgeController.describe(state);
    if (state == LinkState.retrying) status += ' (next try in ~${link.retryInSeconds}s)';
    return Card(
      child: ListTile(
        leading: Icon(Icons.bluetooth, color: color),
        title: Text(title),
        subtitle: Text(radio == null ? 'Not chosen' : '${radio!.name.isEmpty ? radio!.id : radio!.name}\n$status'),
        isThreeLine: radio != null,
        trailing: TextButton(onPressed: enabled ? onChoose : null, child: const Text('Choose')),
      ),
    );
  }
}

/// What this phone bridges: MeshCore with Meshtastic, or two Meshtastic
/// radios on different presets or frequencies.
class _ModeCard extends StatelessWidget {
  final BridgeController controller;
  const _ModeCard({required this.controller});

  @override
  Widget build(BuildContext context) {
    final c = controller;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('What to bridge', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            SegmentedButton<BridgeMode>(
              segments: const [
                ButtonSegment(value: BridgeMode.meshcoreMeshtastic, label: Text('MeshCore ⇄ Meshtastic')),
                ButtonSegment(value: BridgeMode.meshtasticMeshtastic, label: Text('Meshtastic ⇄ Meshtastic')),
              ],
              selected: {c.mode},
              onSelectionChanged: c.running || c.busy ? null : (v) => c.setMode(v.first),
            ),
            const SizedBox(height: 8),
            Text(
              c.mode.twoMeshtastic
                  ? 'Two Meshtastic radios whose meshes can\'t hear each other, for example one set to the LongFast '
                        'preset and one to LongTurbo (or the same preset on another frequency slot). Set each radio\'s '
                        'preset in the Meshtastic app first.'
                  : 'A MeshCore companion radio and a Meshtastic radio.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}

class _ChannelsCard extends StatelessWidget {
  final BridgeController controller;
  const _ChannelsCard({required this.controller});

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final pairs = c.config.channels;
    return Card(
      child: Column(
        children: [
          ListTile(
            title: const Text('Channel pairs'),
            subtitle: Text(
              c.mode.twoMeshtastic
                  ? 'Slot numbers on each radio (0 = primary channel)'
                  : 'Slot numbers on each radio (0 = primary / Public)',
            ),
            trailing: IconButton(
              tooltip: 'Add pair',
              icon: const Icon(Icons.add),
              onPressed: c.running || pairs.length >= 16
                  ? null
                  : () async {
                      final p = await showDialog<ChannelPair>(
                        context: context,
                        builder: (_) => ChannelPairDialog(mode: c.mode),
                      );
                      if (p != null && !pairs.contains(p)) {
                        await c.updateConfig(c.config.copyWith(channels: [...pairs, p]));
                      }
                    },
            ),
          ),
          for (final p in pairs)
            ListTile(
              dense: true,
              title: Text(pairLabel(p, c.mode)),
              subtitle: c.mode.twoMeshtastic && c.config.passthrough != Passthrough.off && c.running
                  ? Text(c.pairPassesEncrypted(p) ? 'crosses encrypted (same channel on both radios)' : 'crosses as tagged text')
                  : null,
              trailing: IconButton(
                tooltip: 'Remove',
                icon: const Icon(Icons.delete_outline),
                onPressed: c.running ? null : () => c.updateConfig(c.config.copyWith(channels: [...pairs]..remove(p))),
              ),
            ),
        ],
      ),
    );
  }
}

/// Meshtastic-to-Meshtastic: whether channels with the same name and key on
/// both radios cross as the original encrypted packets.
class _PassthroughCard extends StatelessWidget {
  final BridgeController controller;
  const _PassthroughCard({required this.controller});

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final small = Theme.of(context).textTheme.bodySmall;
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
              selected: {c.config.passthrough},
              onSelectionChanged: c.busy ? null : (v) => c.updateConfig(c.config.copyWith(passthrough: v.first)),
            ),
            const SizedBox(height: 8),
            Text(
              'Off: every channel pair crosses as tagged text ("[MTA] Name: hi").\n'
              'Channels: a pair whose two slots hold the same channel (same name AND key, e.g. a private '
              'channel both groups kept) crosses as the original encrypted messages: the real sender, in that '
              'channel, no tag. The bridge never sees the text. Other pairs stay tagged text.\n'
              'Channels + DMs: also direct messages to people on the other mesh.\n'
              'The first time, the bridge turns on MQTT "proxy to client" and channel uplink/downlink on both '
              'radios; they restart once.',
              style: small,
            ),
            if (c.running && c.config.passthrough != Passthrough.off) ...[
              const SizedBox(height: 8),
              Text(
                'Status: ${c.passthroughState}${c.passthroughDetail.isEmpty ? '' : ' (${c.passthroughDetail})'}'
                ' · A → B ${c.passedAtoB} · B → A ${c.passedBtoA}',
                style: small,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
