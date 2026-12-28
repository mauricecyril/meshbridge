// Widgets shared by the ESP32 bridge screen and its setup wizard.

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/bridge_core.dart';
import '../core/remote_proto.dart';
import '../service/remote_controller.dart';

/// Where a radio is in the bridge's connect-and-pair sequence, as a short
/// checklist a first-time user can follow.
class RadioPairingProgress extends StatelessWidget {
  final RemoteRadioStatus status;
  final RemoteFailure? failure;
  const RadioPairingProgress({super.key, required this.status, this.failure});

  static const _steps = [
    (RemoteRadioState.searching, 'Looking for the radio'),
    (RemoteRadioState.connecting, 'Connecting'),
    (RemoteRadioState.pairing, 'Pairing (PIN check)'),
    (RemoteRadioState.setup, 'Getting ready'),
    (RemoteRadioState.ready, 'Connected'),
  ];

  /// Which step of [_steps] a failure code belongs to (-1: none in particular).
  static int _failedStep(String code) => switch (code) {
    'not_found' => 0,
    'connect_failed' || 'timeout' => 1,
    'wrong_pin' || 'pair_failed' || 'pin_timeout' => 2,
    'wrong_firmware' || 'silent' => 3,
    _ => -1,
  };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final failed = failure != null && status.state != RemoteRadioState.ready;
    // After a failure the bridge reports "waiting"; show the step that failed
    // instead, with a red mark, so the user sees how far it got.
    final failedAt = failed ? _failedStep(failure!.code) : -1;
    final current = failedAt >= 0 ? failedAt : _steps.indexWhere((s) => s.$1 == status.state);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < _steps.length; i++)
          ListTile(
            dense: true,
            visualDensity: VisualDensity.compact,
            leading: switch (i) {
              _ when status.state == RemoteRadioState.ready || i < current => Icon(
                Icons.check_circle,
                color: Colors.green.shade600,
              ),
              _ when i == failedAt => Icon(Icons.cancel, color: cs.error),
              _ when i == current && !failed => const SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
              _ => Icon(Icons.radio_button_unchecked, color: cs.outline),
            },
            title: Text(_steps[i].$2, style: i == current ? const TextStyle(fontWeight: FontWeight.w600) : null),
            subtitle: i == 2 && status.waitingForPin ? const Text('Waiting for you to type the PIN') : null,
          ),
        if (status.state == RemoteRadioState.waiting && !failed)
          const Padding(padding: EdgeInsets.only(left: 16), child: Text('Waiting a few seconds before the next try…')),
      ],
    );
  }
}

/// A plain-language explanation of why a radio could not be reached, with
/// the actions that usually fix it.
class FailureCard extends StatelessWidget {
  final RemoteFailure failure;
  final VoidCallback? onRetry;
  final VoidCallback? onChangePin;
  final VoidCallback? onChooseOther;
  final BridgeMode mode;
  const FailureCard({
    super.key,
    required this.failure,
    this.onRetry,
    this.onChangePin,
    this.onChooseOther,
    this.mode = BridgeMode.meshcoreMeshtastic,
  });

  @override
  Widget build(BuildContext context) {
    final help = FailureHelp.forCode(failure.code, failure.radio, mode);
    final cs = Theme.of(context).colorScheme;
    return Card(
      color: cs.errorContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.error_outline, color: cs.onErrorContainer),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    help.title,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(color: cs.onErrorContainer),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(help.advice, style: TextStyle(color: cs.onErrorContainer)),
            const SizedBox(height: 4),
            Text(
              'The bridge also keeps retrying by itself.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.onErrorContainer),
            ),
            const SizedBox(height: 8),
            Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 4,
              children: [
                if (onChooseOther != null)
                  TextButton(onPressed: onChooseOther, child: const Text('Choose another radio')),
                if (onChangePin != null && help.aboutPin)
                  TextButton(onPressed: onChangePin, child: const Text('Change PIN')),
                if (onRetry != null) FilledButton(onPressed: onRetry, child: const Text('Try again')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Asks for a radio's six-digit pairing PIN. The PIN is sent to the bridge
/// and never stored on the phone. With [optional], an empty answer means
/// "no PIN" and is returned as ''.
class PinDialog extends StatefulWidget {
  final RemoteRadioId radio;
  final bool optional;

  /// Set when the radio is waiting for its PIN right now: the dialog closes by
  /// itself when the radio stops waiting (its next try shows a new PIN).
  final RemoteController? promptFrom;
  final BridgeMode mode;
  const PinDialog({
    super.key,
    required this.radio,
    this.optional = false,
    this.promptFrom,
    this.mode = BridgeMode.meshcoreMeshtastic,
  });

  @override
  State<PinDialog> createState() => _PinDialogState();
}

class _PinDialogState extends State<PinDialog> {
  final _text = TextEditingController();
  bool _show = false;

  @override
  void initState() {
    super.initState();
    widget.promptFrom?.addListener(_closeIfOver);
  }

  void _closeIfOver() {
    if (!mounted || widget.promptFrom!.isAwaitingPin(widget.radio)) return;
    widget.promptFrom!.removeListener(_closeIfOver);
    // This dialog itself, even if something else was opened on top of it.
    final route = ModalRoute.of(context);
    if (route != null && route.isActive) Navigator.of(context).removeRoute(route);
  }

  @override
  void dispose() {
    widget.promptFrom?.removeListener(_closeIfOver);
    _text.dispose();
    super.dispose();
  }

  String get _help => widget.radio.isMeshtasticIn(widget.mode)
      ? 'Meshtastic: Settings › Bluetooth › Pairing mode. Fixed PIN (default 123456) is easiest; '
            'with Random PIN, the PIN shows on the radio\'s screen while it pairs.'
      : 'MeshCore companion: the BLE PIN shown on the radio\'s screen or set in the MeshCore app '
            '(default 123456).';

  @override
  Widget build(BuildContext context) {
    final valid = isValidPin(_text.text) || (widget.optional && _text.text.isEmpty);
    return AlertDialog(
      title: Text(
        widget.promptFrom != null
            ? '${widget.radio.labelIn(widget.mode)} radio PIN needed'
            : '${widget.radio.labelIn(widget.mode)} pairing PIN',
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.promptFrom != null)
            const Padding(
              padding: EdgeInsets.only(bottom: 8),
              child: Text('The bridge is pairing with the radio now. Type the PIN within 30 seconds.'),
            ),
          TextField(
            controller: _text,
            autofocus: true,
            obscureText: !_show,
            keyboardType: TextInputType.number,
            maxLength: 6,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(
              labelText: widget.optional ? 'PIN (leave empty if none)' : 'PIN',
              suffixIcon: IconButton(
                tooltip: _show ? 'Hide' : 'Show',
                icon: Icon(_show ? Icons.visibility_off : Icons.visibility),
                onPressed: () => setState(() => _show = !_show),
              ),
            ),
            onChanged: (_) => setState(() {}),
          ),
          Text(_help, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(onPressed: valid ? () => Navigator.pop(context, _text.text) : null, child: const Text('OK')),
      ],
    );
  }
}
