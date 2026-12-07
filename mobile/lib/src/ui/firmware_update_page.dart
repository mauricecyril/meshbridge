// "Update firmware" screen: guided, one step at a time.
//
//   1. What the bridge runs now.
//   2. Get the new firmware: newest from GitHub (default) or a file.
//   3. Check: shows version and what was checked (checksum, signature).
//   4. Install: progress, "keep the phone close", Cancel.
//   5. Done, or what went wrong and what to do.

import 'package:material_ui/material_ui.dart';

import '../core/remote_proto.dart';
import '../service/firmware_update_controller.dart';
import '../service/remote_controller.dart';
import 'firmware_settings_page.dart';

class FirmwareUpdatePage extends StatefulWidget {
  final RemoteController remote;
  const FirmwareUpdatePage({super.key, required this.remote});

  @override
  State<FirmwareUpdatePage> createState() => _FirmwareUpdatePageState();
}

class _FirmwareUpdatePageState extends State<FirmwareUpdatePage> {
  late final FirmwareUpdateController u = FirmwareUpdateController(widget.remote);

  @override
  void dispose() {
    u.dispose();
    super.dispose();
  }

  Future<bool> _confirmLeave() async {
    if (!u.busy) return true;
    final leave = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Stop the update?'),
        content: const Text('The bridge keeps its current firmware if you stop now. Nothing breaks either way.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Keep going')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Stop')),
        ],
      ),
    );
    if (leave == true) await u.cancel();
    return leave == true;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([u, widget.remote]),
      builder: (context, _) => PopScope(
        canPop: !u.busy,
        onPopInvokedWithResult: (didPop, _) async {
          if (didPop) return;
          if (await _confirmLeave() && context.mounted) Navigator.of(context).pop();
        },
        child: Scaffold(
          appBar: AppBar(
            title: const Text('Update bridge firmware'),
            actions: [
              IconButton(
                tooltip: 'Firmware settings',
                icon: const Icon(Icons.tune),
                onPressed: u.busy
                    ? null
                    : () =>
                          Navigator.of(context)
                              .push(MaterialPageRoute<void>(builder: (_) => const FirmwareSettingsPage())),
              ),
            ],
          ),
          body: ListView(padding: const EdgeInsets.all(12), children: _body(context)),
        ),
      ),
    );
  }

  List<Widget> _body(BuildContext context) {
    final h = u.hello;
    final theme = Theme.of(context);
    if (!widget.remote.connected && !u.busy && u.step != UpdateStep.done && u.step != UpdateStep.failed) {
      return const [
        _Info(icon: Icons.link_off, text: 'Connect to the bridge first (back on the Bridge board screen).'),
      ];
    }
    if (h == null) return const [_Info(icon: Icons.hourglass_empty, text: 'Waiting for the bridge…')];
    if (h.otaMode == OtaMode.none) {
      return [
        _Info(
          icon: Icons.usb,
          text:
              'This bridge runs firmware ${h.firmware}, which cannot update over Bluetooth yet. '
              'Install the new firmware once over USB (computer with Chrome, or an Android phone with a USB cable); '
              'after that, updates work from here.',
        ),
      ];
    }
    final kind = h.otaMode == OtaMode.esp ? 'ESP32' : 'nRF52840';
    return [
      Card(
        child: ListTile(
          leading: const Icon(Icons.memory),
          title: Text('Now: firmware ${h.firmware}'),
          subtitle: Text(
            '${h.chipLabel ?? kind} · board ${h.board ?? '?'}'
            '${h.signedOnly ? ' · installs signed firmware only' : ''}',
          ),
        ),
      ),
      if (u.step == UpdateStep.start || u.step == UpdateStep.fetching) ...[
        const _Heading('1. Get the new firmware'),
        FilledButton.icon(
          icon: const Icon(Icons.cloud_download),
          label: const Text('Newest from GitHub'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          onPressed: u.busy ? null : u.fetchLatest,
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          icon: const Icon(Icons.folder_open),
          label: Text(
            h.otaMode == OtaMode.esp ? 'Choose a .bin file on this phone' : 'Choose a .zip package on this phone',
          ),
          onPressed: u.busy ? null : u.pickFile,
        ),
        if (u.step == UpdateStep.fetching) ...[
          const SizedBox(height: 16),
          LinearProgressIndicator(value: u.progress > 0 ? u.progress : null),
          const SizedBox(height: 8),
          Text(u.status),
        ],
      ],
      if (u.step == UpdateStep.ready && u.chosen != null) ...[
        const _Heading('2. Check'),
        Card(
          child: ListTile(
            leading: Icon(Icons.verified, color: theme.colorScheme.primary),
            title: Text(u.status),
            subtitle: Text('From ${u.chosen!.source}. ${u.chosen!.note}'),
          ),
        ),
        const _Heading('3. Install'),
        _Info(
          icon: Icons.info_outline,
          text: h.otaMode == OtaMode.esp
              ? 'Takes 1–3 minutes. Keep the phone next to the bridge and this screen open. The bridge keeps bridging '
                    'until it restarts at the end. If anything goes wrong, it keeps its current firmware.'
              : 'Takes 2–4 minutes. The bridge stops bridging, restarts into its update mode, and the app sends the '
                    'firmware. Keep the phone next to it and this screen open.',
        ),
        const SizedBox(height: 8),
        FilledButton.icon(
          icon: const Icon(Icons.system_update),
          label: Text(u.upToDate ? 'Install again anyway' : 'Install now'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          onPressed: u.install,
        ),
        TextButton(onPressed: u.reset, child: const Text('Choose something else')),
      ],
      if (u.step == UpdateStep.sending || u.step == UpdateStep.restarting) ...[
        const _Heading('Installing'),
        LinearProgressIndicator(value: u.step == UpdateStep.restarting ? null : u.progress),
        const SizedBox(height: 8),
        Text('${u.status}${u.step == UpdateStep.sending ? ' ${(u.progress * 100).round()}%' : ''}'),
        const SizedBox(height: 8),
        const _Info(icon: Icons.phone_android, text: 'Keep this screen open and the phone near the bridge.'),
        if (u.step == UpdateStep.sending) TextButton(onPressed: u.cancel, child: const Text('Cancel')),
      ],
      if (u.step == UpdateStep.done) ...[
        Card(
          color: theme.colorScheme.primaryContainer,
          child: ListTile(leading: const Icon(Icons.check_circle), title: Text(u.status)),
        ),
        const _Info(icon: Icons.settings_backup_restore, text: 'Radios, channel pairs and pairings were kept.'),
        FilledButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Back to the bridge')),
      ],
      if (u.step == UpdateStep.failed) ...[
        Card(
          color: theme.colorScheme.errorContainer,
          child: ListTile(
            leading: const Icon(Icons.error_outline),
            title: Text(u.error ?? 'Something went wrong.'),
            subtitle: u.recovery != null ? Text(u.recovery!) : null,
          ),
        ),
        if (u.canResendDfu) ...[
          FilledButton(onPressed: u.resendDfu, child: const Text('Send again')),
          TextButton(onPressed: u.reset, child: const Text('Start over')),
        ] else
          FilledButton(onPressed: u.reset, child: const Text('Try again')),
      ],
    ];
  }
}

class _Heading extends StatelessWidget {
  final String text;
  const _Heading(this.text);
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
    child: Text(text, style: Theme.of(context).textTheme.titleMedium),
  );
}

class _Info extends StatelessWidget {
  final IconData icon;
  final String text;
  const _Info({required this.icon, required this.text});
  @override
  Widget build(BuildContext context) => Card(
    child: ListTile(leading: Icon(icon), title: Text(text)),
  );
}
