// "Install on a new board" (Android only): puts the bridge firmware on an
// ESP32 board over a USB-OTG cable, then reads the board's pairing passkey
// over the same cable so the person can pair the app straight away.
//
// iPhones cannot do this (iOS gives apps no access to USB serial devices):
// the screen says so and points to the web flasher on a computer.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:usb_serial/usb_serial.dart';

import '../firmware/esp_loader.dart';
import '../firmware/firmware_catalog.dart';
import '../firmware/firmware_source.dart';
import '../firmware/usb_serial_link.dart';
import '../service/settings_store.dart';
import 'board_picture.dart';

/// The web flasher, for computers (and for iPhone users).
const String webFlasherHint =
    'On a computer, open the MeshBridge web flasher in Chrome or Edge (link in the project\'s README), '
    'pick your board and click Install.';

enum _Step { loading, pickBoard, plugIn, working, done, failed }

class UsbFlashPage extends StatefulWidget {
  const UsbFlashPage({super.key});

  @override
  State<UsbFlashPage> createState() => _UsbFlashPageState();
}

class _UsbFlashPageState extends State<UsbFlashPage> {
  _Step _step = _Step.loading;
  FirmwareCatalog? _catalog;
  FirmwareBoard? _board;
  String _status = '';
  String? _error;
  double _progress = 0;
  String? _passkey;
  bool _cancelled = false;
  GitHubFirmwareSource? _src;

  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid) _loadCatalog();
  }

  @override
  void dispose() {
    _cancelled = true;
    _src?.close();
    super.dispose();
  }

  void _set(_Step s, [String status = '']) {
    if (!mounted) return;
    setState(() {
      _step = s;
      _status = status;
    });
  }

  Future<void> _loadCatalog() async {
    _set(_Step.loading, 'Getting the list of boards from GitHub…');
    final settings = FirmwareSettings();
    try {
      _src?.close();
      _src = GitHubFirmwareSource(
        repo: await settings.repo() ?? defaultFirmwareRepo,
        tag: await settings.tag() ?? defaultFirmwareTag,
        token: await settings.token(),
      );
      _catalog = await _src!.catalog();
      _set(_Step.pickBoard);
    } on FirmwareSourceException catch (e) {
      _failWith(e.message);
    } on ArgumentError {
      _failWith('The firmware source in Firmware settings is not valid.');
    }
  }

  void _failWith(String message) {
    if (!mounted) return;
    setState(() {
      _error = message;
      _step = _Step.failed;
    });
  }

  Future<void> _install() async {
    final board = _board, src = _src;
    if (board == null || src == null) return;
    setState(() {
      _error = null;
      _progress = 0;
      _passkey = null;
    });
    _set(_Step.working, 'Downloading the firmware…');
    // 1. Download and check every part.
    final parts = <FlashPart>[];
    try {
      for (final f in board.flash) {
        final bytes = await src.download(f.name);
        final check = checkFirmware(bytes: bytes, file: f, board: board.board, version: _catalog!.version);
        if (!check.ok) return _failWith(check.message);
        parts.add(FlashPart(f.offset!, bytes));
      }
    } on FirmwareSourceException catch (e) {
      return _failWith(e.message);
    }
    if (_cancelled) return;
    // 2. Find the board on USB.
    _set(_Step.working, 'Looking for the board on USB…');
    final List<UsbDevice> devices;
    try {
      devices = await UsbSerialLink.devices();
    } catch (_) {
      return _failWith('Could not look for USB devices.');
    }
    if (devices.isEmpty) {
      return _failWith(
        'No board found. Check the cable: it must be a data cable, connected through a USB-OTG adapter if your '
        'phone needs one. Then try again.',
      );
    }
    final device = devices.length == 1 ? devices.first : await _chooseDevice(devices);
    if (device == null) return _set(_Step.plugIn);
    UsbSerialLink? link;
    try {
      link = await UsbSerialLink.open(device);
      await flashEsp32(
        link: link,
        expectedChip: board.chip,
        parts: parts,
        onStep: (s) => _set(_Step.working, s),
        onProgress: (f) {
          if (mounted) setState(() => _progress = f);
        },
      );
    } on EspLoaderException catch (e) {
      await link?.close();
      return _failWith('${e.message}\n\n${board.bootHint}');
    } catch (e) {
      await link?.close();
      return _failWith('USB error: $e');
    }
    await link.close();
    // 3. Read the pairing passkey over the cable.
    _set(_Step.working, 'Reading the pairing passkey from the board…');
    await Future<void>.delayed(const Duration(seconds: 3));
    _passkey = await _readPasskey(device);
    _set(_Step.done);
  }

  Future<UsbDevice?> _chooseDevice(List<UsbDevice> devices) => showDialog<UsbDevice>(
    context: context,
    builder: (_) => SimpleDialog(
      title: const Text('Which USB device is the board?'),
      children: [
        for (final d in devices)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, d),
            child: Text('${d.productName ?? 'USB device'} (${d.manufacturerName ?? '?'})'),
          ),
      ],
    ),
  );

  /// Asks the new firmware for its passkey over the USB console. Null if the
  /// board did not answer (it can be read later from any serial monitor).
  static Future<String?> _readPasskey(UsbDevice device) async {
    UsbSerialLink? link;
    StreamSubscription<Uint8List>? sub;
    try {
      // The board may have re-appeared on USB after its restart.
      final now = await UsbSerialLink.devices();
      final again = now.where((d) => d.vid == device.vid && d.pid == device.pid).toList();
      if (again.isEmpty) return null;
      link = await UsbSerialLink.open(again.first);
      // Lines idle: on boards with an auto-reset circuit this keeps the chip running.
      await link.setDtr(false);
      await link.setRts(false);
      final found = Completer<String?>();
      final text = StringBuffer();
      final pattern = RegExp(r'passkey(?: for the phone app:)? (\d{6})');
      sub = link.input.listen((bytes) {
        text.write(utf8.decode(bytes, allowMalformed: true));
        final m = pattern.firstMatch(text.toString());
        if (m != null && !found.isCompleted) found.complete(m.group(1));
        if (text.length > 8192) {
          final keep = text.toString().substring(text.length - 512);
          text
            ..clear()
            ..write(keep);
        }
      });
      for (var i = 0; i < 3 && !found.isCompleted; i++) {
        await link.write(Uint8List.fromList(utf8.encode('passkey\r\n')));
        await Future.any([found.future, Future<void>.delayed(const Duration(seconds: 2))]);
      }
      return found.isCompleted ? await found.future : null;
    } catch (_) {
      return null;
    } finally {
      await sub?.cancel();
      await link?.close();
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _step != _Step.working,
      child: Scaffold(
        appBar: AppBar(title: const Text('Install on a new board')),
        body: ListView(padding: const EdgeInsets.all(12), children: _body(context)),
      ),
    );
  }

  List<Widget> _body(BuildContext context) {
    final theme = Theme.of(context);
    if (!Platform.isAndroid) {
      return const [
        Card(
          child: ListTile(
            leading: Icon(Icons.phone_iphone),
            title: Text('iPhones and iPads cannot install firmware over USB'),
            subtitle: Text(
              'iOS does not let apps talk to USB serial devices. $webFlasherHint\n\n'
              'Once the bridge firmware is on the board, this app can update it over Bluetooth.',
            ),
          ),
        ),
      ];
    }
    switch (_step) {
      case _Step.loading:
        return [const LinearProgressIndicator(), const SizedBox(height: 8), Text(_status)];
      case _Step.pickBoard:
        final groups = <String, List<FirmwareBoard>>{};
        for (final b in _catalog!.boards) {
          groups.putIfAbsent(b.group, () => []).add(b);
        }
        return [
          const _Note(
            'Pick your board. You need a USB data cable, and a USB-OTG adapter if your phone has no matching '
            'socket. This erases what is on the board.',
          ),
          for (final g in groups.entries) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 16, 4, 4),
              child: Text(g.key, style: theme.textTheme.titleMedium),
            ),
            for (final b in g.value)
              Card(
                child: ListTile(
                  leading: BoardPicture(b.picture),
                  title: Text(b.name),
                  subtitle: b.canFlashOverUsb
                      ? null
                      : const Text(
                          'Not with this screen: copy the .uf2 file onto the board instead (see the web flasher).',
                        ),
                  enabled: b.canFlashOverUsb,
                  onTap: () {
                    _board = b;
                    _set(_Step.plugIn);
                  },
                ),
              ),
          ],
          const SizedBox(height: 8),
          Text('Firmware version ${_catalog!.version}', style: theme.textTheme.bodySmall),
        ];
      case _Step.plugIn:
        final b = _board!;
        return [
          Card(
            child: ListTile(leading: BoardPicture(b.picture), title: Text(b.name)),
          ),
          const _Note('1. Connect the board to this phone with the USB cable.'),
          const _Note('2. Tap Install. Android asks whether the app may use the USB device: tap OK.'),
          _Note('If it does not start: ${b.bootHint}'),
          const SizedBox(height: 8),
          FilledButton.icon(
            icon: const Icon(Icons.usb),
            label: const Text('Install'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: _install,
          ),
          TextButton(onPressed: () => _set(_Step.pickBoard), child: const Text('Pick another board')),
        ];
      case _Step.working:
        return [
          LinearProgressIndicator(value: _progress > 0 ? _progress : null),
          const SizedBox(height: 8),
          Text('$_status${_progress > 0 ? ' ${(_progress * 100).round()}%' : ''}'),
          const SizedBox(height: 8),
          const _Note('Keep the cable connected and this screen open. This takes 1–3 minutes.'),
        ];
      case _Step.done:
        final pk = _passkey;
        return [
          Card(
            color: theme.colorScheme.primaryContainer,
            child: const ListTile(leading: Icon(Icons.check_circle), title: Text('The bridge firmware is installed.')),
          ),
          if (pk != null)
            Card(
              child: ListTile(
                leading: const Icon(Icons.key),
                title: Text(pk, style: theme.textTheme.headlineMedium?.copyWith(letterSpacing: 4)),
                subtitle: const Text(
                  'Its pairing passkey. Write it down: you type it once, when the app pairs with the bridge.',
                ),
              ),
            )
          else
            const _Note(
              'Could not read the pairing passkey over USB. Unplug and plug the board in again, then open a serial '
              'monitor at 115200 baud and type "passkey".',
            ),
          _Note(
            'Next: unplug the board, power it from any USB charger, and open "Bridge board" → Guided setup '
            'within 2 minutes. To pair later: ${_board?.pairHint ?? ''}',
          ),
          FilledButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Done')),
        ];
      case _Step.failed:
        return [
          Card(
            color: theme.colorScheme.errorContainer,
            child: ListTile(leading: const Icon(Icons.error_outline), title: Text(_error ?? 'Something went wrong.')),
          ),
          const _Note('Nothing is broken: you can always try again. $webFlasherHint'),
          FilledButton(
            onPressed: _catalog == null ? _loadCatalog : () => _set(_board == null ? _Step.pickBoard : _Step.plugIn),
            child: const Text('Try again'),
          ),
        ];
    }
  }
}

class _Note extends StatelessWidget {
  final String text;
  const _Note(this.text);
  @override
  Widget build(BuildContext context) => Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: Text(text));
}
