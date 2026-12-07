import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:universal_ble/universal_ble.dart';

import '../core/text.dart';
import '../service/settings_store.dart';

/// Scans for radios offering [serviceUuid] (or whose name starts with one of
/// [namePrefixes]) and returns the one the user taps.
class DevicePickerPage extends StatefulWidget {
  final String kind;
  final String serviceUuid;
  final List<String> namePrefixes;

  const DevicePickerPage({super.key, required this.kind, required this.serviceUuid, this.namePrefixes = const []});

  @override
  State<DevicePickerPage> createState() => _DevicePickerPageState();
}

class _DevicePickerPageState extends State<DevicePickerPage> {
  static const _maxResults = 100;
  final Map<String, BleDevice> _found = {};
  StreamSubscription<BleDevice>? _sub;
  Timer? _stopTimer;
  bool _scanning = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _scan();
  }

  Future<void> _scan() async {
    setState(() {
      _error = null;
      _found.clear();
    });
    try {
      await UniversalBle.requestPermissions();
      if (!await UniversalBle.hasPermissions()) {
        if (!mounted) return;
        setState(() => _error = 'Bluetooth permission is needed to find radios.');
        return;
      }
      // The page may have closed during the permission prompt: start nothing.
      if (!mounted) return;
      await _sub?.cancel();
      _sub = UniversalBle.scanStream.listen((d) {
        if (!mounted || (_found.length >= _maxResults && !_found.containsKey(d.deviceId))) return;
        setState(() => _found[d.deviceId] = d);
      });
      await UniversalBle.startScan(
        scanFilter: ScanFilter(withServices: [widget.serviceUuid], withNamePrefix: widget.namePrefixes),
      );
      if (!mounted) {
        // Closed while the scan was starting; dispose() may have run first,
        // so release the listener and the scan here.
        await _sub?.cancel();
        await _stopScan();
        return;
      }
      setState(() => _scanning = true);
      _stopTimer?.cancel();
      _stopTimer = Timer(const Duration(seconds: 20), _stopScan); // scanning drains battery
    } catch (e) {
      if (mounted) setState(() => _error = 'Scan failed: $e');
    }
  }

  Future<void> _stopScan() async {
    _stopTimer?.cancel();
    _stopTimer = null;
    try {
      await UniversalBle.stopScan();
    } catch (_) {}
    if (mounted) setState(() => _scanning = false);
  }

  @override
  void dispose() {
    _stopTimer?.cancel();
    _sub?.cancel();
    UniversalBle.stopScan().catchError((_) {});
    super.dispose();
  }

  /// Advertised names come from any nearby device, so they are cleaned of
  /// control and bidi characters before they are shown.
  static String _label(BleDevice d) {
    final name = cleanText(d.name ?? '', 40);
    return name.isEmpty ? 'Unnamed device' : name;
  }

  @override
  Widget build(BuildContext context) {
    final devices = _found.values.toList()..sort((a, b) => (b.rssi ?? -999).compareTo(a.rssi ?? -999));
    return Scaffold(
      appBar: AppBar(
        title: Text('Choose ${widget.kind} radio'),
        actions: [
          if (_scanning)
            const Padding(
              padding: EdgeInsets.all(16),
              child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
            )
          else
            IconButton(tooltip: 'Scan again', icon: const Icon(Icons.refresh), onPressed: _scan),
        ],
      ),
      body: ListView(
        children: [
          if (_error != null) ListTile(leading: const Icon(Icons.error_outline), title: Text(_error!)),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              'Make sure the radio is on, has Bluetooth enabled, and is not connected to another app. '
              'Your phone may ask for the radio\'s pairing PIN the first time the bridge connects.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          for (final d in devices)
            ListTile(
              leading: const Icon(Icons.router),
              title: Text(_label(d)),
              subtitle: Text(d.deviceId),
              trailing: Text(d.rssi != null ? '${d.rssi} dBm' : ''),
              onTap: () async {
                await _stopScan();
                if (context.mounted) Navigator.pop(context, SavedRadio(d.deviceId, cleanText(d.name ?? '', 40)));
              },
            ),
          if (devices.isEmpty && !_scanning && _error == null)
            const ListTile(title: Text('No radios found. Tap refresh to scan again.')),
        ],
      ),
    );
  }
}
